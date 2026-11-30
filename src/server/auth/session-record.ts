import { randomBytes } from 'node:crypto';
import type postgres from 'postgres';
import { accountErasure, requireActiveAccount } from './account-guard';

const IDLE_DAYS = 180;

export const generateId = () => randomBytes(20).toString('hex');

const idleFor = (sql: postgres.ISql, days: number) =>
  sql`now() + interval '1 day' * ${days}`;

export async function insertSession(sql: postgres.ISql, userId: string) {
  await requireActiveAccount(sql, userId);
  const id = generateId();
  const [session] = await sql`
    INSERT INTO sessions (id, user_id, expires_at)
    VALUES (${id}, ${userId}, ${idleFor(sql, IDLE_DAYS)})
    RETURNING expires_at
  `;
  return { id, expiresAt: session.expires_at as Date };
}

export async function readSession(sql: postgres.ISql, id: string) {
  const [session] = await sql`
    SELECT
      s.id,
      s.user_id,
      u.email,
      u.name,
      u.image,
      EXISTS(SELECT 1 FROM passkeys p WHERE p.user_id = u.id) AS has_passkey,
      s.expires_at < ${idleFor(sql, IDLE_DAYS - 1)} AS renewable
    FROM sessions s
    JOIN users u ON u.id = s.user_id
    WHERE s.id = ${id} AND s.expires_at > now()
  `;
  if (!session) return null;
  return {
    id: session.id as string,
    userId: session.user_id as string,
    email: session.email as string,
    name: session.name as string | null,
    image: session.image as string | null,
    hasPasskey: session.has_passkey as boolean,
    renewable: session.renewable as boolean,
  };
}

export async function renewSession(sql: postgres.ISql, id: string) {
  const [session] = await sql`
    UPDATE sessions SET expires_at = ${idleFor(sql, IDLE_DAYS)}
    WHERE id = ${id}
      AND expires_at > now()
      AND expires_at < ${idleFor(sql, IDLE_DAYS - 1)}
      AND NOT EXISTS (${accountErasure(sql, sql`sessions.user_id`)})
    RETURNING expires_at
  `;
  return session ? (session.expires_at as Date) : null;
}
