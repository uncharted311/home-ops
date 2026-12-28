# Proxmox VE Monitoring (PVE-Hosts & API-Exporter)

## 1. Bestätigte Proxmox-Hosts
- **`pve-hpe.srv.seifert.dev`:** `172.16.10.11`
- **`pve-msa2.srv.seifert.dev`:** `172.16.10.12`
- **Monitoring-Host (`victoriaMetrics`):** `172.16.10.251`

---

## 2. Architektur (ohne Docker-Container auf den PVEs)
1. **Proxmox API (`prometheus-pve-exporter`):**
   - Läuft zentral auf `victoriaMetrics` in [`applications/victoriaMetrics/docker-compose.yml`](../../applications/victoriaMetrics/docker-compose.yml) (`prompve/prometheus-pve-exporter:3.12.0`).
   - `vmagent` scrapt darüber beide PVE-Hosts per Job `pve` (`https://<PVE-IP>:8006`) für Cluster-/Node-/VM-/LXC-/Storage-Metriken.
2. **Natives PVE-Host-Tooling:**
   - `prometheus-node-exporter` (Debian-Paket, Port `9100`, gebunden an die Management-IP `172.16.10.11` / `172.16.10.12`).
   - `smartctl_exporter` (`v0.14.0` systemd-Binary, Port `9633`, gebunden an die Management-IP; `v0.15.0` wegen des bekannten PedanticRegistry-SAS/SCSI-Fehlers ausgelassen).

---

## 3. Secrets im Repo hinterlegen / prüfen (`secrets.sops.env`)
Die Proxmox-API-Zugangsdaten gehören **ausschließlich** verschlüsselt in:
- [`applications/victoriaMetrics/secrets.sops.env`](../../applications/victoriaMetrics/secrets.sops.env)

Dort sind genau diese 4 Variablen erforderlich:
```dotenv
PVE_USER=monitoring@pve
PVE_TOKEN_NAME=<dein-token-name>
PVE_TOKEN_VALUE=<dein-token-uuid>
PVE_VERIFY_SSL=false
```
> **Hinweis:** `PVE_USER` darf hier nur `user@realm` (z. B. `monitoring@pve`) enthalten – den Token-Namen erwartet `prometheus-pve-exporter` separat in `PVE_TOKEN_NAME`. Auf Proxmox benötigt der User/Token mindestens die Rolle `PVEAuditor` auf `/`.

Bearbeiten über SOPS aus dem Repo-Root:
```bash
sops applications/victoriaMetrics/secrets.sops.env
```

---

## 4. Einmalige Installation auf `pve-hpe` und `pve-msa2`
Auf beiden PVE-Hosts jeweils einmalig [`infrastructure/proxmox/install_monitoring.sh`](../../infrastructure/proxmox/install_monitoring.sh) als `root` ausführen (installiert keine Container, nur `prometheus-node-exporter`, `smartmontools` und `smartctl_exporter` `v0.14.0` mit SHA-256-Prüfung):
```bash
bash install_monitoring.sh
```
Falls auf den PVEs die Proxmox-Firewall (`pve-firewall`) auf Host-Ebene aktiv ist, `172.16.10.251` (`victoriaMetrics`) explizit freigeben für:
- TCP `8006` (PVE API für `prometheus-pve-exporter`)
- TCP `9100` (`prometheus-node-exporter`)
- TCP `9633` (`smartctl_exporter`)

---

## 5. Dashboards & Alerts
- **Grafana (`grafana-com.conf`):**
  - `Infrastructure/proxmox-pve.json = 10347` (*Proxmox via Prometheus*)
  - `Infrastructure/node-exporter-full.json = 1860` (inkl. `pve-hpe` & `pve-msa2`)
  - `Infrastructure/smartctl-exporter-dashboard.json = 22604` (inkl. `pve-hpe` & `pve-msa2` Laufwerke)
- **Alerts ([`vm-alerts.yml`](../../applications/victoriaMetrics/alerts/vm-alerts.yml)):**
  - `PveExporterDown`, `PveNodeDown`, `PveStorageSpaceLow` (>80 % / >90 % auf lokalen Proxmox-Storages inkl. LVM-Thin) sowie alle `Host*`- und `SmartDisk*`-Regeln.
