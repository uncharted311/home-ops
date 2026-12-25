# Komodo Selektiver Git-Diff-Dispatcher (`gitops-dispatcher`)

Der Stack [`applications/gitops-dispatcher`](../../applications/gitops-dispatcher/docker-compose.yml) ersetzt den pauschalen `Batch Deploy Stack If Changed`-Durchlauf in Komodo durch einen update-stabilen, selektiven Git-Diff-Dispatcher – **ohne** Einzel-Webhooks pro Stack, **ohne** manuelle `Config Files`-Listen und **ohne** Komodo-TypeScript-Actions.

## Architektur & Ablauf

1. **Zentraler Trigger bleibt unverändert:** GitHub sendet weiterhin genau einen Push-Webhook an `https://cicd.<domain>/listener/github/procedure/...` (`GitHub-Deploy`).
2. **`Pre-Deploy` (`pre-deploy.sh`):** Komodo pullt `uncharted311/home-ops` auf `komodo` (`172.16.10.20`) und führt [`pre-deploy.sh`](../../applications/gitops-dispatcher/scripts/pre-deploy.sh) aus:
   - Vergleicht `queued_sha` (bzw. `last_deployed_sha`) gegen `HEAD` per `git diff --no-renames --name-only`.
   - Schreibt einen fortlaufend nummerierten Job nach `/opt/docker/gitops-dispatcher/queue/<seq>_<head>.job`.
   - **Erstlauf:** Initialisiert `last_deployed_sha` und `queued_sha` auf `HEAD`, ohne alle Stacks neu auszurollen.
   - **Force-Push / fehlende History:** Bricht *Fail-Closed* mit Exit-Code `1` ab (kein ungewollter Massen-Redeploy).
3. **Dispatcher-Container (`dispatch.py`):** [`dispatch.py`](../../applications/gitops-dispatcher/scripts/dispatch.py) läuft als gehärteter `python:3.15-alpine`-Container auf `komodo`:
   - Liest dynamisch `ListTags` + `ListFullStacks` (Fallback: `ListStacks` + `GetStack`) über `https://komodo.srv.seifert.dev`.
   - Mappt geänderte Pfade automatisch über `config.run_directory` auf den Komodo-Stacknamen (löst z. B. `applications/victoriaMetrics` → `victoriametrics` ohne Hardcoding auf).
   - Prüft bei Änderungen unter `applications/_default/nginx/` bzw. `applications/_default/certbot/` automatisch alle `docker-compose.yml` im Repo auf `nginx`-/`certbot`-Nutzung (inkl. lokaler Overrides wie `./nginx/nginx.conf` oder `./certbot/certbot-entrypoint.sh`).
   - Überspringt Templates (`changeme`) sowie sich selbst (`gitops-dispatcher`).
   - Deployt Stage 1 (`gitopsFirstStage`) vollständig (inkl. `GetUpdate`-Polling bis `Complete`) und startet erst bei Erfolg Stage 2 (`gitops`).
   - Persistiert erledigte Stacks pro Job in `<job>.done`, sodass bei Teilfehlern nur fehlgeschlagene Stacks erneut versucht werden; bei Fehlern wird der Container-Healthcheck (`/tmp/dispatcher-ok`) entfernt (`unhealthy`).
   - Aktualisiert sich nach abgeschlossenen Jobs per `os.execv` automatisch, wenn `scripts/dispatch.py` geändert wurde.

## Einmalige Einrichtung in Komodo & SOPS

### 1. Komodo Service-User & API-Key (Least Privilege)
In Komodo UI unter **Settings → Users → New Service User**:
- **Name:** `gitops-dispatcher`
- **Rechte:** **Kein** Admin und **keine** Server-/Write-Rechte. Ausschließlich **Base Permissions / Stacks: `Execute`** (optional zusätzlich `Logs`, damit Fehlerzeilen im Dispatcher-Log erscheinen).
- API-Key + API-Secret erzeugen.

### 2. `secrets.sops.env` verschlüsselt anlegen
Die Regel für `applications/gitops-dispatcher/secrets.sops.env` (Root-Key + `komodo` Host-Key) ist in [`.sops.yaml`](../../.sops.yaml) hinterlegt. Im Ordner `applications/gitops-dispatcher/`:

```sh
cat <<'EOF' > secrets.sops.env
KOMODO_API_KEY=<DEIN_KEY>
KOMODO_API_SECRET=<DEIN_SECRET>
EOF
sops -e -i secrets.sops.env
```

### 3. Stack `gitops-dispatcher` in Komodo anlegen
- **Server:** `komodo.srv.seifert.dev`
- **Tags:** **weder** `gitops` **noch** `gitopsFirstStage` (damit er sich nicht selbst triggert)
- **Repo:** `uncharted311/home-ops` · **Reclone:** `DISABLED`
- **Run Directory:** `applications/gitops-dispatcher`
- **File Paths:** `docker-compose.yml`
- **Webhooks:** `DISABLED` (Trigger läuft über `GitHub-Deploy`)
- **Pre Deploy:** `sh ./scripts/pre-deploy.sh`
- **Post Deploy:** *(leer lassen)*
- **Wrapper:** `sops exec-env secrets.sops.env '[[COMPOSE_COMMAND]]'` (`Apply To: up`)

### 4. `GitHub-Deploy` Procedure umstellen
In der bestehenden Procedure `GitHub-Deploy` die beiden `Batch Deploy Stack If Changed`-Stages entfernen und stattdessen **eine Stage** anlegen:
- **Execution:** `Deploy Stack` → **Target:** `gitops-dispatcher`
- Alle Einzel-Webhooks an Produktiv-Stacks bleiben `DISABLED`.
- **Hinweis zu `truenas-sync`:** Falls `truenas-sync` seinen eigenen Webhook laut [truenas_monitoring.md](truenas_monitoring.md) behält, sollte er nicht zusätzlich über `gitops` getriggert werden (sonst doppelte Auslösung); alternativ den separaten Webhook deaktivieren und ihn über das `gitops`-Tag vom Dispatcher mitsteuern lassen.

## Betrieb & Recovery
- **Logs prüfen (auf `komodo`):** `docker logs -f gitops-dispatcher`
- **Queue-Status (auf `komodo`):** `ls -la /opt/docker/gitops-dispatcher/queue/`
- **Nach Force-Push zurücksetzen:** Betroffene Stacks einmal manuell deployen und auf `komodo` den aktuellen Commit als Basis setzen:
  ```sh
  git -C /etc/komodo/stacks/gitops-dispatcher rev-parse HEAD > /opt/docker/gitops-dispatcher/queued_sha
  cp /opt/docker/gitops-dispatcher/queued_sha /opt/docker/gitops-dispatcher/last_deployed_sha
  ```
