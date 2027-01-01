# Komodo Pre-Deploy & Post-Deploy Hooks

Zentrale, generische Hook-Skripte für alle `applications/`-Stacks im Repo statt Copy-Paste in der Komodo-UI.

## Stack-Konvention
- **Core:** `komodo.srv.${SECRET_DOMAIN}` (Version in [all.yml](../../infrastructure/ansible/inventory/group_vars/all.yml)), zentraler GitHub-Listener `https://cicd.${SECRET_DOMAIN}/listener/github/...`.
- **Standard-Felder je Stack:** Server `<host>.srv.${SECRET_DOMAIN}` laut [hosts.yml](../../infrastructure/ansible/inventory/hosts.yml) · Repo `uncharted311/home-ops` (`Reclone: DISABLED`) · Run Directory `applications/<stack>` · File Paths `docker-compose.yml` · Config Files leer (durch Hooks verwaltet) · Einzel-Webhooks `DISABLED` (Auslösung zentral über Procedure `GitHub-Deploy` / [komodo_gitops_dispatcher.md](komodo_gitops_dispatcher.md)).
- **Tags & Stages:** `gitopsFirstStage` (Stage 1) → `gitops` (Stage 2).
- **Sonderfälle:** `victoriametrics` → `applications/victoriaMetrics` (Komodo-Lowercase, via `run_directory` aufgelöst) · `changeme` = Template · `honeypot64` = im Repo, nicht in Komodo angelegt · `sops exec-env secrets.sops.env '[[COMPOSE_COMMAND]]'` Wrapper bei Stacks mit `secrets.sops.env`.

## Komodo-UI Hooks (Einzeiler für alle Stacks)

Komodo führt Hooks direkt im geklonten `Run Directory` (`applications/<stack>`) aus. Daher reicht pro Stack einmalig:

| Hook | `Path` in Komodo-UI | Befehl in Komodo-UI | Hinweise |
| --- | --- | --- | --- |
| **Pre-Deploy** | *(leer)* | `sh ../_default/hooks/pre-deploy.sh` | führt optional `./scripts/pre-deploy.sh` (z. B. `gitops-dispatcher`) automatisch mit aus |
| **Post-Deploy** | *(leer)* | `sh ../_default/hooks/post-deploy.sh` | optional weglassen bei Stacks ohne Bind-Mounts (`ts`, `newt`, `honeypot64`, `gitops-dispatcher`) |

Änderungen an `applications/_default/hooks/*.sh` wirken automatisch ab dem nächsten Deploy des jeweiligen Stacks (triggern über `gitops-dispatcher` bewusst keinen Massen-Redeploy aller 20+ Stacks; im Gegensatz zu `applications/_default/{nginx,certbot}/`).

## Funktionsweise der zentralen Skripte

### [`pre-deploy.sh`](../../applications/_default/hooks/pre-deploy.sh)
Steuert anhand vorhandener Repo-Ordner und Referenzen in `docker-compose.yml`:
- **Basis:** `/opt/docker` und leeres `/opt/docker/.env` (`chmod 600`) anlegen.
- **Nginx (`/opt/docker/nginx`):** Synct `nginx.conf` (`./nginx/` bevorzugt, sonst `_default/`), `includes/`, `templates/`, `*.conf`; legt bei `/opt/docker/nginx/admin.conf`-Mount Platzhalter (`map_whitelist.conf`, `whitelist_admin.conf`) an, ohne bestehende Dateien in `admin.conf/` zu löschen.
- **OpenResty (`/opt/docker/openresty`):** Synct `nginx.conf`, `includes/`, `sites/`, `templates/` und legt `sites-enabled/` + `logs/` an.
- **Certbot (`/opt/docker/certbot`):** Legt `certs/` an und synct `certbot-entrypoint.sh` (`./certbot/` bevorzugt, sonst `_default/`).
- **Host-Skripte:** Synct `./scripts/` → `/opt/docker/scripts/` (`chmod +x *.sh`) bzw. `./scripts/*.sh` → `/opt/docker/crowdsec-central/` (`chmod 750`).
- **CrowdSec (`/opt/docker/crowdsec`):** Legt `data/`, `/opt/docker/crowdsec-db` und ggf. `cf-sync/` (`65532:65532`) an; synct `./crowdsec/acquis.d/`, `./crowdsec/scripts/` und additiv `./crowdsec/*` nach `/opt/docker/crowdsec/config/` (`config.yaml`, Credentials und `hub/` bleiben erhalten).
- **Grafana:** Stellt `/opt/docker/grafana/data` mit Owner `472:472` sicher.
- **Stack-Hook:** Führt ein eventuell vorhandenes `./scripts/pre-deploy.sh` (z. B. `gitops-dispatcher`) automatisch mit aus.

### [`post-deploy.sh`](../../applications/_default/hooks/post-deploy.sh)
Erkennt Container und Abhängigkeiten direkt aus `docker-compose.yml` und speichert MD5-Prüfsummen persistent unter `/var/tmp/komodo-hooks/<stack>/`:
- **Nginx / `*-nginx`:** Startet z. B. `nginx` oder `crowdsec-nginx` bei Änderung unter `/opt/docker/nginx/` (ohne `admin.conf`) neu (nötig wegen neuer Inode nach `rm -f`+`cp` auf Einzeldatei-Bind-Mounts).
- **OpenResty:** Startet bei Änderung unter `/opt/docker/openresty/` oder `/opt/docker/scripts/` erst `*-config-generator` (wartet auf `healthy`), dann `openresty` neu.
- **CrowdSec:** Startet `crowdsec` bei Änderung unter `acquis.d/`, `notifications/`, `profiles.yaml` oder `scripts/` neu.
- **Generatoren (`*-config-generator`, `*-dashboard-sync`):** Erkennt Änderungen an Repo-Configs/Templates, startet den Generator (wartet auf `healthy`) und danach automatisch alle laut `depends_on:` abhängigen Container dieses Stacks neu.
- **Direkte `./`-Bind-Mounts:** Startet gezielt Container mit relativen `./`-Mounts neu, wenn sich die gemounteten Dateien geändert haben (z. B. `sync-cloudflare-ip-list.py`, `wan-probe.sh`, `archive-victorialogs.py`, `./provisioning`).
