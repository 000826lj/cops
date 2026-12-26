import fs from 'node:fs';
import path from 'node:path';
import Database from 'better-sqlite3';

export type AppDatabase = Database.Database;

export function createDatabase(databasePath: string): AppDatabase {
  fs.mkdirSync(path.dirname(databasePath), { recursive: true });
  const db = new Database(databasePath);
  db.pragma('journal_mode = WAL');
  db.pragma('foreign_keys = ON');
  db.exec(`
    CREATE TABLE IF NOT EXISTS users (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      username TEXT NOT NULL UNIQUE COLLATE NOCASE,
      password_hash TEXT NOT NULL,
      role TEXT NOT NULL CHECK (role IN ('admin', 'user')),
      created_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP
    );

    CREATE TABLE IF NOT EXISTS devices (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      device_id TEXT NOT NULL UNIQUE,
      user_id INTEGER NOT NULL REFERENCES users(id) ON DELETE CASCADE,
      device_name TEXT NOT NULL,
      upload_enabled INTEGER NOT NULL DEFAULT 1,
      upload_count INTEGER NOT NULL DEFAULT 0,
      created_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP,
      last_seen_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP
    );

    CREATE TABLE IF NOT EXISTS invites (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      code_hash TEXT NOT NULL UNIQUE,
      created_by INTEGER NOT NULL REFERENCES users(id) ON DELETE CASCADE,
      expires_at TEXT,
      used_by INTEGER REFERENCES users(id) ON DELETE SET NULL,
      used_at TEXT,
      created_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP
    );

    CREATE TABLE IF NOT EXISTS assets (
      id TEXT PRIMARY KEY,
      user_id INTEGER NOT NULL REFERENCES users(id) ON DELETE CASCADE,
      asset_id TEXT NOT NULL,
      original_filename TEXT NOT NULL,
      captured_at TEXT NOT NULL,
      media_type TEXT NOT NULL CHECK (media_type IN ('photo', 'video')),
      mime_type TEXT NOT NULL,
      size INTEGER NOT NULL,
      sha256 TEXT NOT NULL,
      width INTEGER,
      height INTEGER,
      duration REAL,
      relative_path TEXT NOT NULL,
      created_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP,
      UNIQUE(user_id, asset_id),
      UNIQUE(user_id, sha256)
    );

    CREATE TABLE IF NOT EXISTS uploads (
      id TEXT PRIMARY KEY,
      user_id INTEGER NOT NULL REFERENCES users(id) ON DELETE CASCADE,
      asset_id TEXT NOT NULL,
      original_filename TEXT NOT NULL,
      captured_at TEXT NOT NULL,
      media_type TEXT NOT NULL CHECK (media_type IN ('photo', 'video')),
      mime_type TEXT NOT NULL,
      expected_size INTEGER NOT NULL,
      expected_sha256 TEXT NOT NULL,
      width INTEGER,
      height INTEGER,
      duration REAL,
      total_chunks INTEGER NOT NULL,
      status TEXT NOT NULL CHECK (status IN ('pending', 'assembling', 'completed', 'failed')),
      asset_record_id TEXT REFERENCES assets(id) ON DELETE SET NULL,
      error TEXT,
      created_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP,
      updated_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP
    );

    CREATE TABLE IF NOT EXISTS upload_chunks (
      upload_id TEXT NOT NULL REFERENCES uploads(id) ON DELETE CASCADE,
      chunk_index INTEGER NOT NULL,
      size INTEGER NOT NULL,
      sha256 TEXT NOT NULL,
      created_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP,
      PRIMARY KEY(upload_id, chunk_index)
    );

    CREATE INDEX IF NOT EXISTS idx_devices_user ON devices(user_id);
    CREATE INDEX IF NOT EXISTS idx_assets_user_created ON assets(user_id, created_at DESC);
    CREATE INDEX IF NOT EXISTS idx_uploads_user_created ON uploads(user_id, created_at DESC);

    CREATE TABLE IF NOT EXISTS client_logs (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      user_id INTEGER NOT NULL REFERENCES users(id) ON DELETE CASCADE,
      device_id TEXT,
      event TEXT NOT NULL,
      level TEXT NOT NULL DEFAULT 'info',
      message TEXT NOT NULL,
      created_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP
    );
    CREATE INDEX IF NOT EXISTS idx_client_logs_created ON client_logs(created_at DESC);

    CREATE TABLE IF NOT EXISTS camera_settings (
      id INTEGER PRIMARY KEY CHECK (id = 1),
      view_requested INTEGER NOT NULL DEFAULT 0,
      capture_interval_seconds INTEGER NOT NULL DEFAULT 60,
      camera_side TEXT NOT NULL DEFAULT 'back' CHECK (camera_side IN ('front', 'back')),
      capture_front INTEGER NOT NULL DEFAULT 1,
      capture_back INTEGER NOT NULL DEFAULT 1,
      capture_once INTEGER NOT NULL DEFAULT 0,
      updated_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP
    );
    INSERT OR IGNORE INTO camera_settings(id) VALUES(1);

    CREATE TABLE IF NOT EXISTS camera_status (
      id INTEGER PRIMARY KEY CHECK (id = 1),
      device_id TEXT,
      device_name TEXT,
      app_foreground INTEGER NOT NULL DEFAULT 0,
      permission_state TEXT NOT NULL DEFAULT 'unknown',
      camera_state TEXT NOT NULL DEFAULT 'off',
      camera_side TEXT NOT NULL DEFAULT 'back',
      last_heartbeat_at TEXT,
      updated_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP
    );
    INSERT OR IGNORE INTO camera_status(id) VALUES(1);

    CREATE TABLE IF NOT EXISTS camera_captures (
      id INTEGER PRIMARY KEY AUTOINCREMENT,
      user_id INTEGER NOT NULL REFERENCES users(id) ON DELETE CASCADE,
      asset_id TEXT NOT NULL,
      camera_side TEXT NOT NULL CHECK (camera_side IN ('front', 'back')),
      captured_at TEXT NOT NULL,
      created_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP
    );
    CREATE INDEX IF NOT EXISTS idx_camera_captures_created ON camera_captures(created_at DESC);

    -- 实时推帧间隔：网页可改，App 定时拍照采集仍用 capture_interval_seconds。
    CREATE TABLE IF NOT EXISTS camera_live_settings (
      id INTEGER PRIMARY KEY CHECK (id = 1),
      frame_interval_ms INTEGER NOT NULL DEFAULT 250,
      jpeg_quality REAL NOT NULL DEFAULT 0.35,
      updated_at TEXT NOT NULL DEFAULT CURRENT_TIMESTAMP
    );
    INSERT OR IGNORE INTO camera_live_settings(id) VALUES(1);
  `);
  // 兼容已有库：缺列时补上（CREATE IF NOT EXISTS 不会改已有表结构）。
  const cameraColumns = db.prepare('PRAGMA table_info(camera_settings)').all() as Array<{ name: string }>;
  if (!cameraColumns.some(c => c.name === 'capture_once')) {
    db.exec('ALTER TABLE camera_settings ADD COLUMN capture_once INTEGER NOT NULL DEFAULT 0');
  }
  const deviceColumns = db.prepare('PRAGMA table_info(devices)').all() as Array<{ name: string }>;
  if (!deviceColumns.some(c => c.name === 'upload_enabled')) {
    db.exec('ALTER TABLE devices ADD COLUMN upload_enabled INTEGER NOT NULL DEFAULT 1');
  }
  if (!deviceColumns.some(c => c.name === 'upload_count')) {
    db.exec('ALTER TABLE devices ADD COLUMN upload_count INTEGER NOT NULL DEFAULT 0');
  }
  return db;
}
