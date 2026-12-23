---
paths:
  - "**/relations/**"
  - "test/provider/relations/**"
---

# Relations

- `maxDepth` has no cap: past level 8 the reader tracks each row's ancestors (`_inherit`) and does not load the
  relations of a row that is its own ancestor. Child rows of a query result are new instances on every access: pass
  per-row data as a list aligned by index, not by an `Expando` on the fetched map.

- Relations: users declare `FluentRelation` (`one` / `oneOwned` / `many` / `manyToMany` / `through` / `oneOf`, full
  constructor or shortcuts) in `FluentRelations.relations` on the model, or not at all: `_findRelations` turns
  `buildJson` fields holding stored models into `auto` declarations (`autoRelations` setting; the sample decides,
  generic `_stores` test, never type names). At init `buildFluentRelationGraph` resolves them into
  `FluentRelationLink`s (columns, link tables, delete rules) and reports the decisions (`autoRelations` hint) — never
  mutate the user's declarations. `through` is a many-to-many link whose table is the link model's (`linkModel`,
  `isThrough`, read it via `linkSource`; never write its table directly, go through the link provider). `oneOf` /
  owned lists through it are polymorphic (`typeColumn` / `typeValue`, `referenceValues` includes the type; every
  filter on an owned link adds `typeFilter` / `typeCondition`): no SQL FK, so `_polymorphicCascade` deletes / clears
  before a hard delete. Relation storage between versions: `FluentTableSnapshot.relations` + `fluentMigrateRelations`.
  Code lives in `parts/relations/`: graph (+ schema, orphan clean-up), writer (`_saveGraph`), reader
  (`_processRowsBatch`, batched per relation; `FluentLoad.none` travels as task depth 0), ops (`loadRelations`,
  `findRelated`, `findParents`, `countRelated`, `attach`, `detach`).
  Deletes rely on SQLite FK cascade; `cleanupOrphans` only fixes truly dangling references.
  References may span several columns (composite keys): use the link's column lists (`foreignKeys`,
  `referencedColumns`, `linkOwnerColumns`, `linkTargetColumns`) with `referenceValues` / `_rowTuple` / `_tupleFilter`,
  never the joined display getters (`foreignKey`, `linkOwnerColumn`).
- Names: `FluentUtils.toSnakeCase` is the 2.0 word rule; the relation graph is built once more with the 1.x rule
  (`FluentUtils.withLegacyNames`, `_legacyNames`, `parts/relations/fluent_legacy_names.dart`) and the start renames
  what a 1.x database stored under those names (`fluentAdoptLegacyNames` before the tables, reference columns via
  `oldName`, `fluentAdoptLegacyTypeValues` after). Anything new that derives a name from a type or relation name must
  go through `toSnakeCase` so both builds see it.
