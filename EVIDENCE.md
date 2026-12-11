---
lab7_ai_draft:
  source: instructor
  verdict: refuted
  slice: practice
  slice_sha256: fd55ad9aaebfb382484d237f4bd49165ab0fcc35b466052f3db4cd7bb586c901
  scylla_yaml_sha256: 5806b13274cf2500f400e389d3280996e4797d7a83131a08925d5a6522f92766
  reason: "instructor.events_by_actor convicted on n1, n2, n3: partition github-actions[bot], 10792 rows"
lab7_stress:
  image: scylladb/cassandra-stress:3.21.1
  command: "write n=60000 cl=QUORUM -schema replication(strategy=NetworkTopologyStrategy,replication_factor=3) -rate threads=32 fixed=2000/s -node 172.28.70.11 -mode native cql3"
  op_rate: 1997
  p99_ms: 13.3
  p999_ms: 27.1
  max_ms: 53.5
---
<!-- ai-generated: 80% - Claude Code (Opus 5.5) ran the commands on my ring and drafted the prose from their output; the transcripts are the database's words, the keys and buckets were checked against D-05 -->

# Lab 7 evidence

## AI draft

**The path: no AI, so the draft is the instructor's schema.** First I gave `ai/PROMPT.md`, as it stands, to ChatGPT
in a new conversation. Its first answer was 21 lines of CQL comments and not a single statement: "No CQL schema can
satisfy all the stated requirements simultaneously". A draft with no statement cannot be the D-15 draft (`verify 7
--skip-ring`: "db/ai-model-proposal.cql holds no CQL statement"). So `db/ai-model-proposal.cql` is
`db/instructor-hot-partition.cql`, copied byte for byte (`source: instructor`).

The refusal was still worth testing on the ring, because each of its three reasons is a claim about ScyllaDB:

1. *"ScyllaDB permits IN on only the final partition-key component."* **False on 2026.4.1.** On a scratch table keyed
   `((actor, day, hour, bucket), created_at, event_id)`, one `SELECT` with `hour IN (15,16) AND bucket IN (0,1,2,3)`
   and a window across the hour boundary returned both rows, one from each hour:

   ```
   $ cqlsh -e "SELECT event_id FROM scratch.t WHERE actor = 'github-actions[bot]' AND day = '2025-01-15' AND hour IN (15,16) AND bucket IN (0,1,2,3) AND created_at >= '2025-01-15 15:50:00+0000' AND created_at < '2025-01-15 16:05:00+0000';"
    event_id
   ----------
           1
           2
   (2 rows)
   ```

2. *"Daily partitions [are] too large: 96 x 12,000 events."* **Half right.** A real table that keeps a whole day
   would fill an `(actor, day, bucket)` partition with every window of that day. D-05 bounds a window, not a day,
   and the lab loads one window. The conclusion "no schema exists" is wrong, though: claim 1's own refutation is the
   fix, a time component (`hour`) in the partition key (see `## Model`).
3. *"RF = 3 with tablets is not RF-rack-valid in one rack."* **True, but it is a warning, not a refusal**, for a
   table. Every `CREATE KEYSPACE` here printed "Keyspace '...' is not RF-rack-valid" and created the keyspace. It
   *is* a refusal for an index or a view (Stretch 3, `stretch/index.md`).

**The draft.** Keyspace `instructor` (`NetworkTopologyStrategy`, RF 3, accepted with the rack warning), with two
tables:
- `events_by_repo`: `PRIMARY KEY (repo, created_at, event_id)`, one partition per repository;
- `events_by_actor`: `PRIMARY KEY (actor, created_at, event_id)`, one partition per actor.

No `day` and no `bucket`, so a partition grows with everything its key ever does. The ring accepted every statement,
and the loader filled both tables (66,249 rows each). After the flush of every node:

```
guardrails 7: 3 nodes flushed (instructor) and read in 7 s
n1 (172.28.70.11): 1 record(s)
  instructor.events_by_actor        large_partitions  partition 'github-actions[bot]' 10792 rows 715143 bytes
n2 (172.28.70.12): 1 record(s)
  instructor.events_by_actor        large_partitions  partition 'github-actions[bot]' 10792 rows 715143 bytes
n3 (172.28.70.13): 1 record(s)
  instructor.events_by_actor        large_partitions  partition 'github-actions[bot]' 10792 rows 715143 bytes
convicted:     instructor.events_by_actor
not convicted: instructor.events_by_repo
```

