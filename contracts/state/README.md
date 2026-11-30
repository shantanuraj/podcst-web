# Durable state protocol

This is the executable contract implemented by the server and web/iOS/Android
adapters. See [the API reference](../api/README.md) for route selection and payload
fixtures. Activation is a coordinated server, storage and client cutover, not
permission to apply a migration or deploy an incomplete candidate.

[`schema.json`](schema.json) is ordinary JSON Schema draft-07. Definitions are
validated with Ajv without coercion, defaults or removal of unknown properties.
[`fixtures.json`](fixtures.json) is synthetic and shared by web/server, Swift and
Kotlin tests. [`transitions.json`](transitions.json) supplies lost-ack/opposite-action
vectors executed against disposable PostgreSQL. Client tests exercise IndexedDB,
protected atomic files and Room migrations with source retention and failure
injection. These checks are not physical-device or operational recovery proof.

`migrations/active/0010-durable-state.sql` adds the generation, revision heads and
resource streams and backfills existing state deterministically. Invalid historical
positions refuse the migration instead of being silently clamped. Coordinate
writers and backups before activation; required row revisions reject obsolete
inserts, while public obsolete deployments still need their own retirement plan.

## Values and bounds

- Canonical podcast/episode IDs and stream sequences are decimal strings from `1`
  through `9223372036854775807`. Revisions additionally allow `"0"`. No numeric
  JSON IDs, signs, exponents, whitespace or leading zeroes are accepted.
- Account IDs remain opaque strings, not decimal catalogue IDs. Client IDs and
  recovery generations are canonical lower-case UUIDs. A client stream belongs to
  exactly one account **and** one resource; progress and follows are independent.
- `positionSeconds` is an integer in `0...2147483647`, measured on the original
  source timeline, never speed-adjusted or silence-trimmed elapsed time.
- Every progress action includes `completed`: true sets completion, false explicitly
  clears it, and null preserves the server's current completion under the resource
  lock (false for a new row). Snapshots always return a concrete boolean.
- `updatedAtMs` and `followedAtMs` are server epoch-millisecond integers, or explicit
  `null` for an unknown legacy timestamp. They are presentation data, not conflict
  clocks. Revisions determine accepted order.
- A batch contains 1–100 ordered desired-state actions, up to 64 KiB UTF-8, with a
  five-second body deadline. The array index identifies an action within a batch.
  Duplicate resource IDs are permitted: actions execute in array order.
- Progress reads accept at most 200 distinct canonical IDs. Each requested ID has
  one item; `progress: null` means no accessible saved progress, never an omitted
  field. It must not clear a newer local intent.
- A follow snapshot is complete compact membership truth, not a hydrated preview
  page. Only followed memberships appear. No pagination/truncation may imply an
  unfollow. `unavailable` hides all foreign private metadata but preserves the owned
  membership reference so the user can remove it.

## Acceptance and replay

A batch supplies `protocol: 1`, `accountId`, `generation`, `clientId`, `sequence`
and resource-specific `changes`. The authenticated session is authority;
`accountId` only asserts which account may receive that previously persisted work.
An account/generation mismatch is checked before accepting **or replaying** work.

Progress actions set `{episodeId, positionSeconds, completed}`. Follow actions set
`{podcastId, followed}`. There are no toggles, whole-cache replacements or implicit
writes from reads. Following requires current visibility. Unfollowing can remove
an account-owned reference without revealing inaccessible podcast metadata.

The server serializes a resource's accepted actions. Each successfully accepted
action receives the next resource revision, including a new action whose desired
value is unchanged. A progress action can rewind; neither device time nor maximum
position wins. Each affected row stores its accepted revision. `not_found` is a
terminal per-action outcome without a row update or revision increment. The
acknowledgement's revision is the resource head after the batch.

The web client retains terminal follow outcomes for diagnostics without showing
historical failures as Library warnings. An unavailable result appears beside
Follow only for that control's current attempt in the active account session.
This keeps stale actions for removed or merged podcasts quiet while storage,
transport and protocol failures remain visible.

