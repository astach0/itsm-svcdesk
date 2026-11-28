#!/usr/bin/env bash
# ai-generated: 85% - the plumbing is the course's skeleton; Claude Code (Opus 5.5) wrote the shadow phase, the gate loop and the record's prose with me, from my SLO and the measured floor
#
# deploy.sh - Lab 6: a canary release of svcdesk that grades itself: a shadow, two weighted steps, promote or roll back.
#
# Everything above the section "The gate" is the course's plumbing (deploy-skeleton.sh): arguments and environment
# (R-12, R-13), reading deploy.config.yaml (R-07, R-11), Caddy's admin API (R-06, R-14), a Prometheus query, the
# canary (R-14) and the change record (R-23, R-24). The gate at the end, and the record's prose, are mine.
#
#   ./deploy.sh <candidate image reference>          # e.g. ghcr.io/swasik/svcdesk-v2-seeded:2.1.0-rc.1
#
# Exit status (R-15): 0 = promoted, 3 = rolled back; 1 = the script failed (a run without an outcome).
#
# Run by the course (itsmlab release 6, itsmlab verify 6, the grader): inside the checker image, on your stack's
# network, with stdin at end-of-file and every variable of R-13 set. Run by hand: on your machine against the stack
# you started with `docker compose -f release/compose.yml up -d --wait`, with the defaults below. By hand it needs
# bash 4 or newer, curl, jq, yq v4 (https://github.com/mikefarah/yq) and docker with Compose v2, as the checker
# image has; nothing else. It never reads stdin: nobody is there to answer (R-12).
set -euo pipefail

if [ -z "${BASH_VERSINFO:-}" ] || [ "${BASH_VERSINFO[0]}" -lt 4 ]; then
  echo "deploy.sh: needs bash 4 or newer (macOS ships 3.2: brew install bash, or run it with itsmlab release 6)" >&2
  exit 1
fi

# --- arguments ----------------------------------------------------------------------------------------------------
if [[ $# -ne 1 || -z ${1:-} || $1 == -* ]]; then
  echo "usage: ./deploy.sh <candidate image reference>" >&2
  exit 1
fi
CANDIDATE=$1                               # the reference exactly as given: it goes into CHANGE.md verbatim (R-25)

# --- environment (R-13); the defaults are for running by hand -----------------------------------------------------
# COMPOSE_FILE: the course sets your stack plus its override; use `docker compose` without -f and -p.
export COMPOSE_FILE=${COMPOSE_FILE:-release/compose.yml}
# COMPOSE_PROJECT_NAME: the course sets it. Unset, Compose takes `name:` from release/compose.yml (svcdesk-release
# in the template), which is the project `docker compose -f release/compose.yml up` started. Leave it unset by hand
# unless you started the stack with -p.
# PROMETHEUS_URL: the course sets http://prometheus:9090. By hand: the port release/compose.yml publishes.
PROMETHEUS_URL=${PROMETHEUS_URL:-http://127.0.0.1:${PROMETHEUS_PORT:-9090}}
# CADDY_ADMIN_URL: the course sets http://edge:2019. By hand it is unset, because the template does not publish the
# admin API on your machine (and should not: it can reconfigure the proxy). Unset, every admin call runs curl
# INSIDE the edge container, `docker compose exec -T edge curl http://127.0.0.1:2019/...`: the same API, reached
# from where it listens. Set it yourself only if you publish the port on loopback and point it there.
CADDY_ADMIN_URL=${CADDY_ADMIN_URL:-}
CADDY_SERVICE=${CADDY_SERVICE:-edge}       # the compose service that runs caddy:2.11.4 (exec mode only)
# RELEASE_RECORD_DIR: the course gives an empty directory per run. By hand: a new temporary directory, printed at
# the end (never under changes/: that is for the four runs `itsmlab verify 6 --save` records, R-26).
if [[ -z ${RELEASE_RECORD_DIR:-} ]]; then
  RELEASE_RECORD_DIR=$(mktemp -d "${TMPDIR:-/tmp}/lab6-change.XXXXXX")
fi
RELEASE_STRATEGY=${RELEASE_STRATEGY:-canary}   # canary, or flag in Stretch 2's runs (R-31)
CONFIG_FILE=${CONFIG_FILE:-deploy.config.yaml}

# --- logging and time -----------------------------------------------------------------------------------------------
# Everything the script says goes to stderr, so that helpers can print values on stdout for $(...). The course keeps
# both streams as run.log (R-26): say what you read and what you decided, with the numbers.
log() { printf '%s %s\n' "$(date -u +%H:%M:%S)" "$*" >&2; }
die() { log "ERROR: $*"; exit 1; }

now_utc() { date -u +%Y-%m-%dT%H:%M:%SZ; }        # ISO 8601 UTC with Z (R-23)
now_s() { date -u +%s; }
STARTED=$(now_utc)
STARTED_S=$(now_s)
elapsed_s() { echo $(( $(now_s) - STARTED_S )); }

# calc <expression>: floating-point arithmetic, which bash does not have.   calc '10 * (1 - 0.995)'  ->  0.05
calc() { awk "BEGIN { printf \"%.10g\n\", ($1) }"; }
# check <condition>: true when the awk condition holds.                     if check "$share > $threshold"; then ...
check() { awk "BEGIN { exit !($1) }"; }

# dur_seconds <Prometheus duration>: 45s -> 45, 1m30s -> 90, 500ms -> 0.5 (R-07: durations are Prometheus durations)
dur_seconds() {
  local d=$1 total=0 n u
  [[ $d =~ ^([0-9]+(ms|s|m|h|d|w|y))+$ ]] || die "not a Prometheus duration: '$d'"
  while [[ $d =~ ^([0-9]+)(ms|s|m|h|d|w|y)(.*)$ ]]; do
    n=${BASH_REMATCH[1]}; u=${BASH_REMATCH[2]}; d=${BASH_REMATCH[3]}
    case $u in
      ms) total=$(calc "$total + $n / 1000") ;;
      s) total=$(calc "$total + $n") ;;
      m) total=$(calc "$total + $n * 60") ;;
      h) total=$(calc "$total + $n * 3600") ;;
      d) total=$(calc "$total + $n * 86400") ;;
      w) total=$(calc "$total + $n * 604800") ;;
      y) total=$(calc "$total + $n * 31536000") ;;
    esac
  done
  echo "$total"
}

