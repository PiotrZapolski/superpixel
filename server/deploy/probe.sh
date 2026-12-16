#!/usr/bin/env bash
# Probe for the move of superpixel.run (issue #74, docs/sdlc/74-przenosiny-nbg1-2/plan.md), run from
# the agent server: GET /healthz every INTERVAL seconds and log every answer, so the switch can be
# measured (target: 0 errors). The X-Superpixel-Origin header names the server that answered (main,
# nbg1-2; "none" = a server without SUPERPIXEL_ORIGIN), so the counts show how much traffic
# Cloudflare still sends to the old origin. Summary every 60 s and at the end: after DURATION
# seconds, when STOP_FILE appears, or on Ctrl-C / TERM. Exit 1 on any error.
#
#   probe.sh [URL]                          default https://superpixel.run/healthz
#   RESOLVE=superpixel.run:443:127.0.0.1    ask one Caddy directly instead of Cloudflare
#   INTERVAL=1 DURATION=0 (0 = no limit) STOP_FILE=/tmp/superpixel-probe.stop LOG=<file> EVERY=60
set -uo pipefail

URL=${1:-https://superpixel.run/healthz}
INTERVAL=${INTERVAL:-1}
DURATION=${DURATION:-0}
EVERY=${EVERY:-60}
STOP_FILE=${STOP_FILE:-/tmp/superpixel-probe.stop}
LOG=${LOG:-$(mktemp /tmp/superpixel-probe.XXXXXX)}
curl_args=(-s --max-time 5 -o /dev/null -D -)
[ -n "${RESOLVE:-}" ] && curl_args+=(--resolve "$RESOLVE")

declare -A statuses=() origins=()
total=0 errors=0 last_good=0 gap=0
start=$(date +%s)
last_summary=$start

summary () {
  local k s="" o=""
  for k in "${!statuses[@]}"; do s+=" $k=${statuses[$k]}"; done
  for k in "${!origins[@]}"; do o+=" $k=${origins[$k]}"; done
  echo "$(date '+%T') probe $URL: $total requests, errors $errors, longest gap between good answers ${gap}s;" \
    "status${s:- none}; origin${o:- none}. Log: $LOG"
}
finish () { summary; [ "$errors" -eq 0 ]; }
trap 'finish; exit $?' INT TERM

echo "probing $URL every ${INTERVAL}s, log $LOG (stop: touch $STOP_FILE or Ctrl-C)"
while :; do
  [ -f "$STOP_FILE" ] && break
  [ "$DURATION" -gt 0 ] && [ $(( $(date +%s) - start )) -ge "$DURATION" ] && break
  now=$(date +%s.%N)
  head=$(curl "${curl_args[@]}" "$URL" 2>/dev/null | tr -d '\r')
  code=$(awk 'toupper($1) ~ /^HTTP\// {c = $2} END {print c}' <<< "$head")
  origin=$(awk 'tolower($1) == "x-superpixel-origin:" {o = $2} END {print o}' <<< "$head")
  [ -n "$code" ] || code=000
  [ -n "$origin" ] || origin=none
  total=$((total + 1))
  statuses[$code]=$(( ${statuses[$code]:-0} + 1 ))
  case "$code" in
    2??)
      origins[$origin]=$(( ${origins[$origin]:-0} + 1 ))
      if [ "$last_good" != 0 ]; then
        gap=$(awk -v a="$now" -v b="$last_good" -v m="$gap" 'BEGIN { d = a - b; printf "%.1f", (d > m ? d : m) }')
      fi
      last_good=$now ;;
    *) errors=$((errors + 1)); echo "$(date '+%T') ERROR $code $URL" ;;
  esac
  echo "$now $code $origin" >> "$LOG"
  if [ $(( $(date +%s) - last_summary )) -ge "$EVERY" ]; then
    summary
    last_summary=$(date +%s)
  fi
  sleep "$INTERVAL"
done
finish
