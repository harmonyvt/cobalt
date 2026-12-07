-- Alarm-driven large-file stream ingest: records which save engine owns a
-- saving session so GET /studio/<sid> and DELETE /studio/<sid>/line route to
-- the StreamIngest Durable Object without waking CobaltContainer.
ALTER TABLE studio_sessions ADD COLUMN engine TEXT;
