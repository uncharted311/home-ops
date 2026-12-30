# `cross-seed` Betrieb & Gesamtkonzept

`cross-seed` läuft auf Host `arr-torrent` (`172.16.10.232`) im **Hybrid-Modus** mit `autobrr` (Torrents/IRC), `torznab` (RSS & tägliche Suche) und `xseed.sh` (Usenet-Imports von `arr-core`).

## Gesamtkonzept

| Quelle / Weg | Trigger | Endpoint | Zweck |
| :--- | :--- | :--- | :--- |
| Torrents (mit IRC) | `autobrr` (`NEW`) | `http://cross-seed:2468/api/announce` (`arr_network`) | Sofortiges Seed-Race bei neuen Releases |
| Torrents (ohne IRC) | `rssCadence: "30 minutes"` | Prowlarr Torznab RSS | Nicht-IRC-Tracker & späte Re-Uploads alter Releases |
| Neue lokale Torrents | `searchCadence: "1 day"` | Prowlarr Torznab Search | Aktive Nachsuche (`excludeOlder: "14 days"`, `excludeRecentSearch: "7 days"`) |
| Usenet (`SABnzbd*`) | `xseed.sh` (On Import Complete) | `https://cross-seed.srv.${SECRET_DOMAIN}/api/webhook` | Sofortige Cross-Seed-Suche nach Usenet-Import |

## Zentrale Einstellungen (`config.js`)

Defaults in [`applications/arr-torrent/cross-seed/config.js`](../../applications/arr-torrent/cross-seed/config.js):
- `rssCadence`: `"30 minutes"` (überschreibbar via `CROSS_SEED_RSS_CADENCE`)
- `searchCadence`: `"1 day"` (überschreibbar via `CROSS_SEED_SEARCH_CADENCE`)
- `excludeOlder`: `"14 days"`, `excludeRecentSearch`: `"7 days"` (jeder neue Torrent wird in den ersten 14 Tagen bis zu 2× aktiv gesucht; ältere Re-Uploads fangen `autobrr`/RSS gegen den Gesamtbestand ab)
- `includeSingleEpisodes`: `true` (damit neu veröffentlichte Einzelfolgen aus Sonarr/Usenet gematcht werden)
- `delay`: `120`, `searchLimit`: `50`, `matchMode`: `"partial"`, `skipRecheck`: `true`

## Usenet-Integration (`xseed.sh` auf `arr-core`)

- **Nginx auf `arr-torrent`:** [`cross-seed.conf.template`](../../applications/arr-torrent/nginx/templates/cross-seed.conf.template) gibt ausschließlich `POST /api/webhook` per TLS für `arr-core` (`172.16.10.230`) frei (`access_log off;`, restliche Pfade `404`).
- **Skript auf `arr-core`:** [`xseed.sh`](../../applications/arr-core/scripts/xseed.sh) ist read-only unter `/scripts:ro` in `radarr`, `radarr-list`, `sonarr` und `sonarr-anime` gemountet.
- **Wildcard-Filter:** Case-insensitiv auf `*sabnzbd*` (überschreibbar via `CROSS_SEED_USENET_PATTERN`). Deckt alle aktuellen und künftigen Kategorien ab (`SABnzbd - Anime`, `SABnzbd - Serien`, `SABnzbd - Serien-Kids`, `SABnzbd - Movies`, `SABnzbd - Movies - Kids`, `SABnzbd-Trending`). `qBittorrent*`-Imports werden übersprungen (keine Doppel-Trigger).
- **Secret:** `CROSS_SEED_API_KEY` muss in `applications/arr-core/secrets.sops.env` identisch zu `arr-torrent` gepflegt sein; `X-Api-Key` wird per `curl -K -` (stdin) übergeben.
- **UI-Einrichtung (je `*arr`-Instanz):** *Settings → Connect → Custom Script* → `/scripts/xseed.sh`, Trigger: **On Import Complete** (und bei Bedarf **On Upgrade**).
- **DNS:** `cross-seed.srv.${SECRET_DOMAIN}` auf `172.16.10.232` (`arr-torrent`) zeigen lassen.

## `autobrr`-Filter (External Webhook)

- Alle gewünschten Indexer im Filter auswählen, **keine Download-Action** setzen, hohe Priorität (z. B. `100`).
- `x-api-key` aus `CROSS_SEED_API_KEY` (`secrets.sops.env`) setzen:

```json
{
  "name": "cross-seed",
  "version": "1.0",
  "data": {
    "enabled": true,
    "priority": 100,
    "max_downloads_period": 1,
    "max_downloads_window_type": "FIXED",
    "announce_types": ["NEW"],
    "is_auto_updated": false,
    "external": [
      {
        "id": 1,
        "name": "cross-seed",
        "index": 0,
        "type": "WEBHOOK",
        "enabled": true,
        "webhook_host": "http://cross-seed:2468/api/announce",
        "webhook_method": "POST",
        "webhook_data": "{\n  \"name\": {{ toRawJson .TorrentName }},\n  \"guid\": {{ toRawJson .TorrentUrl }},\n  \"link\": {{ toRawJson .TorrentUrl }},\n  \"tracker\": {{ toRawJson .IndexerName }}\n}",
        "webhook_headers": "x-api-key=YOUR_CROSS_SEED_API_KEY",
        "webhook_expect_status": 200,
        "webhook_retry_status": "202",
        "webhook_retry_attempts": 100,
        "webhook_retry_delay_seconds": 900,
        "on_error": "REJECT"
      }
    ],
    "release_profile_duplicate": null
  }
}
```

- Statuscodes von `POST /api/announce`: `200` (Treffer verarbeitet), `202` (Quell-Torrent lädt noch → Retry), `204` (kein Treffer).

## API-Befehle

```sh
# Auf Host arr-torrent ausführen
source /opt/docker/secrets.env

# Vollsuche (ignoriert Alter & letztes Suchintervall)
docker exec -it cross-seed curl -XPOST "http://localhost:2468/api/job?apikey=$CROSS_SEED_API_KEY" \
  -d 'name=search' \
  -d 'ignoreExcludeRecentSearch=true' \
  -d 'ignoreExcludeOlder=true'

# Reguläre Suche
docker exec -it cross-seed curl -XPOST "http://localhost:2468/api/job?apikey=$CROSS_SEED_API_KEY" \
  -d 'name=search'
```
