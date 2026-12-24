# Reading

Every read hides soft-deleted rows (`provider.withTrash.find()` shows them too) and expired rows (`includeExpired: true`).
`relations:` says which relations load — `FluentLoad.eager` (default), `FluentLoad.none` (only the rows) or
`FluentLoad.all` (lazy ones too) — and `maxDepth` how many levels (default 1); see [Relations](relations.md).

```dart
final Post? post = await posts.findById(1);
final List<Post> picked = await posts.findByIds([3, 1, 2]);           // in this order
final List<Post> light = await posts.findAll(relations: FluentLoad.none);
final List<Post> all = await posts.findAll(orderBy: 'created_at DESC');
final Post? newest = await posts.findFirst(orderBy: 'created_at DESC');
final Post? same = await posts.findLast(orderBy: 'created_at'); // the last one of an order
final int open = await posts.count(where: FluentFilter.eq('status', Status.draft));
final bool known = await posts.exists(42);
final bool taken = await users.existsWhere(FluentFilter.eq('email', email)); // stops at the first row
final List<Post> trash = await posts.trash.find();       // only the trash
final Post? any = await posts.withTrash.findById(1);     // live or trashed
```

`orderBy` names columns: `'created_at DESC, id'`, `'"name" COLLATE NOCASE'`, `'lower(name) NULLS LAST'`. Anything else
(sub-queries, `CASE`, comments, `;`) fails with `FluentArgumentException`, so a sort order that comes from the UI
can never run SQL of its own. Map the user's choice to a column instead of passing it through:

```dart
final String orderBy = switch (sort) { Sort.newest => 'created_at DESC', Sort.title => 'title COLLATE NOCASE' };
```

## Filters

`FluentFilter` builds safe, parameterized conditions; Dart values (`bool`, `DateTime`, enums, `Duration`) are converted
like on save.

```dart
FluentFilter.eq('status', Status.published)
    .and(FluentFilter.gte('rating', 4.0))
    .and(FluentFilter.contains('title', 'flutter').or(FluentFilter.inList('id', [1, 2, 3])));
```

Also: `notEq`, `gt`, `lt`, `lte`, `between`, `notInList`, `isNull`, `isNotNull`, `like`, `startsWith`, `endsWith`,
`ids([...])` (rows by key, composite keys too), `related` / `notRelated` / `relatedCount` (by related models), `search`.
Raw conditions: `FluentFilter('"views" > ? * 2', [100])`. A column name with a space or a dash is quoted by you
(otherwise it reads as an expression), values are still converted for it: `FluentFilter.eq('"first name"', 'Ann')`.

More conditions:

```dart
FluentFilter.eq('title', 'dart', ignoreCase: true);             // ASCII letters only
FluentFilter.not(FluentFilter.eq('draft', true));               // rows with NULL match neither side
FluentFilter.allOf([a, b, c]);                                  // AND; an empty list matches every row
FluentFilter.anyOf([a, b]);                                     // OR; an empty list matches nothing
FluentFilter.compareColumns('updated_at', '>', 'sent_at');      // two columns of the same row
FluentFilter.eq(FluentFilter.jsonPath('meta', 'address.city'), 'Oslo'); // inside a JSON column
```

SQLite ignores case for ASCII letters only (`ignoreCase`, `like`, `contains`, `startsWith`, `endsWith`); a value with
other letters is reported (`asciiCaseOnly`): use `search` for it. JSON paths need SQLite's JSON functions (missing on
old Android versions); a wrong path matches nothing.

`findOne(where)` reads the one row a filter describes: `null` for none, a `FluentQueryException` when several match
(`findFirst` takes the first of them).