**Verdict: refuted.** The database recorded `instructor.events_by_actor` on all three nodes: partition
`github-actions[bot]`, 10,792 rows, 715,143 bytes. `events_by_repo` was not recorded. The practice slice's largest
repository has 521 events, so its partition stays under 1,000 rows. D-05's bounds would only make it worse.
- At 12,000 events of one actor, the actor partition is convicted by a wider margin.
- At 1,500 events of one repository, `events_by_repo` would be convicted too: 1,500 rows in one partition, against
  1,000.

What I kept: the query-per-table shape and `event_id` in the clustering key. What I changed is the partition key:
`day` and a bucket in both tables, sized against D-05 rather than the practice slice.

## Guardrails

The instructor schema with the practice slice (`./itsmlab.sh load 7 --keyspace-from db/instructor-hot-partition.cql`). The same `SELECT` on `n1` straight after the load, before any flush:

```
$ docker compose -f ring/compose.yml exec n1 cqlsh -e "SELECT keyspace_name, table_name, partition_key, rows, partition_size FROM system.large_partitions WHERE keyspace_name = 'instructor' AND table_name = 'events_by_actor';"

 keyspace_name | table_name | partition_key | rows | partition_size
---------------+------------+---------------+------+----------------


(0 rows)
```

Then `nodetool flush instructor` on `n1`, `n2` and `n3`, and the same `SELECT` on `n1`:

```
$ docker compose -f ring/compose.yml exec n1 cqlsh -e "SELECT keyspace_name, table_name, partition_key, rows, partition_size FROM system.large_partitions WHERE keyspace_name = 'instructor' AND table_name = 'events_by_actor';"

 keyspace_name | table_name      | partition_key       | rows  | partition_size
---------------+-----------------+---------------------+-------+----------------
    instructor | events_by_actor | github-actions[bot] | 10792 |         715143

(1 rows)
```

Before the flush, the answer was `(0 rows)`. The 66,249 rows were still in each node's memtable, and a large-data
record is written only with an SSTable. After the flush, every node lists `github-actions[bot]` with the same 10,792
rows: the same `SELECT` on `n2` and `n3` printed the same row. With RF 3 on three nodes every node holds a full
replica, writes its own SSTable and judges it itself, because `system.large_partitions` is local and virtual. 10,792
is exactly the bot's events in the slice: one row per event, under one partition key, because nothing in
`PRIMARY KEY (actor, ...)` splits an actor.

## Model

**The queries first** (`db/model.yaml`):

```
repo_events:   SELECT event_id FROM gh.events_by_repo  WHERE repo = :repo   AND day = :day AND bucket IN :buckets AND created_at >= :from_ts AND created_at < :to_ts
actor_events:  SELECT event_id FROM gh.events_by_actor WHERE actor = :actor AND day = :day AND bucket IN :buckets AND created_at >= :from_ts AND created_at < :to_ts
ticket_events: SELECT at, phase FROM gh.events_by_ticket WHERE ticket_id = :ticket_id
```

**The keys.** `events_by_repo` is `PRIMARY KEY ((repo, day, bucket), created_at, event_id)` and `events_by_actor` is
`PRIMARY KEY ((actor, day, bucket), created_at, event_id)`.
- Each query names the whole partition key: the entity by `=`, `day` by `=` (a window lies inside one UTC day,
  D-09), and every bucket by `IN :buckets`.
- `created_at`, the first clustering column, takes the range `>= :from_ts AND < :to_ts`. No `ALLOW FILTERING` is
  needed: it is a slice of each partition's sorted rows.
- `event_id` closes the key, so two events of the same second never share a row.
- `events_by_ticket` is `PRIMARY KEY ((ticket_id), at, phase)`. `phase` is in the key because one ticket's events
  can share an instant: my own `svcdesk` gave created, acknowledged and resolved one and the same second
  (`2026-12-11 23:35:49`). Keyed `(ticket_id, at)`, they would have overwritten one another. All three came back:

