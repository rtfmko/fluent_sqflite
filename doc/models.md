# Models, keys and columns

Imports: `package:fluent_sqflite/fluent_sqflite.dart`; column types, converters and migrations are in `schema.dart`,
logging, diagnostics and tuner settings in `diagnostics.dart`.

A model is a plain class that extends `FluentStorable`; its provider (`FluentProvider<T>`) is the table.

```dart
enum Status { draft, published }

class Post extends FluentStorable with FluentTimestamps {
  Post({this.id, required this.title, this.status = Status.draft, this.tags = const [], this.rating});

  final int? id;
  final String title;
  final Status status;
  final List<String> tags; // stored as JSON
  final double? rating;

  @override
  Map<String, dynamic> buildJson() => {'id': id, 'title': title, 'status': status, 'tags': tags, 'rating': rating};

  @override
  Map<String, List<Enum>> get enumValues => {'status': Status.values};
}

class PostProvider extends FluentProvider<Post> {
  @override
  String get tableName => 'posts';

  // Used to infer the columns: give every field a non-null value.
  @override
  Post get modelSample => Post(title: '', tags: const [''], rating: 0);

  @override
  Post fromJson(Map<String, dynamic> json) => Post(
    id: json['id'] as int?,
    title: json['title'] as String,
    status: json['status'] as Status,
    tags: (json['tags'] as List).cast<String>(),
    rating: json['rating'] as double?,
  );
}
```

## How columns are inferred

`buildJson()` of `modelSample` decides the columns: `String` → TEXT, `int` / `bool` / `Duration` / `Color` → INTEGER,
`double` → REAL, `DateTime` → INTEGER (epoch ms), `List` / `Map` → JSON TEXT, `Enum` → TEXT (by name), `Uri`, `BigInt`,
`Locale`, `TimeOfDay` → TEXT. A `List<int>` is stored as JSON, not as a blob: use `Uint8List` for bytes. Values come back in `fromJson` with their Dart type (`json['created'] as DateTime`).

A field that is `null` in the sample cannot be typed: give the sample a value, or declare the column:

```dart
@override
List<FluentDbColumn> get missingColumns => [FluentDbColumn.timestamp('synced_at')];
```

Column factories: `FluentDbColumn.primary`, `text`, `integer`, `real`, `boolean`, `timestamp`, `blob`, `converted`.
Options: `isNotNull`, `isUnique`, `indexed`, `defaultValue` (a Dart value, or `FluentSqlExpression.currentTimestamp`),
`collation`, `checkConstraint`. `oldName` (rename a column without losing data) belongs to the main constructor only:
`FluentDbColumn(name: 'title', type: FluentDbDataType.text, oldName: 'name')`.

A `defaultValue` is stored like a saved value (the column's converter, an enum converter, the table's `dateTimeFormat`);
when that changes the stored text of a default, the column's `DEFAULT` is updated on the next sync. A `double` NaN
default throws a `FluentSchemaException`; infinity is allowed.

A new `NOT NULL` column without a default on a table that already has rows stays nullable until every row has a value
(`columnKeptNullable`). Give it a `backfill` (a value of the column's type, as it is stored; also on the `text`,
`integer`, `real` and `boolean` factories) and the schema sync rebuilds the table with `NOT NULL` and fills the old rows
with it, in the same start: `FluentDbColumn.text('status', isNotNull: true, backfill: 'new')`. The same holds for a
nullable column that becomes `NOT NULL` while rows hold NULL (only those rows are filled). A backfill is not a default:
later inserts must give a value. It is ignored on a nullable column and when a `defaultValue` is set; a wrong type
throws a `FluentSchemaException`. Rows a `UNIQUE` / `CHECK` rule refuses after the fill go to the quarantine table, as in
any rebuild.

## Keys

The default key is an auto-increment `id`. Saving a model with `id: null` generates it; `model.primaryKeyValue`
returns it afterwards.

```dart
// A text key
@override
FluentDbColumn get primaryKey => FluentDbColumn(name: 'uuid', type: FluentDbDataType.text, isPrimaryKey: true);

// A composite key
@override
List<FluentDbColumn> get primaryKeys => [FluentDbColumn.integer('user_id'), FluentDbColumn.text('day')];
```