Stream state, effects, revisions and acknowledgement commit atomically. Each
stream starts at `"1"`, with one frozen batch in flight. Repeating the immediately
preceding sequence and canonical payload returns the saved acknowledgement,
without touching rows, timestamps, revisions, membership order or latest playback.
An older, changed or skipped sequence is blocked, not renumbered. Keep stream
high-water marks and the last acknowledgement for the account lifetime.

Canonical SHA-256 input is UTF-8 `JSON.stringify` of keys in this order:
`protocol, resource, accountId, generation, clientId, sequence, changes`.
`resource` is `progress` or `follows`. Progress action keys are
`episodeId, positionSeconds, completed`; follow keys are `podcastId, followed`.
Object input order does not matter; action order and exact decimal strings do.
This hash is specific to progress/follows. The legacy numeric Starred hash remains
pinned behind its one-time bridge; new list batches include their scope and list ID.

A saved acknowledgement is not current state. Keep the local overlay until an
authoritative post-ack read from the same account/generation has a revision at
least as high as both the acknowledgement and the last installed snapshot. For
example: A saves position 90 and loses the acknowledgement; B saves position 12;
A's identical retry acknowledges its old revision, leaving B's 12 current. The
same rule prevents a lost-ack follow retry from undoing B's later unfollow.

## Import resolution

`POST /api/subscriptions/resolve` returns one ordered item per input with
`status: resolved | retry | unavailable` and explicit `retryAfterSeconds` nullability.
Its executable item schema is shared with the [feed contract](../feeds/README.md).
Only resolved IDs become follow intents; deadline, capacity and temporary failures
remain retryable without claiming that an import job was queued. Unsafe/hidden
sources remain generic unavailable. Session/generation errors are whole-request
refusals, not successful empty resolution.

Clients preserve unresolved input and per-feed retry deadlines across restart,
account departure and transport failures, and batch by UTF-8 bytes as well as count.
A new-import capacity check never truncates older over-limit pending work. Existing
frozen follow/progress/Starred payloads, sequences and generations are unchanged.

## Completion and account lifecycle

Only an ended event or explicit Mark played completes an episode. A checkpoint
at 94%, 95% or 100% does not. Mark unplayed resets to zero/incomplete. Deliberate
replay clears completion at the chosen source position. A passive checkpoint sends
`completed:null` and preserves server completion, even if another device changed it
after the local cache was read. It still supplies a new position action. Transport failures, reads, queue hydration, shared-link
arrival and timer expiry do not create a completion event.

Guest follows are automatically unioned into the verified account's outbox in
one local transaction, consuming the transferred guest intent exactly once.
Guest progress stays local unless a position is explicitly selected for transfer.
Automatic guest-Starred transfer is unchanged. Never infer intent from a cached
signed-in collection. Queues and downloaded files remain device-local.

Logout checkpoints and retains minimal account-bound pending work, hides its
projection, and resumes it only for the same verified account. Confirmed account
deletion terminally erases that account's pending work. Unknown deletion outcomes
suspend it; a 401 is not deletion confirmation. Persistence errors must remain
visible and cannot be reported as a successful save.

