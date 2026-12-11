-- ai-generated: 60% - Claude Code (Opus 5.5) filled the course's example with my events_by_repo copy and the index on actor; I ran it on the ring
-- Stretch 3 (DATA-SPEC.md D-23): a secondary index is a materialized view.
-- The keyspace gh of db/schema.cql (tablets, RF 3) refuses an index on the one-rack ring (not RF-rack-valid), so the
-- index goes on a copy of events_by_repo in a keyspace with tablets disabled.
-- The index is on actor - the column events_by_repo deliberately does NOT partition by. Its view is a table
-- partitioned by actor, which brings back the instructor's hot partition (github-actions[bot]) in the view
-- (stretch/index.md shows the conviction).
--
--   docker compose -f ring/compose.yml exec -T n1 cqlsh < stretch/index.cql
--   ./itsmlab.sh load 7 --keyspace-from stretch/index.cql
--   ./itsmlab.sh guardrails 7 --keyspace gh_vnodes

CREATE KEYSPACE IF NOT EXISTS gh_vnodes
  WITH replication = {'class': 'NetworkTopologyStrategy', 'replication_factor': 3}
  AND tablets = {'enabled': false};

-- a copy of gh.events_by_repo: the same columns, the same key, the same B
-- buckets: 3
CREATE TABLE IF NOT EXISTS gh_vnodes.events_by_repo (
  repo text,
  day date,
  bucket int,
  created_at timestamp,
  event_id bigint,
  type text,
  actor text,
  org text,
  PRIMARY KEY ((repo, day, bucket), created_at, event_id)
) WITH CLUSTERING ORDER BY (created_at ASC, event_id ASC);

-- the index on actor; its view is events_by_repo_actor_idx_index
CREATE INDEX IF NOT EXISTS events_by_repo_actor_idx ON gh_vnodes.events_by_repo (actor);
