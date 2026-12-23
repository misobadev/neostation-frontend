/// `app_sync_remotes` as every version from v203 to v209 created it, before
/// v212 gave a version seen its server row, time and size.
///
/// Written out on purpose, apart from the frozen
/// `SqliteMigrations.createAppSyncRemotesTableSql` those steps use: it is what
/// devices have, so it shows when the constant is changed after all. Never
/// update it.
const String createAppSyncRemotesTableAtV209Sql = '''
  CREATE TABLE app_sync_remotes (
    id INTEGER PRIMARY KEY AUTOINCREMENT,
    item_id INTEGER NOT NULL REFERENCES app_sync_items(id),
    provider TEXT NOT NULL,
    scope TEXT NOT NULL DEFAULT '',
    server_id TEXT,
    base_revision INTEGER,
    base_hash TEXT,
    server_time INTEGER,
    state TEXT,
    seen_hash TEXT,
    seen_local_token TEXT,
    synced_file_time INTEGER NOT NULL DEFAULT 0,
    synced_file_size INTEGER NOT NULL DEFAULT 0,
    synced_cloud_time INTEGER NOT NULL DEFAULT 0,
    updated_at TEXT DEFAULT CURRENT_TIMESTAMP,
    UNIQUE(item_id, provider, scope)
  );
''';
