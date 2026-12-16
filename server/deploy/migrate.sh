#!/usr/bin/env bash
# Move of superpixel.run (the log service) to nbg1-2 without losing a row (issue #74, the order of the
# steps with gates and rollback is in docs/sdlc/74-przenosiny-nbg1-2/plan.md). Run as root on the OLD
# server (S), in the checkout /var/www/superpixel. It reaches the new one (N) over SSH with a
# temporary key (only for the move, removed afterwards). Rows move as canonical tuples through
# server/migrate.py (inside the log container, or a throwaway python container on the N volume).
#
#   preflight   both sides: SSH, arch, same commit, N healthy, N RAM, same env (by hash); with M0 also counts
#   copy-env    server/.env to N (600) plus the N host lines; only over a missing or the same file
#   sync        snapshot of S, copied into the N volume, swapped in place (backup API), M0 = its max id
#   counts      stats of the rows up to M0 in the last WINDOW_DAYS days on both sides; exit 1 = differ
#   tail        rows of S after M0 imported into N (idempotent); gate inserted + skipped = exported
#   verify      every S row of the last WINDOW_DAYS days is on N (missing = 0)
#   rollback    rows of N after M0 imported into S, then MOVED is removed
#   freeze      there is no write freeze here: prints why and exits 2
#
# Environment: TARGET (default root@162.55.187.39), SSH_KEY (default /root/.ssh/superpixel_migration),
# REPO and TARGET_REPO (default /var/www/superpixel), M0_FILE (default /root/superpixel-migration.M0),
# MOVED (default /root/superpixel-migration.MOVED), WINDOW_DAYS (29), MIN_MEM_MB (300),
# FORCE=1 (sync again after M0 or MOVED, copy-env over a different file).
# Secrets are never printed: .env is compared and reported by sha256 only.
set -euo pipefail