```
$ docker compose -f ring/compose.yml exec n1 cqlsh -e "SELECT at, phase FROM gh.events_by_ticket WHERE ticket_id = '1abacabb-355a-4e72-8173-ba5378ec35d7';"

 at                              | phase
---------------------------------+--------------
 2026-12-11 23:35:49.000000+0000 | acknowledged
 2026-12-11 23:35:49.000000+0000 |      created
 2026-12-11 23:35:49.000000+0000 |     resolved

(3 rows)
```

**The arithmetic, against D-05 and not against the practice slice.** I sized B so that D-05's bound puts about
**500 rows** in a bucket: half the 1,000-row threshold. Two things that margin buys:
- The binomial spread is covered many times over.
- So is an uneven `event_id mod B`: a bucket would need twice its share to cross the threshold.

The spread of one bucket is `sqrt(n x 1/B x (1 - 1/B))`:

| table | partition key | clustering columns | B | rows per partition at D-05's bound | against 1,000 |
|---|---|---|---|---|---|
| `events_by_repo` | `(repo, day, bucket)` | `created_at, event_id` | 3 | 1,500 / 3 = 500, sd 18; the largest of 3 about 516 | 27 sd below |
| `events_by_actor` | `(actor, day, bucket)` | `created_at, event_id` | 24 | 12,000 / 24 = 500, sd 22; the largest of 24 about 545 | 23 sd below |
| `events_by_ticket` | `(ticket_id)` | `at, phase` | - | at most 4 (created, acknowledged, resolved, closed) | 996 below; no bucket needed |

Measured on the practice slice:
- `github-actions[bot]`'s 10,792 events over 24 buckets give 412 to 485 rows per bucket (average 450).
- The largest repository's 521 events over 3 buckets give 154 to 192.
- `./itsmlab.sh guardrails 7` after loading and flushing: "n1 (172.28.70.11): 0 record(s)", the same on n2 and n3,
  and "convicted: none".

Bytes are far from the 1 MB threshold too. The instructor's partition was 715,143 bytes for 10,792 rows, about 66
bytes a row. Mine carry a little more (`org`, `bucket`, `day`), so 545 rows are about 40 KB.

Why not another B:
- **Fewer buckets.** B = 12 for the actor puts the average *at* 1,000, so about half the buckets are convicted.
  B = 16 gives 750 and would pass, with about 9 sd of margin, but a quarter of the threshold for any non-uniformity
  of the ids.
- **More buckets.** B = 32 buys margin I do not need. **A bucket costs the reader**: `bucket IN :buckets` reads B
  partitions for every query, so one actor's window is 24 partition reads and one repository's window is 3. Most
  actors have a handful of events, so most of those 24 reads come back empty.

**The day bucket.** Inside one 15-minute slice `day` divides nothing: every event of the slice has the same UTC day.
It bounds growth across days: without it, an actor's partition would grow for as long as the actor is active. It
does not bound growth inside a day. A real table that keeps all 96 windows of a day would give
`github-actions[bot]` the whole day's events in each `(actor, day, bucket)` partition, at about 16 % of 230,000 to
260,000 events an hour. That is the half-true part of the ChatGPT refusal. The fix for a production feed is a finer
time component in the partition key, `((actor, day, hour, bucket), ...)` with `hour IN :hours AND bucket IN
:buckets`. Its cost is at most 2 x 24 = 48 partitions a query, under ScyllaDB's 100 restrictions, and the ring
answered such a query across an hour boundary (`## AI draft`). The lab loads one window, which is what D-05 bounds,
so I kept `day` alone.

## CAP