Rows of a composite key are addressed with a `FluentKey`: `stats.findById(FluentKey({'user_id': 7, 'day': '2026-10-20'}))`,
or `model.key`. Override `bool get withoutRowId => true;` to make such tables smaller.

Names derived from a model type or a relation name (the default `tableName`, `<model>_id` / `<relation>_id`
columns, link tables) are snake case by words: `UserName` → `user_name`, `HTTPAuthor` → `http_author`, `userID` →
`user_id`, `Item2` → `item2`, `Box<Note>` → `box_note`. A database written by 1.x (`h_t_t_p_author`, `item_2`) is
adopted at the first start: tables, reference and link columns, link tables and polymorphic type values are renamed,
the data stays (`legacyNameAdopted`). Set `tableName` / `foreignKey` to choose a name yourself.

## Indexes and checks

```dart
@override
List<FluentIndex> get indexes => [FluentIndex.unique(['email']), FluentIndex(['last_name', 'first_name'])];

@override
List<FluentCheck> get checks => [const FluentCheck('"end" >= "start"', name: 'valid_period')];
```

Indexes are added to existing databases on the next start. A new or stricter check never deletes rows: rows that
violate it are moved to a quarantine table (see [Schema](schema.md)).

## Converters

A converter decides exactly how one field is stored:

```dart
@override
List<FluentDbColumn> get missingColumns => [
  FluentDbColumn.converted('address', FluentJsonConverter<Address>(fromJson: Address.fromJson)),
  FluentDbColumn.converted('when', const FluentIsoDateTimeConverter()), // ISO text instead of epoch ms
];
```

Built in: `FluentEnumConverter` (what `enumValues` uses: by name, or `byName: false` for the index),
`FluentIsoDateTimeConverter`, `FluentEpochDateTimeConverter` (`utc: true` reads UTC times back), `FluentJsonConverter`. Write your own by extending
`FluentConverter<D, S>` (`toSql`, `fromSql`, `sqlType`).

Built-in types: a `RegExp` keeps its flags; text that is no number, or an integer beyond int64, cannot go into an `INTEGER` / `REAL` column (`unsupportedValue`; numeric text converts), nor can a `String` with a lone UTF-16 surrogate; a `double` NaN cannot be stored (the save fails with `unsupportedValue`;
infinity is fine). The timestamp format keeps `DateTime` in milliseconds: microseconds are cut and reported once per
column as `precisionLost`; keep them with another `dateTimeFormat` (below).

Where SQLite or the platform would lose part of a value, the library keeps it and gives it back on read:

* the sign of `-0.0` (SQLite before 3.55 drops it) and the second pass of the hour repeated when the clocks go back, for
  a local `DateTime` stored as ISO text: a note in the row's `_fs_metadata`, only in rows that need it. A note follows a
  column renamed with `oldName` and a value brought back with `restoreColumns`. Raw queries see the stored form, and so do the `groupBy` columns of an `aggregate` and
  `min` / `max` when one call asks for several of them;
* a text with a NUL character on iOS / macOS: stored escaped; a filter value is escaped the same way. An app that wraps
  sqflite's `databaseFactory` (to log calls with `SqfliteDatabaseFactoryLogger`, for example) sets `FluentConfig(escapeNul: true)`: behind a wrapper the
  library cannot see that the text would be cut, so it does not escape it by itself.

`FluentTableConfig.dateTimeFormat` decides how the `DateTime`s of a table are stored:

| Format | Stored as | Microseconds | Notes |
|---|---|---|---|
| `timestamp` (default) | integer milliseconds | cut, reported | compact and fast |
| `timestampMicros` | integer microseconds | kept | 8 bytes per value instead of 6, as fast; filters, `distinct` and the order are exact |
| `iso8601` | text | kept | readable in any SQLite browser; sorts correctly only when all values use one time zone |

```dart
@override
FluentTableConfig get tableConfig => const FluentTableConfig(dateTimeFormat: FluentDateTimeFormat.timestampMicros);
```

