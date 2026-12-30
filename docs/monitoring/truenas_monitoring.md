# TrueNAS Monitoring (`nas`)

- **TrueNAS-Stack (`monitoring`):** [docker-compose.yml](../../applications/truenas-sync/truenas/docker-compose.yml) (Renovate-überwacht; pusht Metriken → `victoriametrics.srv.${SECRET_DOMAIN}/api/v1/write`, Logs → `victorialogs.srv.${SECRET_DOMAIN}/insert/jsonline`).
- **Komodo `truenas-sync` (`komodo`):** Run Dir `applications/truenas-sync` · File `docker-compose.yml` · Tag `gitops` ([gitops-dispatcher](../gitops/komodo_gitops_dispatcher.md)) · Webhooks `DISABLED` · `Force Recreate: ENABLED` (`truenas-sync-state` dedupliziert Updates per SHA-256).
- **Wrapper:** `sops exec-env secrets.sops.env '[[COMPOSE_COMMAND]]'` (`Apply To: up`) mit `TRUENAS_API_KEY`, `VM_INGEST_USER`, `VM_INGEST_PASSWORD`, `VL_INGEST_USER`, `VL_INGEST_PASSWORD`.
- **Grafana:** **Homelab Overview**, **Node Exporter Full (`1860`)**, **SMARTctl (`22604`)**.
