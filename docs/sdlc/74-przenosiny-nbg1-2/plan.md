# Plan: przenosiny superpixel.run z głównego boxa na nbg1-2 (ARM64) bez przestoju (#74)

Spec: [spec.md](spec.md) (inwentarz, różnice wobec 7native, scalanie danych).

## Pliki

| Plik | Zmiana |
|---|---|
| `server/migrate.py` | nowy: `snapshot`, `stats`, `export`, `import`, `missing` (stdlib) |
| `server/test_migrate.py` | nowy: testy `migrate.py` na plikach SQLite w katalogu tymczasowym |
| `server/app.py` | nagłówek `X-Superpixel-Origin` na `/healthz` z env `SUPERPIXEL_ORIGIN`; `after_id` w `GET /v1/logs` |
| `server/test_app.py` | testy obu dodatków (data provider: z env i bez) |
| `server/triage.py`, `server/test_triage.py` | tryb `--url` (API, token z env, stronicowanie `after_id`) |
| `server/Dockerfile` | `COPY` także `migrate.py` |
| `server/docker-compose.prod.yml` | sieć `${SUPERPIXEL_CADDY_NET:-zoyeai_sail}` |
| `server/docker-compose.nbg1-2.yml` | nowy: `mem_limit` 128 MB, włączany tylko przez `SUPERPIXEL_COMPOSE_EXTRA` |
| `server/.env.example` | `SUPERPIXEL_ORIGIN`, `SUPERPIXEL_CADDY_NET` z opisem |
| `server/deploy/remote-deploy.sh` | build z `--cgroup-parent=$BUILD_SLICE`, gdy ustawione; plik compose z `SUPERPIXEL_COMPOSE_EXTRA`; `.git/indexnow-off`; hook backupu, gdy jest `/etc/portal-backup.d` |
| `server/deploy/migrate.sh` | nowy, na S jako root: `preflight`, `copy-env`, `sync`, `counts`, `tail`, `verify`, `freeze` (kod 2), `rollback` |
| `tests/deploy/migrate-test.sh` | nowy: `migrate.sh` na dwóch lokalnych kontenerach (jak 7native) |
| `server/deploy/probe.sh` | nowy: sonda co 1 s z podsumowaniem (statusy, origin, błędy) |
| `server/deploy/backup-hook.sh` | nowy: hook `portal-backup` na N |
| `server/README.md` | Deploy i One-time setup dla N, czytanie logów przez `triage.py --url` |
| `video/render.sh`, `video/export-web.sh`, `store/render.sh` | host i katalogi przez zmienne, domyślnie `mac-agents` |
| base_portal_wp PR #174 (draft) | blok `superpixel.run` w `deploy/servers/caddy/nbg1-2.Caddyfile`; merge dopiero po kopii certyfikatu (krok 6) |

## Kroki w repo

- [x] 1. Testy, które dziś padają: `test_migrate.py` (kopia spójna, `stats` równe po kopii, `export`
      po `M0`, `import` idempotentny, `missing` = 0 po imporcie i > 0 przed), `test_app.py`
      (nagłówek originu, `after_id`), `test_triage.py` (`--url` na atrapie HTTP z dwiema stronami).
- [x] 2. Kod wg tabeli. Wykonawca: subagent Opus [opus: migracja danych prod], effort high
      [effort: migracja danych prod bez utraty wierszy]; brief wskazuje intent, spec i ten plan.
- [x] 3. Testy przez `heavy` (sekcja Testy), review diffu względem spec. PR zostaje draftem: plan
      zatwierdza orkiestrator przenosin, on robi merge w kroku roota 1.
- [x] 4. Draft PR w base_portal_wp z blokiem Caddy: PiotrZapolski/base_portal_wp#174.

## Kroki roota (orkiestrator z dostępem root do S i N, w tej kolejności)

Każdy krok: bramka (warunek przejścia dalej) i wycofanie. Bramka nie przechodzi = stop, raport.
Do kroku 9 odwiedzający i wtyczka nie widzą żadnej zmiany. Start po 09:00 UTC (triage o 08:45
czyta S przez `docker exec`; krok 11 przestawia je tego samego dnia).

### 0. Stan wyjściowy (tylko odczyt)

