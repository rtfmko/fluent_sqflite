# Server contract (draft)

What a server has to do so that [sync](sync.md) loses nothing and applies nothing twice. The library has no wire
format: your `onPush` / `onPull` / `send` callbacks map these rules to your API. The draft describes what the engine
does today and what its test servers (`test/provider/sync/sync_fake_server.dart`, with versions
`row_version_models.dart`) do.

**Required** is little: take rows and deletions, answer a pull, and apply a repeated change once. **Optional** are
the answer 413 to a push that is too large, [row versions](#row-versions-optional), ["start over"](#start-over-optional), [live data](#live-data-optional) and
[files](#files): a server that knows nothing of them works, and the app needs no setting to say so.

## Keys

Both sides name a row by the same key: a UUID made on the device, or the server's id in
`FluentTableConfig(serverKey:)`. With a server id, the answer to a push returns it with the device's own primary key,
which is how the device matches the two.

## Push

A **state route** sends whole rows in batches (`batchSize`, default 500), in key order: `changed` (new or edited, an
upsert), `deleted` (in the trash) and `deletedKeys` (deleted for good). An **event route** sends one entry, or one batch
of entries, per action. The changes of one row arrive in the order they were made and never in two calls at once. A new
parent row is sent before its children, except when the parent goes by an event route and the child by a state route.

| The server | Answers | The device |
|---|---|---|
| stored the batch | success, optionally its version of the rows | marks them sent; stores the returned rows |
| refuses some rows for good | success with their keys and reasons | keeps them, marked, until edited or retried |
| finds the request too large (optional) | 413, nothing of it applied | sends it again in smaller parts; refuses a single row that is still too large |
| cannot take it now | 408, 429 or 5xx (event routes obey `Retry-After`) | sends it again later |
| does not know the caller | 401 or 403 | pauses the route until `syncNow()` |
| refuses an event entry | another 4xx | marks it `dead` (kept, not sent again) |

* Refuse rows of a **state route** inside a successful answer (`accepted(rejected:, reasons:)`). Another 4xx from
  `onPush` (but 413) marks no row: the whole batch stays pending and is sent again with the next sync.
* **Too large (optional).** A limit for the size of a request needs no agreement with the app: answer 413 and apply nothing. The
  parts carry the same idempotency keys in the same order. Without a limit nothing of this happens.
* A row comes whole. Without row versions two devices that change one row overwrite each other: the last push wins.

## Row versions (optional)

They let the server see that a change was made from an old version of the row, instead of overwriting the newer one. The
app names a column for the version, `FluentTableConfig(serverVersion: 'rev')`. A server without versions ignores it and
answers as before; an app without it pushes as before.

* **Version.** Any number or text that is new with every change of the row (a counter, an ETag). Send it with every row of a
  pull and of `updated`. The device returns it unchanged: in the rows of `changed` and `deleted`, and in
  `batch.deletedVersions` next to `deletedKeys`. For a time, use the text exactly as you write it.
* **Check** each change in this order:
  1. The idempotency key is known: a repeat, same outcome as before.
  2. The last change you applied to this row (its deletion too) has one of `batch.earlierKeys(model)` /
     `batch.deletedEarlierKeys`: no conflict. That was this device; it never heard the answer. Forget the
     last key of a row when somebody else changes it.
  3. The version is the current one, or there is none and you have no such row: no conflict.
  4. Everything else is a conflict: do not apply the change.
* **Answer** conflicts inside a successful answer: `accepted(conflicts: [your current row])`, for a changed row you deleted
  `accepted(deletedConflicts: [its key])`. A deletion of a row you do not have succeeds. The other changes of the batch are
  applied as always.
* **Do not store** a conflict as the outcome of the idempotency key: the change was not applied.
* The device settles it with its conflict policy and sends what is left again at once, based on the version you gave: up to 3
  more times in one sync, then with the next one. For a row you deleted the version is then empty: create it.
* Return `updated` with the new version after every accepted change. Without it the device knows the version only from the next
  pull, and only the earlier keys save it from a conflict with itself.

## Repeat protection

Delivery is at least once: an answer that is lost is asked for again. Every change carries an idempotency key
(`entry.key`; `batch.idempotencyKey(model)` and `batch.deletedIdempotencyKeys`), the same for every try and new for the
next change. Treat it as opaque text.

* Store the key with the outcome, in the transaction that applies the change. A repeat gets the same outcome (also a
  refusal) and changes nothing.
* A change the device keeps over a newer row or deletion it pulled counts as a new change, with a new key: apply it.
* Keys are per change, not per call: a batch sent again may be split differently and carry new changes too.
* Keep them as long as a change may wait on a phone (weeks, not minutes).
* An upsert of a row the server already has, and a deletion of a row it never had, both succeed.

## Pull

Request: `since` (absent the first time: send everything), `cursor` and `page`. Answer: `items`, `deletedKeys`,
`serverTime`, `hasMore`, `cursor`.

* Return every row changed at or after `since`, and the keys of rows deleted since then. Rows sent twice do no harm.
* **Server time.** `serverTime` of the first page is the next `since`; the device keeps it in milliseconds. It has to
  be a time no later commit can fall behind: a transaction still open when the page was read must not end up with an
  older stamp (take the time before the oldest open write, or subtract a safe margin). Without `serverTime` the device
  uses its own clock, which skips changes when it runs ahead.
* **Cursor.** Any JSON value. Use the last key or change number, not an offset: rows change between pages, and a pull
  that broke off goes on from the kept cursor, possibly days later. Answer a cursor you no longer accept with another
  4xx (not 401, 403, 408, 429): the pull starts again from its first page, with the same `since`.
* **Deletes.** Keep deletion markers as long as a device may stay away, or answer "start over" to a device that was away
  longer. Without either it keeps rows you forgot you deleted, until the app empties the table (`clearTable`).
* A row the user may no longer see is a deletion for this user: send its key in `deletedKeys`.

### Start over (optional)

Answer `FluentPullResult.startOver()` (your API: for example 410 with a code of its own) when you cannot say what changed since
`since`: the deletion markers are gone, or the database was put back from a copy.

* The device asks again at once, without `since` and `cursor`. Send **every** row it may keep, in pages as usual: with the last page
  it removes the rows you did not send. Rows with changes not sent yet or refused stay, with their files, and so do rows
  changed while it loads.
* A load that breaks off goes on with its cursor, possibly days later, and removes nothing before its end.
* Never answer it to a request without `since` and `cursor`: the sync fails, nothing is removed, and the device tries again later.
* A server that never answers it needs nothing: a pull works as before.

## Live data (optional)

Send what a pull would send, `items`, `deletedKeys` and the change's `serverTime`, over your own socket or push
message to `applyLive`. Nothing is acknowledged, and the next pull asks for the same changes anyway, so a lost message
loses nothing. After a reconnect the app calls `refresh`.

## Files

`onUpload` sends a file before the row that names it, in a call of its own, and returns the name the row will carry (a URL,
an id).

* Store `key` with the file and the answer. The same key again gets the same answer and stores nothing.
* Answer only when the file is complete. An upload that broke off comes again from the beginning; a protocol that can go on
  from the middle can use `key` as its name.
* Refuse a file for good with a 4xx (413: too big): the row stays on the device, marked. 401, 403, 408, 429 and 5xx: it comes again.
* A file may stay without a row (the row was deleted or changed meanwhile): delete files no row names after some days, not
  hours, since the row may wait for the network.
* Check that the caller may use the file a row names: the name comes from the device.

## Accounts

`batch.account`, `entry.account` and `request.account` say whose data is sent or asked for: use that user's token.
Answer only that user's rows.

## Not covered yet

* A wire format and a server package.
* Conflicts of event entries: an entry is taken or refused, the server has no "conflict" answer for it.
