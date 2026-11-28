---
lab6_blast_radius:
  postmortem_action: {bug: ITSM-104, commit: 06b4c5faab2c50fa011d7e70038afa524692652e}
---
<!-- ai-generated: 70% - Claude Code (Opus 5.5) drafted the arithmetic and the tables from my runs and the sweep; I chose the burn rates, the plan and the change type -->

# Blast radius

## Gate

**Baseline: my own Lab 3 SLO** (`lab3: student`, `slo.md` at `lab3/v1`): availability 99 % and latency 99 % within
0.22 s, over 28 days, so each SLI has an error budget of 1 %. I kept it rather than the checkpoint because my
`kb-index` profile lets 2.0.0 meet it with room to spare: under the course traffic (5,142 searches through my stack,
28.11.2026) the stable build answered 0.37 % with a 5xx (burn 0.37) and 0.23 % slower than 0.22 s (burn 0.23); in
the warm-ups of my practice runs its 5xx share was between 0.35 % and 0.44 %.

**Thresholds: burn rate 10 on both SLIs**, `10 x (1 - 0.99)` = **10 %** bad searches. That is 27 times the 5xx floor,
43 times the latency floor, and a third of the 30 % every errors or slow candidate reaches. A burn rate of 1 (1 %)
would sit within a factor of three of the 5xx floor: on 150 honest canary searches at 0.37 % the chance of two or
more 5xx - already 1.3 % - is about 10 %, so a gate of "share above 1 %" would roll the honest build back in one
step in ten. I put the threshold nearer the bad than the floor - a factor of 3 below the 30 %, a factor of 27 above
the 5xx floor - because the minimum-evidence rule below already protects the honest build, and a lower threshold
would only make the bad candidates a little quicker to catch, which the shadow makes free anyway.

**Minimum evidence.** A phase fails only with at least **5** bad searches *and* a share above 10 %. Both are needed:
"share above 10 %" alone fails an honest canary whose first look holds 1 bad in 8; "5 bad" alone fails a long
honest step (at 0.37 % an honest step reaches 5 5xx after about 1,350 searches). Together, 5 bad and a share above
10 % means at least 5 bad in fewer than 50 searches: for the honest floor that is about C(50,5) x 0.0037^5 = 1.5 x 10^-6
per look, so the dozen or so looks of a promotion cost far less than one false rollback in ten thousand. For a 30 % candidate
the first look already holds 30 or more bad searches in the shadow.

**Searches per phase.** The shadow mirrors every user search: 40 a second, so its 300 searches take about 8 s and,
with the scrape lag, the shadow passes after 10-16 s (483 searches in the committed honest run). Step 1 (10 %, 40 s) sees
4 a second: about 160 searches, above `min_requests: 150`, and eight 5 s buckets for R-22. Step 2 (50 %, 15 s) sees
20 a second: about 250. Each weighted step takes its baseline one scrape (6 s) after the weight change, so that
the searches of the previous phase's last seconds - in the shadow up to 200 - are not counted as the step's: an early
practice run without that wait judged step 1 on 199 searches of which 180 were the shadow's.

**No data.** Every count is `sum(...) or vector(0)`, so an empty result is 0 searches, never "no bad searches":
it cannot reach any `min_requests`, so it cannot pass. A hung candidate is seen by the **arrivals rule**: over the
last 10 s (two scrapes), the canary's observed searches against the whole service's; when the canary got less than
a quarter of the share its weight predicts (one half of all observed searches in the shadow, 10 % or 50 % in a step),
the phase fails. A hang answers at most 120 searches; at 40 mirrored searches a second it stops within 3 s of the
shadow's start, and the rule fails it at the first look with a full window inside the phase, 16-20 s in, while every
user is still served by 2.0.0. The shadow's 300 is more than any hang's 120, so a hang can never pass the shadow by
count. Prometheus not answering three looks in a row, or the deadline (rolled back 15 s before my 170 s), roll back:
the default without evidence is the stable build.

## Blast radius

The four committed runs (`changes/20261128T1147*` to `T1152*`, seed `practice`), against
`failures ~ c + R x w x q x D` with R = 40 searches a second. The decisive fact is **w**: during the shadow the users'
weight on the candidate is 0 - they are all answered by 2.0.0 through nginx - so whatever c and D the gate needs
there, the users pay none of it.

| run | behaviour | outcome | measured blast radius | c | w | q | D (s) | predicted |
|---|---|---|---|---|---|---|---|---|
| rc.1 | hang | rolled back in the shadow after 23.5 s | 1 (1 headerless) | 0 | 0 | 1 | ~20 | 0 |
| rc.2 | honest | promoted after 77.4 s | 0 (3 candidate 5xx - floor 4) | - | 0.10, then 0.50, then 1 | ~0.004 | - | ~0 |
| rc.3 | slow | rolled back in the shadow after 12.4 s | 0 | 5 | 0 | 0.42 | ~10 | 0 |
| rc.4 | errors | rolled back in the shadow after 12.5 s | 0 | 5 | 0 | 0.45 | ~10 | 0 |

