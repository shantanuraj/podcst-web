import { afterEach, describe, expect, test } from 'bun:test';
import { NextRequest } from 'next/server';
import rules from '../contracts/playback/rules.json';
import nextConfig from '../next.config';
import { i18n } from './i18.conf';
import proxy, { config } from './proxy';
import { stateErrorStatus, stateValidator } from './shared/state-contract';

describe('chart redirects', () => {
  test.each([
    '/',
    '/feed/top',
  ])('%s redirects directly to the default region', (pathname) => {
    const response = proxy(
      new NextRequest(`https://www.podcst.app${pathname}`),
    );
    expect(response.status).toBe(307);
    expect(response.headers.get('location')).toBe(
      'https://www.podcst.app/us/feed/top',
    );
  });

  test('the saved region takes precedence over browser languages', () => {
    const response = proxy(
      new NextRequest('https://www.podcst.app/', {
        headers: {
          cookie: 'NEXT_LOCALE=ca',
          'accept-language': 'nl-NL,nl;q=0.9,en;q=0.8',
        },
      }),
    );
    expect(response.headers.get('location')).toBe(
      'https://www.podcst.app/ca/feed/top',
    );
  });

  test('an invalid saved region falls back to browser languages', () => {
    const response = proxy(
      new NextRequest('https://www.podcst.app/feed/top', {
        headers: {
          cookie: 'NEXT_LOCALE=unknown',
          'accept-language': 'nl-NL,nl;q=0.9,en;q=0.8',
        },
      }),
    );
    expect(response.headers.get('location')).toBe(
      'https://www.podcst.app/nl/feed/top',
    );
  });

  test('the first browser language with a listed region decides', () => {
    for (const [languages, region] of [
      ['ko-KR,ko;q=0.9', 'kr'],
      ['en-GB,sv-SE;q=0.8', 'se'],
      ['nb-NO', 'no'],
      ['en-US', 'us'],
    ])
      expect(
        proxy(
          new NextRequest('https://www.podcst.app/', {
            headers: { 'accept-language': languages },
          }),
        ).headers.get('location'),
      ).toBe(`https://www.podcst.app/${region}/feed/top`);
  });

  test('unsupported browser languages use the default region', () => {
    const response = proxy(
      new NextRequest('https://www.podcst.app/', {
        headers: { 'accept-language': 'en-GB,en;q=0.9' },
      }),
    );
    expect(response.headers.get('location')).toBe(
      'https://www.podcst.app/us/feed/top',
    );
  });

  test('redirects preserve query parameters', () => {
    const response = proxy(
      new NextRequest('https://www.podcst.app/?source=bookmark&term=a%20b'),
    );
    expect(response.headers.get('location')).toBe(
      'https://www.podcst.app/us/feed/top?source=bookmark&term=a%20b',
    );
  });

  test('unrelated routes and image endpoints pass through', () => {
    for (const pathname of [
      '/episodes/1',
      '/episodes/1/123',
      '/api/top',
      '/_next/static/chunk.js',
      '/us/feed/top/opengraph-image',
      '/us/feed/top/twitter-image',
      '/us/feed/top/chart/other',
    ]) {
      const response = proxy(
        new NextRequest(`https://www.podcst.app${pathname}`),
      );
      expect(response.headers.get('location')).toBeNull();
      expect(response.headers.get('x-middleware-rewrite')).toBeNull();
    }
  });

  test('root requests reach locale selection without a prior config redirect', async () => {
    const redirects = await nextConfig.redirects?.();
    expect(redirects?.some(({ source }) => source === '/')).toBe(false);
  });
});

