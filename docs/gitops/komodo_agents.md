# Komodo Periphery Agents

- **Standard (Ansible):** Alle `docker_hosts` werden automatisch über Rolle [`komodo_periphery`](../../infrastructure/ansible/roles/komodo_periphery/tasks/main.yml) (`task ansible:docker -- --limit <host> --tags komodo_periphery`) mit Docker, `age`, `sops` (`/etc/sops/age/keys.txt`) und `komodo-periphery` (Port `8120`) provisioniert.
- **Konfiguration & Sicherheit:** Public-Key-Handshake über `core_public_keys` (in `group_vars`), On-Prem-IP-Filter über `komodo_allowed_ips` (`172.16.10.20` in `onprem.yml`), Root-Dir `/etc/komodo`, Terminals deaktiviert (`PERIPHERY_DISABLE_TERMINALS=true`, `PERIPHERY_DISABLE_CONTAINER_TERMINALS=true`).
- **Manueller Fallback (ohne Ansible):**
  - *Linux (systemd):* `setup-periphery.py` aus `moghtech/komodo`, in `/etc/komodo/periphery.config.toml` `allowed_ips` + `core_public_keys` setzen und `systemctl enable --now periphery.service`.
  - *Alpine (Docker-Compose):* `apk add docker docker-cli-compose git ca-certificates curl`, `rc-update add cgroups boot && rc-update add docker default`, Container `ghcr.io/moghtech/komodo-periphery:<version>` mit `8120:8120`, `label komodo.skip: ""` und Volumes `/var/run/docker.sock`, `/proc`, `/etc/komodo`.
