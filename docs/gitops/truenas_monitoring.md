# TrueNAS Monitoring (`nas`)

- **TrueNAS-Stack (`monitoring`):** [`applications/truenas-sync/truenas/docker-compose.yml`](../../applications/truenas-sync/truenas/docker-compose.yml) (von Renovate überwacht; pusht Metriken an `https://victoriametrics.srv.seifert.dev/api/v1/write` und Logs an `https://victorialogs.srv.seifert.dev/insert/jsonline`).
- **Sync über Komodo (`truenas-sync` auf `komodo`):**
  - **Run Directory:** `applications/truenas-sync` · **File Paths:** `docker-compose.yml`
  - **Tags:** `gitops` (wird selektiv über [`gitops-dispatcher`](komodo_gitops_dispatcher.md) ausgelöst)
  - **Webhooks:** `DISABLED` · **Force Recreate:** `ENABLED` *(nötig, damit Änderungen an den gemounteten Dateien `truenas/docker-compose.yml` und `sync-truenas.py` den Container neu starten; `truenas-sync-state` verhindert doppelte TrueNAS-Updates per SHA-256)*.
  - **Wrapper:** `sops exec-env secrets.sops.env '[[COMPOSE_COMMAND]]'` (`Apply To: up`) mit `TRUENAS_API_KEY`, `VM_INGEST_USER`, `VM_INGEST_PASSWORD`, `VL_INGEST_USER`, `VL_INGEST_PASSWORD`.
- **Grafana:** `nas` erscheint in **Homelab Overview**, **Node Exporter Full (`1860`)** und **SMART (`22604`)**.
