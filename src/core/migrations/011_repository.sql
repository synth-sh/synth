CREATE TABLE repository (
  id   INTEGER PRIMARY KEY,
  kind TEXT NOT NULL CHECK (kind IN ('git', 'directory')),
  path TEXT NOT NULL,
  UNIQUE (kind, path)
);

ALTER TABLE project ADD COLUMN repository_id INTEGER REFERENCES repository(id);
CREATE INDEX project_repository ON project(repository_id);