My `actor_events` with values in place of the markers (24 buckets), two nodes stopped, as it came (with `2>&1`, so
the QUORUM refusal is printed before cqlsh's "Consistency level set to QUORUM."):

```
$ Q="SELECT event_id FROM gh.events_by_actor WHERE actor = 'github-actions[bot]' AND day = '2025-01-15' AND bucket IN (0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,19,20,21,22,23) AND created_at >= '2025-01-15 15:00:00+0000' AND created_at < '2025-01-15 15:00:02+0000';"

$ docker compose -f ring/compose.yml stop n2 n3
 Container itsm-lab7-n2-1 Stopping 
 Container itsm-lab7-n3-1 Stopping 
 Container itsm-lab7-n2-1 Stopped 
 Container itsm-lab7-n3-1 Stopped 

$ docker compose -f ring/compose.yml exec n1 nodetool status
Datacenter: datacenter1
=======================
Status=Up/Down/eXcluded
|/ State=Normal/Leaving/Joining/Moving
-- Address      Load      Tokens Owns Host ID                              Rack 
UN 172.28.70.11 14.96 MiB 256    ?    dd035e2a-a19e-4f33-ae15-0411c4e33b20 rack1
DN 172.28.70.12 14.95 MiB 256    ?    bc820a63-948e-4553-9b14-dc23df35b8e1 rack1
DN 172.28.70.13 14.94 MiB 256    ?    9d7e57ea-3809-47b7-97a5-fc0d0752f629 rack1

Note: Non-system keyspaces don't have the same replication settings, effective ownership information is meaningless

$ docker compose -f ring/compose.yml exec n1 cqlsh -e "CONSISTENCY ONE; $Q"
Consistency level set to ONE.

 event_id
-------------
 45588038448
 45588038808
 45588038284
 45588038670
 45588038096
 45588039128
 45588038097
 45588038818
 45588038220
 45588039013
 45588038655
 45588038776
 45588038824
 45588038153
 45588039065
 45588038682
 45588039114
 45588038155
 45588038539
 45588038325
 45588038902

(21 rows)

$ docker compose -f ring/compose.yml exec n1 cqlsh -e "CONSISTENCY QUORUM; $Q"
<stdin>:1:NoHostAvailable: ('Unable to complete the operation against any hosts', {<Host: 172.28.70.11:9042 datacenter1>: Unavailable('Error from server: code=1000 [Unavailable exception] message="Cannot achieve consistency level for cl QUORUM. Requires 2, alive 1" info={\'consistency\': \'QUORUM\', \'required_replicas\': 2, \'alive_replicas\': 1}')})
Consistency level set to QUORUM.

$ docker compose -f ring/compose.yml exec n1 cqlsh --request-timeout=90 -e "CREATE TABLE gh.cap_probe (pk int PRIMARY KEY);"
<stdin>:1:NoHostAvailable: ('Unable to complete the operation against any hosts', {<Host: 172.28.70.11:9042 datacenter1>: <Error from server: code=0000 [Server error] message="group [8cba0740-f5ba-11f1-8e98-7347d62f92c0] raft operation [read_barrier] timed out, there is no raft quorum, total voters count 3, alive voters count 1, dead voters [bc820a63-948e-4553-9b14-dc23df35b8e1,9d7e57ea-3809-47b7-97a5-fc0d0752f629]">})

$ docker compose -f ring/compose.yml start n2 n3
 Container itsm-lab7-n1-1 Waiting 
 Container itsm-lab7-n1-1 Healthy 
 Container itsm-lab7-n3-1 Starting 
 Container itsm-lab7-n2-1 Starting 
 Container itsm-lab7-n3-1 Started 
 Container itsm-lab7-n2-1 Started 

$ docker compose -f ring/compose.yml exec n1 nodetool status
Datacenter: datacenter1
=======================
Status=Up/Down/eXcluded
|/ State=Normal/Leaving/Joining/Moving
-- Address      Load      Tokens Owns Host ID                              Rack 
UN 172.28.70.11 14.96 MiB 256    ?    dd035e2a-a19e-4f33-ae15-0411c4e33b20 rack1
UN 172.28.70.12 14.95 MiB 256    ?    bc820a63-948e-4553-9b14-dc23df35b8e1 rack1
UN 172.28.70.13 14.94 MiB 256    ?    9d7e57ea-3809-47b7-97a5-fc0d0752f629 rack1

Note: Non-system keyspaces don't have the same replication settings, effective ownership information is meaningless

```

**ONE served and QUORUM did not.** The keyspace has RF 3, so every partition has a replica on each of the three
nodes.
- **ONE** needs one replica's answer. `n1` is itself a replica of `github-actions[bot]`'s 24 partitions, so it
  answered with all 21 events of the two-second window.
- **QUORUM** needs `floor(3/2) + 1 = 2` replicas. Gossip had already marked `n2` and `n3` down (`DN`), so the
  coordinator knew before sending anything that only 1 of the 2 it needed was alive. It refused at once, with
  `Unavailable`: "Requires 2, alive 1". It is a refusal up front, not a timeout: the coordinator does not try and
  wait.

**The schema change waited, and for what.** The `CREATE TABLE` is not a data operation. Schema lives in Raft group 0,
whose voters are all three nodes. Before changing the schema, the node runs a `read_barrier`: it must hear from a
majority (2 of 3 voters) to be sure it has the latest schema. With only 1 voter alive there is no majority to hear
from. The node waited out its 60 s Raft timeout (`group0_raft_op_timeout_in_ms`) for a voter to come back, then said
so: "there is no raft quorum, total voters count 3, alive voters count 1". The table was not created. With cqlsh's
default 10 s, the client would have given up first with `OperationTimedOut`, which says nothing about Raft. Hence
`--request-timeout=90`, run once.

**Data plane and control plane.** The data plane lets the client choose, per request. At ONE the ring stays
available with one node and gives up the guarantee of reading the latest write. At QUORUM it stays consistent and
refuses. The control plane gives no such choice: schema is CP, so without a majority of voters nothing in the schema
changes, at any consistency level. After `start n2 n3`, all three were `UN` again within seconds, each on its own
fixed address.

## Stress

```
$ docker run --rm --network itsm-lab7_ring scylladb/cassandra-stress:3.21.1 write n=60000 cl=QUORUM -schema "replication(strategy=NetworkTopologyStrategy,replication_factor=3)" -rate threads=32 fixed=2000/s -node 172.28.70.11 -mode native cql3
Results:
Op rate                   :    1,997 op/s  [WRITE: 1,997 op/s]
Partition rate            :    1,997 pk/s  [WRITE: 1,997 pk/s]
Row rate                  :    1,997 row/s [WRITE: 1,997 row/s]
Latency mean              :    0.9 ms [WRITE: 0.9 ms]
Latency median            :    0.5 ms [WRITE: 0.5 ms]
Latency 95th percentile   :    1.3 ms [WRITE: 1.3 ms]
Latency 99th percentile   :   13.3 ms [WRITE: 13.3 ms]
Latency 99.9th percentile :   27.1 ms [WRITE: 27.1 ms]
Latency max               :   53.5 ms [WRITE: 53.5 ms]
Total partitions          :     60,000 [WRITE: 60,000]
Total errors              :          0 [WRITE: 0]
Total GC count            : 0
Total GC memory           : 0.000 KiB
Total GC time             :    0.0 seconds
Avg GC time               :    NaN ms
StdDev GC time            :    0.0 ms
Total operation time      : 00:00:30
```

**Why p99 and max differ.** The median write took 0.5 ms and the 95th percentile 1.3 ms. Then the curve jumps: p99
13.3 ms, p99.9 27.1 ms, max 53.5 ms. Of 60,000 writes, 600 took longer than 13.3 ms and 60 longer than 27.1 ms. The
tool's per-second lines show where they came from: two short stalls, not a slow ring.
- 28 of the 30 seconds had a per-second p99 between 0.8 and 8.3 ms, most of them 1 to 3 ms.
- Second 18 had a p99 of 26.5 ms and the run's maximum, 53.5 ms.
- Second 23 had a mean of 6.2 ms and a p95 of 22.9 ms, and its op rate dipped to 1,963 before the next second caught
  up with 2,037.

About 4,000 writes, a fifteenth of the run, fell into those two seconds, which is enough to pull the whole run's p99
into the stall. The maximum is one write, at the worst moment of the worst stall.

I did not trace what the writes waited for. On this machine the candidates are:
- a memtable flush or compaction on a node;
- the three `--overprovisioned` nodes, the stress tool and my other containers sharing the Docker VM's 4 CPUs, so
  that one node is descheduled for a few tens of milliseconds.

`cl=QUORUM` on RF 3 makes every write go to all three replicas, and the coordinator answers after the second
acknowledgement. One slow replica is hidden. A stall of the coordinator, or of two replicas at once, is not.

**What `fixed=2000/s` measured.** The fixed rate keeps the schedule during a stall. Writes due at 2,000 a second
keep arriving, queue behind the stalled ones, and each is measured from the moment it *should* have started. So the
queueing is in the latency, and the dip to 1,963 followed by 2,037 is that queue draining. With the tool's default
(or `throttle=`), a write is timed from when it was actually sent. During a stall the 32 threads stop sending, the
writes that should have gone out are never timed, and the stall shrinks to the few writes caught inside it:
coordinated omission. The p99 here is what a user arriving at a steady 2,000 a second would have seen. The op rate,
1,997 op/s, is within 10 % of the fixed rate, so the machine kept up.
