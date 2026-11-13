CREATE TABLE skipped_schedule_occurrences (
  occurrence_key TEXT PRIMARY KEY, schedule_id TEXT NOT NULL REFERENCES schedules(id), reason TEXT NOT NULL
);
