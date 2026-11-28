---
lab6_change:
  id: CHG-20261128T114909Z
  candidate: "itsmlab.local/lab6-candidate:19b11c8a40bd"
  stable: "ghcr.io/swasik/svcdesk-v2-seeded:2.0.0"
  strategy: canary
  change_type: standard
  risk: low
  rollback_plan: "one admin-API call puts the weights back to 100/0/0 (svcdesk-stable only); svcdesk-stable runs 2.0.0 and serves throughout, the candidate is never the only build until the gate passes"
  started: 2026-11-28T11:49:09Z
  finished: 2026-11-28T11:50:27Z
  outcome: promoted
  reason: "every phase passed (shadow, then 10 50 %) within 10 % 5xx and 10 % over 0.22 s"
  actions:
    - {at: 2026-11-28T11:49:11Z, action: "start svcdesk-canary with the candidate at weight 0", autonomy: closed-loop}
    - {at: 2026-11-28T11:49:11Z, action: "set weights 0 0 100 (shadow)", autonomy: closed-loop}
    - {at: 2026-11-28T11:49:27Z, action: "read the canary's SLIs from Prometheus 3 times in the shadow: shadow passed: 483 canary searches, 1 5xx, 2 over 0.22 s", autonomy: read-only}
    - {at: 2026-11-28T11:49:27Z, action: "set weights 90 10 0 (step 1 at 10 %)", autonomy: closed-loop}
    - {at: 2026-11-28T11:50:10Z, action: "read the canary's SLIs from Prometheus 7 times at weight 10: step 1 at 10 % passed: 160 canary searches, 1 5xx, 0 over 0.22 s", autonomy: read-only}
    - {at: 2026-11-28T11:50:10Z, action: "set weights 50 50 0 (step 2 at 50 %)", autonomy: closed-loop}
    - {at: 2026-11-28T11:50:27Z, action: "read the canary's SLIs from Prometheus 2 times at weight 50: step 2 at 50 % passed: 200 canary searches, 2 5xx, 0 over 0.22 s", autonomy: read-only}
    - {at: 2026-11-28T11:50:27Z, action: "set weights 0 100 0 (promote)", autonomy: closed-loop}
---
# Change record

Release of `itsmlab.local/lab6-candidate:19b11c8a40bd` over `ghcr.io/swasik/svcdesk-v2-seeded:2.0.0`, run unattended by deploy.sh.

The gate's thresholds are my Lab 3 SLOs as burn rates (deploy.config.yaml): a phase fails when more than
10 % of the canary's searches answer 5xx, or more than 10 % take longer than 0.22 s, each
with at least 5 such searches, or when the canary's searches stop arriving. The front matter's
`reason` is what decided this run.

## Why this change type

A **standard** change. The procedure is the same for every candidate and fully scripted, and its risk is bounded
before it starts: 2.0.0 keeps running and keeps serving throughout; the candidate first answers only mirrored copies
whose answers nobody sees (the shadow, at least 300 searches); users meet it at 10 % and then 50 %, each step gated
on my SLO's burn rates; and the way back is one admin-API call, 100/0/0, that does not touch the stable build. That
is ITIL's "pre-authorized ... well understood and fully documented", and the pre-authorisation is this procedure, not
a person in the loop - nobody is at the keyboard during a run, so nobody could approve anything in it.

The evidence for "well understood" is the practice runs committed under `changes/` and the sweep over the sixteen
practice seeds described in BLAST-RADIUS.md: every errors, slow and hung candidate was rolled back in the shadow,
before any user reached it, and every honest one was promoted. It would stop being standard - become a **normal**
change, assessed and authorised each time - for a candidate the weights cannot undo (a schema migration, writes to
shared data, a changed contract with `kb-index`), for any change to deploy.sh or deploy.config.yaml themselves
(the procedure is what is pre-authorised), or once a run rolled back an honest build or promoted a bad one. An
**emergency** change would skip the shadow and keep one short step: it gives up the zero-user check to save the
minute it costs, which I would accept only when 2.0.0 itself is the incident.

## Risk and what bounds it

Users can be hurt only once the candidate holds weight. In the shadow they are served by 2.0.0 through nginx; the
mirrored copies time out after 300 ms and their answers are thrown away. At the first step a candidate that went bad
after the shadow would cost about c + R x w x q x D: for one that stops answering, 0 + 40 x 0.10 x 1 x 16 = 64
searches (the arrivals rule needs a 10 s window plus one scrape and one look); for one that fails a third of its
searches, 5 + 40 x 0.10 x 0.3 x 10 = 17. Both are under the 150 ceiling at 10 %. At the second step (50 %) the same
hang would cost about 320, which is why every bad behaviour has to be caught before it: the shadow sees 300 searches,
more than the 120 after which a hang stops. The deadline (170 s, rolled back 15 s before it) bounds a run whose
evidence never arrives, and Prometheus not answering three looks in a row rolls back too: no data is never a pass.

What the gate cannot see is left unbounded: a wrong answer with status 200 inside the latency threshold, extra load
on `kb-index`, and anything that happens after the promotion, when 2.0.0 no longer takes traffic.

## Routing changes (ITSM-104)

Every change of who serves the users, in order, with its time and author. Weights are stable, canary, shadow.

| at | author | from | to | why |
|---|---|---|---|---|
| 2026-11-28T11:49:11Z | deploy.sh (unattended, closed-loop), started by the course runner | 100 0 0 | 0 0 100 | shadow |
| 2026-11-28T11:49:27Z | deploy.sh (unattended, closed-loop), started by the course runner | 0 0 100 | 90 10 0 | step 1 at 10 % |
| 2026-11-28T11:50:10Z | deploy.sh (unattended, closed-loop), started by the course runner | 90 10 0 | 50 50 0 | step 2 at 50 % |
| 2026-11-28T11:50:27Z | deploy.sh (unattended, closed-loop), started by the course runner | 50 50 0 | 0 100 0 | promote: every phase passed |
