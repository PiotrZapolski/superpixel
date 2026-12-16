#!/usr/bin/env bash
# Test of server/deploy/migrate.sh without servers (issue #74): two throwaway log containers built from
# server/ (S and N, own names and volumes), two git checkouts, and the "target" side run locally instead
# of over SSH. Covers every command: freeze, copy-env, sync (first database, in place under the running
# app, in place with the app stopped), counts, preflight, tail, verify, rollback and the guards.
# Needs docker; on the agent server run it with heavy. Not part of CI (no docker there): run it when
# server/deploy/migrate.sh or server/migrate.py changes.
#   heavy tests/deploy/migrate-test.sh
set -uo pipefail

cd "$(dirname "$0")/../.."
mkdir -p "${HOME}/.cache"
WORK=$(mktemp -d "${HOME}/.cache/superpixel-migrate-test.XXXXXX")
id=$(basename "$WORK" | tr -dc 'a-zA-Z0-9' | tr '[:upper:]' '[:lower:]' | tail -c 7)
S=sp-migtest-s-$id N=sp-migtest-n-$id IMAGE=superpixel-log:migrate-test

export TARGET=local-test SSH_KEY=/dev/null REPO=$WORK/s TARGET_REPO=$WORK/n
export CONTAINER=$S TARGET_CONTAINER=$N TARGET_VOLUME=$N VOLUME_LABELS="--label superpixel.migrate-test=$id"
export PY_IMAGE=$IMAGE M0_FILE=$WORK/M0 MOVED=$WORK/MOVED MIN_MEM_MB=1
# shellcheck source=server/deploy/migrate.sh
source server/deploy/migrate.sh
set +e
# The target side runs here.
remote () { bash -c "$*"; }
run () { ( set -e; main "$@" ); }

cleanup () {
  docker rm -f "$S" "$N" >/dev/null 2>&1
  docker volume rm "$S" "$N" >/dev/null 2>&1
  find "$WORK" -mindepth 1 -delete; rmdir "$WORK"
}
trap cleanup EXIT

fails=0
check () { if [ "$2" = "$3" ]; then echo "ok   $1"; else echo "FAIL $1: got [$2] want [$3]"; fails=$((fails + 1)); fi; }
has () { if [[ "$2" == *"$3"* ]]; then echo "ok   $1"; else echo "FAIL $1: [$3] not in [$2]"; fails=$((fails + 1)); fi; }

healthy () {
  for _ in $(seq 1 60); do
    [ "$(docker inspect -f '{{.State.Health.Status}}' "$1" 2>/dev/null)" = healthy ] && return 0
    sleep 1
  done
  echo "FAIL $1 not healthy"; docker logs --tail 20 "$1"; exit 1
}
start () { docker run -d --name "$1" -v "$1:/data" "$IMAGE" >/dev/null && healthy "$1"; }
mig () { docker exec -i "$1" python migrate.py "${@:2}"; }
row () { # install msg -> one JSON line, received now
  local now; now=$(date -u +%Y-%m-%dT%H:%M:%S.000Z)
  printf '{"domain": "example.com", "install": "%s", "level": "info", "msg": "%s", "received_at": "%s", "scan_id": null, "src": "meta", "t": "%s", "version": "0.1.7"}\n' "$1" "$2" "$now" "$now"
}

docker build -q -t "$IMAGE" server >/dev/null || { echo "build failed"; exit 1; }

# Checkouts: N is a clone of S (same commit), .env only on S.
mkdir -p "$REPO/server"
cp server/migrate.py "$REPO/server/"
git -C "$REPO" init -q && git -C "$REPO" add server && git -C "$REPO" -c user.name=t -c user.email=t@t commit -qm init
git clone -q "$REPO" "$TARGET_REPO"
printf 'SUPERPIXEL_INGEST_KEY=ingest-test\nSUPERPIXEL_READ_TOKEN=secret-read-token-1234\nSUPERPIXEL_ORIGIN=main' > "$REPO/server/.env"

start "$S"
{ row inst-a "zażółć gęślą jaźń"; row inst-a dup; row inst-a dup; row inst-b '\"quoted\"'; } | mig "$S" import >/dev/null

# freeze
out=$(run freeze 2>&1); rc=$?
check "freeze exits 2" "$rc" 2
has "freeze explains why" "$out" "drops it on any answer other than 2xx"

# copy-env
out=$(run copy-env 2>&1); rc=$?
check "copy-env" "$rc" 0
check "env on N is 600" "$(stat -c %a "$TARGET_REPO/server/.env")" 600
check "env shared part same" "$(env_common_hash target)" "$(env_common_hash local)"
check "host lines on N, S origin dropped" "$(grep -c -E '^(SUPERPIXEL_ORIGIN=nbg1-2|SUPERPIXEL_CADDY_NET=portals|BUILD_SLICE=build.slice|SUPERPIXEL_COMPOSE_EXTRA=docker-compose.nbg1-2.yml|SUPERPIXEL_ORIGIN=main)$' "$TARGET_REPO/server/.env")" 4
check "secret never printed" "$([[ "$out" == *secret-read-token* ]] && echo yes || echo no)" no
out=$(run copy-env 2>&1); rc=$?
check "copy-env again: same file" "$rc/$([[ "$out" == *"already the same"* ]] && echo same)" "0/same"
echo "OTHER=1" >> "$TARGET_REPO/server/.env"
out=$(run copy-env 2>&1); rc=$?
check "copy-env refuses a different file" "$rc" 1
out=$(FORCE=1 run copy-env 2>&1); rc=$?
check "FORCE=1 copy-env keeps the old file" "$rc/$(tail -n 1 "$TARGET_REPO/server/.env.before-move")" "0/OTHER=1"