TARGET=${TARGET:-root@162.55.187.39}
SSH_KEY=${SSH_KEY:-/root/.ssh/superpixel_migration}
REPO=${REPO:-/var/www/superpixel}
TARGET_REPO=${TARGET_REPO:-/var/www/superpixel}
CONTAINER=${CONTAINER:-superpixel-log}
TARGET_CONTAINER=${TARGET_CONTAINER:-superpixel-log}
# Named as docker compose names it (project "server", volume key "superpixel_data"), with its labels,
# so the first "compose up" on N adopts the volume sync created.
TARGET_VOLUME=${TARGET_VOLUME:-server_superpixel_data}
VOLUME_LABELS=${VOLUME_LABELS:---label com.docker.compose.project=server --label com.docker.compose.volume=superpixel_data}
PY_IMAGE=${PY_IMAGE:-python:3.12-alpine}
APP_UID=10001
M0_FILE=${M0_FILE:-/root/superpixel-migration.M0}
MOVED=${MOVED:-/root/superpixel-migration.MOVED}
WINDOW_DAYS=${WINDOW_DAYS:-29}
MIN_MEM_MB=${MIN_MEM_MB:-300}
# Host opt-in lines of N (server/.env). They are not part of the shared env and not compared.
HOST_KEYS='SUPERPIXEL_ORIGIN|SUPERPIXEL_CADDY_NET|BUILD_SLICE|SUPERPIXEL_COMPOSE_EXTRA'
TARGET_ENV_LINES=${TARGET_ENV_LINES:-"SUPERPIXEL_ORIGIN=nbg1-2
SUPERPIXEL_CADDY_NET=portals
BUILD_SLICE=build.slice
SUPERPIXEL_COMPOSE_EXTRA=docker-compose.nbg1-2.yml"}
SEED=/tmp/superpixel-migration-seed.db
SSH=(ssh -i "$SSH_KEY" -o BatchMode=yes -o StrictHostKeyChecking=accept-new)

log () { echo "[$(date '+%T')] $*"; }
die () { echo "STOP: $*" >&2; exit 1; }
remote () { "${SSH[@]}" "$TARGET" "$@"; }
# Run a shell snippet on one side: on local|target 'snippet'. Stdin goes through.
on () { if [ "$1" = local ]; then bash -c "$2"; else remote "bash -c $(printf '%q' "$2")"; fi; }

repo_of () { if [ "$1" = local ]; then echo "$REPO"; else echo "$TARGET_REPO"; fi; }

# A JSON field of the one-line output of migrate.py (flat object, numbers, strings or null).
field () { sed -n "s/.*\"$1\": \([^,}]*\).*/\1/p" <<< "$2" | tr -d '"'; }

# Shell snippet that runs migrate.py with ARGS on a side. S: inside its running container. N: inside
# its container when it runs, otherwise in a throwaway container on the volume (before the first start).
py_snippet () {
  if [ "$1" = local ]; then
    echo "docker exec -i $CONTAINER python migrate.py $2"
    return
  fi
  echo "if [ \"\$(docker inspect -f '{{.State.Running}}' $TARGET_CONTAINER 2>/dev/null)\" = true ]; then
  exec docker exec -i $TARGET_CONTAINER python migrate.py $2
elif docker volume inspect $TARGET_VOLUME >/dev/null 2>&1; then
  exec docker run --rm -i --user $APP_UID:$APP_UID -v $TARGET_VOLUME:/data -v $TARGET_REPO/server/migrate.py:/app/migrate.py:ro -w /app $PY_IMAGE python migrate.py $2
else
  echo 'no $TARGET_CONTAINER and no volume $TARGET_VOLUME' >&2; exit 1
fi"
}
py () { on "$1" "$(py_snippet "$1" "$2")" < /dev/null; }  # no input
py_in () { on "$1" "$(py_snippet "$1" "$2")"; }          # rows on stdin

# Root shell on the N volume (file moves and ownership; the app user cannot chown).
volume_sh () { echo "docker run --rm -i -v $TARGET_VOLUME:/data $PY_IMAGE sh -c $(printf '%q' "$1")"; }

health () { on "$1" "docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' $2 2>/dev/null || echo missing"; }
running () { [ "$(on "$1" "docker inspect -f '{{.State.Running}}' $2 2>/dev/null || true")" = true ]; }

since () { date -u -d "-$WINDOW_DAYS days" +%Y-%m-%dT%H:%M:%SZ; }

read_m0 () {
  [ -f "$M0_FILE" ] || die "no $M0_FILE: run sync first"
  local m0
  m0=$(cat "$M0_FILE")
  [[ "$m0" =~ ^[0-9]+$ ]] || die "$M0_FILE does not hold an id"
  echo "$m0"
}

new_work () {
  WORK_DIR=$(mktemp -d)
  trap 'find "$WORK_DIR" -mindepth 1 -delete; rmdir "$WORK_DIR"' EXIT
}

# sha256 (12 chars) of server/.env without the host lines, or "missing".
env_common_hash () {
  on "$1" "f=$(repo_of "$1")/server/.env; if [ -f \$f ]; then awk '!/^($HOST_KEYS)=/' \$f | sha256sum | cut -c1-12; else echo missing; fi"
}

preflight () {
  remote true < /dev/null || die "no SSH to $TARGET with $SSH_KEY"
  local ok=1 a b mem
  log "target arch: $(on target 'uname -m' < /dev/null)"
  a=$(git -C "$REPO" rev-parse HEAD)
  b=$(on target "git -C $TARGET_REPO rev-parse HEAD" < /dev/null || echo none)
  if [ "$a" = "$b" ]; then log "commit: same (${a:0:12})"; else log "commit: DIFFERENT (${a:0:12} / ${b:0:12})"; ok=0; fi
  a=$(health local "$CONTAINER" < /dev/null); b=$(health target "$TARGET_CONTAINER" < /dev/null)
  log "health: local $a, target $b"
  [ "$a" = healthy ] && [ "$b" = healthy ] || ok=0
  mem=$(on target "awk '/MemAvailable/ {print int(\$2/1024)}' /proc/meminfo" < /dev/null)
  if [ "$mem" -ge "$MIN_MEM_MB" ]; then log "target RAM available: $mem MB"; else log "target RAM available: $mem MB, BELOW $MIN_MEM_MB"; ok=0; fi
  a=$(env_common_hash local < /dev/null); b=$(env_common_hash target < /dev/null)
  if [ "$a" = "$b" ] && [ "$a" != missing ]; then log "env: same ($a)"; else log "env: DIFFERENT ($a / $b)"; ok=0; fi
  if [ -f "$M0_FILE" ]; then counts || ok=0; fi
  [ "$ok" = 1 ] || die "preflight found differences (see above)"
  log "preflight OK"
}

copy_env () {
  local src=$REPO/server/.env dst=$TARGET_REPO/server/.env a b mode
  [ -f "$src" ] || die "no $src here"
  on target "test -d $TARGET_REPO/server" < /dev/null || die "no checkout $TARGET_REPO on $TARGET"
  new_work
  (umask 077; { awk "!/^($HOST_KEYS)=/" "$src"; printf '%s\n' "$TARGET_ENV_LINES"; } > "$WORK_DIR/env")
  if on target "test -f $dst" < /dev/null; then
    if [ "$(sha256sum < "$WORK_DIR/env")" = "$(on target "sha256sum < $dst" < /dev/null)" ]; then
      log "env on $TARGET is already the same (sha256 $(sha256sum < "$WORK_DIR/env" | cut -c1-12))"
      return 0
    fi
    [ "${FORCE:-0}" = 1 ] || die "$TARGET has a different $dst (FORCE=1 replaces it, the old one is kept as .env.before-move)"
    on target "cp -p $dst $dst.before-move" < /dev/null
  fi
  on target "umask 077 && cat > $dst.part && chmod 600 $dst.part && mv $dst.part $dst" < "$WORK_DIR/env"
  a=$(env_common_hash local < /dev/null); b=$(env_common_hash target < /dev/null)
  mode=$(on target "stat -c %a $dst" < /dev/null)
  log "env copied: shared part sha256 $a here, $b on target; mode $mode; host lines: $(printf '%s' "$TARGET_ENV_LINES" | cut -d= -f1 | tr '\n' ' ')"
  if [ "$a" != "$b" ] || [ "$mode" != 600 ]; then die "env on $TARGET differs after the copy"; fi
}

sync () {
  if [ -f "$MOVED" ] && [ "${FORCE:-0}" != 1 ]; then die "the service was moved already ($MOVED): this would overwrite newer rows on N"; fi
  if [ -f "$M0_FILE" ] && [ "${FORCE:-0}" != 1 ]; then die "sync ran already (M0 in $M0_FILE); FORCE=1 replaces every row on N with a fresh copy"; fi
  remote true < /dev/null || die "no SSH to $TARGET with $SSH_KEY"
  running local "$CONTAINER" < /dev/null || die "$CONTAINER is not running here"
  local snap m0 got rc
  snap=$(docker exec "$CONTAINER" python migrate.py snapshot "$SEED" < /dev/null) || die "snapshot on S failed"
  m0=$(field max_id "$snap"); [ "$m0" != null ] || m0=0
  log "snapshot S: $snap"
  on target "docker volume inspect $TARGET_VOLUME >/dev/null 2>&1 || docker volume create $VOLUME_LABELS $TARGET_VOLUME >/dev/null" < /dev/null
  # The volume may be new and filled before the first container start, when docker would copy the
  # image's /data ownership: chown here, the app runs as uid $APP_UID.
  docker exec "$CONTAINER" cat "$SEED" | gzip -1 | on target "gunzip | $(volume_sh "cat > /data/.logs.db.seed.part && chown $APP_UID:$APP_UID /data /data/.logs.db.seed.part && mv /data/.logs.db.seed.part /data/logs.db.seed")" \
    || die "copy of the snapshot to N failed"
  docker exec "$CONTAINER" rm -f "$SEED"
  got=$(py target "stats --db /data/logs.db.seed")
  [ "$got" = "$snap" ] || die "the copy on N differs from the snapshot ($got)"
  # Swap. No database yet (first start still to come): hard link, which fails when the app created one
  # meanwhile. Otherwise the backup API replaces the content in place, also under the running app.
  rc=0
  on target "$(volume_sh "if [ -e /data/logs.db ]; then exit 3; fi; if [ -e /data/logs.db-wal ] || [ -e /data/logs.db-shm ]; then exit 4; fi; ln /data/logs.db.seed /data/logs.db || exit 3")" < /dev/null || rc=$?
  case "$rc" in
    0) log "swap: first database on N" ;;
    3) py target "restore /data/logs.db.seed" > /dev/null || die "restore on N failed"; log "swap: replaced in place" ;;
    4) die "N has logs.db-wal or -shm without logs.db: check the volume $TARGET_VOLUME" ;;
    *) die "swap on N failed ($rc)" ;;
  esac
  on target "$(volume_sh "rm -f /data/logs.db.seed")" < /dev/null
  got=$(py target "stats --max-id $m0")
  [ "$got" = "$snap" ] || die "N after the swap differs from the snapshot ($got)"
  (umask 077; echo "$m0" > "$M0_FILE.part" && mv "$M0_FILE.part" "$M0_FILE")
  log "sync OK: N has the snapshot of S, M0=$m0 in $M0_FILE"
}

