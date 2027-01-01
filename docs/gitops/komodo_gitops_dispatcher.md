# Komodo Git-Diff-Dispatcher (`gitops-dispatcher`)

Selektiver GitOps-Dispatcher in [`applications/gitops-dispatcher`](../../applications/gitops-dispatcher/docker-compose.yml) ohne Einzel-Webhooks, `Config Files`-Listen oder TS-Actions.

## Ablauf
1. **Trigger:** Einziger GitHub-Push-Webhook → `https://cicd.${SECRET_DOMAIN}/listener/github/procedure/...` (`GitHub-Deploy`).
2. **Pre-Deploy ([`pre-deploy.sh`](../../applications/gitops-dispatcher/scripts/pre-deploy.sh)):** Läuft nach Pull auf `komodo` (`172.16.10.20`), diffed `queued_sha`/`last_deployed_sha..HEAD` via `git diff --no-renames --name-only`, schreibt `/opt/docker/gitops-dispatcher/queue/<seq>_<head>.job`. Erstlauf setzt Basis auf `HEAD` (ohne Redeploy); fehlende History/Force-Push bricht *Fail-Closed* mit Exit `1` ab.
3. **Dispatcher ([`dispatch.py`](../../applications/gitops-dispatcher/scripts/dispatch.py), `python:3.15-alpine`):**
   - API via `https://komodo.srv.${SECRET_DOMAIN}` (`ListTags` + `ListFullStacks`, Fallback `ListStacks`+`GetStack`); mappt Pfade über `config.run_directory` (z. B. `applications/victoriaMetrics` → `victoriametrics`).
   - Änderungen unter `applications/_default/nginx/` oder `certbot/` prüfen alle `docker-compose.yml` auf Nutzung (inkl. lokaler Overrides); überspringt `changeme` & sich selbst.
   - Führt erst `gitopsFirstStage` (`GetUpdate`-Polling bis `Complete`) und bei Erfolg `gitops` aus; `<job>.done` sichert Wiederaufnahme bei Teilfehlern; Fehler entfernen `/tmp/dispatcher-ok` (`unhealthy`); `os.execv` bei Selbständerung.

## Setup (Komodo & SOPS)
- **Service-User `gitops-dispatcher`:** Kein Admin/Write; nur **Base Permissions / Stacks: `Execute`** (+ optional `Logs`).
- **SOPS (`.sops.yaml` passt bereits für `applications/gitops-dispatcher/secrets.sops.env`):** `KOMODO_API_KEY`, `KOMODO_API_SECRET` → `sops -e -i secrets.sops.env`.
- **Stack `gitops-dispatcher`:** Server `komodo.srv.${SECRET_DOMAIN}` · Tags: **keins** (`gitops`/`gitopsFirstStage` weglassen!) · Repo `uncharted311/home-ops` (`Reclone: DISABLED`) · Run Dir `applications/gitops-dispatcher` · File `docker-compose.yml` · Webhooks `DISABLED` · Pre-Deploy `sh ../_default/hooks/pre-deploy.sh` (ruft `./scripts/pre-deploy.sh` automatisch auf) · Wrapper `sops exec-env secrets.sops.env '[[COMPOSE_COMMAND]]'` (`Apply To: up`).
- **Procedure `GitHub-Deploy`:** Alte Batch-Stages durch `Deploy Stack → gitops-dispatcher` ersetzen; Produktiv-Webhooks `DISABLED` (auch `truenas-sync` läuft via Tag `gitops` + `Force Recreate: ENABLED`, s. [truenas_monitoring.md](../monitoring/truenas_monitoring.md)).

## Betrieb & Recovery
```sh
docker logs -f gitops-dispatcher
ls -la /opt/docker/gitops-dispatcher/queue/
# Basis nach Force-Push manuell resetten:
git -C /etc/komodo/stacks/gitops-dispatcher rev-parse HEAD > /opt/docker/gitops-dispatcher/queued_sha
cp /opt/docker/gitops-dispatcher/queued_sha /opt/docker/gitops-dispatcher/last_deployed_sha
```
