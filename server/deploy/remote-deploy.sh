#!/usr/bin/env bash
# Pull-based deploy, runs on the prod box as root.
# Triggered every 2 minutes by the systemd timer superpixel-deploy.timer
# (service: superpixel-deploy.service); it may also be run by hand.
# It fetches origin/master, and rebuilds the container only when server/ changed
# or the container is not running and healthy.
#
# Host settings in server/.env (or the environment of the run), empty on the main box, which therefore
# deploys exactly as before:
#   SUPERPIXEL_COMPOSE_EXTRA  extra compose file in server/ (nbg1-2: docker-compose.nbg1-2.yml)
#   BUILD_SLICE               build the image with docker build --cgroup-parent=<slice> (compose has
#                             no cgroup parent for builds), then compose up --no-build
# .git/indexnow-off skips IndexNow (a new server before the switch). When /etc/portal-backup.d exists,
# the backup hook is linked there as superpixel.sh.
#
# Everything lives in main() so bash parses the whole script before running it;
# git reset below may rewrite this very file mid-run.
set -euo pipefail

main() {
    local repo=/var/www/superpixel
    local container=superpixel-log

    cd "$repo"
    git fetch --quiet origin master

    local old new
    old=$(git rev-parse HEAD)
    new=$(git rev-parse origin/master)

    container_status() {
        docker inspect -f '{{if .State.Running}}{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}{{else}}stopped{{end}}' "$container" 2>/dev/null || echo missing
    }

    # Tell search engines (IndexNow) about the sitemap URLs, once per version of server/site.
    # Also called from the early exits: the run that first ships this function still executes the
    # previous script, so the next timer tick catches up. One attempt, never fails the deploy.
    notify_indexnow() {
        local marker="$repo/.git/indexnow-site" site
        if [ -e "$repo/.git/indexnow-off" ]; then
            return 0
        fi
        site=$(git -C "$repo" rev-parse HEAD:server/site) || return 0
        if [ "$(cat "$marker" 2>/dev/null)" = "$site" ]; then
            return 0
        fi
        echo "$site" > "$marker" || return 0
        timeout 60 docker exec "$container" python indexnow.py || echo "WARN: IndexNow submit failed" >&2
    }

    if [ "$old" = "$new" ] && [ "$(container_status)" = "healthy" ]; then
        notify_indexnow
        exit 0
    fi

    git reset --hard origin/master

    if [ "$old" != "$new" ] && git diff --quiet "$old" "$new" -- server/ && [ "$(container_status)" = "healthy" ]; then
        echo "no server changes"
        notify_indexnow
        exit 0
    fi

    cd server
    if [ ! -f .env ]; then
        echo "ERROR: $repo/server/.env is missing. Create it from .env.example (chmod 600) and deploy again." >&2
        exit 1
    fi

    if [ -d /etc/portal-backup.d ]; then
        ln -sfn "$repo/server/deploy/backup-hook.sh" /etc/portal-backup.d/superpixel.sh
    fi

    # A host setting: the run's environment first, else the last KEY= line of .env (read, never sourced).
    host_setting() {
        local value=${!1:-}
        if [ -z "$value" ]; then
            value=$(grep -E "^$1=" .env | tail -n 1 | cut -d= -f2- || true)
        fi
        echo "$value"
    }

    local compose=(docker compose -f docker-compose.yml -f docker-compose.prod.yml)
    local extra slice
    extra=$(host_setting SUPERPIXEL_COMPOSE_EXTRA)
    if [ -n "$extra" ]; then
        if ! [[ "$extra" =~ ^[A-Za-z0-9._-]+\.yml$ ]] || [ ! -f "$extra" ]; then
            echo "ERROR: SUPERPIXEL_COMPOSE_EXTRA=$extra is no compose file in server/" >&2
            exit 1
        fi
        compose+=(-f "$extra")
    fi
    slice=$(host_setting BUILD_SLICE)
    if [ -n "$slice" ]; then
        if ! [[ "$slice" =~ ^[A-Za-z0-9_.@-]+\.slice$ ]]; then
            echo "ERROR: BUILD_SLICE=$slice is no systemd slice name" >&2
            exit 1
        fi
        local image
        image=$("${compose[@]}" config --images)
        DOCKER_BUILDKIT=1 docker build --cgroup-parent="$slice" -t "$image" .
        "${compose[@]}" up -d --no-build
    else
        "${compose[@]}" up -d --build
    fi

    local status=unknown
    for _ in $(seq 1 15); do
        status=$(docker inspect -f '{{if .State.Health}}{{.State.Health.Status}}{{else}}none{{end}}' "$container" 2>/dev/null || echo missing)
        if [ "$status" = "healthy" ]; then
            break
        fi
        sleep 2
    done

    echo "$container health: $status"

    if [ "$status" != "healthy" ]; then
        docker logs --tail 50 "$container" >&2 || true
        exit 1
    fi
    echo "deployed $(git rev-parse --short HEAD)"
    notify_indexnow
}

main
exit 0
