# superpixel-log

A tiny log ingest service at https://superpixel.run. The Superpixel extension POSTs its debug log
warnings here, and the developer reads them back with a secret token. Python 3.12 stdlib only
(`http.server` + `sqlite3`), no dependencies. Data lives in SQLite at `/data/logs.db` on the
`superpixel_data` Docker volume.

## Keys

- `SUPERPIXEL_INGEST_KEY` is public by design. It ships in the open-source extension, so it only
  keeps out casual noise. Abuse is limited by the per-IP rate limit and the size limits.
- `SUPERPIXEL_READ_TOKEN` is secret. Anyone with it can read every log entry. If it is empty, all
  reads return 401.

## API

### `GET /healthz`

200 `ok` (text/plain). When `SUPERPIXEL_ORIGIN` is set, the response carries
`X-Superpixel-Origin: <value>`, so a probe can tell which box answered (during the move to nbg1-2).

### `POST /v1/logs`

Headers: `X-Superpixel-Key: <ingest key>`, `Content-Type: application/json`.

```json
{
  "install": "<random, per scan>",
  "version": "0.1.0",
  "scan": {"id": "<string>", "domain": "example.com"},
  "entries": [
    {"t": "<ISO time>", "level": "info|warn|error", "src": "bing", "msg": "..."}
  ]
}
```

`scan` may be `null`. `install` is required (non-empty) for compatibility, but it is not an install
id: the extension sends the scan id there, or a fresh random value for a batch outside a scan, so
nothing links batches to a user. Older builds sent a persistent random id; they delete it on start.

- Body at most 256 KiB, checked from `Content-Length` before reading (413).
- 1 to 500 entries (400 otherwise).
- Truncation: `msg` 1000 chars, `src` 40, `install` 64, `version` 20, `scan.domain` 253,
  `scan.id` 64, `t` 40. A `level` other than info, warn or error is stored as info.
- Missing or wrong key: 401. Bad JSON or shape: 400. Success: 204.
- Rate limit: 30 POSTs per rolling minute per client IP (first hop of `X-Forwarded-For`, which
  Caddy sets), in memory only: 429. The IP is never written to SQLite or the logs.
- `OPTIONS /v1/logs` answers 204 with `Access-Control-Allow-Origin: *`.

### `GET /v1/logs`

Header: `Authorization: Bearer <read token>`, otherwise 401.

Optional query params:

| param     | meaning                                              |
|-----------|------------------------------------------------------|
| `since`   | ISO time, returns rows with `received_at >= since`   |
| `level`   | minimum level: info < warn < error                   |
| `src`     | exact match                                          |
| `install` | exact match                                          |
| `domain`  | exact match on the scan domain                       |
| `limit`   | default 200, max 2000                                |
| `after_id`| integer, returns rows with `id > after_id` (paging)  |

Returns the latest `limit` matching rows, ordered oldest to newest. With `after_id` it returns the
first `limit` rows after that id instead (ascending), so a reader pages forward by passing the last
id it got. A non-integer `after_id` is 400.

```json
{"entries": [{"id": 1, "received_at": "2026-10-05T12:00:00.000Z", "install": "...",
  "version": "0.1.0", "scan_id": "...", "domain": "example.com",
  "t": "...", "level": "warn", "src": "bing", "msg": "..."}]}
```

`received_at` is server time in UTC. Anything else returns 404 `{"error":"not found"}`.

Retention: on insert, at most every 10 minutes, rows older than 30 days are deleted and only the
newest 200000 rows are kept.

No personal data: the service stores no client IP. The access log on stderr (`docker logs`) has
only the method, the path without query string and the status; never the IP, query strings or
headers. Public privacy policy: `/privacy/` and `/pl/privacy/` (files in `site/`).

## Reading logs

```sh
source ~/.superpixel.env
curl -s -H "Authorization: Bearer $SUPERPIXEL_READ_TOKEN" 'https://superpixel.run/v1/logs?level=warn&limit=100'
```

Triage digest (summary of repeated messages, adapter finish statuses per platform, raw entries per
scan; excludes install `claude-smoke`). From anywhere, over the API (token from the env, never
printed; pages with `after_id`; exit 1 when the API fails):

```sh
SUPERPIXEL_READ_TOKEN=... python3 server/triage.py --url https://superpixel.run --hours 26
```

On the box that runs the container: `docker exec superpixel-log python triage.py --hours 26`.

## Tests

`python -m unittest discover -s server -p 'test_*.py' -v` (runs in GitHub CI, job `server`).

## Deploy

Deploy = push to `master`. The prod box polls every 2 minutes (systemd timer
`superpixel-deploy.timer`, as root): `server/deploy/remote-deploy.sh` fetches `origin/master`, resets
to it, and rebuilds and restarts the container only when `server/` changed or the container is not
running and healthy. It then waits for the container to report healthy.

