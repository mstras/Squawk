import { DatabaseSync } from 'node:sqlite';
import fs from 'node:fs';
import path from 'node:path';

const SCHEMA = `
PRAGMA journal_mode = WAL;
PRAGMA foreign_keys = ON;
PRAGMA busy_timeout = 5000;

CREATE TABLE IF NOT EXISTS users (
  id             TEXT PRIMARY KEY,
  name           TEXT NOT NULL,
  token_hash     TEXT NOT NULL UNIQUE,
  invite_code    TEXT NOT NULL UNIQUE,
  recovery_hash  TEXT,
  created_at     INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS devices (
  id              TEXT NOT NULL,
  user_id         TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  platform        TEXT NOT NULL,
  apns_token      TEXT,
  ptt_token       TEXT,
  ptt_channel_id  TEXT,
  sandbox         INTEGER NOT NULL DEFAULT 0,
  updated_at      INTEGER NOT NULL,
  PRIMARY KEY (user_id, id)
);

CREATE TABLE IF NOT EXISTS channels (
  id          TEXT PRIMARY KEY,
  kind        TEXT NOT NULL CHECK (kind IN ('direct','group')),
  name        TEXT,
  join_code   TEXT UNIQUE,
  direct_key  TEXT UNIQUE,
  created_by  TEXT NOT NULL,
  created_at  INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS members (
  channel_id  TEXT NOT NULL REFERENCES channels(id) ON DELETE CASCADE,
  user_id     TEXT NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  joined_at   INTEGER NOT NULL,
  PRIMARY KEY (channel_id, user_id)
);

CREATE TABLE IF NOT EXISTS messages (
  id           TEXT PRIMARY KEY,
  channel_id   TEXT NOT NULL REFERENCES channels(id) ON DELETE CASCADE,
  sender_id    TEXT NOT NULL,
  duration_ms  INTEGER NOT NULL,
  mime         TEXT NOT NULL,
  size         INTEGER NOT NULL,
  waveform     TEXT,
  created_at   INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS messages_channel ON messages(channel_id, created_at);

CREATE TABLE IF NOT EXISTS deliveries (
  message_id  TEXT NOT NULL REFERENCES messages(id) ON DELETE CASCADE,
  user_id     TEXT NOT NULL,
  heard_at    INTEGER,
  PRIMARY KEY (message_id, user_id)
);
CREATE INDEX IF NOT EXISTS deliveries_unheard ON deliveries(user_id, heard_at);
`;

export function openDatabase(dataDir) {
  fs.mkdirSync(dataDir, { recursive: true });
  const db = new DatabaseSync(path.join(dataDir, 'squawk.db'));
  db.exec(SCHEMA);
  ensureColumn(db, 'users', 'recovery_hash', 'TEXT');
  ensureColumn(db, 'messages', 'waveform', 'TEXT');
  return db;
}

function ensureColumn(db, table, column, type) {
  const cols = db.prepare(`PRAGMA table_info(${table})`).all();
  if (!cols.some((c) => c.name === column)) {
    db.exec(`ALTER TABLE ${table} ADD COLUMN ${column} ${type}`);
  }
}