(q measured by my gate on the mirrored searches: 62 slow of 147, 67 failed of 149.) The errors and the slow
candidate failed at the first look that held mirrored searches - 147 and 149 of them, 5 s after the shadow began -
and the script spent the rest of its 12 s starting the candidate and writing the record. The hang answered its first
40 mirrored searches and then nothing; the arrivals rule needs a 10 s window that lies inside the phase plus one
scrape, so it fired at the look 16-20 s in. The one failure in rc.1 is a user search that took more than 1 s through
nginx while the hung candidate held the mirrored copies: the shadow is not perfectly free. Over the sixteen practice
seeds the same happened in 1 of 16 hang runs and 3 of 16 slow runs (1 each), while every errors run was 0, and every
bad candidate in all 64 runs was rolled back in the shadow (errors after 7-13 s, slow 7-13 s, hang 18-24 s).

The honest run's blast radius is the floor's noise: 3 of its 1,090 answers were `kb-index`'s ordinary 5xx, against
4 the stable build's share predicts (0.39 % x 1,090), so 0. Over the sixteen seeds it was 0 to 6; a 6 is a run where
the candidate happened to draw 9 of `kb-index`'s failures while the stable's share predicted 3 - a few, against 150.

**Without the shadow** (or for a bad behaviour that starts only after it), step 1 at w = 0.10 would have to catch
it, with D about 11 s (up to 5 s for the scrape, up to 5 s for the next look, the admin call): errors at q = 0.45 cost
5 + 40 x 0.10 x 0.45 x 11 = **25**; slow at q = 0.42 a little more, because a slow search is observed 1.2-2 s
after the user gave up - 5 + 40 x 0.10 x 0.42 x 13 = **27**; a hang, c = 0 and q = 1, needs the arrivals window as
well, D about 21 s: 40 x 0.10 x 1 x 21 = **84**. The hang dominates, through D, and D through the window: a first
step at 25 % would make it 210, over the ceiling, and a `[5m]` window would make D minutes. That is why the first step
is 10 %, the arrivals window two scrapes, and the shadow 300 searches - longer than any hang can stay healthy.

## Change classification

**Standard change**, and every record says so. My grounds are the three words of ITIL's definition, each with its
evidence. *Low risk*: no user meets the candidate before it has answered 300 mirrored searches within both
thresholds, and the step where they do meet it is 10 %, where the worst behaviour I can still miss there - a hang
that starts after the shadow - costs about 64 searches, under half the ceiling. *Well understood*: 64 runs over the
sixteen practice seeds and the four committed runs reached the right verdict every time, the bad ones before any user
saw them. *Fully documented*: the procedure is this file, deploy.sh and deploy.config.yaml, and every run leaves a
record with each action and each routing change. What is pre-authorised is the procedure, so a change to deploy.sh or
deploy.config.yaml - a new threshold, a shorter shadow - is itself a **normal** change, reviewed before it runs.

The autonomy ladder, per kind of action:

| action | class | why |
|---|---|---|
| start the candidate in `svcdesk-canary` at weight 0 | closed-loop | no user can reach it; undoing it is the next release |
| read the canary's SLIs from Prometheus | read-only | changes nothing; every decision cites these numbers |
| switch the shadow on, set a step's weights | closed-loop | each move is bounded in advance (shadow, then 10 %, then 50 %) and only taken after the gate passed the phase before |
| roll back (100/0/0) | closed-loop | the safe direction; a rollback that waits for a person is paid for at 4 to 20 failed searches a second |
| promote (0/100/0) | closed-loop | the only move after which nothing watches; see below |

If this were not a course lab I would move one action up the ladder: the **promotion** would be approve-then-act,
on an approval given before the run (the release ticket approved by the service owner, naming the candidate),
because after it 2.0.0 serves nothing and the gate has stopped looking - a regression that needs more than 75 s or
more than 50 % of the traffic to show is then the users' to find. The rollback must stay closed-loop. Evidence that
would make me drop the standard classification: one honest build rolled back or one bad build promoted in practice,
a bad behaviour my two SLIs cannot see (a wrong answer with status 200), or a hang whose onset comes after the
shadow's 300 searches - the 120 of R-30 is a lab bound, not a property of software.

## Postmortem action

**ITSM-104**, from my Lab 4 postmortem (`lab4/v2`): *"Record every feature-flag change with its time and author in the
change log, post it to the chat channel and show it on the shop dashboard, so that 'what changed?' is answered in
one place."* In that incident three faults had been switched on through feature flags, and the on-call found them
only by reading the flag service's state at 07:11:26 - there was no record of which switch changed, when, or by whom.

In this release process the switch that decides what users get is Caddy's weights. The commit named in the front
matter routes every weight change in deploy.sh through one function, `log_routing_change`: it adds a row to a
**Routing changes** table at the end of the run's CHANGE.md (UTC time, author, the weights before, the weights after,
why), writes a `ROUTING` line to run.log, and, when `CHANGE_CHAT_WEBHOOK` is set, posts the same line as a JSON
message to that chat webhook - best effort, 2 s, never failing the release. The author is `CHANGE_AUTHOR`, by default
"deploy.sh (unattended, closed-loop), started by" the user who ran it. A run shows it working in every record under
`changes/`: the honest run's table holds its four routing changes (shadow on, 10 %, 50 %, promote), each bad run's
its two (shadow on, roll back), and "what changed?" is answered from one file.

Where it stops short: the graded runs have no network, so the chat post is shown only by its code, not by a message;
nothing reaches a dashboard (my release stack has no Grafana, and Prometheus takes no annotations); the author is
asserted, not authenticated; and flagd changes are not covered, because my release does not use a flag.
