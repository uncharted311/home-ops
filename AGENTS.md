# Agent Guidelines (`home-ops`)

## 1. Ist-Zustand prüfen & Rückfragen vermeiden
- **Vor Rückfragen, Aussagen oder Fehleranalysen** zuerst den aktuellen Aufbau im Repo prüfen:
  - **Host-Typ (VM vs. LXC vs. VPS), IPs & Gruppen:** [`hosts.yml`](infrastructure/ansible/inventory/hosts.yml) (`onprem_docker` = VMs mit `proxmox_guest: true`; `onprem_generic` = LXC mit `proxmox_type: lxc`; `public_*` = Cloud VPS), `host_vars/` & `group_vars/`.
  - **Host-Konfiguration & Provisioning:** [`infrastructure/ansible/playbooks/`](infrastructure/ansible/playbooks/) und `infrastructure/ansible/roles/*/tasks/*.yml` prüfen, um OS, installierte Dienste und Pfade sicher zu bestimmen.
  - **Stacks & Pipeline:** [`applications/`](applications/), [`docs/`](docs/README.md) (z. B. [komodo_deploy_hooks.md](docs/gitops/komodo_deploy_hooks.md)) und `.github/` prüfen.
  - **Logs & Metriken:** Bei Fehlersuche direkt über die Grafana Read-Only-API ([victorialogs_observability.md](docs/monitoring/victorialogs_observability.md)) abfragen.
- **Befehle über Taskfile:** Für Ansible- und Secret-Aufgaben immer [`Taskfile.yml`](Taskfile.yml) prüfen und `task <name> -- ...` statt roher `ansible-playbook`-Befehle liefern (Details: [docs/ansible/README.md](docs/ansible/README.md)).
- Nur nachfragen, wenn nicht-versionierte Stände fehlen (z. B. Komodo-UI, Proxmox-UI, DNS, laufende Container); bestätigte Stände direkt unter `docs/` dokumentieren.

## 2. Security-First
- Änderungen aus Angreiferperspektive prüfen: Header-/IP-Spoofing, Origin-/Pfad-Bypässe, Token-/Cookie-Replay, Privilege Escalation, Secret-Lecks und unsichere Fallbacks (*Fail-Closed* bevorzugen).
- Defense-in-Depth & Least Privilege umsetzen; verbleibende Restrisiken oder Trade-offs offen benennen.

## 3. Dokumentation & Abschluss
- **Dokumentationsstandard:** Neue oder angepasste Doku unter `docs/<gebiet>/` (`ansible/`, `applications/`, `gitops/`, `infrastructure/`, `monitoring/`) ablegen und in [`docs/README.md`](docs/README.md) verlinken – **kurz, strukturiert (Listen/Tabellen) und mit den nötigen technischen Details** (Hosts, IPs, Ports, Befehle, Pfade).
- **Keine Secrets/Domains in Doku:** Niemals Klartext-Secrets, Keys, Tokens, E-Mails oder reale Domains in `docs/` ablegen – immer Container-Platzhalter nutzen (z. B. `qbit.srv.${SECRET_DOMAIN}` statt realer Domain).
- Generelle Regeln direkt in `AGENTS.md`, Detailabläufe/-skripte unter `docs/` vor Kontext-Komprimierung festhalten.
- **Commit-Message am Antwortende:** Ausschließlich dann als Einzeiler `<type>(<scope>): <subject>` (ohne Body) ausgeben, wenn ein aktueller `git status --short`-Check am Antwortende tatsächlich uncommittete Änderungen zeigt – **niemals** bei reinen Fragen/Analysen ohne Repo-Änderungen oder blind aus früheren Antworten wiederholt.

## 4. Repo-Standards
- Alle Shell-, YAML-, JSON-, Compose- und Markdown-Dateien strikt **LF** (`CRLF=False`), ohne BOM.
- Keine separaten `.env`-Dateien unter `applications/*/`; `TZ=Europe/Berlin` direkt im Container definieren.
- Host-übergreifende interne Service-Kommunikation TLS-verschlüsselt über Nginx (+ möglichst Auth); `expose:` statt direkter Host-`ports:`.
- Keine Klartext-Secrets: immer `secrets.sops.env` mit passendem Host-Age-Key in [`.sops.yaml`](.sops.yaml) (`path_regex` case-sensitiv).