# --- tools ------------------------------------------------------------------------------------------------------------
for tool in curl jq yq docker awk; do
  command -v "$tool" >/dev/null 2>&1 || die "$tool is missing (R-12 lists what the checker image has; by hand, install it or use itsmlab release 6)"
done
yq --version 2>&1 | grep -q 'mikefarah' || die "yq is not mikefarah's yq v4 (https://github.com/mikefarah/yq): $(yq --version 2>&1 | head -n 1)"
docker compose version >/dev/null 2>&1 || die "docker compose (Compose v2) is missing"

# --- deploy.config.yaml (R-07, R-11) ----------------------------------------------------------------------------------
[[ -f $CONFIG_FILE ]] || die "$CONFIG_FILE not found: copy deploy.config.example.yaml to deploy.config.yaml and fill it in"

# cfg <path below lab6_deploy>: one value of the file, or an error when it is missing or null.
cfg() {
  local v
  v=$(yq -e ".lab6_deploy.$1" "$CONFIG_FILE" 2>/dev/null) || die "$CONFIG_FILE: lab6_deploy.$1 is missing or null (R-07)"
  printf '%s\n' "$v"
}

SLO_WINDOW=$(cfg slo.window)
AVAILABILITY_OBJECTIVE=$(cfg slo.availability.objective)
LATENCY_OBJECTIVE=$(cfg slo.latency.objective)
LATENCY_THRESHOLD_S=$(cfg slo.latency.threshold_seconds)
AVAILABILITY_MAX_BURN=$(cfg gate.availability.max_burn_rate)
LATENCY_MAX_BURN=$(cfg gate.latency.max_burn_rate)
MIN_REQUESTS=$(cfg gate.min_requests)
interval=$(cfg gate.interval)
INTERVAL_S=$(dur_seconds "$interval")
timeout=$(cfg timeout)
TIMEOUT_S=$(dur_seconds "$timeout")
mapfile -t STEP_WEIGHTS < <(yq '.lab6_deploy.steps[].weight' "$CONFIG_FILE")
mapfile -t step_durations < <(yq '.lab6_deploy.steps[].min_duration' "$CONFIG_FILE")
(( ${#STEP_WEIGHTS[@]} > 0 )) || die "$CONFIG_FILE: lab6_deploy.steps is empty (R-10)"
STEP_MIN_S=()                              # STEP_WEIGHTS[i] per cent for at least STEP_MIN_S[i] seconds
for d in "${step_durations[@]}"; do
  STEP_MIN_S+=("$(dur_seconds "$d")")
done

# time_left_s: seconds until your own deadline (lab6_deploy.timeout). The course kills the script at 180 s, and a
# killed run has no outcome (R-15): leave yourself the time to roll back and write the record.
time_left_s() { calc "$TIMEOUT_S - $(elapsed_s)"; }

# --- the stack ----------------------------------------------------------------------------------------------------------
# stack_curl <curl arguments...>: curl as seen from inside the stack's network. Run by the course the script is on
# that network already; by hand (CADDY_ADMIN_URL unset) it runs inside the edge container, which has curl.
stack_curl() {
  if [[ -n $CADDY_ADMIN_URL ]]; then
    curl "$@"
  else
    docker compose exec -T "$CADDY_SERVICE" curl "$@"
  fi
}

# caddy_admin <METHOD> <path> [<content type> <body>]: one call of Caddy's admin API; prints the answer.
caddy_admin() {
  local method=$1 path=$2 base=${CADDY_ADMIN_URL:-http://127.0.0.1:2019}
  local args=(-sS --fail-with-body --max-time 10 -X "$method")
  if [[ $# -ge 4 ]]; then
    args+=(-H "Content-Type: $3" --data-binary "$4")
  fi
  stack_curl "${args[@]}" "${base%/}$path"
}

# The stack as Compose resolves it (with the course's override, when the course runs the script).
STACK_JSON=$(docker compose config --format json) || die "docker compose config failed for COMPOSE_FILE=$COMPOSE_FILE"

# The Caddyfile is the one in release/compose.yml (the config named $CADDYFILE_CONFIG, as `docker compose config`
# resolves it); set_weights changes the numbers after weighted_round_robin and nothing else, so the stack's file
# and what the script loads never drift apart. Keep `admin 0.0.0.0:2019` in it: POST /load replaces the WHOLE
# configuration, the admin listener included, and without that line the admin API moves to the container's own
# localhost, where the course's runner no longer reaches it.
CADDYFILE_CONFIG=${CADDYFILE_CONFIG:-caddyfile}
CADDYFILE_TEMPLATE=$(jq -er --arg c "$CADDYFILE_CONFIG" '.configs[$c].content' <<<"$STACK_JSON") \
  || die "no config '$CADDYFILE_CONFIG' with inline content in the stack (R-01: configuration goes in through configs: content:)"
n=$(grep -cE 'weighted_round_robin([[:space:]]+[0-9]+)+' <<<"$CADDYFILE_TEMPLATE" || true)
[[ $n == 1 ]] || die "the Caddyfile must have exactly one 'lb_policy weighted_round_robin <weights>' line (it has $n)"

# caddyfile_with_weights <w1> <w2> ...: the stack's Caddyfile with these weights.
caddyfile_with_weights() {
  sed -E "s/weighted_round_robin([[:space:]]+[0-9]+)+/weighted_round_robin $*/" <<<"$CADDYFILE_TEMPLATE"
}

# get_weights: the weights Caddy runs now, space-separated in upstream order, e.g. "90 10".
# weights_by_upstream: the same as lines "<upstream> <weight>", e.g. "svcdesk-canary:8080 10".
WRR='[.. | objects | select(.handler? == "reverse_proxy" and .load_balancing.selection_policy.policy? == "weighted_round_robin")] | first // empty'
get_weights() {
  caddy_admin GET /config/ | jq -r "$WRR"' | .load_balancing.selection_policy.weights | map(tostring) | join(" ")'
}
weights_by_upstream() {
  caddy_admin GET /config/ \
    | jq -r "$WRR"' | [.upstreams, .load_balancing.selection_policy.weights] | transpose[] | "\(.[0].dial) \(.[1])"'
}

# set_weights <stable> <canary>: load the Caddyfile with these weights (whole numbers, in upstream order; a stack
# with a third upstream, such as Stretch 1's recipe, passes three). Refuses all-zero weights (R-06: Caddy 2.11.4
# then answers no request at all), then reads the weights back and fails unless Caddy runs exactly these.
set_weights() {
  local w sum=0 got body
  (( $# >= 2 )) || die "set_weights needs one weight per upstream, e.g. set_weights 90 10"
  for w in "$@"; do
    [[ $w =~ ^[0-9]+$ ]] || die "set_weights: '$w' is not a whole number"
    sum=$(( sum + w ))
  done
  (( sum > 0 )) || die "set_weights $*: refused - with every weight at 0 Caddy 2.11.4 answers no request at all (R-06)"
  body=$(caddyfile_with_weights "$@")
  [[ -n $body ]] || die "set_weights: empty Caddyfile"
  caddy_admin POST /load text/caddyfile "$body" >/dev/null \
    || { log "set_weights $*: Caddy refused the configuration"; return 1; }
  got=$(get_weights) || { log "set_weights $*: could not read the weights back"; return 1; }
  [[ $got == "$*" ]] || { log "set_weights $*: Caddy runs '$got'"; return 1; }
  log "weights now $*"
}

# start_canary <image>: put an image into svcdesk-canary, the one command R-14 allows for it. Only svcdesk-canary is
# recreated; it keeps whatever weight Caddy gives it (put it at 0 first). Waits until the new container answers
# /health. Your own requests to svcdesk-canary are not the users' (R-14), but a search you send counts towards the
# hang's onset like any other (RELEASE-SPEC.md R-30).
start_canary() {
  local image=$1 i
  CANARY_IMAGE=$image docker compose up -d --no-deps --wait svcdesk-canary >&2 \
    || { log "start_canary: compose could not start svcdesk-canary with $image"; return 1; }
  for i in $(seq 1 30); do
    if stack_curl -fsS --max-time 2 http://svcdesk-canary:8080/health >/dev/null 2>&1; then
      log "svcdesk-canary runs $image"
      return 0
    fi
    sleep 1
  done
  log "start_canary: svcdesk-canary did not answer /health within 30 s"
  return 1
}

# --- Prometheus -----------------------------------------------------------------------------------------------------
# prom_query <PromQL> [<time>]: one instant query against your Prometheus, evaluated now or at <time> (Unix seconds).
# The query must return exactly one number (use sum(...) around a vector). Prints it and returns:
#   0  a number (possibly +Inf);
#   1  Prometheus did not answer, refused the query, or returned more than one series;
#   2  NO DATA: an empty result, or NaN (0 divided by 0: nothing to count yet).
# 2 is not a pass and not a failure: what it means for your gate is your decision (the empty-data case, R-28).
# Under set -e, call it inside `if` or with `||`, never bare:
#   if share=$(prom_query "$q"); then ...; else rc=$?; ...; fi
# Two numbers that belong together - a count and its 5xx or its le bucket - must come from the same scrape: read them
# in one query, or give every query of one look the same <time>, a second or two in the past (trap 4):
#   at=$(( $(now_s) - 2 )); n=$(prom_query "$q_all" "$at") && bad=$(prom_query "$q_5xx" "$at") || ...
prom_query() {
  local body n value
  local -a at=()
  [[ -n ${2:-} ]] && at=(--data-urlencode "time=$2")
  body=$(curl -sS --fail-with-body --max-time 5 "${PROMETHEUS_URL%/}/api/v1/query" --data-urlencode "query=$1" \
    ${at[@]+"${at[@]}"} 2>&1) \
    || { log "prom_query: no answer from $PROMETHEUS_URL, or an error: ${body:0:300}"; return 1; }
  [[ $(jq -r '.status' <<<"$body" 2>/dev/null) == success ]] \
    || { log "prom_query: ${body:0:300}"; return 1; }
  case $(jq -r '.data.resultType' <<<"$body") in
    scalar) value=$(jq -r '.data.result[1]' <<<"$body") ;;
    vector)
      n=$(jq '.data.result | length' <<<"$body")
      (( n == 0 )) && return 2
      (( n == 1 )) || { log "prom_query: $n series, expected one (aggregate with sum): $1"; return 1; }
      value=$(jq -r '.data.result[0].value[1]' <<<"$body") ;;
    *) log "prom_query: a range or string result, expected one number: $1"; return 1 ;;
  esac
  [[ $value == NaN ]] && return 2
  printf '%s\n' "$value"
}

# --- the change record (R-23, R-24, R-27) ---------------------------------------------------------------------------
# Your decisions about this change, the same for every run. The record check accepts only the values listed.
CHANGE_TYPE=standard             # standard | normal | emergency
RISK=low                         # low | medium | high
ROLLBACK_PLAN="one admin-API call puts the weights back to 100/0/0 (svcdesk-stable only); svcdesk-stable runs 2.0.0 and serves throughout, the candidate is never the only build until the gate passes"

STABLE_IMAGE=$(jq -r '.services["svcdesk-stable"].image // empty' <<<"$STACK_JSON")
[[ -n $STABLE_IMAGE ]] || die "the stack has no service svcdesk-stable (R-01)"

ACTIONS=()
RECORD_WRITTEN=0

# yaml_str <text>: a quoted YAML string (a JSON string is one).
yaml_str() { jq -Rn --arg s "$1" '$s'; }

# record_action <autonomy> <what the script did> [<approval>]: one entry of `actions`, stamped now. The autonomy
# ladder of Lecture 6: read-only, suggest, approve-then-act, closed-loop. approve-then-act needs the approval that
# existed before the run (a change ticket, a CAB decision): nobody can approve during it (R-24).
record_action() {
  local autonomy=$1 text=$2 approval=${3:-} entry
  case $autonomy in
    read-only|suggest|approve-then-act|closed-loop) ;;
    *) die "record_action: autonomy '$autonomy' is not one of read-only, suggest, approve-then-act, closed-loop" ;;
  esac
  entry="{at: $(now_utc), action: $(yaml_str "$text"), autonomy: $autonomy"
  if [[ $autonomy == approve-then-act ]]; then
    [[ ${#approval} -ge 5 ]] || die "record_action: approve-then-act needs the approval it acts on (R-24)"
    entry+=", approval: $(yaml_str "$approval")"
  fi
  ACTIONS+=("$entry}")
  log "action [$autonomy] $text"
}

# record_body: the prose below the front matter, read by the lecturer (R-27): the same reasoning for every run, with
# this run's candidate and thresholds.
record_body() {
  cat <<EOF
# Change record

Release of \`$CANDIDATE\` over \`$STABLE_IMAGE\`, run unattended by deploy.sh.

The gate's thresholds are my Lab 3 SLOs as burn rates (deploy.config.yaml): a phase fails when more than
$(calc "100 * ${AVAILABILITY_T:-0}") % of the canary's searches answer 5xx, or more than $(calc "100 * ${LATENCY_T:-0}") % take longer than ${LE:-?} s, each
with at least ${MIN_BAD:-?} such searches, or when the canary's searches stop arriving. The front matter's
\`reason\` is what decided this run.

## Why this change type

A **standard** change. The procedure is the same for every candidate and fully scripted, and its risk is bounded
before it starts: 2.0.0 keeps running and keeps serving throughout; the candidate first answers only mirrored copies
whose answers nobody sees (the shadow, at least 300 searches); users meet it at 10 % and then 50 %, each step gated
on my SLO's burn rates; and the way back is one admin-API call, 100/0/0, that does not touch the stable build. That
is ITIL's "pre-authorized ... well understood and fully documented", and the pre-authorisation is this procedure, not
a person in the loop - nobody is at the keyboard during a run, so nobody could approve anything in it.

The evidence for "well understood" is the practice runs committed under \`changes/\` and the sweep over the sixteen
practice seeds described in BLAST-RADIUS.md: every errors, slow and hung candidate was rolled back in the shadow,
before any user reached it, and every honest one was promoted. It would stop being standard - become a **normal**
change, assessed and authorised each time - for a candidate the weights cannot undo (a schema migration, writes to
shared data, a changed contract with \`kb-index\`), for any change to deploy.sh or deploy.config.yaml themselves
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
on \`kb-index\`, and anything that happens after the promotion, when 2.0.0 no longer takes traffic.

EOF
  routing_changes_table
}

# write_record <promoted|rolled-back> <reason>: $RELEASE_RECORD_DIR/CHANGE.md with R-23's front matter.
write_record() {
  local outcome=$1 reason=$2 finished a
  finished=$(now_utc)
  case $CHANGE_TYPE in standard|normal|emergency) ;; *) log "WARNING: change_type '$CHANGE_TYPE' is not standard, normal or emergency" ;; esac
  case $RISK in low|medium|high) ;; *) log "WARNING: risk '$RISK' is not low, medium or high" ;; esac
  (( ${#ROLLBACK_PLAN} >= 20 )) || log "WARNING: rollback_plan is shorter than 20 characters"
  (( ${#reason} >= 10 )) || log "WARNING: reason is shorter than 10 characters"
  (( ${#ACTIONS[@]} >= 3 )) || log "WARNING: ${#ACTIONS[@]} actions recorded; R-24 wants at least three"
  mkdir -p "$RELEASE_RECORD_DIR"
  {
    echo "---"
    echo "lab6_change:"
    echo "  id: CHG-${STARTED//[-:]/}"
    echo "  candidate: $(yaml_str "$CANDIDATE")"
    echo "  stable: $(yaml_str "$STABLE_IMAGE")"
    echo "  strategy: $RELEASE_STRATEGY"
    echo "  change_type: $CHANGE_TYPE"
    echo "  risk: $RISK"
    echo "  rollback_plan: $(yaml_str "$ROLLBACK_PLAN")"
    echo "  started: $STARTED"
    echo "  finished: $finished"
    echo "  outcome: $outcome"
    echo "  reason: $(yaml_str "$reason")"
    echo "  actions:"
    for a in "${ACTIONS[@]}"; do
      echo "    - $a"
    done
    echo "---"
    record_body
  } >"$RELEASE_RECORD_DIR/CHANGE.md"
  RECORD_WRITTEN=1
  log "record: $RELEASE_RECORD_DIR/CHANGE.md"
}

# finish <promoted|rolled-back> <reason>: write the record and exit 0 or 3 (R-15). Call it only once the routing it
# reports is in place. In a canary run it checks Caddy first - promoted: every upstream but svcdesk-canary at 0;
# rolled back: svcdesk-canary at 0 - and exits 1, a run without an outcome, when the weights disagree.
finish() {
  local outcome=$1 reason=$2 weights canary others
  case $outcome in promoted|rolled-back) ;; *) die "finish: the outcome is promoted or rolled-back, not '$outcome'" ;; esac
  if [[ $RELEASE_STRATEGY == canary ]]; then
    weights=$(weights_by_upstream) || die "finish: could not read Caddy's weights"
    canary=$(awk '$1 == "svcdesk-canary:8080" { print $2 }' <<<"$weights")
    others=$(awk '$1 != "svcdesk-canary:8080" { s += $2 } END { print s + 0 }' <<<"$weights")
    if [[ $outcome == promoted ]] && ! (( ${canary:-0} > 0 && others == 0 )); then
      die "finish promoted, but Caddy's weights are: $(tr '\n' ' ' <<<"$weights")- the stable build still takes requests"
    fi
    if [[ $outcome == rolled-back ]] && (( ${canary:-0} != 0 )); then
      die "finish rolled-back, but Caddy's weights are: $(tr '\n' ' ' <<<"$weights")- the candidate still takes requests"
    fi
  fi
  write_record "$outcome" "$reason"
  log "outcome: $outcome - $reason ($(elapsed_s) s)"
  if [[ $outcome == promoted ]]; then exit 0; else exit 3; fi
}

on_exit() {
  local rc=$?
  if (( RECORD_WRITTEN == 0 )); then
    log "exited with status $rc before finish: no record, no outcome (R-15, R-23)"
  fi
}
trap on_exit EXIT

log "candidate $CANDIDATE, stable $STABLE_IMAGE, strategy $RELEASE_STRATEGY"
log "config: SLO window $SLO_WINDOW; availability $AVAILABILITY_OBJECTIVE (max burn $AVAILABILITY_MAX_BURN);" \
    "latency $LATENCY_OBJECTIVE under ${LATENCY_THRESHOLD_S}s (max burn $LATENCY_MAX_BURN);" \
    "min_requests $MIN_REQUESTS; interval ${INTERVAL_S}s; timeout ${TIMEOUT_S}s;" \
    "steps ${STEP_WEIGHTS[*]} % for ${STEP_MIN_S[*]} s"
log "Prometheus $PROMETHEUS_URL; Caddy admin ${CADDY_ADMIN_URL:-via docker compose exec $CADDY_SERVICE}"


# --- ITSM-104: every routing change, with its time and author, in one change log ------------------------------------
# My Lab 4 postmortem's action item ITSM-104: "Record every feature-flag change with its time and author in the
# change log, post it to the chat channel and show it on the shop dashboard, so that "what changed?" is answered in
# one place." In this release process the switch that decides which build users get is Caddy's weights, so every
# weight change goes through log_routing_change: a row of the record's "Routing changes" table (time, author, from,
# to, why), a ROUTING line in run.log, and - when CHANGE_CHAT_WEBHOOK is set - one JSON message to that chat webhook.
# The webhook is best effort (2 s, never fails the run): a release must not stop because the chat is down.
CHANGE_AUTHOR=${CHANGE_AUTHOR:-"deploy.sh (unattended, closed-loop), started by ${USER:-the course runner}"}
CHANGE_CHAT_WEBHOOK=${CHANGE_CHAT_WEBHOOK:-}
ROUTING_CHANGES=()

# log_routing_change <from weights> <to weights> <why>
log_routing_change() {
  local at from=$1 to=$2 why=$3 text
  at=$(now_utc)
  ROUTING_CHANGES+=("| $at | $CHANGE_AUTHOR | $from | $to | $why |")
  text="svcdesk release $CANDIDATE: weights (stable canary shadow) $from -> $to at $at by $CHANGE_AUTHOR: $why"
  log "ROUTING $text"
  if [[ -n $CHANGE_CHAT_WEBHOOK ]]; then
    curl -sS --max-time 2 -o /dev/null -H 'Content-Type: application/json' \
      --data "$(jq -cn --arg t "$text" '{text: $t}')" "$CHANGE_CHAT_WEBHOOK" \
      || log "ITSM-104: the chat webhook did not take the message; the record keeps it"
  fi
}

# routing_changes_table: the change log, for the record's body.
routing_changes_table() {
  local row
  echo "## Routing changes (ITSM-104)"
  echo
  echo "Every change of who serves the users, in order, with its time and author. Weights are stable, canary, shadow."
  echo
  echo "| at | author | from | to | why |"
  echo "|---|---|---|---|---|"
  for row in "${ROUTING_CHANGES[@]}"; do
    echo "$row"
  done
}

# =====================================================================================================================
# The gate (RELEASE-SPEC.md R-09, R-10, R-15, R-19 to R-22, R-29, R-30)
# =====================================================================================================================
# The plan, all read from deploy.config.yaml: (1) the candidate into svcdesk-canary at weight 0; (2) the shadow -
# weights 0/0/100, every user request served by 2.0.0 through nginx and a copy of it sent to the candidate - until
# the candidate has answered shadow.min_requests mirrored searches within both thresholds; (3) each step of `steps`
# (weights 100-w/w/0) until it has lasted min_duration, seen min_requests canary searches and stayed within both
# thresholds; (4) promote (0/100/0). Any failed look rolls back at once (100/0/0), in one admin call.
#
# One look, every `interval`, all numbers evaluated at the same instant (one scrape, trap 4):
#   n   canary searches observed since the phase began (raw counter differences, no extrapolation);
#   e   of them answered 5xx            -> availability fails when e >= MIN_BAD and e/n > max_burn x (1 - objective)
#   s   of them slower than threshold   -> latency fails when      s >= MIN_BAD and s/n > max_burn x (1 - objective)
#   the arrivals: the canary's searches over the last STALL_WINDOW_S against the whole service's - a canary that gets
#   less than STALL_FRACTION of the share its weight (or the mirror) predicts has stopped being observed, which is
#   what a hung candidate looks like to Prometheus (its held searches are never observed). That fails the phase.
# No data is never a pass: an empty sum is 0 searches (`or vector(0)`), which can neither reach min_requests nor
# satisfy the arrivals rule; Prometheus not answering MAX_PROM_ERRORS looks in a row rolls back.
#
# The constants below are the shape of the decision, not thresholds of the SLO (those stay in deploy.config.yaml,
# R-11). MIN_BAD: the honest floor (kb-index's 0.15-0.4 % 5xx, a few % slow) must not fail a step on one unlucky
# search (RELEASE-SPEC.md section 8: with 5 bad searches required a false rollback on availability is negligible).
MIN_BAD=5
STALL_WINDOW_S=10          # two scrapes: long enough to hold samples, short enough to see a hang within ~15 s
STALL_FRACTION=0.25        # the canary got less than a quarter of the searches its weight predicts
MAX_PROM_ERRORS=3
RESERVE_S=15               # stop and roll back while there is time to do it and write the record (kill at 180 s)
SETTLE_S=0                 # set to one scrape (6 s) before a phase that follows canary traffic; see run_phase

AVAILABILITY_T=$(calc "$AVAILABILITY_MAX_BURN * (1 - $AVAILABILITY_OBJECTIVE)")
LATENCY_T=$(calc "$LATENCY_MAX_BURN * (1 - $LATENCY_OBJECTIVE)")
# The `le` label as Prometheus 3 stores it: 0.22 -> "0.22", 1 -> "1.0" (RELEASE-SPEC.md section 2).
LE=$(awk "BEGIN { printf \"%.10g\", $LATENCY_THRESHOLD_S }")
[[ $LE == *.* ]] || LE="$LE.0"
SHADOW_MIN_REQUESTS=$(yq '.lab6_deploy.shadow.min_requests // 0' "$CONFIG_FILE")
NUPSTREAMS=$(grep -oE 'weighted_round_robin([[:space:]]+[0-9]+)+' <<<"$CADDYFILE_TEMPLATE" | awk '{ print NF - 1 }')
log "gate: availability fails above $AVAILABILITY_T, latency (slower than ${LE} s) above $LATENCY_T, each with at" \
    "least $MIN_BAD bad searches; arrivals below $STALL_FRACTION of the expected share over ${STALL_WINDOW_S} s fail;" \
    "shadow until $SHADOW_MIN_REQUESTS mirrored searches; $NUPSTREAMS upstreams"

# weights_for <stable> <canary> [<shadow>]: the weights in upstream order.
weights_for() {
  if (( NUPSTREAMS == 3 )); then echo "$1 $2 ${3:-0}"; else echo "$1 $2"; fi
}

# apply_weights: set_weights with two retries - one failed admin call must not leave the candidate holding traffic.
# apply_weights <why> <weights...>: every change also goes into the change log (ITSM-104).
apply_weights() {
  local why=$1 try from; shift
  from=$(get_weights 2>/dev/null) || from="unknown"
  for try in 1 2 3; do
    if set_weights "$@"; then
      log_routing_change "$from" "$*" "$why"
      return 0
    fi
    log "set_weights $* failed (try $try)"
    sleep 1
  done
  return 1
}

SEL='job="svcdesk", track="canary", http_route="/kb/search"'
Q_N="sum(http_server_request_duration_seconds_count{$SEL}) or vector(0)"
Q_E="sum(http_server_request_duration_seconds_count{$SEL, http_response_status_code=~\"5..\"}) or vector(0)"
Q_FAST="sum(http_server_request_duration_seconds_bucket{$SEL, le=\"$LE\"}) or vector(0)"
Q_ALL='sum(http_server_request_duration_seconds_count{job="svcdesk", http_route="/kb/search"}) or vector(0)'

# counters <time>: "n e fast all" - the canary's three counters and the whole service's count at one instant.
counters() {
  local at=$1 n e f a
  n=$(prom_query "$Q_N" "$at") || return 1
  e=$(prom_query "$Q_E" "$at") || return 1
  f=$(prom_query "$Q_FAST" "$at") || return 1
  a=$(prom_query "$Q_ALL" "$at") || return 1
  echo "$n $e $f $a"
}

PHASE_REASON=""
PHASE_LOOKS=0
# run_phase <name> <expected canary share of all observed searches> <min searches> <min seconds> <weights...>
# Returns 0 when the phase passed, 1 when it failed; PHASE_REASON says why, with the numbers.
run_phase() {
  local name=$1 share=$2 need=$3 min_s=$4; shift 4
  local t0 c b_n b_e b_f b_a now at elapsed n e f a cn ce cf slow e_share s_share prev arrived total expected errs=0
  apply_weights "$name" "$@" || { PHASE_REASON="$name: Caddy refused the weights $*"; return 1; }
  record_action closed-loop "set weights $* ($name)"
  t0=$(now_s)
  # The counters when the phase began, so that every look judges this phase's searches alone. After a phase in
  # which the canary had traffic, the newest sample at t0 is up to one scrape old and the searches of the previous
  # phase's last seconds are scraped after it (in the shadow, up to 200): wait one scrape (SETTLE_S) and take the
  # baseline then. That loses a few seconds of this phase's own searches, never adds the previous phase's.
  if (( SETTLE_S > 0 )); then sleep "$SETTLE_S"; fi
  if c=$(counters "$(now_s)"); then read -r b_n b_e b_f b_a <<<"$c"; else b_n=0 b_e=0 b_f=0 b_a=0; fi
  PHASE_LOOKS=0
  while :; do
    sleep "$INTERVAL_S"
    now=$(now_s); at=$(( now - 1 )); elapsed=$(( now - t0 ))
    if ! c=$(counters "$at"); then
      errs=$(( errs + 1 ))
      log "$name: Prometheus did not answer ($errs in a row)"
      if (( errs >= MAX_PROM_ERRORS )); then
        PHASE_REASON="$name: Prometheus did not answer $errs looks in a row"
        return 1
      fi
      continue
    fi
    errs=0
    PHASE_LOOKS=$(( PHASE_LOOKS + 1 ))
    read -r n e f a <<<"$c"
    # A counter below its starting value was reset (the canary restarted): count from zero.
    if check "$n < $b_n"; then b_n=0 b_e=0 b_f=0; fi
    cn=$(calc "$n - $b_n"); ce=$(calc "$e - $b_e"); cf=$(calc "$f - $b_f")
    slow=$(calc "$cn - $cf")
    if check "$cn > 0"; then e_share=$(calc "$ce / $cn"); s_share=$(calc "$slow / $cn"); else e_share=0 s_share=0; fi
    log "$name ${elapsed}s: $cn canary searches, $ce 5xx ($(calc "100 * $e_share") %), $slow over ${LE} s ($(calc "100 * $s_share") %)"
    if check "$ce >= $MIN_BAD && $e_share > $AVAILABILITY_T"; then
      PHASE_REASON="availability: $ce of $cn canary searches answered 5xx ($(calc "100 * $e_share") %) against a $(calc "100 * $AVAILABILITY_T") % threshold in the $name"
      return 1
    fi
    if check "$slow >= $MIN_BAD && $s_share > $LATENCY_T"; then
      PHASE_REASON="latency: $slow of $cn canary searches slower than $LE s ($(calc "100 * $s_share") %) against a $(calc "100 * $LATENCY_T") % threshold in the $name"
      return 1
    fi
    # The arrivals, once the window lies wholly inside the phase plus one scrape.
    if (( elapsed >= STALL_WINDOW_S + 6 )) && prev=$(counters "$(( at - STALL_WINDOW_S ))"); then
      arrived=$(calc "$n - $(cut -d ' ' -f 1 <<<"$prev")")
      total=$(calc "$a - $(cut -d ' ' -f 4 <<<"$prev")")
      expected=$(calc "$share * $total")
      if check "$total >= 20 && $arrived < $STALL_FRACTION * $expected"; then
        PHASE_REASON="arrivals: the canary's searches stopped - $arrived observed in the last $STALL_WINDOW_S s where its share of $total predicts $expected, in the $name (a candidate that stops answering is never observed)"
        return 1
      fi
    fi
    if (( elapsed >= min_s )) && check "$cn >= $need"; then
      PHASE_REASON="$name passed: $cn canary searches, $ce 5xx, $slow over $LE s"
      return 0
    fi
    if check "$(time_left_s) < $RESERVE_S"; then
      PHASE_REASON="deadline: the $name had not passed with $(time_left_s) s left ($cn of $need canary searches)"
      return 1
    fi
  done
}

# roll_back <reason>: the stable build takes everything again, in one call, then the record and exit 3.
roll_back() {
  local reason=$1
  log "ROLL BACK: $reason"
  apply_weights "roll back: $reason" $(weights_for 100 0 0) || die "the rollback's weights were refused: the candidate may still take requests"
  record_action closed-loop "set weights $(weights_for 100 0 0) (roll back)"
  finish rolled-back "$reason"
}

if [[ $RELEASE_STRATEGY != canary ]]; then
  log "RELEASE_STRATEGY=$RELEASE_STRATEGY: this script implements the canary strategy only, and releases as a canary"
fi

# 1. The candidate in place at weight 0: nobody sees it yet.
start_canary "$CANDIDATE" || roll_back "the candidate did not start, or did not answer /health within 30 s"
record_action closed-loop "start svcdesk-canary with the candidate at weight 0"

# 2. The shadow (Stretch 1, R-29): every user served by 2.0.0, every search copied to the candidate. Through nginx
#    each user search is observed twice, once on each track, so the canary's expected share of all is one half.
HAS_SHADOW=0
if (( NUPSTREAMS == 3 )) && check "$SHADOW_MIN_REQUESTS > 0"; then
  HAS_SHADOW=1
  if run_phase shadow 0.5 "$SHADOW_MIN_REQUESTS" 0 $(weights_for 0 0 100); then
    record_action read-only "read the canary's SLIs from Prometheus $PHASE_LOOKS times in the shadow: $PHASE_REASON"
    log "$PHASE_REASON"
  else
    record_action read-only "read the canary's SLIs from Prometheus $PHASE_LOOKS times in the shadow"
    roll_back "$PHASE_REASON (caught in the shadow: no user was answered by the candidate)"
  fi
fi

# 3. The weighted steps. Each follows a phase in which the canary had traffic (the shadow, or the step before),
#    except a first step with no shadow: only that one takes its baseline at once.
for i in "${!STEP_WEIGHTS[@]}"; do
  w=${STEP_WEIGHTS[$i]}
  if (( i > 0 || HAS_SHADOW )); then SETTLE_S=6; else SETTLE_S=0; fi
  if run_phase "step $(( i + 1 )) at $w %" "$(calc "$w / 100")" "$MIN_REQUESTS" "${STEP_MIN_S[$i]}" \
      $(weights_for $(( 100 - w )) "$w" 0); then
    record_action read-only "read the canary's SLIs from Prometheus $PHASE_LOOKS times at weight $w: $PHASE_REASON"
    log "$PHASE_REASON"
  else
    record_action read-only "read the canary's SLIs from Prometheus $PHASE_LOOKS times at weight $w"
    roll_back "$PHASE_REASON"
  fi
done

# 4. Every phase passed: the candidate takes everything.
apply_weights "promote: every phase passed" $(weights_for 0 100 0) || roll_back "Caddy refused the promotion's weights"
record_action closed-loop "set weights $(weights_for 0 100 0) (promote)"
finish promoted "every phase passed (shadow, then ${STEP_WEIGHTS[*]} %) within $(calc "100 * $AVAILABILITY_T") % 5xx and $(calc "100 * $LATENCY_T") % over $LE s"
