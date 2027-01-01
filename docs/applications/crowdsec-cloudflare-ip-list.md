# CrowdSec → Cloudflare Custom IP List Sync

Ersetzt `crowdsec-cloudflare-worker` auf `oc-arm2` (`130.162.231.88`), da der Worker-Bouncer (`v0.0.18`) im Cloudflare Free Tier pro eingehendem HTTP-Request ~4 KV-Reads auslöst (Limit: `100.000 Reads/Tag`), während `crowdsecurity/cs-cloudflare-bouncer` seit **02.09.2026** archiviert ist.

## Architektur & 90/10-Budget
- **Dienst:** `crowdsec-cf-ip-list-sync` (`python:3.15-alpine`, keine externen Pakete, `read_only: true`, `cap_drop: [ALL]`, Non-Root `65532:65532`) in [`applications/crowdsec/docker-compose.yml`](../../applications/crowdsec/docker-compose.yml).
- **Skript:** [`applications/crowdsec/scripts/sync-cloudflare-ip-list.py`](../../applications/crowdsec/scripts/sync-cloudflare-ip-list.py).
- **API:** Nutzt CrowdSec-LAPI (`http://crowdsec:8080/v1/decisions`) und die Cloudflare Rules Lists API (`PUT /accounts/{id}/rules/lists/{list_id}/items`).
- **Cloudflare Free-Tier-Limit:** `1` Custom IP List mit max. `10.000` Einträgen Account-weit, **0 KV-Reads pro Request**.
- **Priorisierung (90/10-Regel):**
  1. `PRIORITY_ORIGINS` (`cscli,crowdsec`) werden immer zuerst übernommen und dürfen bis **100 %** (`10.000`) belegen.
  2. `FILL_ORIGINS` (`CAPI,lists`) füllen nur bis `CF_LIST_FILL_PERCENT` (**90 % = `9.000`**), sodass **10 % (`1.000` Slots)** für manuelle (`cscli`) und automatisierte (`crowdsec`) Sperren frei bleiben. (`blocklist-import` wird bewusst ausgespart, um das 157k-JSON nicht in den `256M`-Container zu laden; `CAPI` + `lists` liefern bereits ~20k Einträge.)
- **Normalisierung & Security:**
  - Private/Loopback/Link-Local/Multicast/Reserved-Netze sowie `ALLOWLIST` (inkl. eigener `PUBLIC_IPv4_*`/`PUBLIC_IPv6_*` und DynDNS-FQDNs `DNS_ADMIN_*`, die bei jedem Sync-Zyklus frisch aufgelöst und bei DNS-Fehlern gecacht werden; `overlaps()`-Prüfung gegen IPv6-`/64`-Kollisionen) werden verworfen.
  - `FILL_ORIGINS` werden deterministisch nach `id` absteigend sortiert, um unnötige Cloudflare-`PUT`s zu vermeiden.
  - IPv4 `/32` → Einzel-IP; IPv4-CIDR `< /8` werden übersprungen.
  - IPv6-Hostadressen / Präfixe `> /64` → `/64` (Cloudflare IP Lists akzeptieren nur `/4`–`/64`); Präfixe `< /16` werden übersprungen.
  - **Fail-Closed & Rate-Limit-Schutz:** Bei LAPI- oder API-Fehlern wird die bestehende Cloudflare-Liste **nicht** überschrieben oder geleert. Updates laufen **inkrementell per Diff** (`DELETE` entfernter Item-IDs vor `POST` neuer IPs; volles `PUT` nur bei leerer Liste), um Cloudflare-Error `10040` (`HTTP 429`) zu vermeiden.
  - **Zweistufiges Intervall & Churn-Schutz:** `PRIORITY_ORIGINS` (`cscli,crowdsec`) werden alle `SYNC_INTERVAL_SECONDS=300` (5 min) geprüft; `FILL_ORIGINS` (`CAPI,lists`) nur alle `FILL_REFRESH_SECONDS=43200` (12 h) und ab mindestens `FILL_MIN_DIFF=50` geänderten Fill-IPs aktualisiert (mit `WRITE_STEP_PAUSE_SECONDS=5` Pause zwischen `DELETE` und `POST`).
  - **Persistenter State & 429-Backoff:** Zustand (`digest`, `priority_digest`, `last_fill_entries`, `backoff_seconds`, `backoff_until`) liegt persistent unter `/opt/docker/crowdsec/cf-sync` (`/state/cf-sync-state.json`, UID `65532`), sodass Container-Neustarts keinen aktiven `HTTP 429`-Cooldown zurücksetzen (`15m → 30m → 1h → 2h → max. 6h`, beachtet `Retry-After` und loggt `CF-Ray`).

## Benötigte Secrets (`applications/crowdsec/secrets.sops.env`)
| Variable | Beschreibung |
| --- | --- |
| `CLOUDFLARE_ACCOUNT_ID` | Cloudflare Account-ID |
| `CLOUDFLARE_WAF_API_TOKEN` | Scoped API-Token **nur** mit Berechtigung `Account → Account Filter Lists → Edit` (Least Privilege) |
| `CROWDSEC_CLOUDFLARE_WORKER_API_KEY` | Bestehender CrowdSec-LAPI-Bouncer-Key (wiederverwendet, keine Neuregistrierung nötig) |

## Einmalige Einrichtung in Cloudflare
1. **API-Token erstellen:** *My Profile → API Tokens → Create Token → Custom Token*:
   - Permission: `Account` → `Account Filter Lists` → `Edit`
   - Account Resources: nur den eigenen Account einschließen.
2. **Secrets eintragen:** `CLOUDFLARE_ACCOUNT_ID` und `CLOUDFLARE_WAF_API_TOKEN` via `sops applications/crowdsec/secrets.sops.env` ergänzen.
3. **Stack deployen** (übernimmt die bestehende Free-Tier-IP-List `crowdsec_managed_challenge` und befüllt sie mit max. `9.000 / 10.000` Einträgen).
4. **WAF Custom Rule in *jeder* Zone anlegen** (`*.${SECRET_DOMAIN}` usw.):
   - *Security → WAF → Custom rules → Create rule*
   - Expression: `(ip.src in $crowdsec_managed_challenge)`
   - Action: `Managed Challenge` (empfohlen) oder `Block`
5. **Nach erfolgreicher Prüfung:** Alte Worker-Routen (`crowdsec-cloudflare-worker-bouncer`) unter *Workers & Pages → Settings → Domains & Routes* entfernen, damit keine KV-Reads mehr anfallen.

## Betrieb & Prüfung
- **Logs prüfen:** `docker logs -f crowdsec-cf-ip-list-sync`
- **Trockenlauf / Cooldown (ohne Cloudflare-Write):** Standardmäßig temporär über `DRY_RUN=${CF_SYNC_DRY_RUN:-true}` aktiviert, um den Cloudflare Error `10040` über 24–48 h abklingen zu lassen; nach Ablauf in [`docker-compose.yml`](../../applications/crowdsec/docker-compose.yml) wieder auf `false` zurücksetzen (`DRY_RUN` überschreibt den gespeicherten Sync-Digest nicht).
- **Healthcheck:** Prüft `/tmp/.cf-sync-ok` (`-mmin -20`, Aktualisierung nach jedem erfolgreichen Sync/No-Op alle `300s`).