A new table, and a column added later, store the format from the start. A number does not say its unit, so a table that
already holds times does not change to or from `timestampMicros` by itself: the start fails with `migrationRefused` before
anything is changed (`resetOnSchemaError` keeps the file), and the hint shows the step that converts them (see
[Schema](schema.md#changing-the-format-of-stored-times)). Your own SQL on such a column (a `rawSql` step, `rawQuery`, a
trigger) must use microseconds. What a converter of yours stores, only you know: a converter that changes its unit needs
an ordinary step. The library's own columns (`created_at`, `updated_at`,
`deleted_at`, the expiry) are milliseconds in every format.

A stored enum value the enum no longer has reads as `null` with a `mappingValue` warning whose
hint has the `UPDATE` that fixes the rows; in a NOT NULL column it is a `FluentSchemaException`.
ISO-8601 text written by the library always has six fraction digits (`2026-01-02T03:04:05.000000Z`); three-digit values of
an earlier version are padded once at start (`storedFormatAdopted`; a read-only database gets a `mappingValue` warning
instead). `aggregate` keeps the UTC flag of a date result.

A converter on a key column is applied once. Keys you pass (`findById`, `FluentKey`, `FluentFilter.ids`, `save`) and
keys on models are Dart values and are converted like on save; keys the library reads from rows, and the reference
columns that point at them, hold the stored form and are never converted again. Server keys in sync (`deletedKeys`,
tombstones) are Dart values.

## Mixins

A mixin adds a feature and the calls that go with it — a model without it does not even see them:

