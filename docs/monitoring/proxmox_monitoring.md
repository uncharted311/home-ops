# Proxmox VE Monitoring

- **Hosts:** `pve-hpe.srv.${SECRET_DOMAIN}` (`172.16.10.11`) · `pve-msa2.srv.${SECRET_DOMAIN}` (`172.16.10.12`) · Monitoring `victoriaMetrics` (`172.16.10.251`)
- **Architektur (keine Container auf PVEs):**
  - `prometheus-pve-exporter:3.12.0` zentral auf `victoriaMetrics` ([docker-compose.yml](../../applications/victoriaMetrics/docker-compose.yml)) scrapt PVE API (`https://<IP>:8006`).
  - Nativ auf PVEs (systemd, an Management-IP gebunden): `prometheus-node-exporter` (`9100`) + `smartctl_exporter` `v0.14.0` (`9633`; `v0.15.0` wegen SAS/SCSI PedanticRegistry-Bug ausgelassen).
- **Firewall (`172.16.10.251` → PVEs):** TCP `8006`, `9100`, `9633`.
- **Secrets (`sops` [secrets.sops.env](../../applications/victoriaMetrics/secrets.sops.env)):** Rolle `PVEAuditor` auf `/`; `PVE_USER` nur `user@realm` (z. B. `monitoring@pve`), Token-Name separat:
```dotenv
PVE_USER=monitoring@pve
PVE_TOKEN_NAME=<dein-token-name>
PVE_TOKEN_VALUE=<dein-token-uuid>
PVE_VERIFY_SSL=false
```
- **Dashboards (`grafana-com.conf`) & Alerts ([vm-alerts.yml](../../applications/victoriaMetrics/alerts/vm-alerts.yml)):** `10347` (Proxmox), `1860` (Node Exporter Full), `22604` (SMARTctl) · Alerts `PveExporterDown`, `PveNodeDown`, `PveStorageSpaceLow`, `Host*`, `SmartDisk*`.