```bash
# S
docker ps --filter name=superpixel-log --format '{{.Names}} {{.Image}} {{.Status}}'
docker exec superpixel-log python -c "import sqlite3;c=sqlite3.connect('/data/logs.db');print(c.execute('select count(*),max(id) from entries').fetchone())"
du -sh /opt/superpixel-store /opt/superpixel-video /opt/superpixel-e2e; ls /opt/superpixel-e2e | head
systemctl is-active superpixel-deploy.timer; crontab -l | grep -i superpixel; ls /etc/cron.d | grep -i superpixel
grep -rl superpixel /etc/systemd/system /etc/cron.d 2>/dev/null   # inne unity, kopie bazy
# N
uname -m; free -m; df -h /opt; docker network inspect portals -f '{{.Name}}'
systemctl cat build.slice | grep -E 'MemoryMax|CPUQuota'
cf-origin-lock status | head -n 5; systemctl is-active portal-backup.timer; ls -d /etc/portal-backup.d
docker stats --no-stream --format '{{.Name}} {{.MemUsage}}' | sort -k2 -h | tail -n 5
```

Cloudflare (strefa superpixel.run): rekordy A/AAAA apex i www, tryb SSL (Full / Full strict).
Host claude-runnera zadania OS id 3 (gdzie biegnie `docker exec superpixel-log`).

Bramka: S healthy, N `aarch64`, sieć `portals`, `build.slice` z `MemoryMax=1G`, `cf-origin-lock`
aktywny, katalog hooków jest, wolne RAM N co najmniej 300 MB. Wycofanie: nie dotyczy.

### 1. Merge tego PR (deploy na S)

Merge PR #75 (CI zielone). Timer S wdraża nowy obraz; nowe zmienne są opcjonalne, więc S działa
jak dziś. Na S do `server/.env` dopisać `SUPERPIXEL_ORIGIN=main` (plik nieśledzony),
`systemctl start superpixel-deploy`.

Bramka: `curl -sI https://superpixel.run/healthz` = 200 z `X-Superpixel-Origin: main`;
`docker exec superpixel-log python migrate.py stats` działa; obraz zbudowany bez `--cgroup-parent`.
Wycofanie: revert PR #75 (timer wdroży poprzedni commit).

### 2. Sonda (serwer agentów, przez całe przenosiny)

`server/deploy/probe.sh` w tle na serwerze agentów, zapis do pliku, stop przez plik stop.
Bramka: 0 błędów przez 5 min, origin 100% `main`. Wycofanie: plik stop.

### 3. Tymczasowy klucz SSH S -> N

Jak 7native krok 3: klucz `/root/.ssh/superpixel_migration`, wpis na N z
`from="65.108.140.190",no-agent-forwarding,no-port-forwarding,no-X11-forwarding`.
Bramka: S widzi `aarch64` przez ten klucz. Wycofanie: usunąć wpis i klucz.

### 4. Checkout i `.env` na N (bez startu kontenera)

```bash
# N
git clone https://github.com/PiotrZapolski/superpixel.git /var/www/superpixel
touch /var/www/superpixel/.git/indexnow-off
# S
/var/www/superpixel/server/deploy/migrate.sh copy-env
#   dopisuje na N: SUPERPIXEL_ORIGIN=nbg1-2, SUPERPIXEL_CADDY_NET=portals,
#   BUILD_SLICE=build.slice, SUPERPIXEL_COMPOSE_EXTRA=docker-compose.nbg1-2.yml
```

Bramka: skrót sha256 wspólnej części `.env` równy na S i N, na N `stat -c '%a' server/.env` = 600.
Wycofanie: na N usunąć `/var/www/superpixel`.

### 5. Kopia danych i pierwszy start na N

```bash
# S
/var/www/superpixel/server/deploy/migrate.sh sync      # snapshot S, podmiana bazy N, zapis M0
# N
ln -sf /var/www/superpixel/server/deploy/superpixel-deploy.{service,timer} /etc/systemd/system/
systemctl daemon-reload && systemctl start superpixel-deploy   # build arm64 pod build.slice, start
systemctl enable --now superpixel-deploy.timer                  # stan "both": deployują S i N
# S
/var/www/superpixel/server/deploy/migrate.sh preflight   # ten sam commit, N healthy, counts kopii = S do M0
```

Bramka: `preflight OK`, `M0` w `/root/superpixel-migration.M0`, na N kontener healthy,
`docker inspect -f '{{.HostConfig.Memory}}' superpixel-log` = 134217728, w czasie builda
`systemd-cgls /build.slice` pokazuje build, `/etc/portal-backup.d/superpixel.sh` istnieje.
Wycofanie: na N `systemctl disable --now superpixel-deploy.timer`, `docker rm -f superpixel-log`,
`docker volume rm server_superpixel_data`.

### 6. Certyfikat i Caddy na N

