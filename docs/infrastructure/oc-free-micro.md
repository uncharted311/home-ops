# `oc-free-micro` OS-Profil (Oracle Free Tier, 1/8 OCPU / ~1 GiB RAM)

## Zweck & Aktivierung
- **Reines OS-Profil** ohne app-spezifische Konfiguration – wiederverwendbar für jeden weiteren Free-Tier-Server gleicher Klasse (z. B. `oc-amd2`).
- Aktivierung in [`infrastructure/ansible/inventory/hosts.yml`](../../infrastructure/ansible/inventory/hosts.yml):
  ```yaml
  oc-amd2:
    ansible_host: <IP>
    guest_type: oc-free-micro
  ```
- [`basic.yml`](../../infrastructure/ansible/playbooks/basic.yml) validiert `guest_type` (`^[a-z0-9][a-z0-9_-]*$`) und lädt automatisch [`infrastructure/ansible/inventory/profiles/oc-free-micro.yml`](../../infrastructure/ansible/inventory/profiles/oc-free-micro.yml).

## Enthaltene OS-Optimierungen (`profiles/oc-free-micro.yml`)
| Bereich | Konfiguration |
| --- | --- |
| Swap | `/swapfile` (`2048 MiB`, Modus `0600`), `vm.swappiness=10` (`bootstrap/tasks/swap.yml`) |
| Journald | `SystemMaxUse=100M`, `SystemKeepFree=500M` |
| `node_exporter` | Ohne `systemd`/Hardware-Collectoren; `apt`/`nvme`/`smartmon`-Timer aus |
| Cloud-Bloat | `snapd`, `canonical-livepatch`, `ModemManager`, `udisks2`, `fwupd`, `packagekit`, `apport`, `openipmi`, `rpcbind`, `iscsid`, `lxd-installer.socket` deaktiviert |
| Vector (`log_shipper`) | Aktiv & kompakt: `--threads 1`, `32 MiB` Disk-Buffer, `batch.max_events=100`, `request.concurrency=1`, `MemoryHigh=112M`, `MemoryMax=160M`, `CPUQuota=30%`, `Nice=10` (volle Secret-Redaction bleibt erhalten) |
| `public_vmagent` | `60s` Scrape-Intervall, `MemoryMax=128M`, `Nice=10` |
| `public_firewall` / Bouncer | DynDNS-Timer `10min`, Bouncer-Update `60s` |
| Lokaler `crowdsec`-Agent | Low-Memory-Drop-in (`GOGC=50`, `GOMEMLIMIT=140MiB`, `Nice=5`, `MemoryHigh=160M`, `MemoryMax=220M`), nur OS-Collections (`linux`, `sshd`), SSH-`acquis.d` (`journalctl`, übersprungen falls bereits in `/etc/crowdsec/acquis.yaml`) |
| GitOps-`acquis.d`-Sync | `crowdsec-docker-acquis.path` + `/usr/local/sbin/sync-crowdsec-docker-acquis` synchronisiert generisch `/opt/docker/crowdsec/acquis.d/*.{yml,yaml}` → `/etc/crowdsec/acquis.d/gitops-*.yaml` (inkl. `crowdsec -t`-Validierung, Rollback bei Fehler und Entfernen veralteter Dateien) |
| `patchmon_agent` | `openscap_enabled: false`, `docker_bench_enabled: false`, `docker: true` |
| `public_backup` | Bleibt aktiv (sichert `/opt/docker/*`) |

## Trennung OS vs. Anwendung (GitOps)
- **Ansible:** verwaltet ausschließlich OS, Agent-Limits, SSH-Überwachung und den generischen Sync-Mechanismus.
- **GitOps (`applications/<app>/crowdsec/acquis.d/*.yaml`):** Komodo [`pre-deploy.sh`](../../applications/_default/hooks/pre-deploy.sh) spiegelt die app-eigenen Dateien nach `/opt/docker/crowdsec/acquis.d/` (z. B. [teamspeak.yaml](../../applications/ts/crowdsec/acquis.d/teamspeak.yaml)), der Host-Path-Watcher übernimmt sie automatisch in `crowdsec.service`.
- Wird eine App auf eine andere VM verschoben oder entfernt, bereinigt der Sync veraltete `gitops-*.yaml`-Dateien automatisch.
- **Hinweis für app-spezifische CrowdSec-Collections** (z. B. `crowdsecurity/teamspeak3`): bewusst nicht im OS-Profil hinterlegt; auf dem jeweiligen Zielhost bei Bedarf einmalig per `sudo cscli collections install <vendor>/<collection>` nachinstallieren.

## Ausrollen & Prüfen
```bash
# Bei Erst-Rollout / sehr wenig freiem RAM optional zuerst nur Swap + Dienst-Entschlackung:
task ansible:base -- --limit oc-amd2 --tags lowmem

# Danach (oder direkt, da lowmem jetzt VOR dem ersten APT-Lauf ausgeführt wird):
task ansible:base -- --limit oc-amd2
```
Nachprüfung auf dem Host:
```bash
sudo systemctl status prometheus-node-exporter vector vmagent crowdsec crowdsec-firewall-bouncer crowdsec-docker-acquis.path
sudo cscli metrics show acquisition
```
- Einmalig manuell prüfen (nicht in Ansible überschrieben, um LAPI-Credentials nicht zu riskieren): läuft `crowdsec` auf dem Host nur als Agent zur zentralen LAPI (`https://crowdsec.${SECRET_DOMAIN}:8443`, `api.server.enable: false` in `/etc/crowdsec/config.yaml`)?
