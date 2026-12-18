# TrueNAS 25.10 (Goldeye) Monitoring via Custom App (GitOps-Sync)

Anstelle der offiziellen `node-exporter (ix-app)` (die Port `9100` unverschlüsselt am Host öffnet) läuft auf TrueNAS die Custom App `monitoring` mit `node-exporter` (nur `127.0.0.1:9100`), `smartctl-exporter` (nur `127.0.0.1:9633`) und `vmagent`, der alle Metriken TLS-verschlüsselt mit Basic Auth an `https://victoriametrics.srv.seifert.dev/api/v1/write` pusht.

## GitOps & Container-Updates (Variante 2 via `applications/truenas-sync`)

- Die TrueNAS-Compose-Definition liegt unter [`applications/truenas-sync/truenas/docker-compose.yml`](../../applications/truenas-sync/truenas/docker-compose.yml).
- **Renovate** überwacht diese Datei automatisch über den `docker-compose`-Manager (`.renovaterc.json5`) und erstellt PRs für neue Image-Versionen (`alpine`, `node-exporter`, `smartctl-exporter`, `vmagent`).
- Nach einem Renovate-Merge und Deploy des Stacks [`applications/truenas-sync`](../../applications/truenas-sync/docker-compose.yml) auf `komodo` (`172.16.10.20`) rendert [`sync-truenas.py`](../../applications/truenas-sync/scripts/sync-truenas.py) die Compose-YAML mit `VM_INGEST_USER` / `VM_INGEST_PASSWORD` und synchronisiert die App `monitoring` über die TrueNAS-WebSocket-API (`wss://nas.srv.seifert.dev/api/current`):
  - Existiert `monitoring` bereits, wird per `app.update` aktualisiert (nur bei geändertem SHA-256-Hash).
  - Existiert `monitoring` noch nicht, wird die App automatisch per `app.create` angelegt.

## Einrichtung in Komodo (`komodo.srv.seifert.dev`)

1. Auf TrueNAS in der UI unter **Benutzer-Icon oben rechts → My API Keys** einen API-Key erstellen (und sicherstellen, dass `node-exporter (ix-app)` gelöscht ist).
2. Secrets in `applications/truenas-sync/secrets.sops.env` (via `.sops.yaml` mit Root- und `komodo`-Age-Key) oder direkt als Komodo-Stack-Variablen hinterlegen:
   - `TRUENAS_API_KEY`
   - `VM_INGEST_USER`
   - `VM_INGEST_PASSWORD`
3. In der Komodo-UI einen Stack **`truenas-sync`** auf Server `komodo` mit Repo-Pfad `applications/truenas-sync`, `File Paths: docker-compose.yml`, **`Webhook Enabled: ENABLED`** und **`Force Recreate: ENABLED`** anlegen und deployen.
   *(Wichtig: `Force Recreate` sorgt dafür, dass `truenas-sync` bei Änderungen an den gemounteten Dateien `truenas/docker-compose.yml` oder `scripts/sync-truenas.py` neu gestartet wird, obwohl `applications/truenas-sync/docker-compose.yml` unverändert bleibt. Das Volume `truenas-sync-state` mit dem SHA-256-Hash bleibt dabei erhalten.)*

## Dashboards in Grafana

- `nas` erscheint direkt in **Homelab Overview** und **Node Exporter Full (`1860`)**.
- Alle Festplatten-/SSD-/NVMe-SMART-Werte erscheinen im Dashboard **`13355`** (`Infrastructure/smartctl-exporter.json`).