Kopia `certificates/<wystawca>/superpixel.run` (i www, jeśli jest) z kontenera Caddy S do `caddy`
na N, jak 7native krok 8. Dopiero potem merge base_portal_wp#174 (job `deploy-servers` stosuje
Caddyfile z walidacją).

Bramka na N: `curl -s --resolve superpixel.run:443:127.0.0.1 -D- https://superpixel.run/healthz`
= 200, `X-Superpixel-Origin: nbg1-2`, certyfikat ważny (nie wystawiony na nowo). Wycofanie: revert
base_portal_wp#174.

### 7. Próba generalna na N

```bash
# N (klucz ingest i token z server/.env, bez wypisywania)
R='--resolve superpixel.run:443:127.0.0.1'
curl -s $R -o /dev/null -w '%{http_code}\n' https://superpixel.run/
curl -s $R -o /dev/null -w '%{http_code}\n' -X POST https://superpixel.run/v1/logs \
  -H "X-Superpixel-Key: $SUPERPIXEL_INGEST_KEY" -H 'Content-Type: application/json' \
  -d '{"install":"migration-rehearsal","version":"0","scan":null,"entries":[{"t":"2026-12-16T00:00:00Z","level":"info","src":"migration","msg":"rehearsal"}]}'
curl -s $R -H "Authorization: Bearer $SUPERPIXEL_READ_TOKEN" 'https://superpixel.run/v1/logs?limit=5' | grep -c migration-rehearsal
# S
/var/www/superpixel/server/deploy/migrate.sh counts
/var/www/superpixel/server/deploy/migrate.sh tail && /var/www/superpixel/server/deploy/migrate.sh verify
FORCE=1 /var/www/superpixel/server/deploy/migrate.sh sync    # świeża kopia, wiersze próby znikają
```

Bramka: strona 200, zapis 204, wiersz próby w odczycie, `tail` i `verify` przechodzą, po ponownym
`sync` na N zero wierszy `migration-rehearsal`, sonda nadal 0 błędów. Wycofanie: nie dotyczy (N
nie dostaje jeszcze ruchu).

### 8. Ostatni preflight

`migrate.sh preflight` jeszcze raz (commit mógł się zmienić), wolne RAM N co najmniej 300 MB.

### 9. Origin w Cloudflare

A `superpixel.run` i A `www` (proxied zostaje) z 65.108.140.190 na 162.55.187.39; AAAA z IPv6 S,
jeśli są: na IPv6 N albo usunąć.

Bramka (sonda): w ciągu 2 min udział `main` spada do 0, `nbg1-2` 100%, `errors 0`. Wycofanie:
rekordy z powrotem na S (S nadal pracuje), potem `migrate.sh rollback` (wiersze N po `M0` na S).

### 10. Dociągnięcie ogona

Po 15 min bez nowych wierszy na S (`migrate.sh counts`, max id S stały):

```bash
# S
/var/www/superpixel/server/deploy/migrate.sh tail     # export --after-id M0 na S, import na N
/var/www/superpixel/server/deploy/migrate.sh verify   # missing na N = 0 dla wierszy S z 29 dni
```

Bramka: `inserted + skipped = exported`, `verify: missing 0`. Wycofanie: `tail` jest idempotentny,
powtórzyć; rozjazd bez przyczyny = stop, S zostaje nietknięty.

### 11. Wyłączenie S (stan "only") i domknięcie

```bash
# S
systemctl disable --now superpixel-deploy.timer
docker update --restart=no superpixel-log && docker stop -t 30 superpixel-log
touch /root/superpixel-migration.MOVED          # sync odmawia bez FORCE=1
# N
rm /var/www/superpixel/.git/indexnow-off
/usr/local/sbin/portal-backup && restic snapshots --tag files --latest 1
```

Materiał roboczy (spec, inwentarz): `superpixel-store` i `superpixel-video` przez rsync na
`mac-agents:~/superpixel/` (rendery tylko na starym Macu), `superpixel-e2e` jako `tar.gz` na
Storage Box; sha256 po obu stronach. Z S nic nie znika do kroku 12.

Zadanie OS id 3: krok 1 promptu na `python3 server/triage.py --url https://superpixel.run --hours 26`,
sekret `SUPERPIXEL_READ_TOKEN`, w `allowed_tools` `Bash(python3 server/triage.py:*)` zamiast
`docker exec superpixel-log`. Skill `hertzner` (inwentarz): superpixel na N. Sonda stop, wynik do
issue #74.

