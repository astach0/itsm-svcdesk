<!-- ai-generated: 60% - Claude Code (Opus 5.5) ran the commands on my ring and drafted the prose; I checked the numbers against the output -->
# Stretch 3 - a secondary index is a materialized view (D-23)

`stretch/index.cql` copies `gh.events_by_repo` (the same columns, the same key `((repo, day, bucket), created_at,
event_id)`, B = 3) into `gh_vnodes`, a keyspace with `tablets = {'enabled': false}`, and indexes it on `actor`. My own
keyspace `gh` refuses the index (the last command below): with tablets on, RF 3 on a one-rack ring is not
RF-rack-valid, and views need it.

## `system_schema.views` before and after, and the view's columns

```
$ docker compose -f ring/compose.yml exec n1 cqlsh -e "SELECT keyspace_name, view_name, base_table_name FROM system_schema.views;"

 keyspace_name | view_name | base_table_name
---------------+-----------+-----------------


(0 rows)
$ docker compose -f ring/compose.yml exec -T n1 cqlsh < stretch/index.cql
$ docker compose -f ring/compose.yml exec n1 cqlsh -e "SELECT keyspace_name, view_name, base_table_name FROM system_schema.views;"

 keyspace_name | view_name                      | base_table_name
---------------+--------------------------------+-----------------
     gh_vnodes | events_by_repo_actor_idx_index |  events_by_repo

(1 rows)
$ docker compose -f ring/compose.yml exec n1 cqlsh -e "SELECT column_name, kind, position, type FROM system_schema.columns WHERE keyspace_name = 'gh_vnodes' AND table_name = 'events_by_repo_actor_idx_index';"

 column_name | kind          | position | type
-------------+---------------+----------+-----------
       actor | partition_key |        0 |      text
      bucket |    clustering |        3 |       int
  created_at |    clustering |        4 | timestamp
         day |    clustering |        2 |      date
    event_id |    clustering |        5 |    bigint
   idx_token |    clustering |        0 |    bigint
        repo |    clustering |        1 |      text

(7 rows)
$ docker compose -f ring/compose.yml exec -T n1 cqlsh -e "CREATE INDEX IF NOT EXISTS actor_idx ON gh.events_by_repo (actor);"
<stdin>:1:InvalidRequest: Error from server: code=2200 [Invalid query] message="Materialized views and secondary indexes are not supported on the keyspace 'gh': The keyspace 'gh' is required to be RF-rack-valid. That condition is violated for DC 'datacenter1': RF=3 vs. rack count=1."
```

Before the file: no view. After it: `events_by_repo_actor_idx_index`, whose base table is `events_by_repo`. The index
is a table the database maintains for me. Its partition key is the indexed column, `actor`. Its clustering columns are
`idx_token` (the base partition's token) followed by the base table's whole primary key (`repo`, `day`, `bucket`,
`created_at`, `event_id`). So a lookup by `actor` reads one partition of the view and then one partition of the base
table per hit.

## What that means for `actor`: the hot partition comes back

`events_by_repo` is partitioned by repository precisely so that one actor's events are spread over many partitions.
The index on `actor` gathers them back into **one** partition of the view. The practice slice loaded into the copy,
then every node flushed:

```
$ ./itsmlab.sh load 7 --keyspace-from stretch/index.cql
itsmlab: loading the tables of index.cql at 172.28.70.11:9042, 172.28.70.12:9042, 172.28.70.13:9042 with the practice slice (66249 events); B for a bucket column from comments
gh_vnodes.events_by_repo: 66249 rows in 19.3 s (repo, day, bucket, created_at, event_id, actor, org, type; bucket = event_id mod 3)
next: `itsmlab guardrails 7 --keyspace <keyspace>` flushes every node and shows what the database recorded
$ ./itsmlab.sh guardrails 7 --keyspace gh_vnodes
guardrails 7: 3 nodes flushed (gh_vnodes) and read in 4 s; views read with their tables: gh_vnodes.events_by_repo_actor_idx_index
n1 (172.28.70.11): 2 record(s)
  gh_vnodes.events_by_repo_actor_idx_index large_partitions  partition 'github-actions[bot]' 7150 rows 477181 bytes
  gh_vnodes.events_by_repo_actor_idx_index large_partitions  partition 'github-actions[bot]' 2781 rows 184686 bytes
n2 (172.28.70.12): 2 record(s)
  gh_vnodes.events_by_repo_actor_idx_index large_partitions  partition 'github-actions[bot]' 8153 rows 544262 bytes
  gh_vnodes.events_by_repo_actor_idx_index large_partitions  partition 'github-actions[bot]' 2639 rows 175044 bytes
n3 (172.28.70.13): 2 record(s)
  gh_vnodes.events_by_repo_actor_idx_index large_partitions  partition 'github-actions[bot]' 8054 rows 537622 bytes
  gh_vnodes.events_by_repo_actor_idx_index large_partitions  partition 'github-actions[bot]' 2738 rows 181703 bytes
convicted:     gh_vnodes.events_by_repo_actor_idx_index (a view of events_by_repo)
not convicted: gh_vnodes.events_by_repo
```

The base table is not convicted. Its view is, on all three nodes, with the partition `github-actions[bot]`: D-12's
conviction for a table I never created myself. The view's partition was written in pieces, in more than one SSTable
per node, because the view is built while the base table is loaded and a memtable is flushed along the way. On n2 and
n3 the two recorded pieces add up to exactly 10,792 rows, the bot's events in the slice. On n1 they add up to 9,931,
and the remaining 861 rows sit in an SSTable under the 1,000-row threshold, which records nothing (DATA-SPEC.md 4.3,
fact 5: a partition is judged one SSTable at a time).

So an index on a high-skew column is a schema decision with the same arithmetic as a table's key. Here it re-creates
the instructor's `PRIMARY KEY (actor, ...)` behind my back, without even the `day` and `bucket` that bound my
`events_by_actor`. Query-first answers this with a second table, `events_by_actor` with its 24 buckets, not an index.
