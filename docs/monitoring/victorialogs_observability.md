# VictoriaLogs Tiered Storage, Filterung & Grafana Read-Only

## 1. Two-Tier Architektur (`victoriaMetrics` `172.16.10.251`)
- **Warm (`victorialogs-warm`):** SSD `/opt/docker/victoria/vldata` (UID `3003:3003`), `--retentionPeriod=4d`, `--retention.maxDiskUsagePercent=85`; Ziel aller Ingests (`victorialogs.srv.${SECRET_DOMAIN}/insert/` & `vl-ingest.${SECRET_DOMAIN}`).
- **Cold (`victorialogs-cold`):** TrueNAS-NFS `172.16.10.5:/mnt/hddstore/systeme/victorialogs` → `/mnt/logs` (UID `3003:3003`, 2 TiB Quote, via [victoriaMetrics.yml](../../infrastructure/ansible/inventory/host_vars/victoriaMetrics.yml) `bootstrap_nfs_mounts`), `--retentionPeriod=30d`, `--retention.maxDiskSpaceUsageBytes=1800GiB`.
- **Archiver (`victorialogs-archiver`):** [archive-victorialogs.py](../../applications/victoriaMetrics/scripts/archive-victorialogs.py) läuft stündlich für UTC-Tagespartitionen `<= today_utc - 3 Tage` (>48h), prüft *Fail-Closed* `/proc/mounts` auf NFS (`/victoria-logs-cold`), snapshottet Warm (`/internal/partition/snapshot/create`), kopiert atomar ins NFS, löscht Warm-Snapshot, attach auf Cold, detach auf Warm.
- **Query (`victorialogs-select`):** `--storageNode=victorialogs-warm:9428,victorialogs-cold:9428 --search.allowPartialResponse`; Nginx (`victorialogs.srv.${SECRET_DOMAIN}`) proxyt `location /` und blockt `/internal/` mit `403`.

## 2. Vector-Pipeline & Suppression
- **Ziele:** `docker_hosts` (`onprem_docker`, `public_docker`), `public_generic` (`mail`), `nas` ([truenas-sync](../../applications/truenas-sync/truenas/docker-compose.yml)). LXC (`onprem_generic` / `virtualization_type == lxc`) & Proxmox-Hosts ausgenommen.
- **Filter ([vector.yaml.j2](../../infrastructure/ansible/roles/log_shipper/templates/vector.yaml.j2)):** Host-Logs auf `PRIORITY <= 4`, Auth-Units (`sshd`, `sudo`, `su`, `login`, `systemd-logind`, `crowdsec`, `nftables`) & Kernel-Alerts (OOM, I/O, NFS); Docker-Logs vollständig (außer `vector`, `victorialogs*`).
- **Healthcheck/Noise-Suppression:** Nginx/OpenResty `$loggable` & Apache `000-default.conf` unterdrücken `2xx`/`3xx`-Healthchecks (`curl`, `wget`, `Gatus`, `Go-http-client`, `/health*`, `/ping`, `/status.php`) sowie `victoriametrics.srv`/`victorialogs.srv`/`grafana` Query-Noise (`GF_LOG_FILTERS`).
- **Normalisierung & Whitelist:** `.level` (`critical|error|warning|info|debug|trace`, Default `info`, plus `jsonData.logLevelRules` in [datasources.yml](../../applications/grafana/provisioning/datasources/datasources.yml)); entfernt doppelte Timestamps/Level-Präfixe aus `.message`; Whitelist: `timestamp`, `host`, `env`, `source_type`, `container_name`, `unit`, `level`, `message`.
- **Redaction:** `redact_secrets` maskiert rekursiv vor Buffer/Transport Query-Secrets, Auth-Header/Cookies, Basic-Auth-URLs, JSON-Secrets, JWTs, PEMs, Age/SOPS, GitHub-/Grafana-Tokens & Discord-Webhooks (`[REDACTED]`).

## 3. Grafana Read-Only API
- Service-Account-Rolle **`Viewer`**; Token (`GRAFANA_VIEWER_TOKEN` / `glsa_...`) und Domain (`SECRET_DOMAIN`) liegen **nur** lokal (z. B. Windows User-Env, nie im Repo).
- **Ausführung im Agenten:** Da die Standard-Sandbox kein Netzwerk hat, den Abfragebefehl auf der Workstation **außerhalb der Netzwerk-Sandbox** (`BypassSandbox: true`) ausführen.
```powershell
$token = if ($env:GRAFANA_VIEWER_TOKEN) { $env:GRAFANA_VIEWER_TOKEN } else { [Environment]::GetEnvironmentVariable("GRAFANA_VIEWER_TOKEN", "User") }
$domain = if ($env:SECRET_DOMAIN) { $env:SECRET_DOMAIN } else { [Environment]::GetEnvironmentVariable("SECRET_DOMAIN", "User") }
$body = '{"queries":[{"refId":"A","datasource":{"type":"victoriametrics-logs-datasource","uid":"victorialogs"},"editorMode":"code","queryType":"instant","expr":"* | sort by (_time desc) | limit 20"}],"from":"now-1h","to":"now"}'
Invoke-RestMethod -Method Post -Uri "https://grafana.srv.$domain/api/ds/query" -Headers @{ Authorization = "Bearer $token" } -ContentType "application/json" -Body $body
```
