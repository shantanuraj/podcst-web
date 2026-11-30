import { cookies } from 'next/headers';
import { sql } from '../db';
import { readSession, renewSession } from './session-record';

const SESSION_COOKIE = 'session';

const store = (
  cookieStore: Awaited<ReturnType<typeof cookies>>,
  id: string,
  expiresAt: Date,
) =>
  cookieStore.set(SESSION_COOKIE, id, {
    httpOnly: true,
    secure: process.env.NODE_ENV === 'production',
    sameSite: 'lax',
    expires: expiresAt,
    path: '/',
  });

export async function setSessionCookie({
  id,
  expiresAt,
}: {
  id: string;
  expiresAt: Date;
}) {
  const cookieStore = await cookies();
  const previous = cookieStore.get(SESSION_COOKIE)?.value;
  if (previous && previous !== id)
    await sql`DELETE FROM sessions WHERE id = ${previous}`;
  store(cookieStore, id, expiresAt);
}

/** Cookie value only; callers must validate it against an unexpired session. */
export async function getSessionId() {
  const cookieStore = await cookies();
  return cookieStore.get(SESSION_COOKIE)?.value;
}

export async function getSession() {
  const sessionId = await getSessionId();
  return sessionId ? readSession(sql, sessionId) : null;
}

export async function checkSession() {
  const session = await getSession();
  if (!session?.renewable) return session;
  try {
    const expiresAt = await renewSession(sql, session.id);
    if (expiresAt) store(await cookies(), session.id, expiresAt);
  } catch (error) {
    console.error(
      'Session renewal refused',
      (error as { code?: unknown } | null)?.code,
    );
  }
  return session;
}

export async function deleteSession(): Promise<void> {
  const cookieStore = await cookies();
  const sessionId = cookieStore.get(SESSION_COOKIE)?.value;

  if (sessionId) {
    await sql`DELETE FROM sessions WHERE id = ${sessionId}`;
  }

  cookieStore.delete(SESSION_COOKIE);
}