- IndexNow: after a healthy deploy the script runs `indexnow.py` in the container, which sends every
  `sitemap.xml` URL in one POST to `api.indexnow.org`. One attempt per version of `server/site/`
  (marker `.git/indexnow-site`); a failure only logs a warning. The HTTP status is in the journal.
  Send again by hand: `docker exec superpixel-log python indexnow.py`
  The file `.git/indexnow-off` turns this off (nbg1-2 before the switch).
- Backup hook: when `/etc/portal-backup.d` exists, the script links
  `/etc/portal-backup.d/superpixel.sh` to `server/deploy/backup-hook.sh`, which writes a consistent
  `backup.db` next to `logs.db` on the volume and prints the paths for restic (`backup.db`, `.env`).
- Logs: `journalctl -u superpixel-deploy -n 50`
- Manual deploy: `systemctl start superpixel-deploy`

Host settings, read from the environment first, then from `server/.env` (never sourced). All empty
on the main box, which keeps today's behaviour:

| key | effect |
|---|---|
| `SUPERPIXEL_ORIGIN` | value of `X-Superpixel-Origin` on `/healthz` (`main`, `nbg1-2`) |
| `SUPERPIXEL_CADDY_NET` | external network of the host's Caddy (default `zoyeai_sail`; nbg1-2: `portals`) |
| `BUILD_SLICE` | `*.slice`: the image is built with `docker build --cgroup-parent`, then `compose up --no-build` |
| `SUPERPIXEL_COMPOSE_EXTRA` | extra compose file in `server/` (nbg1-2: `docker-compose.nbg1-2.yml`, 128 MB RAM) |

### One-time server setup (as root on 65.108.140.190)

1. Clone the repo: `git clone https://github.com/PiotrZapolski/superpixel.git /var/www/superpixel`.
2. Create `server/.env` from `server/.env.example`, fill both values, `chmod 600 server/.env`.
3. Add `server/deploy/Caddyfile.snippet` to the shared Caddy config as described in
   `/root/SERVER.md` section 5, then reload Caddy. Point the `superpixel.run` and
   `www.superpixel.run` DNS A records at the box.
4. Install the timer:

   ```sh
   ln -sf /var/www/superpixel/server/deploy/superpixel-deploy.{service,timer} /etc/systemd/system/ && systemctl daemon-reload && systemctl enable --now superpixel-deploy.timer
   ```

5. First deploy: `systemctl start superpixel-deploy`.

### nbg1-2 (issue #74)

The second box (Hetzner nbg1-2, 162.55.187.39, aarch64) runs the same timer and script. The steps,
gates and rollback are in `docs/sdlc/74-przenosiny-nbg1-2/plan.md`; in short:

1. Clone into `/var/www/superpixel` and `touch .git/indexnow-off` (only the box that serves
   superpixel.run pings IndexNow; remove the file after the switch).
2. On the main box: `server/deploy/migrate.sh preflight`, then `copy-env` (copies `.env` with mode
   600 and adds the four host settings above; prints only sha256, never the values).
3. `migrate.sh sync` copies a consistent snapshot of the database to the nbg1-2 volume and writes the
   cutoff id M0 to `/root/superpixel-migration.M0`. Install and start the timer on nbg1-2.
4. Add the `superpixel.run` block to the nbg1-2 Caddy, switch DNS, watch with
   `server/deploy/probe.sh` (one request per second, summary of statuses, origins and errors).
5. `migrate.sh tail` merges rows the main box got after M0, `verify` checks nothing is missing,
   `counts` compares both sides.

`migrate.sh` commands (run as root on the main box; `TARGET`, `SSH_KEY` and the rest in its header):

| command | what it does |
|---|---|
| `preflight` | SSH, arch, git HEAD, health and free RAM on both boxes, `.env` hashes |
| `copy-env` | `.env` to nbg1-2 (refuses to overwrite a different one unless `FORCE=1`, which keeps `.env.before-move`) |
| `sync` | snapshot to nbg1-2, swapped in atomically (backup API into a live database); refuses after M0 or `MOVED` unless `FORCE=1`, which drops rows written on nbg1-2 |
| `counts` | rows up to M0 on both sides (count, max id, sha256 of canonical rows) |
| `tail` | rows after M0 from main to nbg1-2, duplicates skipped by the canonical tuple |
| `verify` | every row of the main box in the window is on nbg1-2 |
| `rollback` | rows after M0 from nbg1-2 back to main, removes `MOVED` |
| `freeze` | explains why there is no write freeze, exits 2 |

Test: `bash tests/deploy/migrate-test.sh` (two local containers stand in for both boxes).