* `FluentTimestamps` — `createdAt` / `updatedAt`, filled by the library (columns `created_at` / `updated_at`).
* `FluentSoftDeletable` — deletes go to a trash (`deletedAt`, `isDeleted`); adds `provider.trash`
  (find, restore, deleteForever, empty) and `provider.withTrash`; see [Writing](writing.md#delete-and-soft-delete).
* `FluentRelations` — relations to other models (`relations`); adds `loadRelations`, `findRelated`, `countRelated`,
  `attach`, `detach`; see [Relations](relations.md).
* `FluentSyncable` (on the provider) — change tracking and push / pull; see [Sync](sync.md).

## Reserved member names

A model is your class, but it shares its namespace with the library's members. Do not use these names for fields or
methods of a model that mean something else; keep the column name and rename the Dart member
(`'key': settingKey` in `buildJson`).

Members of the model class and its mixins (a field with one of these names overrides the library's, or does not
compile):

| From | Names |
|---|---|
| `FluentStorable` | `buildJson`, `checks`, `enumValues`, `expiryColumn`, `formatToString`, `indexes`, `isRelationLoaded`, `key`, `migrations`, `missingColumns`, `primaryKey`, `primaryKeyValue`, `primaryKeys`, `tableConfig`, `tableSchema`, `timeToLive`, `withoutRowId` |
| `FluentTimestamps` | `createdAt`, `createdAtColumn`, `updatedAt`, `updatedAtColumn` |
| `FluentSoftDeletable` | `deletedAt`, `isDeleted`, `softDeleteColumn` |
| `FluentRelations` | `relations` |

Calls added by extensions (a member of the model with the same name hides the call, without an error):

| For | Names |
|---|---|
| every model | `delete`, `exists`, `findParents`, `refresh`, `save`, `update` |
| `FluentSoftDeletable` | `deleteForever`, `restore` |
| `FluentRelations` | `attach`, `countRelated`, `detach`, `findRelated`, `loadRelations` |

## Calls on the model

Every call exists on the model itself, on its provider and as a `FluentDb` static — use whichever reads best:

```dart
final Post post = Post(title: 'Hello');
await post.save();                      // = posts.save(post) = FluentDb.save<Post>(post)
await post.delete();
final Post? fresh = await post.refresh();
final Article? owner = (await comment.findParents<Article>()).firstOrNull;
```

## Expiry

`timeToLive` says how long a row lives after it is saved: once the time has passed the row is hidden from every read
and removed by `clearExpired()` and the start-up maintenance (`includeExpired: true` still sees it). Set it per instance,
Writes treat an expired row as missing, like `findById`: `update`, `updateAll`, `patch` skip it, `updateById` /
`updateWhere` skip it unless `includeExpired: true` (its expiry stays), `insertOnly` writes a new row over it, and
`upsert` renews it (the model's `timeToLive`, or no expiry when the model has none). `watch` drops a row when it expires,
following `db.clock` in tests.
or for the whole table — then every save extends the life:

```dart
await (Session(token: t)..timeToLive = const Duration(hours: 1)).save();

class CachedImage extends FluentStorable {
  @override
  Duration? get timeToLive => const Duration(days: 30);
  // ...
}
```

## Provider without a subclass

A table that needs no own provider class is one call:

```dart
final FluentProvider<Note> notes = FluentProvider<Note>.table('notes', sample: Note(title: ''), fromJson: Note.fromJson);
```

One model in
several tables: choose with `FluentDb.providerOf<Note>(table: 'archived_notes')`. Sync (`FluentSyncable`) and other
overrides still need a subclass.

## Database groups

A `FluentGroup` is one database file with its providers. Options: `config` (`FluentDbConfig`), `directory`, `readOnly`
(prebuilt files), `inMemory` (tests, caches), `removedColumns`, `archiveRetention`, `resetOnSchemaError` (throw-away caches
only), `autoRelationFallback`. Use `dbKey` to address a group when a model lives in several databases.

`dbKey` is optional: a single database needs no key and is the file `fluent.db` (`FluentGroup.defaultDbName`, which
never changes): `await FluentDb.init([FluentGroup(providerList: [notes])]);`

One provider instance belongs to one group: a second group needs its own instance (`init` refuses a shared one).

## Settings

Settings live on three levels; a narrower one wins:

| Level | Where | Holds |
|---|---|---|
| global | `FluentDb.init(groups, config: FluentConfig(...))`, later `FluentDb.configure(...)` | watchdogs, maintenance intervals, mapping of big lists, `diagnostics` (hints / tuner), `defaultPolicy`, and the defaults below |
| database | `FluentGroup(config: FluentDbConfig(...))` | SQLite pragmas (journal, synchronous, cache, foreign keys, busy timeout), `readConnections`, `diagnostics` |
| table | the model's `FluentTableConfig get tableConfig` | how dates and enums are stored, trash retention, full-text and more |

`FluentDb.init(groups)` without `config:` keeps the settings in use (the last `configure` / `init(config:)`), not the defaults;
the same for `planMigrations`. `trashPurgeInterval`, `optimizeInterval`, `pauseWatchdog`, `transactionWatchdog` and `committedReadTimeout`: `null`
switches the timer off, zero or a negative value falls back to the default (`configFallback`). `trashPurgeInterval` and
`optimizeInterval` are at least 1 s (`FluentConfig.minMaintenanceInterval`); a shorter one is raised to it
(`configFallback`) — tests move `db.clock` instead of waiting.

`trashRetention`, `indexReferences` and `fullText` exist on all three levels; on the database and table levels `null`
follows the wider one (the global values are never null),
`readConnections` on the global and database levels.

```dart
await FluentDb.init(groups, config: const FluentConfig(trashRetention: Duration(days: 30)));

FluentGroup(dbKey: AppDb.ledger, providerList: [...], config: FluentDbConfig.highIntegrity); // FULL sync, no WAL

class Draft extends FluentStorable with FluentSoftDeletable {
  @override
  FluentTableConfig get tableConfig => const FluentTableConfig(trashRetention: Duration(days: 2));
}
```

### When the device loses power

The defaults (WAL, `FluentSynchronous.normal`) are fast: a commit reaches the storage a little later. An app that crashes
or is killed loses nothing. A device that loses power (an empty battery, a hard reset) can lose the last commits: new
saves as well as the "sent" marks of a sync, whose changes then go out again with the same idempotency key. The file
itself stays intact.

For a database whose every save matters, such as payments, write each commit at once. It costs time per write, so keep
it to that database and put many saves into one `saveAll` or transaction:

```dart
FluentGroup(dbKey: AppDb.payments, providerList: [...], config: const FluentDbConfig(synchronous: FluentSynchronous.full));
```
