# Intent: przenosiny superpixel.run z głównego boxa na nbg1-2 (ARM64) bez przestoju (#74)

## Problem

Decyzja Piotra 2026-12-16 (PiotrZapolski/second_brain#424): aplikacje, które nie muszą być na
głównym boxie Hetzner (65.108.140.190), schodzą na nbg1-2 (162.55.187.39, arm64, Norymberga).
superpixel.run (kontener `superpixel-log`, obraz z `server/`, ok. 6 MB RAM, SQLite na wolumenie
`server_superpixel_data`) jest jedną z nich. Metoda sprawdzona tego samego dnia na 7native.com
(PiotrZapolski/7native#75: 906 odczytów sondy w 20 min, zero błędów serwera).

## Dla kogo

- Użytkownicy wtyczki Superpixel z włączonym zdalnym logiem: ich partie logów nie mogą przepaść
  (wtyczka nie ponawia: każda odpowiedź spoza 2xx gubi partię, `background/remote-log.js`).
- Odwiedzający stronę superpixel.run (landing, polityka prywatności, wyszukiwarki).
- Codzienny triage logów (zadanie OS `Superpixel daily log triage`, id 3), który dziś czyta bazę
  przez `docker exec superpixel-log` na głównym boxie.

## Sukces

- superpixel.run serwowany z nbg1-2, origin w Cloudflare 162.55.187.39.
- Sonda co 1 s przez całe przełączenie: zero odpowiedzi innych niż 200.
- Zero utraty danych: każdy wiersz `entries` ze starego serwera jest w bazie nbg1-2 (sumy kontrolne
  z `migrate.py`), także wiersze, które doszły na stary serwer po zrobieniu kopii.
- Deploy po pushu na `master` trafia na nbg1-2; stary serwer już nie deployuje.
- Kopia restic nbg1-2 obejmuje bazę i `.env`; triage z 2026-12-17 przechodzi na nowym serwerze.
- Stary stos zatrzymany i trzymany 7 dni (do 2026-12-23), potem usunięty po teście odtworzenia.

## Czego nie robimy

- Żadnych zmian zachowania zapisu (`POST /v1/logs`), retencji, kluczy ani wtyczki. Dwa dodatki
  tylko do odczytu (nagłówek originu na `/healthz`, stronicowanie `after_id` w `GET /v1/logs`)
  służą sondzie i triage.
- Nie zmieniamy pasa CI ani kolejki (repo publiczne, merge po zielonym CI).
- Nie stawiamy runnera GitHub Actions dla tego repo: repo jest publiczne (powód i zamiennik w spec).
- Katalogi robocze renderów (`/opt/superpixel-store`, `/opt/superpixel-video`,
  `/opt/superpixel-e2e`) nie jadą na nbg1-2: to nie jest część serwisu, rendery należą do starego
  Maca (tabela przydziału zasobów). Archiwizujemy je i przestawiamy skrypty, nic więcej.
