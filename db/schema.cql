-- ai-generated: 70% - Claude Code (Opus 5.5) wrote the CQL from my queries, keys and the D-05 arithmetic in EVIDENCE.md; I checked it on the ring
-- Lab 7 model (DATA-SPEC.md D-03, D-06 to D-11). Query-first: each table answers one query of db/model.yaml.
--
-- events_by_repo   ((repo, day, bucket), created_at, event_id)   B = 3:  1,500 / 3  = 500 rows per bucket at D-05's bound
-- events_by_actor  ((actor, day, bucket), created_at, event_id)  B = 24: 12,000 / 24 = 500 rows per bucket at D-05's bound
-- events_by_ticket ((ticket_id), at, phase)                      at most four rows per ticket
--
-- bucket = event_id mod B (the loader fills it); a query asks every bucket: bucket IN :buckets.
-- day bounds a partition's growth over days, not inside one 15-minute window.

CREATE KEYSPACE IF NOT EXISTS gh
  WITH replication = {'class': 'NetworkTopologyStrategy', 'replication_factor': 3};

CREATE TABLE IF NOT EXISTS gh.events_by_repo (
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

CREATE TABLE IF NOT EXISTS gh.events_by_actor (
  actor text,
  day date,
  bucket int,
  created_at timestamp,
  event_id bigint,
  type text,
  repo text,
  org text,
  PRIMARY KEY ((actor, day, bucket), created_at, event_id)
) WITH CLUSTERING ORDER BY (created_at ASC, event_id ASC);

CREATE TABLE IF NOT EXISTS gh.events_by_ticket (
  ticket_id text,
  at timestamp,
  phase text,
  priority text,
  state text,
  day date,
  PRIMARY KEY ((ticket_id), at, phase)
) WITH CLUSTERING ORDER BY (at ASC, phase ASC);
