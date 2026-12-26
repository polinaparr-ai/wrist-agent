-- Wrist Agent v2 tables. Safe to run on the existing database: the old
-- `tasks` table is left alone and nothing here drops data.

CREATE TABLE IF NOT EXISTS wa_notes (
  id TEXT PRIMARY KEY,
  text TEXT NOT NULL,
  created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ', 'now'))
);

-- Topics: separate conversations. (Older databases get these added by the
-- Worker itself on first use; see ensureTopics in worker.mjs.)
CREATE TABLE IF NOT EXISTS wa_conversations (
  id TEXT PRIMARY KEY,
  title TEXT NOT NULL,
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL
);

-- Conversation history; the agent sees the recent turns of the current topic.
CREATE TABLE IF NOT EXISTS wa_messages (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  role TEXT NOT NULL CHECK (role IN ('user', 'assistant')),
  content TEXT NOT NULL,
  conversation_id TEXT,
  created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ', 'now'))
);

-- Long-term facts about you ("prefers window seats", "partner is called ...").
CREATE TABLE IF NOT EXISTS wa_memory (
  id INTEGER PRIMARY KEY AUTOINCREMENT,
  fact TEXT NOT NULL UNIQUE,
  created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ', 'now'))
);

-- Actions: emails awaiting confirmation, and jobs for the Mac agent.
CREATE TABLE IF NOT EXISTS wa_jobs (
  id TEXT PRIMARY KEY,
  kind TEXT NOT NULL,
  payload TEXT NOT NULL,
  summary TEXT NOT NULL,
  status TEXT NOT NULL CHECK (status IN ('awaiting_confirmation', 'queued', 'running', 'done', 'failed', 'cancelled')),
  result TEXT,
  created_at TEXT NOT NULL,
  updated_at TEXT NOT NULL
);
CREATE INDEX IF NOT EXISTS wa_jobs_status ON wa_jobs (status, created_at);

-- Makes watch retries safe: the same request ID returns the same answer.
CREATE TABLE IF NOT EXISTS wa_requests (
  id TEXT PRIMARY KEY,
  response TEXT NOT NULL,
  created_at TEXT NOT NULL DEFAULT (strftime('%Y-%m-%dT%H:%M:%fZ', 'now'))
);

CREATE TABLE IF NOT EXISTS wa_kv (
  key TEXT PRIMARY KEY,
  value TEXT NOT NULL,
  updated_at TEXT NOT NULL
);
