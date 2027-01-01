# Ansible (`infrastructure/ansible`)

## Ausführung (`Taskfile.yml`)
Befehle immer aus dem Repo-Root über [`Taskfile.yml`](../../Taskfile.yml) starten (unter Windows automatisch via `wsl /usr/local/bin/wsl-ansible-run` inkl. SSH-Agent `ansible:check-ssh`):

| Task | Zweck / Beispiel |
| --- | --- |
| `task ansible:base -- --limit <host>` | OS-Bootstrap, Hardening, Firewall, `vmagent`, `log_shipper`, `public_backup` (`basic.yml`) |
| `task ansible:docker -- --limit <host>` | Docker Engine, `komodo_core` (`komodo`), `komodo_periphery` (`docker_hosts.yml`) |
| `task ansible:check -- --limit <host>` | Dry-Run (`--check --diff`) für `docker_hosts.yml` |
| `task ansible:lint` | `ansible-lint` auf `basic.yml` & `docker_hosts.yml` |
| `task ansible:inventory` | Aufgelöste Gruppen-/Host-Struktur (`ansible-inventory --graph`) |
| `task ansible:deps` | Gepinnte Collections aus `requirements.yml` installieren |

## Inventar & Host-Typen (`inventory/hosts.yml`)
Quelle für Hostnamen, IPs und Virtualisierung ist ausschließlich [`hosts.yml`](../../infrastructure/ansible/inventory/hosts.yml) + `host_vars/*.yml`:
- **`onprem_docker`:** On-Prem **VMs** (`proxmox_guest: true`, ohne `proxmox_type: lxc`) mit Docker + Komodo Periphery.
- **`onprem_generic`:** On-Prem **LXC-Container** (`proxmox_guest: true`, `proxmox_type: lxc`, z. B. `cloudflare-ddns`, `cloudflared`; `log_shipper_enabled: false` in `group_vars/onprem_generic.yml`).
- **`public_docker` / `public_generic`:** Externe Cloud VPS (`oc-arm1`, `oc-arm2`, `oc-amd2`, `ztna`, `mail`).
- **Nicht über `hosts.yml` gemanagt:** `pve-hpe` (`172.16.10.11`), `pve-msa2` (`172.16.10.12`), `nas` (`172.16.10.5`).

## Playbooks, Tags & Role-Tasks
Vor Aussagen zu OS, Pfaden, Paketen oder Diensten jeweilige Role-Tasks unter [`infrastructure/ansible/roles/`](../../infrastructure/ansible/roles/) prüfen:
- [`basic.yml`](../../infrastructure/ansible/playbooks/basic.yml): `bootstrap` (`alpine.yml`, `debian.yml`, `alpine_gpu.yml`, `network.yml`, `nfs.yml`, `sops.yml`, `tun.yml`, `watchdog.yml`, `auto_reboot.yml`), `patchmon_agent`, `public_firewall` (`firewall`), `public_crowdsec_bouncer` (`crowdsec`), `public_vmagent` (`vmagent`, `monitoring`), `log_shipper` (`logging`; `cleanup_lxc.yml` auf LXC), `public_backup` (`backup`), `reboot`.
- [`docker_hosts.yml`](../../infrastructure/ansible/playbooks/docker_hosts.yml): `docker` (`alpine.yml`, `debian.yml`), `komodo_core` (`komodo`), `komodo_periphery`, `crowdsec_central` (`oc-arm2`-Timer unter `/opt/docker/crowdsec-central/`).