counts () {
  local m0 s a b
  m0=$(read_m0); s=$(since)
  a=$(py local "stats --max-id $m0 --since $s"); b=$(py target "stats --max-id $m0 --since $s")
  log "up to M0=$m0 since $s: local $a"
  log "up to M0=$m0 since $s: target $b"
  log "after M0: local $(field count "$(py local "stats --after-id $m0")") rows, target $(field count "$(py target "stats --after-id $m0")") rows"
  log "all: local $(py local stats), target $(py target stats)"
  if [ "$a" = "$b" ]; then log "counts: same"; return 0; fi
  log "counts: DIFFERENT"
  return 1
}

# Rows of FROM after M0 imported into TO; gate inserted + skipped = exported.
merge () {
  local from=$1 to=$2 m0 n got ins skip
  m0=$(read_m0)
  new_work
  py "$from" "export --after-id $m0" > "$WORK_DIR/rows.jsonl"
  n=$(wc -l < "$WORK_DIR/rows.jsonl")
  got=$(py_in "$to" import < "$WORK_DIR/rows.jsonl")
  ins=$(field inserted "$got"); skip=$(field skipped "$got")
  log "$from -> $to after M0=$m0: exported $n, inserted $ins, skipped $skip"
  [ $((ins + skip)) = "$n" ] || die "inserted + skipped is not the number of exported rows"
}

