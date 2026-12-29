# Agent Guidelines (`home-ops`)

## 1. Rückfragen statt Raten
- Vor Rückfragen erst das Repo (`applications/`, `infrastructure/`, `docs/`, `.github/`) auf bekannte Versionen, Hostnamen, Endpoints, Inventar und Konventionen prüfen.
- Fehlen externe/nicht versionierte Stände (z. B. Komodo-UI, Proxmox-Settings, DNS, laufende Container): nicht raten, gezielt nachfragen und bestätigte Stände direkt unter `docs/` dokumentieren.
- Bei Komodo `Pre-Deploy`/`Post-Deploy` zuerst [komodo_deploy_hooks.md](docs/gitops/komodo_deploy_hooks.md) lesen.

## 2. Security-First
- Änderungen immer aus Angreiferperspektive prüfen: Header-/IP-Spoofing, Origin-/Pfad-Bypässe, Token-/Cookie-Replay, Privilege Escalation, Secret-Lecks und unsichere Fallbacks (*Fail-Closed* bevorzugen).
- Defense-in-Depth & Least Privilege umsetzen; verbleibende Restrisiken oder Trade-offs offen benennen.

## 3. Wissen sichern & Abschluss
- Festgelegte generelle Regeln in `AGENTS.md` und Detailabläufe/-skripte unter `docs/` vor Kontext-Komprimierung festhalten.
- Commit-Message am Antwortende **nur** bei tatsächlich vorhandenen, uncommitteten Änderungen (`git status`/`git diff`) als Einzeiler im Format `<type>(<scope>): <subject>` (ohne Body) ausgeben.

## 4. Repo-Standards
- Alle Shell-, YAML-, JSON-, Compose- und Markdown-Dateien strikt **LF** (`CRLF=False`), ohne BOM.
- Keine separaten `.env`-Dateien unter `applications/*/`; `TZ=Europe/Berlin` direkt im Container definieren.
- Host-übergreifende interne Service-Kommunikation immer TLS-verschlüsselt über Nginx (+ möglichst Auth); `expose:` statt direkter Host-`ports:`.
- Keine Klartext-Secrets: immer `secrets.sops.env` mit passendem Host-Age-Key in `.sops.yaml` (Case-Sensitivity im `path_regex` prüfen).