describe('shared Discover rewrites', () => {
  test.each([
    ...i18n.locales,
  ])('%s uses its own country cache key', (locale) => {
    const response = proxy(
      new NextRequest(`https://www.podcst.app/${locale}/feed/top`),
    );
    expect(response.headers.get('x-middleware-rewrite')).toBe(
      `https://www.podcst.app/discover-render/en/${locale}/feed/top`,
    );
    expect(response.headers.get('location')).toBeNull();
  });

  test.each([
    'en',
    'nl',
    'fr',
    'sv',
    'ko',
    'es',
    'hi',
  ])('%s uses its own language cache key', (language) => {
    const response = proxy(
      new NextRequest('https://www.podcst.app/ca/feed/top/chart', {
        headers: {
          cookie: `NEXT_UI_LANG=${language}; NEXT_LOCALE=us; session=private-account`,
        },
      }),
    );
    expect(response.headers.get('x-middleware-rewrite')).toBe(
      `https://www.podcst.app/discover-render/${language}/ca/feed/top/chart`,
    );
    expect(response.headers.get('set-cookie')).toBeNull();
  });

  test.each([
    'unknown',
    'FR',
    'constructor',
    'toString',
    '__proto__',
  ])('invalid language %s uses English', (language) => {
    const response = proxy(
      new NextRequest('https://www.podcst.app/nl/feed/top', {
        headers: { cookie: `NEXT_UI_LANG=${language}` },
      }),
    );
    expect(response.headers.get('x-middleware-rewrite')).toBe(
      'https://www.podcst.app/discover-render/en/nl/feed/top',
    );
  });

  test('rewrites preserve repeated and encoded query values', () => {
    const response = proxy(
      new NextRequest(
        'https://www.podcst.app/fr/feed/top/chart?tag=a&tag=b&term=a%20b&_rsc=fixture',
      ),
    );
    expect(response.headers.get('x-middleware-rewrite')).toBe(
      'https://www.podcst.app/discover-render/en/fr/feed/top/chart?tag=a&tag=b&term=a%20b&_rsc=fixture',
    );
  });

  test.each([
    'unknown',
    'gb',
    'US',
    'constructor',
  ])('unsupported country %s cannot create a cache key', (locale) => {
    const response = proxy(
      new NextRequest(`https://www.podcst.app/${locale}/feed/top`),
    );
    expect(response.headers.get('x-middleware-rewrite')).toBeNull();
  });

  test.each([
    '',
    '/chart',
  ])('rewritten %s requests pass through without redirecting to the public URL', (suffix) => {
    const response = proxy(
      new NextRequest(
        `https://www.podcst.app/ca/feed/top${suffix}?source=link`,
        { headers: { cookie: 'NEXT_UI_LANG=fr' } },
      ),
    );
    const destination = response.headers.get('x-middleware-rewrite');
    expect(destination).toBe(
      `https://www.podcst.app/discover-render/fr/ca/feed/top${suffix}?source=link`,
    );
    if (!destination) throw new Error('Discover rewrite missing');
    const rewritten = proxy(new NextRequest(destination));
    expect(rewritten.headers.get('x-middleware-next')).toBe('1');
    expect(rewritten.headers.get('location')).toBeNull();
    expect(rewritten.headers.get('x-middleware-rewrite')).toBeNull();
  });

  test('matcher includes public Discover routes and skips internal destinations', () => {
    expect(config.matcher).toContain('/:locale/feed/top/:path*');
    expect(config.matcher).not.toContain('/discover-render/:path*');
  });

  test('cross-origin API mutations are still refused', () => {
    const response = proxy(
      new NextRequest('https://www.podcst.app/api/top', {
        method: 'POST',
        headers: {
          origin: 'https://untrusted.invalid',
          'sec-fetch-site': 'cross-site',
        },
      }),
    );
    expect(response.status).toBe(403);
    expect(response.headers.get('cache-control')).toBe('private, no-store');
    expect(response.headers.get('x-middleware-rewrite')).toBeNull();
  });
});

