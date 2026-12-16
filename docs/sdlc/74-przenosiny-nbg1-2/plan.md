# Plan: przenosiny superpixel.run z głównego boxa na nbg1-2 (ARM64) bez przestoju (#74)

Spec: [spec.md](spec.md)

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
| `server/.env.example` | `SUPERPIXEL_ORIGIN`, `SUPERPIXEL_CADDY_NET` z opisem |
| `server/deploy/remote-deploy.sh` | `.git/indexnow-off`; instalacja hooka backupu, gdy jest `/etc/portal-backup.d` |
| `server/deploy/migrate.sh` | nowy, na S jako root: `preflight`, `copy-env`, `seed`, `tail`, `verify`, `rollback-tail` |
| `server/deploy/probe.sh` | nowy: sonda co 1 s z podsumowaniem (statusy, origin, błędy) |
| `server/deploy/backup-hook.sh` | nowy: hook `portal-backup` na N |
| `server/README.md` | sekcja Deploy i One-time setup dla N, czytanie logów przez `triage.py --url` |
| `video/render.sh`, `video/export-web.sh`, `store/render.sh` | host i katalogi renderów przez zmienne, domyślnie `mac-agents` |
| base_portal_wp (osobny draft PR) | blok `superpixel.run` w `deploy/servers/caddy/nbg1-2.Caddyfile` |

## Kroki w repo

- [ ] 1. Testy, które dziś padają: `test_migrate.py` (kopia spójna, `stats` równe po kopii, `export`
      po `M0`, `import` idempotentny, `missing` = 0 po imporcie i > 0 przed), `test_app.py`
      (nagłówek originu, `after_id`), `test_triage.py` (`--url` na atrapie HTTP z dwiema stronami).
- [ ] 2. Kod wg tabeli. Wykonawca: subagent Opus [opus: migracja danych prod], effort high
      [effort: migracja danych prod bez utraty wierszy]; brief wskazuje intent, spec i ten plan.
- [ ] 3. `python -m unittest discover -s server -p 'test_*.py' -v`, `shellcheck` skryptów
      deploy, `docker build --platform linux/arm64` przez `heavy`, review diffu, PR ready.
- [ ] 4. Draft PR w base_portal_wp z blokiem Caddy (merge dopiero w kroku roota 6).

## Kroki roota (orkiestrator z dostępem root do S i N, w tej kolejności)

Każdy krok: bramka (warunek przejścia dalej) i wycofanie. Bramka nie przechodzi = stop, raport.
Do kroku 8 odwiedzający i wtyczka nie widzą żadnej zmiany.

### 0. Stan wyjściowy (tylko odczyt)

```bash
# S
docker ps --filter name=superpixel-log --format '{{.Names}} {{.Status}}'
docker exec superpixel-log python -c "import sqlite3;c=sqlite3.connect('/data/logs.db');print(c.execute('select count(*),max(id) from entries').fetchone())"
du -sh /opt/superpixel-store /opt/superpixel-video /opt/superpixel-e2e; ls /opt/superpixel-e2e | head
systemctl is-active superpixel-deploy.timer
# gdzie biegnie zadanie OS id 3 (docker exec superpixel-log): host claude-runnera
# N
uname -m; free -m; df -h /opt; docker network inspect portals -f '{{.Name}}'
cf-origin-lock status | head -n 5; systemctl is-active portal-backup.timer; ls -d /etc/portal-backup.d
```

Plus w Cloudflare (strefa superpixel.run): rekordy A/AAAA apex i www, tryb SSL (Full / Full strict).

Bramka: S healthy, N `aarch64`, sieć `portals`, `cf-origin-lock` aktywny, katalog hooków jest.
Rekord AAAA z IPv6 S: do zmiany w kroku 8 razem z A. Wycofanie: nie dotyczy.

### 1. Merge tego PR (deploy na S)

Timer S wdraża nowy obraz (nowe pola są opcjonalne). Na S do `server/.env` dopisać
`SUPERPIXEL_ORIGIN=main` (plik nieśledzony), `systemctl start superpixel-deploy`.

Bramka: `curl -sI https://superpixel.run/healthz` = 200 z `X-Superpixel-Origin: main`;
`docker exec superpixel-log python migrate.py stats` działa. Wycofanie: revert PR.

### 2. Sonda (serwer agentów, przez całe przenosiny)

`server/deploy/probe.sh` w tle na serwerze agentów (zapis do pliku, stop przez plik stop).
Bramka: 0 błędów przez 5 min, origin 100% `main`.

### 3. Tymczasowy klucz SSH S -> N

Jak 7native krok 3, klucz `/root/.ssh/superpixel_migration`, wpis na N z
`from="65.108.140.190",no-agent-forwarding,no-port-forwarding,no-X11-forwarding`.
Bramka: S widzi `aarch64` przez ten klucz. Wycofanie: usunąć wpis i klucz.

### 4. Checkout, `.env` i timer na N (bez startu kontenera)

```bash
# N
git clone https://github.com/PiotrZapolski/superpixel.git /var/www/superpixel
touch /var/www/superpixel/.git/indexnow-off
# S
/var/www/superpixel/server/deploy/migrate.sh copy-env   # dopisuje SUPERPIXEL_ORIGIN=nbg1-2, SUPERPIXEL_CADDY_NET=portals
```

Bramka: skrót sha256 wspólnej części `.env` równy na S i N, na N `stat -c '%a' server/.env` = 600.
Wycofanie: na N usunąć `/var/www/superpixel`.

### 5. Kopia danych i pierwszy start na N

