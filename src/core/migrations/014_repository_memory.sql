CREATE TABLE repository_memory (
  id            INTEGER PRIMARY KEY AUTOINCREMENT,
  repository_id INTEGER NOT NULL REFERENCES repository(id) ON DELETE CASCADE,
  session_id    INTEGER REFERENCES session(id) ON DELETE SET NULL,
  message_id    INTEGER REFERENCES message(id) ON DELETE SET NULL,
  tool_call_id  INTEGER REFERENCES tool_call(id) ON DELETE SET NULL,
  kind          TEXT NOT NULL CHECK (kind IN ('manual', 'command', 'decision', 'gotcha')),
  body          TEXT NOT NULL,
  snapshot      TEXT NOT NULL
);
CREATE INDEX repository_memory_repository ON repository_memory(repository_id, id DESC);
