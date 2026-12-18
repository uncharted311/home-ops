# TrueNAS 25.10 (Goldeye) Monitoring via Custom App (TLS Push)

Anstelle der offiziellen `node-exporter (ix-app)` (die Port `9100` unverschlüsselt am Host öffnet) läuft auf TrueNAS eine kompakte Custom App mit `node-exporter` (nur `127.0.0.1:9100`), `smartctl-exporter` (nur `127.0.0.1:9633`) und `vmagent`, der alle Metriken TLS-verschlüsselt mit Basic Auth an `https://victoriametrics.srv.seifert.dev/api/v1/write` pusht.

## Migration auf TrueNAS

1. In der TrueNAS-UI unter **Apps → Installed** die bestehende App **`node-exporter (ix-app)`** stoppen/löschen (`Delete`).
2. Unter **Apps → Discover Apps → Custom App → ︙ → Install via YAML** folgende Compose-Konfiguration einfügen (als App-Name z. B. `monitoring`, `<VM_INGEST_USER>` & `<VM_INGEST_PASSWORD>` analog `applications/victoriaMetrics/secrets.sops.env` ersetzen):

```yaml
services:
  monitoring-init:
    image: alpine:3.25
    container_name: monitoring-init
    restart: "no"
    environment:
      - TZ=Europe/Berlin
      - VM_INGEST_PASSWORD=<VM_INGEST_PASSWORD>
    volumes:
      - vmagent-config:/out
    entrypoint: ["/bin/sh", "-c"]
    command:
      - |
        cat <<'EOF' > /out/prometheus.yml
        global:
          scrape_interval: 30s
          scrape_timeout: 10s
          external_labels:
            host: nas

        scrape_configs:
          - job_name: 'node_exporter'
            static_configs:
              - targets: ['127.0.0.1:9100']
                labels:
                  host: nas
          - job_name: 'smartctl'
            static_configs:
              - targets: ['127.0.0.1:9633']
                labels:
                  host: nas
        EOF
        printf '%s' "$$VM_INGEST_PASSWORD" > /out/vm-ingest-password
        chmod 644 /out/prometheus.yml
        chmod 600 /out/vm-ingest-password

  node-exporter:
    image: prom/node-exporter:v1.13.1
    container_name: node-exporter
    restart: unless-stopped
    network_mode: host
    pid: host
    command:
      - "--path.rootfs=/host"
      - "--web.listen-address=127.0.0.1:9100"
    volumes:
      - /:/host:ro,rslave

  smartctl-exporter:
    image: prometheuscommunity/smartctl-exporter:v0.15.0
    container_name: smartctl-exporter
    restart: unless-stopped
    network_mode: host
    privileged: true
    command:
      - "--web.listen-address=127.0.0.1:9633"

  vmagent:
    image: victoriametrics/vmagent:v1.158.0
    container_name: vmagent
    restart: unless-stopped
    network_mode: host
    depends_on:
      monitoring-init:
        condition: service_completed_successfully
      node-exporter:
        condition: service_started
      smartctl-exporter:
        condition: service_started
    volumes:
      - vmagent-config:/etc/prometheus:ro
      - vmagent-data:/vmagentdata
    command:
      - "--promscrape.config=/etc/prometheus/prometheus.yml"
      - "--remoteWrite.url=https://victoriametrics.srv.seifert.dev/api/v1/write"
      - "--remoteWrite.basicAuth.username=<VM_INGEST_USER>"
      - "--remoteWrite.basicAuth.passwordFile=/etc/prometheus/vm-ingest-password"
      - "--remoteWrite.tmpDataPath=/vmagentdata"
      - "--httpListenAddr=127.0.0.1:8429"
      - "--memory.allowedPercent=10"

volumes:
  vmagent-config: {}
  vmagent-data: {}
```

## Dashboards in Grafana
- `nas` erscheint direkt in **Homelab Overview** und **Node Exporter Full (`1860`)**.
- Alle Festplatten-/SSD-/NVMe-SMART-Werte erscheinen im Dashboard **`13355`** (`Infrastructure/smartctl-exporter.json`).
