-- table __fluent_deferred_deletes
CREATE TABLE __fluent_deferred_deletes (tbl TEXT NOT NULL, key TEXT NOT NULL, PRIMARY KEY (tbl, key));

-- table __fluent_fts
CREATE TABLE "__fluent_fts" (tbl TEXT PRIMARY KEY, definition TEXT NOT NULL, revision INTEGER NOT NULL);

-- table __fluent_live
CREATE TABLE __fluent_live (tbl TEXT NOT NULL, key TEXT NOT NULL, at INTEGER NOT NULL, PRIMARY KEY (tbl, key));

-- table __fluent_outbox
CREATE TABLE __fluent_outbox (id INTEGER PRIMARY KEY AUTOINCREMENT, tbl TEXT NOT NULL, kind TEXT NOT NULL, row_key TEXT NOT NULL, route TEXT NOT NULL DEFAULT 'state', version INTEGER, status TEXT NOT NULL, attempts INTEGER NOT NULL DEFAULT 0, created_at INTEGER NOT NULL DEFAULT 0, last_attempt_at INTEGER, next_attempt_at INTEGER, sent_at INTEGER, waited_ms INTEGER, last_error TEXT, lease_owner TEXT, lease_until INTEGER, payload TEXT, entry_key TEXT, op TEXT, run_id INTEGER);

-- table __fluent_outbox_waits
CREATE TABLE __fluent_outbox_waits (entry_id INTEGER NOT NULL, tbl TEXT NOT NULL, route TEXT NOT NULL, row_key TEXT NOT NULL, PRIMARY KEY (entry_id, tbl, route, row_key));

-- table __fluent_owner
CREATE TABLE "__fluent_owner" ("space" TEXT NOT NULL);

-- table __fluent_schema
CREATE TABLE "__fluent_schema" ("table_name" TEXT PRIMARY KEY, "revision" INTEGER NOT NULL, "snapshot" TEXT NOT NULL, "updated_at" INTEGER NOT NULL);

-- table __fluent_schema_history
CREATE TABLE "__fluent_schema_history" ("id" INTEGER PRIMARY KEY AUTOINCREMENT, "table_name" TEXT NOT NULL, "from_revision" INTEGER NOT NULL, "to_revision" INTEGER NOT NULL, "changes" TEXT NOT NULL, "success" INTEGER NOT NULL, "error" TEXT, "duration_ms" INTEGER NOT NULL, "applied_at" INTEGER NOT NULL);

-- table __fluent_stats
CREATE TABLE "__fluent_stats" (key TEXT PRIMARY KEY, tbl TEXT NOT NULL, action TEXT NOT NULL, shape TEXT NOT NULL, avg_ms REAL NOT NULL, avg_rows REAL, samples INTEGER NOT NULL, failures INTEGER NOT NULL, last_used INTEGER NOT NULL);

-- table __fluent_sync_meta
CREATE TABLE __fluent_sync_meta (key TEXT PRIMARY KEY, value TEXT);

-- table __fluent_sync_state
CREATE TABLE __fluent_sync_state (tbl TEXT PRIMARY KEY, last_pull INTEGER, cursor TEXT, cursor_page INTEGER, cursor_time INTEGER, loaded_at INTEGER, server_time INTEGER);

-- table __fluent_tombstones
CREATE TABLE __fluent_tombstones (tbl TEXT NOT NULL, key TEXT NOT NULL, deleted_at INTEGER NOT NULL, PRIMARY KEY (tbl, key));

-- index __fluent_outbox_dead
CREATE INDEX __fluent_outbox_dead ON __fluent_outbox (tbl, route) WHERE kind = 'event' AND status = 'dead';

-- index __fluent_outbox_event
CREATE INDEX __fluent_outbox_event ON __fluent_outbox (tbl, route, row_key, id) WHERE kind = 'event';

-- index __fluent_outbox_pending
CREATE INDEX __fluent_outbox_pending ON __fluent_outbox (tbl, route, id) WHERE kind = 'event' AND status = 'pending';

-- index __fluent_outbox_retry
CREATE INDEX __fluent_outbox_retry ON __fluent_outbox (tbl, route, next_attempt_at) WHERE kind = 'event' AND status IN ('failed', 'sending');

-- index __fluent_outbox_row
CREATE UNIQUE INDEX __fluent_outbox_row ON __fluent_outbox (tbl, kind, row_key, route) WHERE kind <> 'event';

-- index __fluent_outbox_waits_parent
CREATE INDEX __fluent_outbox_waits_parent ON __fluent_outbox_waits (tbl, row_key, route);