describe('retired native builds', () => {
  const settings = [
    'NATIVE_MINIMUM_BUILD_IOS',
    'NATIVE_MINIMUM_BUILD_ANDROID',
  ] as const;
  const agent = (platform: string, build: string | number, version = '1.0') =>
    rules.client.userAgent
      .replace('{version}', version)
      .replace('{platform}', platform)
      .replace('{build}', String(build));
  const ask = (
    headers: Record<string, string>,
    path = '/api/top',
    method = 'GET',
  ) =>
    proxy(
      new NextRequest(`https://www.podcst.app${path}`, { method, headers }),
    );
  const native = (userAgent?: string) => ({
    'x-podcst-client': 'native',
    ...(userAgent === undefined ? {} : { 'user-agent': userAgent }),
  });
  const passes = (response: Response) =>
    response.headers.get('x-middleware-next') === '1';

  afterEach(() => {
    for (const name of settings) delete process.env[name];
  });

  test('nothing is refused until a minimum is configured', () => {
    for (const headers of [
      native(agent('iOS', 1)),
      native(agent('Android', 1)),
      native('okhttp/5.0'),
      native(),
    ])
      expect(passes(ask(headers))).toBe(true);
  });

  test('a build below its platform minimum must update', async () => {
    process.env.NATIVE_MINIMUM_BUILD_IOS = '38';
    const response = ask(native(agent('iOS', 37)));
    expect(response.status).toBe(stateErrorStatus.update_required);
    expect(await response.json()).toEqual({
      code: 'update_required',
      message: 'Update Podcst to keep using this app',
    });
    expect(stateValidator('error')(await ask(native()).json())).toBe(true);
    expect(response.headers.get('cache-control')).toBe('private, no-store');
    expect(Number(response.headers.get('retry-after'))).toBeGreaterThan(0);
    expect(response.headers.get('vary')).toBeNull();
    for (const build of [38, 39, 2100000000])
      expect(passes(ask(native(agent('iOS', build))))).toBe(true);
  });

  test('builds are compared, not marketing versions', () => {
    process.env.NATIVE_MINIMUM_BUILD_ANDROID = '120';
    expect(ask(native(agent('Android', 119, '9.9'))).status).toBe(426);
    expect(passes(ask(native(agent('Android', 120, '1.0'))))).toBe(true);
  });

  test('each platform answers only to its own minimum', () => {
    process.env.NATIVE_MINIMUM_BUILD_IOS = '38';
    expect(passes(ask(native(agent('Android', 1))))).toBe(true);
    process.env.NATIVE_MINIMUM_BUILD_ANDROID = '5';
    expect(ask(native(agent('Android', 4))).status).toBe(426);
    expect(passes(ask(native(agent('iOS', 38))))).toBe(true);
  });

  test('a marked request that does not state a build is below any minimum', () => {
    process.env.NATIVE_MINIMUM_BUILD_ANDROID = '1';
    for (const userAgent of [
      undefined,
      '',
      'Podcst/38 CFNetwork/3826.500.131 Darwin/25.1.0',
      'okhttp/5.0',
      'Podcst/1.0 (+https://www.podcst.app; iOS)',
      agent('iOS', 0),
      agent('iOS', '1.5'),
      agent('Windows', 9),
      `Mozilla/5.0 ${agent('iOS', 99)}`,
    ])
      expect(ask(native(userAgent)).status).toBe(426);
  });

  test('requests without the native marker are never refused', () => {
    process.env.NATIVE_MINIMUM_BUILD_IOS = '38';
    process.env.NATIVE_MINIMUM_BUILD_ANDROID = '38';
    for (const headers of [
      {},
      { 'user-agent': agent('iOS', 1) },
      {
        'user-agent': 'Mozilla/5.0 (iPhone; CPU iPhone OS 26_0 like Mac OS X)',
      },
      { 'x-podcst-client': 'web', 'user-agent': agent('iOS', 1) },
    ] as Record<string, string>[]) {
      const response = ask(headers);
      expect(passes(response)).toBe(true);
      expect(response.headers.get('vary')).toBeNull();
    }
  });

  test('every API route and method is covered, and nothing outside it', () => {
    process.env.NATIVE_MINIMUM_BUILD_IOS = '38';
    const retired = native(agent('iOS', 1));
    for (const [method, path] of [
      ['GET', '/api/top'],
      ['GET', '/api/episodes/1'],
      ['GET', '/api/auth/session'],
      ['PUT', '/api/progress'],
      ['POST', '/api/subscriptions'],
      ['POST', '/api/account/deletion'],
      ['DELETE', '/api/account/deletion'],
      ['GET', '/api/account/deletion/status'],
      ['POST', '/api/auth/logout/extra'],
    ])
      expect(ask(retired, path, method).status).toBe(426);
    expect(ask(retired, '/us/feed/top').status).not.toBe(426);
    expect(ask(retired, '/episodes/1').status).not.toBe(426);
  });

  test('a retired build can still reconcile a deletion and sign out', () => {
    process.env.NATIVE_MINIMUM_BUILD_IOS = '38';
    for (const path of ['/api/account/deletion/status', '/api/auth/logout'])
      for (const userAgent of [agent('iOS', 1), undefined])
        expect(passes(ask(native(userAgent), path, 'POST'))).toBe(true);
  });

  test('an unusable setting refuses nothing', () => {
    for (const value of ['', ' ', 'abc', '1.0', '-3', '0', '38 builds']) {
      process.env.NATIVE_MINIMUM_BUILD_IOS = value;
      expect(passes(ask(native(agent('iOS', 1))))).toBe(true);
      expect(passes(ask(native()))).toBe(true);
    }
    process.env.NATIVE_MINIMUM_BUILD_IOS = ' 38 ';
    expect(ask(native(agent('iOS', 37))).status).toBe(426);
  });

  test('retirement is decided before the origin check', () => {
    process.env.NATIVE_MINIMUM_BUILD_ANDROID = '10';
    const response = ask(
      { ...native(agent('Android', 9)), origin: 'https://untrusted.invalid' },
      '/api/progress',
      'PUT',
    );
    expect(response.status).toBe(426);
  });
});
