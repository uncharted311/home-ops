# SOPS & Secret-Verwaltung

- **Regeln ([`.sops.yaml`](../../.sops.yaml)):** Jede `applications/<stack>/secrets.sops.env` braucht vor dem Catch-All eine eigene `creation_rule` (Root-Age-Key + Host-Age-Key aus `/etc/sops/age/keys.txt`, `path_regex` case-sensitiv).
- **Taskfile-Befehle (Repo-Root):**
  - `task application:create-secrets` – erzeugt 39-stellige Secrets (`pwgen -s -y 39 1`)
  - `task application:sync-secrets` – aktualisiert Empfänger-Keys (`sops updatekeys -y`) für alle `applications/*/secrets.sops.env`, `all.sops.yml` & `public.sops.yml`
- **Neue `secrets.sops.env` verschlüsseln (Repo-Root):**
  ```sh
  sops --encrypt --input-type dotenv --output-type dotenv \
    --output ./applications/<stack>/secrets.sops.env ./applications/<stack>/secrets.env
  ```
- **Bestehende Datei bearbeiten:** `sops applications/<stack>/secrets.sops.env`