# sync before N ever ran: new volume, first database by hard link
out=$(run sync 2>&1); rc=$?
check "sync without N container" "$rc" 0
has "sync made the first database" "$out" "swap: first database on N"
check "M0 is the max id of S" "$(cat "$M0_FILE")" 4
check "volume labelled" "$(docker volume inspect -f '{{index .Labels "superpixel.migrate-test"}}' "$N")" "$id"
check "volume owned by the app user" "$(docker run --rm -v "$N:/data" "$IMAGE" stat -c %u:%g /data /data/logs.db | tr '\n' ' ')" "10001:10001 10001:10001 "
check "no seed left on N" "$(docker run --rm -v "$N:/data" "$IMAGE" ls /data | grep -c seed)" 0
check "no snapshot left in S" "$(docker exec "$S" ls /tmp | grep -c seed)" 0
out=$(run sync 2>&1); rc=$?
check "second sync without FORCE refused" "$rc/$([[ "$out" == *"sync ran already"* ]] && echo guarded)" "1/guarded"

start "$N"
check "N after start has all rows of S" "$(mig "$N" stats)" "$(mig "$S" stats)"
out=$(run counts 2>&1); rc=$?
check "counts same" "$rc" 0
out=$(run preflight 2>&1); rc=$?
check "preflight OK" "$rc/$(tail -n 1 <<< "$out" | grep -o 'preflight OK')" "0/preflight OK"

# rehearsal write on N, new rows on S after M0
row migration-rehearsal rehearsal | mig "$N" import >/dev/null
{ row inst-a "after copy"; row inst-c "after copy"; } | mig "$S" import >/dev/null
out=$(run counts 2>&1); rc=$?
check "counts up to M0 ignore newer rows" "$rc" 0
out=$(run verify 2>&1); rc=$?
check "verify finds the 2 rows N misses" "$rc/$(grep -o '"missing": [0-9]*' <<< "$out")" '1/"missing": 2'
out=$(run tail 2>&1); rc=$?
check "tail" "$rc/$(grep -o 'exported.*' <<< "$out")" "0/exported 2, inserted 2, skipped 0"
out=$(run tail 2>&1); rc=$?
check "tail again adds nothing" "$rc/$(grep -o 'exported.*' <<< "$out")" "0/exported 2, inserted 0, skipped 2"
out=$(run verify 2>&1); rc=$?
check "verify after tail" "$rc" 0

# FORCE=1 sync under the running app: in place, the rehearsal row is gone, N keeps running
started=$(docker inspect -f '{{.State.StartedAt}}' "$N")
out=$(FORCE=1 run sync 2>&1); rc=$?
check "FORCE=1 sync with N running" "$rc" 0
has "sync replaced in place" "$out" "swap: replaced in place"
check "N equals S again" "$(mig "$N" stats)" "$(mig "$S" stats)"
check "rehearsal row gone" "$(mig "$N" export | grep -c migration-rehearsal)" 0
check "M0 moved on" "$(cat "$M0_FILE")" 6
check "N not restarted" "$(docker inspect -f '{{.State.StartedAt}}' "$N")" "$started"
check "N still healthy" "$(docker inspect -f '{{.State.Health.Status}}' "$N")" healthy

# rows written on N after the switch go back to S; MOVED guards sync and goes away on rollback
row inst-d "after switch" | mig "$N" import >/dev/null
touch "$MOVED"
out=$(FORCE=0 run sync 2>&1); rc=$?
check "sync refused after MOVED" "$rc/$([[ "$out" == *"moved already"* ]] && echo guarded)" "1/guarded"
out=$(run rollback 2>&1); rc=$?
check "rollback" "$rc/$(grep -o 'exported.*' <<< "$out")" "0/exported 1, inserted 1, skipped 0"
check "MOVED removed" "$([ -e "$MOVED" ] && echo yes || echo no)" no
check "S has the N row" "$(mig "$S" export | grep -c 'after switch')" 1

# N stopped with a database: in place through a throwaway container
docker stop -t 5 "$N" >/dev/null
out=$(FORCE=1 run sync 2>&1); rc=$?
check "FORCE=1 sync with N stopped" "$rc" 0
has "stopped N replaced in place" "$out" "swap: replaced in place"
docker start "$N" >/dev/null && healthy "$N"
check "N equals S after the stopped swap" "$(mig "$N" stats)" "$(mig "$S" stats)"
check "duplicates survive" "$(mig "$N" export | grep -c '"msg": "dup"')" 2

if [ "$fails" != 0 ]; then echo "$fails failed"; exit 1; fi
echo "all ok"