A session that ends without the user asking is not a logout. The account stays
active on the device, its projection stays visible and its pending work keeps
growing in place, paused until that account signs in again. The
[API contract](../api/README.md#conventions) defines the three ways a session ends
and the sign-in required state.

## Errors and recovery fencing

All responses, including errors, are private/no-store and vary on Cookie. Mutation
request defenses are the same as other authenticated APIs. Error bodies contain
stable `code` and bounded human-readable `message` fields:

| Code | HTTP | Client action | Disposition |
| --- | --- | --- | --- |
| `invalid_request` | 400 | Preserve work; surface invalid input | Retry |
| `unauthenticated` | 401 | Enter sign-in required; pause until the original account authenticates | Pause |
| `request_forbidden` | 403 | Preserve work; fix request context | Retry |
| `not_found` | 404 | Preserve work; resource unavailable | Retry |
| `account_mismatch` | 409 | Suspend the old account's work | Fence |
| `sequence_conflict` | 409 | Block the stream; never reset or renumber | Fence |
| `recovery_required` | 409 | Preserve work; explicit reconciliation required | Fence |
| `update_required` | 426 | Require an update without discarding local work | Retry, and show the update state |
| `request_too_large` | 413 | Preserve the frozen batch; fix before sending | Retry |
| `request_timeout` | 408 | Retry identical work | Retry |
| `rate_limited` | 429 | Retry identical work after `Retry-After` seconds | Retry |
| `unavailable` | 503 | Retry identical work with backoff | Retry |

Native clients choose a disposition from `code`. The one status they also read is
401: account and catalogue routes send it without a `code`, and it pauses like
`unauthenticated`. No other status selects a disposition.

- **Fence.** The server has told this stream to stop. The client records the `code`
  with the stream, sends nothing more on it, and keeps the frozen batch, its
  sequence and its generation exactly as they are. Only the reconciliation
  described below clears a fence. The client raises the same `recovery_required`
  fence itself when a snapshot for the verified account carries a generation
  other than the one its pending work was frozen under.
- **Pause.** Work waits, unrecorded, until the original account authenticates.
  A native client is then in sign-in required, which it derives from holding no
  credential for the account it remembers; nothing is written to the stream.
- **Retry.** The client keeps the frozen batch and sends the identical request
  again after the larger of `Retry-After` and the `sync.retry` backoff in
  [`rules.json`](../playback/rules.json). Nothing about the failure is persisted,
  so a later answer from the server is the only thing that changes the outcome.
  A released client cannot repair a frozen batch, which is why the codes that
  ask for a fix are retried: the batch can only succeed once the server accepts it.

Everything a client cannot place in this table is a Retry: an unknown `code`, an
error body without one, a transport failure, and a success body it cannot decode
or that fails its checks — an acknowledgement that does not match the frozen
batch, a snapshot for another scope shape, a revision behind one already
installed. Not understanding the server is never a reason to fence.

`generation` is a recovery fence, not a retry counter. A restored server can be
behind a client even when its next expected sequence appears valid. Before
restored traffic is admitted, the recovery procedure must rotate the generation
and fence old writers. Clients must never automatically replace a persisted
batch's generation, renumber it, or upload cached collections after a mismatch.

Native clients may adopt a new generation automatically when both resource
streams have no queued or frozen actions. They validate progress and complete
membership snapshots for the verified account and the same new generation before
replacing the shared scope atomically. Already-blocked clients still perform these
reads so an idle device can recover without clearing its storage.

When pending actions prevent adoption, the user may explicitly choose **Use synced
version** to replace those actions with the account's current saved state. The
client validates fresh snapshots and rejects the replacement if the account or
pending work changes during the reads. This choice does not replay or renumber the
old actions. Unresolved import sources remain available for resolution.

The schema also retains the initial `legacy_generation`. Numeric Starred flights
predate generation fencing. The migration service checks the authenticated account
and current generation, then refuses legacy replay if the current generation has
changed since migration. Fetching a new generation cannot make an old ambiguous
flight safe. The original numeric Starred hash and stored acknowledgement remain
unchanged; converting that frozen request to strings is not a retry.

The `/api/lists/:id/migration` bridge and client conversion journals preserve both
accepted and unaccepted legacy batches across an intervening opposite action. They
return a normalized scoped/string-ID acknowledgement without changing the stored
legacy result. Unsafe stored numeric IDs remain visibly unresolved, not guessed.
Ambiguous unsequenced progress stays local until explicit reapply creates new intent.

Guest-position selection is explicit and commits the new account intent with its
consumed-source marker. Queue and migration sources remain scoped and survive failed
activation. Terminal erasure uses durable fences; an unreadable source whose owner
cannot be established is retained and prevents a false successful-erasure report.
Ordinary logout never writes that terminal fence.

Generation rotation, post-restore reconciliation, obsolete-writer fencing and
client storage conversion must be proven before activation. This contract does
not implement or authorize a restore procedure.