`findLast` is `findFirst` in the reversed order: each `orderBy` term is turned around and the key, descending, breaks
ties. Without `orderBy` it takes the highest key, which needs a single numeric key; a text, UUID or composite key fails
with `FluentArgumentException` (name the order). A [`FluentSingle`](writing.md#one-object-per-table) table needs none.

## Typed columns

Declare a column once on the model and the compiler checks its name and value type:

```dart
class Note extends FluentStorable {
  static const FluentColumn<bool> done = FluentColumn('done');
  static const FluentColumn<String> title = FluentColumn('title');
  static const FluentColumn<DateTime> createdAt = FluentColumn('created_at');
  // ...
}

await notes.find(where: Note.done.eq(false).and(Note.title.contains('milk')), orderBy: Note.createdAt.desc.then(Note.title.asc));
```

A column has `eq`, `notEq`, `gt`, `gte`, `lt`, `lte`, `between`, `inList`, `notInList`, `isNull`, `isNotNull`,
`eqColumn` (and `notEqColumn`, `gtColumn`, ...), `json<R>(path)`, `asc` / `desc`; text columns also `like`, `contains`,
`startsWith`, `endsWith`. The name is the key `buildJson` writes. String filters and `orderBy` strings keep working;
`FluentOrder.asc('column')` / `.desc('column')` build an order without a column declaration.

Values are Dart values and are stored like their column on save when the query runs: the column's converter, the
`enumValues` enum (by name or by index, `storeEnumsAsNames`), the table's `dateTimeFormat`, epoch milliseconds for
timestamp / soft-delete / expiry columns. `contains` / `startsWith` / `endsWith` match `%`, `_` and `\` literally;
`like` keeps its wildcards.

`FluentFilter.ids([...])`, `inList` and `notInList` take any number of values, in every call (find, count, aggregates,
watch, findPage, updateWhere, deleteWhere, trash, related filters). Up to 900 values are bound as arguments; a longer
list goes into a temporary table of the connection the call runs on, so no statement ever binds more than 900
arguments (SQLite before 3.32, e.g. Android 11 and older, refuses more than 999) and the values never appear in the
SQL text.

## Paging


**`findPage` (recommended):** keyset pagination. Each page starts right after the last row of the previous one, so
rows added or deleted meanwhile never make pages repeat or skip rows, and page 100 is as fast as page 1.

```dart
FluentPage<Post> page = await posts.findPage(orderBy: 'created_at', descending: true, limit: 30);
// later: the next page
page = await posts.findPage(orderBy: 'created_at', descending: true, limit: 30, after: page.next);
if (!page.hasMore) print('the end');
```

The key is added to the order, so equal `orderBy` values have a fixed order. A cursor can be kept as text
(`page.next!.encode()`, `FluentCursor.decode(text)`; bytes and non-finite doubles survive the round trip, garbage text fails
with a `FluentArgumentException`). A cursor on a `DateTime` column works for iso8601 tables too. An index on the `orderBy` column makes big tables fast.

**`limit` / `offset`:** fine for small, rarely changing lists. Always pass `orderBy` — without it SQLite returns rows in no
defined order, so pages can repeat or skip rows (the library prints a hint with the fix).

`findPage(orderBy:)` names columns the model writes in `buildJson` (or its timestamp / soft-delete columns); others are
refused before the first page. A negative `limit` or `offset` is refused everywhere (`FluentArgumentException`).

## Live queries

```dart
final StreamSubscription<List<Post>> sub = posts.watch(where: FluentFilter.eq('status', Status.published), orderBy: 'created_at DESC')
    .listen((list) => setState(() => _posts = list));

posts.watchById(1).listen((post) => print(post?.title));
```

A watcher re-runs when its table or a table its relations load from changes (every `maxDepth` level), but only when
the change can alter its result; changes of one frame are coalesced (`coalesce`, default 16 ms). Rows that expire
(`timeToLive`) leave the result on their own: the watcher looks again when the next shown row expires. Cancel the
subscription when the widget goes away.

For values that are not lists of models (sums, counts, projections), `watchValue` re-runs any query after a change
and emits only when the result differs:

```dart
StreamBuilder<num>(
  stream: orders.watchValue(() => orders.sum('total', where: FluentFilter.eq('status', OrderStatus.paid))),
  builder: (context, s) => Text('${s.data ?? 0}'),
);
```

## Filters by relations

Filter by the models of a relation without SQL: `related` (at least one), `notRelated` (none), `relatedCount`.
The name is the one declared in `relations`; a path follows several relations.

```dart
await articles.find(where: FluentFilter.related('author', FluentFilter.eq('name', 'Ann')));
await articles.find(where: FluentFilter.related('comments'));                     // with at least one comment
await articles.find(where: FluentFilter.notRelated('tags'));                      // without tags
await articles.find(where: FluentFilter.relatedCount('comments', min: 5));
await articles.find(where: FluentFilter.related('author.company', FluentFilter.eq('country', 'UA')));
```

They work for every relation type (one, owned, many-to-many, a model related to itself), combine with `and` / `or`
and work in every read, `count`, aggregates, `deleteWhere` / `updateWhere` and `watch` (which then also follows the
related tables). Related rows in the trash, expired ones and rows outside the relation's own `where` do not count.
Reference columns are indexed, so these filters stay fast (see `indexReferences` in [performance](performance.md)).

## Search

Declare a full-text index and search its columns:

```dart
@override
List<FluentIndex> get indexes => [FluentIndex.fullText(['title', 'body'])];

final List<Note> found = await notes.search(query, limit: 30);           // best matches first
await notes.find(where: FluentFilter.search(query).and(FluentFilter.eq('archived', false)));
```

* Every word must occur, in any indexed column; the last word also matches longer words (search as you type,
  `prefix: false` turns it off). Punctuation, quotes and operators in the text are separators, so user input never
  breaks the query. An empty text matches every row.
* Case and diacritics are ignored in every language. There is no stemming: "cats" does not find "cat".
* The library keeps a SQLite FTS table (`__fluent_fts_<table>`) up to date with every write (triggers), fills it from
  existing rows when the index is added and rebuilds it when the table changes.
* `fullText` (`FluentConfig`, per database `FluentDbConfig`, per table `FluentTableConfig`): `auto` (default) uses FTS5 and ranks by relevance; where the device's SQLite has
  no FTS5 (some Android versions) it uses FTS4 (no ranking) and logs it. `fts4` gives the same behaviour on every
  device; `off` keeps no FTS tables and compares words with `LIKE` (slow on big tables, a hint says so).
* The table needs a rowid (not `withoutRowId`).

## Projections and aggregates

```dart
final List<Map<String, dynamic>> rows = await posts.findMaps(columns: ['id', 'title', 'created_at'], orderBy: 'id');
final List<String> emails = await users.pluck<String>('email', orderBy: 'email');
final List<Status> used = await posts.pluck<Status>('status', distinct: true);

final num revenue = await orders.sum('total', where: FluentFilter.eq('status', OrderStatus.paid)); // 0 when empty
final double? average = await orders.avg('total');
final DateTime? first = await orders.min<DateTime>('created_at');
final int customers = await orders.countDistinct('customer_id');

final List<Map<String, dynamic>> byStatus = await orders.aggregate(
  groupBy: ['status'],
  values: {'orders': const FluentAggregate.count(), 'revenue': const FluentAggregate.sum('total')},
  having: FluentFilter.gt('revenue', 1000),   // result names
  orderBy: 'revenue DESC',
);
byStatus.first['status']; // OrderStatus.paid: group columns, min and max come back as Dart values
```

Maps hold Dart values (`DateTime`, enums, lists, converted values), like models. They are not models on purpose: a
model built from some columns would carry defaults in the others, and saving it would overwrite them. `sum` / `avg`
take numeric columns; aggregates skip the trash and expired rows like every read.

## Raw SQL

```dart
final List<Map<String, dynamic>> rows = await posts.rawQuery('SELECT status, COUNT(*) AS n FROM posts GROUP BY status');
await posts.execute('UPDATE posts SET rating = 0 WHERE rating IS NULL');
```

The escape hatch for what the model API cannot express. `rawQuery` only runs read-only SQL (`SELECT`, `VALUES`, `WITH … SELECT`, reading `PRAGMA`s; one statement; anything
that writes fails with `FluentArgumentException`), returns
stored values and sees all rows (no soft-delete or expiry filter); `execute` runs statements that change data.
Pass values as arguments (`rawQuery(sql, arguments: [...])`, `FluentFilter('"a" = ?', [a])`), never inside the
text: see [Security](security.md).

### What raw SQL sees

SQL works on the stored form, which is not always the Dart value. This holds for `rawQuery`, `execute`, triggers and
hand-written `FluentFilter(sql)` conditions; in the last two rows also for some aggregates:

| Value | Stored form | What to do |
|---|---|---|
| `DateTime` | milliseconds, microseconds or ISO text (`dateTimeFormat`) | `datetime(at / 1000, 'unixepoch')`, with `timestampMicros` `at / 1000000`; a `DateTime` argument of a hand-written condition follows the table's format, so compare `created_at` and the other library times with `millisecondsSinceEpoch` or `FluentFilter.gt` |
| a text with a NUL character, on iOS / macOS | escaped: `\uE000` + `0` for each NUL, `\uE000\uE001` at the end; it sorts after other texts, and full-text search sees that form | read it with `find`, `findMaps` or `pluck`; as a filter value pass the Dart text to `FluentFilter.eq` |
| `-0.0` | `0.0` before SQLite 3.55, the sign is a note in the row's `_fs_metadata`; the `groupBy` columns of `aggregate` and several `min` / `max` in one call give `0.0` too | read the row, or ask for one `min` / `max` per call |
| a local `DateTime` as ISO text in the hour repeated when the clocks go back | the wall-clock time; which of the two hours is a note, seen as for `-0.0` | store UTC or a timestamp format |

`execute` does not touch the notes: a raw `0.0` written over a `-0.0` reads back as `-0.0` until the library writes the
column (`updateById`, `save`). A later raw write over a time of the repeated hour is read as written.

On Android a raw query, a ranked `search` or an aggregate that returns a row over 2 MB fails with `rowTooBig`: the library
cannot repeat foreign SQL in chunks. Leave the big column out of the `SELECT`, take a part of it (`substr`), or read the
rows with `find` / `findMaps`.

## Through `FluentDb` and models

Every read is also a static (`FluentDb.find<Post>(...)`, `FluentDb.findPage<Post>(...)`) — `dbKey` selects the
database when a model lives in several. `post.refresh()` reloads a model, `post.exists()` checks it.

## SQLite version of the device

On Android and iOS the app uses the SQLite of the operating system, so some SQL depends on the OS version
(source: the `sqflite` notes, `doc/version.md`; run `SELECT sqlite_version()` to check a device):

| Platform and OS | SQLite |
|---|---|
| Android API 21 / 24 / 26 / 27 | 3.8 / 3.9 / 3.18 / 3.19 |
| iOS 11.0 / 12.1 / 13.1.3 | 3.19.3 / 3.24.0 / 3.28.0 |
| macOS 10.14.2 | 3.24.0 |

* `NULLS FIRST` / `NULLS LAST` in `orderBy` work on every version: before SQLite 3.30 (Android 11 and older) the library
  sorts by `column IS NULL` first instead, which cannot use an index for that order.
* `jsonPath` / `FluentColumn.json` need SQLite's JSON functions (Android 14, or a bundled SQLite). Without them the read
  fails with a `FluentQueryException` that says so.
* `json_extract` and the other JSON functions need the JSON1 module (built in from 3.38; older builds may lack it).
* `INSERT ... RETURNING` needs 3.35, upserts 3.24.
* Android 16 (SQLite 3.44.5) has no FTS5: search uses FTS4 without ranking (see Search). Where a feature matters, add
  `sqflite_common_ffi` (bundles a recent SQLite) or test on the lowest OS you support.
