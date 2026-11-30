import { client } from '../../contracts/playback/rules.json';

const minimums = {
  iOS: () => process.env.NATIVE_MINIMUM_BUILD_IOS,
  Android: () => process.env.NATIVE_MINIMUM_BUILD_ANDROID,
};

type Platform = keyof typeof minimums;

const platforms = Object.keys(minimums) as Platform[];
const build = '[1-9][0-9]{0,9}';
const identity = new RegExp(
  `^${client.userAgent
    .replace(/[.*+?^${}()|[\]\\]/g, '\\$&')
    .replace('\\{version\\}', '\\S+')
    .replace('\\{platform\\}', `(?<platform>${platforms.join('|')})`)
    .replace('\\{build\\}', `(?<build>${build})`)}`,
);
const exempt = new Set([
  'POST /api/account/deletion/status',
  'POST /api/auth/logout',
]);

function minimum(platform: Platform) {
  const value = minimums[platform]()?.trim() ?? '';
  return new RegExp(`^${build}$`).test(value) ? Number(value) : null;
}

export function isRetiredNativeBuild(request: Request, pathname: string) {
  if (request.headers.get('x-podcst-client') !== 'native') return false;
  if (exempt.has(`${request.method} ${pathname}`)) return false;
  if (platforms.every((platform) => minimum(platform) === null)) return false;
  const stated = identity.exec(request.headers.get('user-agent') ?? '')?.groups;
  if (!stated) return true;
  const floor = minimum(stated.platform as Platform);
  return floor !== null && Number(stated.build) < floor;
}

export function updateRequired() {
  return Response.json(
    {
      code: 'update_required',
      message: 'Update Podcst to keep using this app',
    },
    {
      status: 426,
      headers: { 'Cache-Control': 'private, no-store', 'Retry-After': '300' },
    },
  );
}
