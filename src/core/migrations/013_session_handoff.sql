CREATE TABLE session_handoff (
  session_id INTEGER PRIMARY KEY REFERENCES session(id) ON DELETE CASCADE,
  body       TEXT NOT NULL
);
