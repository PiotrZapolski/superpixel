# Spec: przenosiny superpixel.run z głównego boxa na nbg1-2 (ARM64) bez przestoju (#74)

Intent: [intent.md](intent.md)

Oznaczenia: **S** = stary serwer (główny box, 65.108.140.190), **N** = nbg1-2 (162.55.187.39, arm64).

## Zachowanie

Po przenosinach: Cloudflare (proxied) kieruje superpixel.run i www na N. Caddy N (`/opt/caddy/Caddyfile`
z base_portal_wp, sieć `portals`) przekazuje ruch do kontenera `superpixel-log` z tego samego obrazu co
dziś (python:3.12-alpine, multi-arch, build natywnie na N). Dane w SQLite na wolumenie
`server_superpixel_data` na N. Deploy: timer `superpixel-deploy.timer` na N (jak dziś na S), S nie
deployuje. Zachowanie API i strony bez zmian.

### Co różni się od 7native#75 i dlaczego

| Element 7native | Tutaj | Powód |
|---|---|---|
| Runner GitHub Actions na N, deploy włączany zmienną repo | Timer pull na N (`remote-deploy.sh`), włączany instalacją timera, wyłączany na S `systemctl disable --now` | Repo jest publiczne: self-hosted runner na repo publicznym wykona kod z PR z forka na serwerze portali. Deploy pull już dziś jest "osobnym deployem na serwerze docelowym" i nie potrzebuje żadnych poświadczeń. |
| Zamrożenie zapisów (503 z `Retry-After`) | Brak zamrożenia; dociągnięcie ogona po przełączeniu | Wtyczka nie ponawia wysyłki: 503 = utracona partia. Zapisy to wyłącznie dopisywanie wierszy (bez UPDATE), więc oba serwery mogą przyjmować zapisy naraz, a różnicę da się scalić bez konfliktów. |
| Zrzut MySQL | Kopia SQLite przez API backup (`sqlite3.Connection.backup`) w kontenerze | Spójna kopia bez zatrzymania aplikacji. |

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
- Klienci: nie dotyczy (brak wysyłki, publikacji). Zmiana infrastruktury z wyraźnej decyzji Piotra
  (second_brain#424), więc merge po zielonym CI wg reguły merge.
