import {
  afterAll,
  beforeAll,
  describe,
  expect,
  mock,
  spyOn,
  test,
} from 'bun:test';
import { randomUUID } from 'node:crypto';
import postgres from 'postgres';
import { startPostgres } from '../../../scripts/lib/postgres-sandbox';
import { createSchemaFixture } from '../../../scripts/lib/schema-fixture';
import { insertSession, renewSession } from './session-record';

const DAY = 86_400_000;

describe.skipIf(!process.env.PG_BIN)(
  'session renewal on disposable PostgreSQL',
  () => {
    let cluster: ReturnType<typeof startPostgres>;
    let sql: postgres.Sql;
    let unprivileged: postgres.Sql;
    let service: typeof import('./session');
    let cookie: string | undefined;
    let written: { value: string; expires: Date }[] = [];

    beforeAll(async () => {
      cluster = startPostgres();
      sql = postgres({ ...cluster.options, max: 10 });
      await createSchemaFixture(sql);
      await sql.unsafe(`
        CREATE ROLE session_reader LOGIN;
        GRANT SELECT ON sessions, users, passkeys, account_erasure_intents TO session_reader;
        GRANT UPDATE (id) ON sessions TO session_reader;
      `);
      unprivileged = postgres({
        ...cluster.options,
        username: 'session_reader',
      });
      mock.module('../db', () => ({ sql }));
      mock.module('next/headers', () => ({
        cookies: async () => ({
          get: (name: string) =>
            name === 'session' && cookie ? { value: cookie } : undefined,
          set: (
            _name: string,
            value: string,
            { expires }: { expires: Date },
          ) => {
            cookie = value;
            written.push({ value, expires });
          },
          delete: () => {
            cookie = undefined;
          },
        }),
      }));
      service = await import('./session');
    }, 30_000);

    afterAll(async () => {
      await unprivileged?.end();
      await sql?.end();
      await cluster?.stop();
    });

    function present(id: string) {
      cookie = id;
      written = [];
    }

    async function signIn(remaining?: string) {
      const userId = randomUUID();
      await sql`INSERT INTO users (id, email) VALUES (${userId}, ${`${userId}@example.invalid`})`;
      const session = await insertSession(sql, userId);
      if (remaining)
        await sql`UPDATE sessions SET expires_at = now() + ${remaining}::interval WHERE id = ${session.id}`;
      return { userId, ...session };
    }

    async function row(id: string) {
      const [session] =
        await sql`SELECT expires_at, xmin::text AS version FROM sessions WHERE id = ${id}`;
      return session as { expires_at: Date; version: string } | undefined;
    }

    test('sign-in grants the idle lifetime and returns the stored expiry', async () => {
      const session = await signIn();
      const stored = await row(session.id);
      expect(session.expiresAt).toEqual(stored?.expires_at as Date);
      const remaining = session.expiresAt.getTime() - Date.now();
      expect(remaining).toBeGreaterThan(179.9 * DAY);
      expect(remaining).toBeLessThanOrEqual(180 * DAY);
    });

    test('a check inside the renewal window reads without writing', async () => {
      const session = await signIn('179 days 12 hours');
      const before = await row(session.id);
      present(session.id);
      expect((await service.checkSession())?.userId).toBe(session.userId);
      expect(written).toEqual([]);
      expect(await row(session.id)).toEqual(before);
    });

    test('reads outside the session check never renew', async () => {
      const session = await signIn('20 days');
      const before = await row(session.id);
      present(session.id);
      expect((await service.getSession())?.renewable).toBe(true);
      expect(await service.getSessionId()).toBe(session.id);
      expect(written).toEqual([]);
      expect(await row(session.id)).toEqual(before);
    });

    test('a due check extends once and sends the cookie the stored expiry', async () => {
      const session = await signIn('20 days');
      present(session.id);
      expect((await service.checkSession())?.userId).toBe(session.userId);
      const renewed = await row(session.id);
      expect(written).toEqual([
        { value: session.id, expires: renewed?.expires_at as Date },
      ]);
      const remaining = (renewed?.expires_at as Date).getTime() - Date.now();
      expect(remaining).toBeGreaterThan(179.9 * DAY);
      expect(remaining).toBeLessThanOrEqual(180 * DAY);
      expect((await service.checkSession())?.userId).toBe(session.userId);
      expect(written).toHaveLength(1);
      expect(await row(session.id)).toEqual(renewed);
    });

    test('concurrent due checks write one renewal', async () => {
      const session = await signIn('20 days');
      present(session.id);
      const sessions = await Promise.all(
        Array.from({ length: 12 }, () => service.checkSession()),
      );
      expect(sessions.map((found) => found?.id)).toEqual(
        Array(12).fill(session.id),
      );
      const renewed = await row(session.id);
      expect(written).toEqual([
        { value: session.id, expires: renewed?.expires_at as Date },
      ]);
    });

    test('an expired session is refused and never revived', async () => {
      const session = await signIn('-1 second');
      const before = await row(session.id);
      present(session.id);
      expect(await service.checkSession()).toBeNull();
      expect(await renewSession(sql, session.id)).toBeNull();
      expect(written).toEqual([]);
      expect(await row(session.id)).toEqual(before);
    });

    test('a session logged out after it was read is not recreated', async () => {
      const session = await signIn('20 days');
      present(session.id);
      expect((await service.getSession())?.renewable).toBe(true);
      await service.deleteSession();
      expect(await renewSession(sql, session.id)).toBeNull();
      present(session.id);
      expect(await service.checkSession()).toBeNull();
      expect(written).toEqual([]);
      expect(await row(session.id)).toBeUndefined();
    });

    test('a deleted account leaves nothing to renew', async () => {
      const session = await signIn('20 days');
      await sql`DELETE FROM users WHERE id = ${session.userId}`;
      present(session.id);
      expect(await renewSession(sql, session.id)).toBeNull();
      expect(await service.checkSession()).toBeNull();
      expect(written).toEqual([]);
      expect(await row(session.id)).toBeUndefined();
    });

    test('an account accepted for erasure keeps its remaining expiry', async () => {
      const session = await signIn('20 days');
      await sql`
        INSERT INTO account_erasure_intents (operation_id, action, account_id, accepted_at, receipt_expires_at)
        VALUES (${randomUUID()}, 'erase_account', ${session.userId}, now(), now() + interval '7 days')
      `;
      const before = await row(session.id);
      present(session.id);
      await expect(insertSession(sql, session.userId)).rejects.toThrow(
        'Authentication required',
      );
      expect((await service.checkSession())?.userId).toBe(session.userId);
      expect(written).toEqual([]);
      expect(await row(session.id)).toEqual(before);
    });

    test('a refused renewal leaves the session valid and unchanged', async () => {
      const session = await signIn('20 days');
      const before = await row(session.id);
      present(session.id);
      const log = spyOn(console, 'error').mockImplementation(() => {});
      mock.module('../db', () => ({ sql: unprivileged }));
      try {
        expect((await service.checkSession())?.userId).toBe(session.userId);
        expect(log.mock.calls).toEqual([['Session renewal refused', '42501']]);
      } finally {
        mock.module('../db', () => ({ sql }));
        log.mockRestore();
      }
      expect(written).toEqual([]);
      expect(await row(session.id)).toEqual(before);
    });

    test('signing in again revokes the presented session and stores the new one', async () => {
      const first = await signIn();
      const second = await insertSession(sql, first.userId);
      present(first.id);
      await service.setSessionCookie(second);
      expect(written).toEqual([
        { value: second.id, expires: second.expiresAt },
      ]);
      expect(await row(first.id)).toBeUndefined();
      expect((await service.getSession())?.id).toBe(second.id);
    });
  },
);
