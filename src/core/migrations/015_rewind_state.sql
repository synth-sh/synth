ALTER TABLE message ADD COLUMN steering INTEGER NOT NULL DEFAULT 0;
CREATE TABLE rewind_state (
  message_id INTEGER PRIMARY KEY REFERENCES message(id) ON DELETE CASCADE,
  todos TEXT NOT NULL,
  handoff TEXT,
  authorization_id INTEGER NOT NULL
);
