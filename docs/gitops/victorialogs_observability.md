# VictoriaLogs Tiered Storage, Log-Filterung & Grafana Read-Only Zugriff

## 1. Two-Tier VictoriaLogs Architektur (`victoriaMetrics` `172.16.10.251`)

- **Warm-Storage (`victorialogs-warm`):**
  - Lokale VM-SSD (`/opt/docker/victoria/vldata`, UID `3003:3003`), `--retentionPeriod=4d` (`--retention.maxDiskUsagePercent=85`).
  - Alle Log-Ingests (`POST https://victorialogs.srv.seifert.dev/insert/` sowie `vl-ingest.seifert.dev`) routen ausschließlich auf `victorialogs-warm:9428`.
- **Cold-Storage (`victorialogs-cold`):**
  - Dedizierter TrueNAS-NFS-Mount `172.16.10.5:/mnt/hddstore/systeme/victorialogs` → `/mnt/logs` (UID `3003:3003`, 2 TiB Quote), `--retentionPeriod=30d` (`--retention.maxDiskSpaceUsageBytes=1800GiB`).
  - Konfiguriert über [`victoriaMetrics.yml`](../../infrastructure/ansible/inventory/host_vars/victoriaMetrics.yml) via `bootstrap_nfs_mounts`.
- **Archivierung (`victorialogs-archiver`):**
  - [`archive-victorialogs.py`](../../applications/victoriaMetrics/scripts/archive-victorialogs.py) prüft stündlich abgeschlossene UTC-Tagespartitionen (`YYYYMMDD`) älter als `48h` (`<= today_utc - 3 Tage`).
  - Prüft *Fail-Closed* per `/proc/mounts`, ob `/victoria-logs-cold` wirklich als NFS eingehängt ist.
  - Erstellt einen Snapshot auf Warm (`POST /internal/partition/snapshot/create`), kopiert ihn atomar ins NFS-Ziel, löscht den Warm-Snapshot, hängt die Partition via `POST /internal/partition/attach` auf Cold ein und bereinigt sie nach Bestätigung via `POST /internal/partition/detach` auf Warm.
- **Query-Gateway (`victorialogs-select`):**
  - Startet mit `--storageNode=victorialogs-warm:9428,victorialogs-cold:9428` und `--search.allowPartialResponse`.
  - Nginx (`victorialogs.srv.seifert.dev`, `location /`) proxyt lesende Grafana-/LogsQL-Abfragen gegen `victorialogs-select:9428` und blockiert `/internal/` explizit mit `403`.

## 2. Log-Abdeckung, Filterung & Secret-Maskierung (`Vector`)

- **Abgedeckte Gruppen:** `docker_hosts` (`onprem_docker` + `public_docker`), `public` (`public_generic`: `mail`) sowie `nas` ([`truenas-sync`](../../applications/truenas-sync/truenas/docker-compose.yml)). LXC-Container (`onprem_generic`, `proxmox_type: lxc` / `virtualization_type == lxc`) sowie Proxmox-Hosts sind bewusst ausgenommen.
- **Host-Log-Filterung:** In [`vector.yaml.j2`](../../infrastructure/ansible/roles/log_shipper/templates/vector.yaml.j2) werden Host-Logs auf `PRIORITY <= 4` (`emerg`..`warning`), Auth-/Security-Units (`sshd`, `sudo`, `su`, `login`, `systemd-logind`, `crowdsec`, `nftables`) und Kernel-Alerts (OOM, I/O, NFS) reduziert; alle Docker-Container-Logs (außer `vector`, `victorialogs*`) bleiben vollständig erhalten.
- **Healthcheck- & Monitoring-Suppression:** Alle Nginx-/OpenResty-Instanzen blenden erfolgreiche (`2xx`/`3xx`) Healthchecks (`curl`, `wget`, `Gatus`, `Go-http-client`, `/health`, `/healthz`, `/ping`, `/api/health`) über `$loggable` aus; `4xx`/`5xx`-Antworten bleiben sichtbar. Auf `victoriaMetrics` (`victorialogs.srv`, `victoriametrics.srv` inkl. `vl-grafana`, `vl-insert`, `vm-insert`) sowie beim Grafana-Datasource-Polling (`/api/ds/query`, `/api/datasources/`, `/api/prometheus/grafana/`) werden erfolgreiche `2xx`/`3xx`-Requests ebenfalls unterdrückt (`$ingest_loggable` / `$loggable`).
- **Loglevel-Normalisierung, Deduplizierung & Feld-Whitelist:** Vector extrahiert `.level` (`critical`, `error`, `warning`, `info`, `debug`, `trace`) aus strukturierten Feldern, eingebettetem JSON, Log-Präfixen (`[WRN]`, `level=error`, `ERROR:`) bzw. `journald` `PRIORITY` (Default bei fehlendem Level: `info`), entfernt anschließend redundante Zeitstempel (`Syslog`, `ISO8601`, `Nginx CLF`, `time=...`) und Loglevel-Präfixe aus `.message` und beschränkt Events per Whitelist auf `timestamp`, `host`, `env`, `source_type`, `container_name`, `unit`, `level` und `message` (keine `container_id`, `container_created_at`, `image`, `file`, `stream` oder `systemd`-Hash-Felder); zusätzlich mappt [`datasources.yml`](../../applications/grafana/provisioning/datasources/datasources.yml) über `jsonData.logLevelRules` (inkl. Catch-all `info` für Alt-Logs) gegen `UNK` ab.
- **Secret-Maskierung:** `redact_secrets` maskiert rekursiv vor dem Disk-Buffer/Transport Query-Secrets (`X-Emby-Token=`, `api_key=`, `token=`, `password=`, `secret=`, `sid=`), Auth-Header & Cookies, Basic-Auth-URLs, JSON-Secret-Felder, JWTs, PEM Private Keys, Age-/SOPS-Strings, GitHub-/Grafana-Tokens sowie Discord-Webhooks durch `[REDACTED]`.

## 3. Grafana Lese-Zugriff (Debugging)

- **Methode:** Grafana Service Account mit Rolle **`Viewer`** (Least Privilege, kein Schreibrecht, kein direkter `9428`-Zugriff) über `POST https://grafana.srv.seifert.dev/api/ds/query` (Datasource `uid: victorialogs` / `victoriametrics`).
- **Secret-Ablage:** Das Token (`glsa_...`) wird **niemals** im Git-Repo gespeichert, sondern lokal auf der Admin-Workstation (z. B. Windows-Umgebungsvariable `$env:GRAFANA_VIEWER_TOKEN`).
- **PowerShell-Abfrage (Windows):** In PowerShell 5.1 `Invoke-RestMethod` nutzen (und `queryType: "instant"` bzw. `"stats"`/`"statsRange"` setzen):
  ```powershell
  $token = $env:GRAFANA_VIEWER_TOKEN; if (-not $token) { $token = [Environment]::GetEnvironmentVariable("GRAFANA_VIEWER_TOKEN", "User") }
  $body = '{"queries":[{"refId":"A","datasource":{"type":"victoriametrics-logs-datasource","uid":"victorialogs"},"editorMode":"code","queryType":"instant","expr":"* | sort by (_time desc) | limit 20"}],"from":"now-1h","to":"now"}'
  Invoke-RestMethod -Method Post -Uri "https://grafana.srv.seifert.dev/api/ds/query" -Headers @{ Authorization = "Bearer $token" } -ContentType "application/json" -Body $body
  ```