verify () {
  local s n got
  s=$(since)
  new_work
  py local "export --since $s" > "$WORK_DIR/rows.jsonl"
  n=$(wc -l < "$WORK_DIR/rows.jsonl")
  got=$(py_in target missing < "$WORK_DIR/rows.jsonl")
  log "verify since $s: S rows $n, N $got"
  if [ "$(field input "$got")" != "$n" ] || [ "$(field missing "$got")" != 0 ]; then
    die "verify: N misses rows of S"
  fi
  log "verify OK: missing 0"
}

freeze () {
  cat <<'EOF'
No write freeze for superpixel.run. The extension (background/remote-log.js) sends a batch once and
drops it on any answer other than 2xx, without a retry: a 503 during a freeze would lose those rows.
Writes only append rows, so both origins take writes during the switch, and the rows S got after M0
are merged into N by their canonical tuple: migrate.sh tail, then migrate.sh verify.
EOF
  exit 2
}

main () {
  local cmd=${1:-}
  case "$cmd" in
    preflight) preflight ;;
    copy-env) copy_env ;;
    sync) sync ;;
    counts) counts ;;
    tail) merge local target ;;
    verify) verify ;;
    rollback)
      running local "$CONTAINER" < /dev/null || die "$CONTAINER is not running here: docker start $CONTAINER first"
      merge target local
      rm -f "$MOVED"
      log "READY: switch superpixel.run and www in Cloudflare back to this server"
      ;;
    freeze) freeze ;;
    *) sed -n '2,23p' "${BASH_SOURCE[0]}"; exit 2 ;;
  esac
}

# Sourced (tests/deploy/migrate-test.sh): only the functions, no command.
if [[ "${BASH_SOURCE[0]}" != "$0" ]]; then return 0; fi
main "$@"
