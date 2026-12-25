# Agent Guidelines for `home-ops`

## Rückfragen statt Raten (Wichtig)
- **Erst das gesamte Repo durchsuchen, dann fragen:** Prüfe vor jeder Rückfrage aktiv das ganze Repository (`applications/`, `infrastructure/`, `docs/`, `.github/`), ob Versionsstände, Hostnamen, Endpoints, Inventar-Daten oder Konventionen bereits vorhanden sind – stelle keine Fragen zu Fakten, die im Repo stehen.
- Wenn danach der aktuelle Zustand von Konfigurationen, externen Diensten oder Repository-fremden Komponenten (z. B. Komodo-UI-Stacks/-Hooks, Proxmox-Host-Settings, DNS, laufende Container) nicht im Repo liegt oder nicht bekannt ist: **rate nicht und erfinde nichts**, sondern frage gezielt beim User nach dem aktuellen Stand und dokumentiere bestätigte externe Stände anschließend direkt unter `docs/`, damit sie künftig vorliegen.
- Lies vorhandene Repo-Dokumentation zuerst – insbesondere [komodo_deploy_hooks.md](docs/gitops/komodo_deploy_hooks.md), wenn es um Komodo `Pre-Deploy` / `Post-Deploy` geht.

## Security-First & Angriffsflächen-Prüfung (Wichtig)
- Betrachte mögliche Architekturen, Konfigurationen und Code-Änderungen immer auch explizit **aus Sicherheitssicht (Angreiferperspektive)**: Prüfe gezielt auf Header-/IP-Spoofing, Origin- oder Pfad-Bypässe, Cookie-/Token-Replay, Privilege Escalation, Secret-Lecks sowie unsichere Fallback-Pfade (*Fail-Closed* statt stiller Deaktivierung bei Sicherheitsprüfungen).
- Entwirf und härte Lösungen konsequent nach **Defense-in-Depth** und **Least Privilege**, damit Angreifer es maximal schwer haben, Mechanismen auszunutzen oder zu umgehen; verbleibende Restrisiken oder bewusste Trade-offs sind offen zu benennen.

## Wissen & Vorgaben rechtzeitig sichern
- Sobald neue generelle Vorgaben, Konventionen oder Architektur-Entscheidungen mit dem User festgelegt werden – und grundsätzlich rechtzeitig bevor Kontext komprimiert wird oder Informationen verloren gehen könnten –, halte generelle Regeln direkt in `AGENTS.md` und detaillierte Abläufe/Skripte unter `docs/` fest.

## Abschluss & Git-Commits
- Sende am Ende einer Antwort **nur dann** eine Commit-Message, wenn tatsächlich noch nicht übertragene Änderungen im Repo vorliegen (zuvor per `git status`/`git diff` prüfen; bei reinen Rückfragen oder bereits committettem Stand keine Commit-Message wiederholen).
- Commit-Messages immer kurz als **Einzeiler** im Format `<type>(<scope>): <subject>` ohne langen Body ausgeben.

## Repository-Standards
- Alle Shell-, YAML-, JSON-, Compose- und Markdown-Dateien müssen **LF** (`CRLF=False`) ohne BOM verwenden.
- Keine separaten `.env`-Dateien in `applications/*/` anlegen; `TZ=Europe/Berlin` direkt als normale Umgebungsvariable im jeweiligen Container definieren.
- Interne Service-zu-Service-Kommunikation über Host-Grenzen hinweg (z. B. Grafana → VictoriaMetrics / VictoriaLogs) immer **TLS-verschlüsselt** über Nginx und nach Möglichkeit mit Authentifizierung einrichten; direkte unverschlüsselte Host-Ports vermeiden (`expose:` statt `ports:`).
- Secrets niemals im Klartext ablegen – immer über `secrets.sops.env` mit passendem Host-Age-Key in `.sops.yaml` (Groß-/Kleinschreibung im `path_regex` exakt prüfen).
