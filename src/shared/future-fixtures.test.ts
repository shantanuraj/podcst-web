import { expect, test } from 'bun:test';
import { readdirSync, readFileSync } from 'node:fs';
import { join } from 'node:path';
import unknownValues from '../../contracts/api/unknown-values.json';
import index from '../../contracts/fixtures/future/index.json';
import { feedValidator } from './feed-contract';
import { stateValidator } from './state-contract';

const directory = join(import.meta.dir, '../../contracts/fixtures/future');
const body = (file: string): unknown =>
  JSON.parse(readFileSync(join(directory, file), 'utf8'));
const schemas: Record<string, (value: unknown) => boolean> = {
  FeedRefreshResponse: feedValidator('refreshResponse'),
  FollowSnapshot: stateValidator('followSnapshot'),
  FollowAcknowledgement: stateValidator('followAcknowledgement'),
  FollowResolution: stateValidator('followResolution'),
  ProgressAcknowledgement: stateValidator('progressAcknowledgement'),
  ProgressSnapshot: stateValidator('progressSnapshot'),
};

function freshness(value: unknown): unknown[] {
  if (!value || typeof value !== 'object') return [];
  return Object.entries(value).flatMap(([key, child]) =>
    key === 'freshness' && child ? [child] : freshness(child),
  );
}

test('every future fixture is indexed', () => {
  const files = readdirSync(directory).filter((file) => file !== 'index.json');
  expect(files.sort()).toEqual(Object.keys(index).sort());
});

test('future fixtures are not what this server sends', () => {
  const text = (file: string) => readFileSync(join(directory, file), 'utf8');
  for (const [file, entry] of Object.entries(index)) {
    expect(text(file)).toContain(unknownValues.placeholder);
    const validate = schemas[entry.decodesAs];
    if (validate) expect(validate(body(file))).toBe(false);
    for (const value of freshness(body(file)))
      expect(feedValidator('freshness')(value)).toBe(false);
  }
});

test('each substitute for an unknown value is a value this server sends', () => {
  for (const { known, unknown } of Object.values(unknownValues.fields)) {
    expect(known).toContain(unknown);
    expect(known).not.toContain(unknownValues.placeholder);
  }
});
