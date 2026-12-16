# Spec: przenosiny superpixel.run z głównego boxa na nbg1-2 (ARM64) bez przestoju (#74)

Intent: [intent.md](intent.md)

Oznaczenia: **S** = stary serwer (główny box, 65.108.140.190), **N** = nbg1-2 (162.55.187.39, arm64).

## Zachowanie

Po przenosinach: Cloudflare (proxied) kieruje superpixel.run i www na N. Caddy N (`/opt/caddy/Caddyfile`
z base_portal_wp, sieć `portals`) przekazuje ruch do kontenera `superpixel-log` z tego samego obrazu co
dziś (python:3.12-alpine, multi-arch, build natywnie na N). Dane w SQLite na wolumenie
`server_superpixel_data` na N. Deploy: timer `superpixel-deploy.timer` na N (jak dziś na S), S nie
deployuje. Zachowanie API i strony bez zmian.

### Inwentarz (z repo; czego repo nie mówi, sprawdza krok roota 0)

| Rzecz | Dziś (S) | Po przenosinach |
|---|---|---|
| Usługa produkcyjna | kontener `superpixel-log` (`server/app.py`): strona superpixel.run (`server/site`), `POST /v1/logs` (log zdarzeń wtyczki), `GET /v1/logs` (odczyt z tokenem), `/healthz` | to samo na N, obraz arm64 |
| Blok Caddy | `server/deploy/Caddyfile.snippet` w Caddy S, sieć `zoyeai_sail` | blok w `nbg1-2.Caddyfile` (base_portal_wp PR #174), sieć `portals` |
| Deploy | `superpixel-deploy.timer` co 2 min, `remote-deploy.sh` (pull `master`, compose) | ten sam timer na N; na S wyłączony |
| Env | `server/.env`: klucz ingest (publiczny), token odczytu (sekret) | kopia `migrate.sh copy-env` (600, skrót sha256) + `SUPERPIXEL_ORIGIN`, `SUPERPIXEL_CADDY_NET`, `BUILD_SLICE`, `SUPERPIXEL_COMPOSE_EXTRA` |
| Crony, scheduler, worker | brak cronów i kolejek; retencja (30 dni, 200 000 wierszy) w procesie aplikacji, przy zapisie najwyżej co 10 min | tak samo; po przełączeniu działa tylko na stronie, która przyjmuje zapisy, S zatrzymany w kroku 10 |
| Poczta, webhooki | brak | brak |
| Integracje | IndexNow po deployu (`indexnow.py`); zadanie OS id 3 (triage, 08:45 UTC) przez `docker exec superpixel-log` | IndexNow tylko z N po przełączeniu (`.git/indexnow-off` do tego czasu); triage przez `triage.py --url` (HTTP, token) |
| Certyfikat | Let's Encrypt w Caddy S, Cloudflare proxied | kopia certyfikatu z Caddy S do Caddy N przed merge bloku |
| Kopie | brak kopii bazy w repo (do sprawdzenia w kroku 0) | restic `portal-backup` na N, hook `/etc/portal-backup.d/superpixel.sh` |
| Uptime | superpixel.run nie jest w uptime robocie OS | bez zmian (nowe alerty tylko na prośbę Piotra); sonda co 1 s w czasie przenosin |
| Materiał roboczy | `/opt/superpixel-store` (10 MB, grafiki sklepu), `/opt/superpixel-video` (0,9 GB, render wideo), `/opt/superpixel-e2e` (0,7 GB, wyniki e2e) | nie serwis: patrz niżej |

Materiał roboczy nie idzie na N (serwer portali, 25 GB wolne). Propozycja: `superpixel-store` i
`superpixel-video` przenieść na drugi host agentów (stary Mac, `mac-agents`): rendery i media robi
się tylko tam (reguła przydziału zasobów), a skrypty `video/` i `store/` dostają host przez zmienną.
`superpixel-e2e` to wyniki testów do odtworzenia: archiwum na Storage Box i usunięcie z S. Oba
archiwa z sumą sha256, usunięcie z S dopiero po 2026-12-23.

### Co różni się od 7native#75 i dlaczego

| Element 7native | Tutaj | Powód |
|---|---|---|
| Runner GitHub Actions na N (`7native-nbg1-2`), deploy włączany zmienną repo `DEPLOY_NBG1_2` (brak / both / only) | Timer pull na N (`remote-deploy.sh`); "both" = timer włączony na S i N, "only" = timer S wyłączony | 7native jest prywatne, superpixel publiczne, a fork PR bez zgody uruchamia workflow każdy, kto ma już zmergowany PR (`approval_policy: first_time_contributors`). Runner z dockerem na N (serwer kilku portali) = root dla obcego kodu. Deploy pull już dziś jest osobnym deployem na serwerze docelowym, bez poświadczeń. |
| Zamrożenie zapisów flagą w Caddyfile (503 na zapisy) | Brak zamrożenia; oba originy przyjmują zapisy, ogon S scalany na N po przełączeniu | Co dzieje się z zapisem: wtyczka (`background/remote-log.js`) wysyła partię raz i przy każdej odpowiedzi innej niż 2xx ją porzuca, bez ponowienia. 503 = utracone wpisy. Zapisy to wyłącznie dopisywanie wierszy, więc scalenie po krotce kanonicznej jest bezkonfliktowe. `migrate.sh freeze` tylko to wypisuje i kończy się kodem 2. |
| Zrzut MySQL z sumami tabel | Kopia SQLite przez API backup w kontenerze, `counts` = liczba, max id, sha256 wierszy kanonicznych | Spójna kopia bez zatrzymania aplikacji. |
| rsync plików | nie dotyczy | Serwis nie ma plików poza bazą i `.env`. |
| `build.slice` i `--cgroup-parent` | to samo, `BUILD_SLICE=build.slice` w env timera N; build poza compose (`docker build`, potem `compose up --no-build`) | Compose nie ma `cgroup_parent` dla builda. Na S bez `BUILD_SLICE` zachowanie jak dziś. |
| Limity RAM | `docker-compose.nbg1-2.yml`: `mem_limit` 128 MB (jedyny kontener, razem pod 200 MB), włączany `SUPERPIXEL_COMPOSE_EXTRA` | Na S bez zmian. |

Odrzucone także: przekierowanie zapisów S do N przez Caddy S w czasie przełączenia (N przyjmuje
80/443 tylko od Cloudflare, `cf-origin-lock`, a obejście blokady to nowa dziura).

### Scalanie danych (nowy `server/migrate.py`, stdlib, w obrazie)

Wiersz kanoniczny = krotka `(received_at, install, version, scan_id, domain, t, level, src, msg)`;
`id` nie jest częścią danych (na N nowe wiersze dostaną inne id).

- `snapshot <plik>`: spójna kopia bazy API backup.
- `stats [--after-id N]`: liczba wierszy, max id, sha256 posortowanych wierszy kanonicznych (JSON).
- `export [--after-id N] [--since <iso>]`: wiersze kanoniczne jako JSON Lines na stdout, rosnąco po id.
- `import`: JSON Lines ze stdin, w jednej transakcji, pomija wiersz, którego krotka kanoniczna już
  jest w bazie (ponowienie bezpieczne). Wypisuje `inserted`, `skipped`.
- `missing`: JSON Lines ze stdin, wypisuje liczbę wierszy, których krotki nie ma w bazie (bez zapisu).

Komendy roota (`server/deploy/migrate.sh` na S, nazwy jak we wzorcu): `preflight`, `copy-env`,
`sync` (kopia S -> N, atomowa podmiana bazy N; po `$MOVED` tylko z `FORCE=1`), `counts`, `tail`,
`verify`, `freeze` (wyjaśnienie, kod 2), `rollback`.

Próba generalna na N przed przełączeniem: `sync`, zapis testowy `POST /v1/logs` przez
`--resolve superpixel.run:443:127.0.0.1` z `install: migration-rehearsal`, `counts`, odczyt przez
API; potem `FORCE=1 sync` jeszcze raz, więc wiersze próby znikają, a `M0` jest świeże.

Przebieg: kopia S -> N przed przełączeniem (zapamiętane `M0` = max id kopii, bramka: `stats` kopii
na N = `stats --after-id 0` S z chwili kopii). Po przełączeniu i 15 min bez nowych wierszy na S:
`export --after-id M0` na S, `import` na N. Bramka końcowa (`migrate.sh verify`): pełny `export`
S (wiersze z ostatnich 29 dni) puszczony w `missing` na N daje 0. Porównujemy zbiory, nie skróty
całej bazy, bo N ma już własne nowe wiersze.

### Dodatki w aplikacji

- `GET /healthz`: gdy `SUPERPIXEL_ORIGIN` w env jest ustawione, odpowiedź ma nagłówek
  `X-Superpixel-Origin: <wartość>` (S: `main`, N: `nbg1-2`). Ciało bez zmian (`ok`). Sonda liczy
  po nim udział starego originu.
- `GET /v1/logs?after_id=N`: wiersze z id > N rosnąco, najwyżej `limit` (stronicowanie w przód).
  Bez `after_id` zachowanie jak dziś (ostatnie `limit`).
- `triage.py --url https://superpixel.run`: czyta przez API (token z `SUPERPIXEL_READ_TOKEN`,
  stronicuje `after_id`), ten sam raport co z `--db`. Triage przestaje zależeć od hosta kontenera.

### Deploy i konfiguracja

- `docker-compose.prod.yml`: sieć Caddy z `${SUPERPIXEL_CADDY_NET:-zoyeai_sail}` (S bez zmian, N
  `portals` w `server/.env`).
- `remote-deploy.sh`: IndexNow pomijany, gdy istnieje `.git/indexnow-off` (N do przełączenia; S po
  przełączeniu nie deployuje wcale). Gdy istnieje katalog `/etc/portal-backup.d`, instaluje hook
  `superpixel.sh` (symlink do `server/deploy/backup-hook.sh`).
- `backup-hook.sh`: `docker exec superpixel-log python migrate.py snapshot /data/backup.db`, wypisuje
  ścieżki do restic: `server/.env` i `backup.db` w katalogu wolumenu (żywy plik SQLite nie jest
  spójną kopią).
- Blok Caddy na N (draft PR w base_portal_wp): `superpixel.run, www.superpixel.run`, www -> apex 301,
  `request_body max_size 300KB`, `header_up X-Forwarded-For {client_ip}` (limit 30/min liczony po
  odwiedzającym z `CF-Connecting-IP`, nie po krawędzi Cloudflare).
- `probe.sh` (uruchamiany z serwera agentów): co 1 s `GET https://superpixel.run/healthz`, liczy
  statusy, origin z nagłówka i błędy; podsumowanie co 60 s i na końcu (plik stop).

## Przypadki brzegowe

- Wiersz zapisany na S po kopii, a przed przełączeniem: łapie go ogon (`id > M0`).
- Partia w locie w chwili przełączenia trafia na S albo na N, nigdy na oba (jedno żądanie, jeden
  origin); dociągnięcie ogona ją obejmuje. Duplikat przy ponowieniu `import`: pomijany po krotce.
- Retencja na N w trakcie (30 dni, 200 000 wierszy) usuwa tylko stare wiersze; `verify` ogranicza
  okno do `received_at >= now - 29 dni`.
- Kolejność odczytu: `GET /v1/logs` sortuje po id, więc wiersze ogona z okna przełączenia (kilka
  minut) dostaną id po nowszych wierszach N. Akceptowane: triage grupuje po skanie i czasie `t`.
- Push na `master` w trakcie: deployują oba serwery (ten sam commit); `preflight` sprawdza zgodność
  commitu przed kopią i przed ogonem.
- N nie ma certyfikatu przed przełączeniem: kopiujemy katalogi certyfikatów z Caddy S (jak 7native
  krok 8); bez nich Caddy N pobierze certyfikat HTTP-01 przez Cloudflare po przełączeniu, a
  Cloudflare w trybie Full (strict) dałby wtedy 526 przez chwilę, stąd kopia jest bramką.
- Wycofanie po wyłączeniu S: start kontenera S, `export` z N (`--after-id` z momentu kopii N),
  `import` na S, origin z powrotem. `import` z deduplikacją działa w obie strony.

## Polityki

- Security i dostęp: bez runnera self-hosted (repo publiczne). Tymczasowy klucz SSH S -> N z
  `from="65.108.140.190"`, usuwany w kroku końcowym. `.env` kopiowany 600, skrót sha256 w raporcie,
  nigdy treść. Token odczytu dla triage jako sekret zadania OS, nie w prompcie.
- Dane: brak danych osobowych (serwis nie zapisuje IP). Migracja bez zmiany schematu, zgodna wstecz.
  Retencja bez zmian. Stary wolumen trzymany 7 dni.
- Pieniądze i ceny: nie dotyczy.
- Klienci: nie dotyczy (brak wysyłki, publikacji). PR zostaje draftem, plan zatwierdza orkiestrator
  przenosin; kod nie zmienia zachowania S, dopóki na hoście nie ma `BUILD_SLICE`,
  `SUPERPIXEL_COMPOSE_EXTRA` i `SUPERPIXEL_ORIGIN`.