Bramka: sonda `errors 0` przez całe okno, restic ma `backup.db` i `server/.env`, ręczny przebieg
zadania 3 kończy się raportem z oknem 26 h, sumy archiwów równe. Wycofanie: `docker start
superpixel-log` na S, krok 9 wstecz, `migrate.sh rollback`.

### 12. Po 2026-12-23

Test odtworzenia `backup.db` z restic N (liczba wierszy równa `counts`), potem na S: usunięcie
kontenera, wolumenu `server_superpixel_data`, `/var/www/superpixel`, unitów timera, bloku Caddy
superpixel w configu S, klucza migracji, katalogów `/opt/superpixel-*`. Issue zamknięte razem z flagą.

## Testy

- `heavy python3 -m unittest discover -s server -p 'test_*.py' -v` (job `server` w CI).
- `heavy docker run --rm -v "$PWD":/w -w /w koalaman/shellcheck:v0.10.0 -x server/deploy/*.sh tests/deploy/*.sh`
- Build arm64: job CI `server-image-arm64` na `ubuntu-24.04-arm` (build, `/healthz` z nagłówkiem
  originu, `migrate.py stats`); `heavy docker build --platform linux/arm64` na S pada (`exec format
  error`, brak qemu).
- `heavy bash tests/deploy/migrate-test.sh`: `sync`, `counts`, `tail`, `verify`, `rollback` na dwóch
  lokalnych kontenerach (SSH podmienione na lokalne wywołanie), także `sync` po `MOVED` bez `FORCE`.
- `actionlint .github/workflows/full-tests.yml`.

## Ryzyka

- Partia wtyczki zgubiona w przełączeniu: nie przez serwer (brak 503), tylko przez błąd sieci po
  stronie klienta, jak w każdej chwili. Wykrycie: sonda, `verify`.
- Cloudflare 526 przy braku certyfikatu na N: bramka kroku 6.
- Build arm64 zabity w `build.slice` (1 GB): deploy pada, działający kontener zostaje; obraz to
  python-alpine, build zajmuje kilkadziesiąt MB.
- RAM N (ok. 1,3 GB wolne): kontener ma 128 MB limitu, dziś zużywa ok. 6 MB.
- Rate limit po przenosinach liczony po odwiedzającym (`CF-Connecting-IP`), a nie po krawędzi CF:
  to poprawka, ale zmienia liczbę 429; sprawdzić w logach N dzień po.
- Triage pada 2026-12-17, jeśli krok 11 nie zostanie zrobiony przed 08:45 UTC.
- Wycofanie zawsze przez rekordy Cloudflare + `migrate.sh rollback` do kroku 12.

## Odstępstwa

Od metody 7native#75 (szczegóły i powody w spec, "Co różni się od 7native"):

1. Brak runnera `superpixel-nbg1-2` i zmiennej repo: repo publiczne, deploy przez timer pull na N;
   stany "both" i "only" to włączony i wyłączony timer S (kroki 5 i 11).
2. Brak zamrożenia zapisów: wtyczka nie ponawia, 503 = utrata; zamiast tego scalenie ogona po
   krotce kanonicznej (kroki 9 i 10). `migrate.sh freeze` to wypisuje i kończy się kodem 2.
3. Dane: kopia SQLite API backup i `counts` po wierszach kanonicznych zamiast zrzutu MySQL i sum
   tabel; brak plików do rsync.
4. Build poza compose (`docker build --cgroup-parent`), bo compose nie przekazuje `cgroup_parent`.
5. Próba generalna dochodzi jako osobny krok (7) z zapisem testowym i ponowną kopią.

Od tego planu po implementacji (review diffu, head 5acc52f):

1. Build arm64 sprawdza CI na runnerze `ubuntu-24.04-arm` (darmowy w repo publicznym), nie `heavy`:
   S to x86 bez qemu, a do starego Maca (arm64) sesja nie ma klucza SSH.
2. `migrate.py restore` podmienia bazę N w miejscu (API backup), także pod działającą aplikacją;
   `sync` odmawia już przy istniejącym pliku M0 (nie tylko po `MOVED`) bez `FORCE=1`.
3. `rollback` usuwa plik `MOVED`; `triage.py --url` kończy się kodem 1 przy błędzie API.
4. Cztery opcje hosta czytane najpierw ze środowiska, potem z ostatniej linii `server/.env`
   (bez `source`); hook kopii wypisuje też ścieżkę `server/.env` dla restic.
5. Skrypty renderu (`video/`, `store/`) domyślnie na `mac-agents`; stary układ na Hetznerze przez
   zmienne `HOST`, `REMOTE_DIR`, `VIDEO_DIR`, `RENDER_LIMITS`.