```bash
# S
/var/www/superpixel/server/deploy/migrate.sh seed    # snapshot S, kopia do wolumenu N, zapis M0
# N
ln -sf /var/www/superpixel/server/deploy/superpixel-deploy.{service,timer} /etc/systemd/system/
systemctl daemon-reload && systemctl start superpixel-deploy   # build arm64 i start
systemctl enable --now superpixel-deploy.timer
# S
/var/www/superpixel/server/deploy/migrate.sh preflight   # ten sam commit, N healthy, stats kopii = S do M0
```

Bramka: `preflight OK`, `M0` zapisane w `/root/superpixel-migration.M0`, `docker ps` na N healthy,
`/etc/portal-backup.d/superpixel.sh` istnieje. Wycofanie: na N `systemctl disable --now
superpixel-deploy.timer`, `docker rm -f superpixel-log`, `docker volume rm server_superpixel_data`.

### 6. Certyfikaty i Caddy na N

Kopia `certificates/<wystawca>/superpixel.run` (i www, jeśli jest) z kontenera Caddy S do `caddy`
na N, jak 7native krok 8. Potem merge draft PR base_portal_wp (job `deploy-servers` stosuje
Caddyfile z walidacją).

Bramka na N: `curl -s --resolve superpixel.run:443:127.0.0.1 -D- https://superpixel.run/healthz`
= 200, `X-Superpixel-Origin: nbg1-2`, certyfikat ważny; `POST /v1/logs` z kluczem ingest i
`install: claude-smoke` = 204. Wycofanie: revert PR base_portal_wp.

### 7. Ostatni preflight

`migrate.sh preflight` jeszcze raz (commit mógł się zmienić). Sonda: 0 błędów.

### 8. Origin w Cloudflare

A `superpixel.run` i A `www` (proxied zostaje) z 65.108.140.190 na 162.55.187.39; AAAA z IPv6 S,
jeśli są: na IPv6 N albo usunąć.

Bramka (sonda): w ciągu 2 min udział `main` spada do 0, `nbg1-2` 100%, `errors 0`. Wycofanie:
rekordy z powrotem na S (S nadal pracuje), potem `migrate.sh rollback-tail` (wiersze N po `M0`
na S).

### 9. Dociągnięcie ogona

Po 15 min bez nowych wierszy na S (`migrate.py stats` na S, max id stały):

```bash
# S
/var/www/superpixel/server/deploy/migrate.sh tail     # export --after-id M0 na S, import na N
/var/www/superpixel/server/deploy/migrate.sh verify   # missing na N = 0 dla wierszy S z 29 dni
```

Bramka: `inserted + skipped = exported`, `verify: missing 0`. Wycofanie: `tail` jest idempotentny,
powtórzyć; rozjazd bez przyczyny = stop, S zostaje nietknięty.

### 10. Wyłączenie S i domknięcie

```bash
# S
systemctl disable --now superpixel-deploy.timer
docker update --restart=no superpixel-log && docker stop -t 30 superpixel-log
tar -C /opt -czf /root/superpixel-opt-2026-12.tgz superpixel-store superpixel-video superpixel-e2e
# kopia archiwum na mac-agents (~/archive/), sha256 równe po obu stronach
# N
rm /var/www/superpixel/.git/indexnow-off
/usr/local/sbin/portal-backup && restic snapshots --tag files --latest 1
```

Zadanie OS id 3: krok 1 promptu na `python3 server/triage.py --url https://superpixel.run --hours 26`,
sekret `SUPERPIXEL_READ_TOKEN`, w `allowed_tools` `Bash(python3 server/triage.py:*)` zamiast
`docker exec superpixel-log`. Skill `hertzner` (inwentarz): superpixel na N.
Sonda stop, wynik do issue.

Bramka: sonda `errors 0` przez całe okno, restic ma `backup.db` i `server/.env`, ręczny przebieg
zadania 3 kończy się raportem z oknem 26 h. Wycofanie: `docker start superpixel-log` na S, krok 8
wstecz, `rollback-tail`.

### 11. Po 2026-12-23

Test odtworzenia `backup.db` z restic N (liczba wierszy równa `stats`), potem na S: usunięcie
kontenera, wolumenu `server_superpixel_data`, `/var/www/superpixel`, unitów timera, bloku Caddy
superpixel w configu S, klucza migracji, katalogów `/opt/superpixel-*` (archiwum na mac-agents
zostaje). Issue zamknięte razem z flagą.

## Testy

- `python -m unittest discover -s server -p 'test_*.py' -v` (job `server` w CI).
- `heavy docker run --rm -v "$PWD":/w -w /w koalaman/shellcheck:v0.10.0 -x server/deploy/*.sh`
- `heavy docker build --platform linux/arm64 -t superpixel-log:arm64-test server`
- Próba `migrate.sh seed/tail/verify` na dwóch lokalnych kontenerach (dwa wolumeny, `SSH` podmienione
  na lokalny `sh -c`), wynik w sekcji Weryfikacja.

## Ryzyka

- Partia wtyczki zgubiona w przełączeniu: nie przez serwer (brak 503), tylko przez błąd sieci po
  stronie klienta, jak w każdej chwili. Wykrycie: sonda, `verify`.
- Cloudflare 526 przy braku certyfikatu na N: bramka kroku 6 (certyfikat z S przed przełączeniem).
- Rate limit po przenosinach liczony inaczej (po odwiedzającym zamiast po krawędzi CF): to poprawka,
  ale zmienia liczbę 429; sprawdzić w logach N dzień po.
- Zadanie triage pada 2026-12-17, jeśli krok 10 nie zostanie zrobiony przed 08:45 UTC: przenosiny
  zaczynamy po 09:00 albo krok 10 tego samego dnia.
- Wycofanie zawsze przez rekordy Cloudflare + `rollback-tail` do kroku 11.

## Odstępstwa

Uzupełniane po implementacji.
