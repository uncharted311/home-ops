# Komodo Pre-Deploy & Post-Deploy Hooks

Diese Dokumentation speichert das generische Komodo `Pre-Deploy`- und `Post-Deploy`-Setup für GitOps-Stacks unter `applications/` sowie die einheitliche Komodo-Stack-Konvention und stack-spezifische Erweiterungen (z. B. `grafana`).

## Stack-Konvention in Komodo (UI / Inventar)

- **Komodo Core:** `komodo.srv.<domain>` (Version gepinnt in [all.yml](../../infrastructure/ansible/inventory/group_vars/all.yml)), zentraler GitHub-Webhook-Listener über `https://cicd.<domain>/listener/github/...`.
- **Einheitliche Stack-Struktur:** Alle Stacks unter `applications/<stack>/` sind in Komodo identisch konfiguriert:
  - **Server:** `<host>.srv.<domain>` (bzw. zugehöriger Ziel-Host laut [hosts.yml](../../infrastructure/ansible/inventory/hosts.yml))
  - **Repo:** `uncharted311/home-ops` (`Reclone: DISABLED`)
  - **Run Directory:** `applications/<stack>` (z. B. `applications/arr-core`)
  - **File Paths:** `docker-compose.yml`
  - **Config Files:** Nicht einzeln manuell gepflegt (da `Pre-Deploy` Templates/Scripts nach `/opt/docker/...` synchronisiert und `Post-Deploy` per Hash-Vergleich gezielt neu lädt/startet)
  - **Webhooks & Deployment-Auslösung:** Bei allen Einzel-Stacks deaktiviert (inkl. `truenas-sync`, das regulär über das Tag `gitops` mitgesteuert wird); zentraler GitHub-Webhook läuft weiterhin über die Procedure `GitHub-Deploy` ([komodo_gitops_dispatcher.md](komodo_gitops_dispatcher.md)).
  - **Tags & Stages:**
    - Produktiv-Stacks tragen das Tag `gitops` (bzw. `gitopsFirstStage` für Stage 1).
    - `GitHub-Deploy` führt über `gitops-dispatcher` ein lokales `git diff` durch und deployt nur betroffene Stacks (erst `gitopsFirstStage`, danach `gitops`).
  - **Bekannte Namensabweichungen / Sonderfälle (Stack-Name → Repo-Ordner):**
    - `victoriametrics` → `applications/victoriaMetrics` (Komodo erzwingt Kleinschreibung bei Stack-Namen; wird vom `gitops-dispatcher` dynamisch über `run_directory` aufgelöst)
    - `changeme`: Stack-Template auf `komodo.srv.seifert.dev` (kein deployter Stack)
    - `honeypot64`: im Repo unter `applications/honeypot64/` vorhanden, aktuell nicht als Stack in Komodo angelegt
  - **Pre-Deploy / Post-Deploy:** Einheitlich die unten stehenden generischen Hooks; zusätzlich `sops exec-env secrets.sops.env '[[COMPOSE_COMMAND]]'`-Wrapper bei Stacks mit `secrets.sops.env`.

## Default Pre-Deploy (generisch)

```sh
APP="$(basename "$PWD")"
REPO_APPS="$(dirname "$PWD")"
DEFAULT_DIR="$REPO_APPS/_default"

# 1. Host-Basisverzeichnis & leere Env-Dateien bei Erst-Deployment anlegen
mkdir -p /opt/docker
[ -f /opt/docker/.env ] || (touch /opt/docker/.env && chmod 600 /opt/docker/.env)

# 2. Nginx nur einrichten, wenn im Stack verwendet
if grep -qE 'image:[[:space:]]*.*nginx' docker-compose.yml 2>/dev/null; then
  mkdir -p /opt/docker/nginx/includes /opt/docker/nginx/templates
  rm -f /opt/docker/nginx/*.conf /opt/docker/nginx/includes/* /opt/docker/nginx/templates/*

  # Eigene nginx.conf aus dem App-Ordner bevorzugen, sonst Fallback auf _default
  if [ -f "./nginx/nginx.conf" ]; then
    cp -fL "./nginx/nginx.conf" /opt/docker/nginx/nginx.conf
  elif [ -f "$DEFAULT_DIR/nginx/nginx.conf" ]; then
    cp -fL "$DEFAULT_DIR/nginx/nginx.conf" /opt/docker/nginx/nginx.conf
  fi

  # Includes: Zuerst _default kopieren, danach App-eigene Includes darueberkopieren
  for inc_dir in "$DEFAULT_DIR/nginx/includes" "./nginx/includes"; do
    if [ -d "$inc_dir" ]; then
      for f in "$inc_dir"/*; do
        [ -f "$f" ] && cp -fL "$f" /opt/docker/nginx/includes/
      done
    fi
  done

  # Zusaetzliche .conf-Dateien (ausser nginx.conf) sowie Templates aus dem App-Ordner kopieren
  find ./nginx -maxdepth 1 -type f -name '*.conf' ! -name 'nginx.conf' -exec cp -fL {} /opt/docker/nginx/ \; 2>/dev/null || true
  if [ -d "./nginx/templates" ]; then
    for f in ./nginx/templates/*; do
      [ -f "$f" ] && cp -fL "$f" /opt/docker/nginx/templates/
    done
  fi
fi

# 3. OpenResty (z. B. proxy) modular einrichten, wenn im Repo/Stack verwendet
if [ -d "./openresty" ] || grep -qE 'image:[[:space:]]*.*openresty' docker-compose.yml 2>/dev/null; then
  mkdir -p /opt/docker/openresty/includes /opt/docker/openresty/sites /opt/docker/openresty/templates /opt/docker/openresty/sites-enabled
  rm -f /opt/docker/openresty/*.conf /opt/docker/openresty/includes/* /opt/docker/openresty/sites/* /opt/docker/openresty/templates/*

  [ -f "./openresty/nginx.conf" ] && cp -fL "./openresty/nginx.conf" /opt/docker/openresty/nginx.conf

  for sub in includes sites templates; do
    if [ -d "./openresty/$sub" ]; then
      for f in "./openresty/$sub"/*; do
        [ -f "$f" ] && cp -fL "$f" "/opt/docker/openresty/$sub/"
      done
    fi
  done
fi

# 4. Certbot separat pruefen (fuer nginx- und openresty-Stacks)
if grep -qE 'image:[[:space:]]*.*certbot' docker-compose.yml 2>/dev/null; then
  mkdir -p /opt/docker/certbot/certs
  if [ -f "./certbot/certbot-entrypoint.sh" ]; then
    cp -fL "./certbot/certbot-entrypoint.sh" /opt/docker/certbot/certbot-entrypoint.sh
    chmod +x /opt/docker/certbot/certbot-entrypoint.sh
  elif [ -f "$DEFAULT_DIR/certbot/certbot-entrypoint.sh" ]; then
    cp -fL "$DEFAULT_DIR/certbot/certbot-entrypoint.sh" /opt/docker/certbot/certbot-entrypoint.sh
    chmod +x /opt/docker/certbot/certbot-entrypoint.sh
  fi
fi

# 5. Host-gemountete Stack-Scripts (z. B. /opt/docker/scripts bei proxy)
if [ -d "./scripts" ] && grep -qE '/opt/docker/scripts' docker-compose.yml 2>/dev/null; then
  mkdir -p /opt/docker/scripts
  rm -f /opt/docker/scripts/*
  for f in ./scripts/*; do
    [ -f "$f" ] && cp -fL "$f" /opt/docker/scripts/
  done
  find /opt/docker/scripts -type f -name '*.sh' -exec chmod +x {} +
fi

# 6. CrowdSec modular synchronisieren, sofern ./crowdsec im App-Ordner vorhanden ist
if [ -d "./crowdsec" ]; then
  if [ -d "./crowdsec/acquis.d" ] && grep -qE '/opt/docker/crowdsec/acquis\.d' docker-compose.yml 2>/dev/null; then
    mkdir -p /opt/docker/crowdsec/acquis.d
    rm -f /opt/docker/crowdsec/acquis.d/*.conf /opt/docker/crowdsec/acquis.d/*.yml /opt/docker/crowdsec/acquis.d/*.yaml
    for f in ./crowdsec/acquis.d/*; do
      [ -f "$f" ] && cp -fL "$f" /opt/docker/crowdsec/acquis.d/
    done
  fi

  if [ -d "./crowdsec/scripts" ] && grep -qE '/opt/docker/crowdsec/scripts' docker-compose.yml 2>/dev/null; then
    mkdir -p /opt/docker/crowdsec/scripts
    rm -f /opt/docker/crowdsec/scripts/*
    for f in ./crowdsec/scripts/*; do
      [ -f "$f" ] && cp -fL "$f" /opt/docker/crowdsec/scripts/
    done
    find /opt/docker/crowdsec/scripts -type f -name '*.sh' -exec chmod +x {} +
  fi

  if grep -qE '/opt/docker/crowdsec/config' docker-compose.yml 2>/dev/null; then
    mkdir -p /opt/docker/crowdsec/config
    for cs_dir in ./crowdsec/*; do
      [ -d "$cs_dir" ] || continue
      cs_name="$(basename "$cs_dir")"
      [ "$cs_name" = "scripts" ] && continue
      if [ "$cs_name" = "acquis.d" ] && grep -qE '/opt/docker/crowdsec/acquis\.d' docker-compose.yml 2>/dev/null; then
        continue
      fi
      mkdir -p "/opt/docker/crowdsec/config/$cs_name"
      cp -rfL "$cs_dir/." "/opt/docker/crowdsec/config/$cs_name/"
    done
  elif [ -d "./crowdsec/acquis.d" ] && ! grep -qE '/opt/docker/crowdsec/acquis\.d' docker-compose.yml 2>/dev/null; then
    mkdir -p /opt/docker/crowdsec/acquis.d
    rm -f /opt/docker/crowdsec/acquis.d/*.conf /opt/docker/crowdsec/acquis.d/*.yml /opt/docker/crowdsec/acquis.d/*.yaml
    for f in ./crowdsec/acquis.d/*; do
      [ -f "$f" ] && cp -fL "$f" /opt/docker/crowdsec/acquis.d/
    done
  fi
fi

# 7. Grafana-Datenverzeichnis-Rechte sicherstellen (UID/GID 472), falls im Compose genutzt
if grep -qE '/opt/docker/grafana/data' docker-compose.yml 2>/dev/null; then
  if [ ! -d /opt/docker/grafana/data ]; then
    mkdir -p /opt/docker/grafana/data
    chown 472:472 /opt/docker/grafana/data
  elif [ "$(stat -c '%u:%g' /opt/docker/grafana/data 2>/dev/null)" != "472:472" ]; then
    chown -R 472:472 /opt/docker/grafana/data
  fi
fi
```

## Default Post-Deploy (generisch + Grafana / ZTNA / Status)

```sh
# Nginx nur neu laden/starten, wenn der Container läuft und sich Configs/Templates geändert haben
if [ -d /opt/docker/nginx ] && docker ps --format '{{.Names}}' | grep -qx 'nginx'; then
  NGINX_TMPL_FILES=$(find /opt/docker/nginx/templates -type f 2>/dev/null | sort)
  NGINX_FILES=$(find /opt/docker/nginx -maxdepth 2 -type f 2>/dev/null | sort)
  NGINX_TMPL_HASH=$([ -n "$NGINX_TMPL_FILES" ] && printf '%s\n' "$NGINX_TMPL_FILES" | xargs md5sum | md5sum | cut -d' ' -f1 || echo "")
  NGINX_HASH=$([ -n "$NGINX_FILES" ] && printf '%s\n' "$NGINX_FILES" | xargs md5sum | md5sum | cut -d' ' -f1 || echo "")
  if [ -n "$NGINX_TMPL_HASH" ] && [ "$NGINX_TMPL_HASH" != "$(cat /tmp/nginx_templates.md5 2>/dev/null)" ]; then
    docker restart nginx >/dev/null 2>&1 && echo "$NGINX_TMPL_HASH" > /tmp/nginx_templates.md5 && echo "$NGINX_HASH" > /tmp/nginx_total.md5
  elif [ -n "$NGINX_HASH" ] && [ "$NGINX_HASH" != "$(cat /tmp/nginx_total.md5 2>/dev/null)" ]; then
    docker exec nginx nginx -t >/dev/null 2>&1 && docker exec nginx nginx -s reload && echo "$NGINX_HASH" > /tmp/nginx_total.md5
  fi
fi

# OpenResty / Proxy: Config-Generator & OpenResty neu starten, wenn Templates/Configs/Scripts geändert wurden
if [ -d /opt/docker/openresty ] && docker ps --format '{{.Names}}' | grep -qx 'openresty'; then
  OPENRESTY_FILES=$(find /opt/docker/openresty/nginx.conf /opt/docker/openresty/includes /opt/docker/openresty/sites /opt/docker/openresty/templates /opt/docker/scripts -type f 2>/dev/null | sort)
  if [ -n "$OPENRESTY_FILES" ]; then
    OPENRESTY_HASH=$(printf '%s\n' "$OPENRESTY_FILES" | xargs md5sum | md5sum | cut -d' ' -f1)
    if [ "$OPENRESTY_HASH" != "$(cat /tmp/openresty_total.md5 2>/dev/null)" ]; then
      if docker ps --format '{{.Names}}' | grep -qx 'proxy-config-generator'; then
        docker restart proxy-config-generator >/dev/null 2>&1
        i=0
        while [ "$i" -lt 20 ]; do
          [ "$(docker inspect -f '{{.State.Health.Status}}' proxy-config-generator 2>/dev/null)" = "healthy" ] && break
          sleep 1
          i=$((i + 1))
        done
      fi
      docker restart openresty >/dev/null 2>&1 && echo "$OPENRESTY_HASH" > /tmp/openresty_total.md5
    fi
  fi
fi

# CrowdSec nur neu starten, wenn der Container läuft und sich acquis-Dateien oder Custom-Scripts geändert haben
if docker ps --format '{{.Names}}' | grep -qx 'crowdsec'; then
  CROWDSEC_FILES=$(find /opt/docker/crowdsec/acquis.d /opt/docker/crowdsec/config/acquis.d /opt/docker/crowdsec/scripts -maxdepth 2 -type f \( -name "*.conf" -o -name "*.yml" -o -name "*.yaml" -o -name "*.sh" \) 2>/dev/null | sort)
  if [ -n "$CROWDSEC_FILES" ]; then
    CROWDSEC_HASH=$(printf '%s\n' "$CROWDSEC_FILES" | xargs md5sum | md5sum | cut -d' ' -f1)
    if [ "$CROWDSEC_HASH" != "$(cat /tmp/crowdsec_acquis_total.md5 2>/dev/null)" ]; then
      docker restart crowdsec >/dev/null 2>&1 && echo "$CROWDSEC_HASH" > /tmp/crowdsec_acquis_total.md5
    fi
  fi
fi

# Grafana Dashboard-Sync nur neu starten, wenn Container läuft und sich Dashboards/Wrapper geändert haben
if docker ps --format '{{.Names}}' | grep -qx 'grafana-dashboard-sync'; then
  SYNC_FILES=$(find ./scripts ./dashboards -type f 2>/dev/null | sort)
  if [ -n "$SYNC_FILES" ]; then
    GRAFANA_SYNC_HASH=$(printf '%s\n' "$SYNC_FILES" | xargs md5sum | md5sum | cut -d' ' -f1)
    if [ "$GRAFANA_SYNC_HASH" != "$(cat /tmp/grafana_sync_total.md5 2>/dev/null)" ]; then
      docker restart grafana-dashboard-sync >/dev/null 2>&1 && echo "$GRAFANA_SYNC_HASH" > /tmp/grafana_sync_total.md5
    fi
  fi
fi

# Grafana nur neu starten, wenn Container läuft und sich Provisioning (Datasources/Dashboards-Provider) geändert hat
if [ -d ./provisioning ] && docker ps --format '{{.Names}}' | grep -qx 'grafana'; then
  PROV_FILES=$(find ./provisioning -type f 2>/dev/null | sort)
  if [ -n "$PROV_FILES" ]; then
    GRAFANA_PROV_HASH=$(printf '%s\n' "$PROV_FILES" | xargs md5sum | md5sum | cut -d' ' -f1)
    if [ "$GRAFANA_PROV_HASH" != "$(cat /tmp/grafana_prov_total.md5 2>/dev/null)" ]; then
      docker restart grafana >/dev/null 2>&1 && echo "$GRAFANA_PROV_HASH" > /tmp/grafana_prov_total.md5
    fi
  fi
fi

# ZTNA: Config-Generator & abhängige Dienste nur neu starten, wenn sich Templates/Scripts geändert haben
if docker ps --format '{{.Names}}' | grep -qx 'ztna-config-generator'; then
  ZTNA_TRAEFIK_FILES=$(find ./scripts ./traefik -type f 2>/dev/null | sort)
  ZTNA_PANGOLIN_FILES=$(find ./scripts ./pangolin -type f 2>/dev/null | sort)
  ZTNA_TRAEFIK_HASH=$([ -n "$ZTNA_TRAEFIK_FILES" ] && printf '%s\n' "$ZTNA_TRAEFIK_FILES" | xargs md5sum | md5sum | cut -d' ' -f1 || echo "")
  ZTNA_PANGOLIN_HASH=$([ -n "$ZTNA_PANGOLIN_FILES" ] && printf '%s\n' "$ZTNA_PANGOLIN_FILES" | xargs md5sum | md5sum | cut -d' ' -f1 || echo "")

  NEED_TRAEFIK_RESTART=0
  NEED_PANGOLIN_RESTART=0
  [ -n "$ZTNA_TRAEFIK_HASH" ] && [ "$ZTNA_TRAEFIK_HASH" != "$(cat /tmp/ztna_traefik_total.md5 2>/dev/null)" ] && NEED_TRAEFIK_RESTART=1
  [ -n "$ZTNA_PANGOLIN_HASH" ] && [ "$ZTNA_PANGOLIN_HASH" != "$(cat /tmp/ztna_pangolin_total.md5 2>/dev/null)" ] && NEED_PANGOLIN_RESTART=1

  if [ "$NEED_TRAEFIK_RESTART" = "1" ] || [ "$NEED_PANGOLIN_RESTART" = "1" ]; then
    docker restart ztna-config-generator >/dev/null 2>&1
    i=0
    while [ "$i" -lt 20 ]; do
      [ "$(docker inspect -f '{{.State.Health.Status}}' ztna-config-generator 2>/dev/null)" = "healthy" ] && break
      sleep 1
      i=$((i + 1))
    done
    if [ "$NEED_PANGOLIN_RESTART" = "1" ]; then
      docker restart pangolin >/dev/null 2>&1 && echo "$ZTNA_PANGOLIN_HASH" > /tmp/ztna_pangolin_total.md5
    fi
    if [ "$NEED_TRAEFIK_RESTART" = "1" ]; then
      docker restart traefik >/dev/null 2>&1 && echo "$ZTNA_TRAEFIK_HASH" > /tmp/ztna_traefik_total.md5
    fi
  fi
fi

# Status: Gatus / wan-probe nur neu starten, wenn sich Templates/Scripts geändert haben
if docker ps --format '{{.Names}}' | grep -qx 'status-config-generator'; then
  STATUS_FILES=$(find ./scripts ./gatus -type f 2>/dev/null | sort)
  if [ -n "$STATUS_FILES" ]; then
    STATUS_HASH=$(printf '%s\n' "$STATUS_FILES" | xargs md5sum | md5sum | cut -d' ' -f1)
    if [ "$STATUS_HASH" != "$(cat /tmp/status_config_total.md5 2>/dev/null)" ]; then
      docker restart status-config-generator >/dev/null 2>&1
      i=0
      while [ "$i" -lt 20 ]; do
        [ "$(docker inspect -f '{{.State.Health.Status}}' status-config-generator 2>/dev/null)" = "healthy" ] && break
        sleep 1
        i=$((i + 1))
      done
      docker ps --format '{{.Names}}' | grep -qx 'gatus' && docker restart gatus >/dev/null 2>&1
      docker ps --format '{{.Names}}' | grep -qx 'wan-probe' && docker restart wan-probe >/dev/null 2>&1
      echo "$STATUS_HASH" > /tmp/status_config_total.md5
    fi
  fi
fi

# VictoriaMetrics: Monitoring-Config-Generator & abhängige Services bei Änderungen neu laden
if docker ps --format '{{.Names}}' | grep -qx 'monitoring-config-generator'; then
  MON_FILES=$(find ./scripts ./alertmanager ./mktxp ./victoria -type f 2>/dev/null | sort)
  if [ -n "$MON_FILES" ]; then
    MON_HASH=$(printf '%s\n' "$MON_FILES" | xargs md5sum | md5sum | cut -d' ' -f1)
    if [ "$MON_HASH" != "$(cat /tmp/monitoring_config_total.md5 2>/dev/null)" ]; then
      docker restart monitoring-config-generator >/dev/null 2>&1
      i=0
      while [ "$i" -lt 20 ]; do
        [ "$(docker inspect -f '{{.State.Health.Status}}' monitoring-config-generator 2>/dev/null)" = "healthy" ] && break
        sleep 1
        i=$((i + 1))
      done
      docker ps --format '{{.Names}}' | grep -qx 'mikrotik-mktxp' && docker restart mikrotik-mktxp >/dev/null 2>&1
      docker ps --format '{{.Names}}' | grep -qx 'alertmanager' && docker restart alertmanager >/dev/null 2>&1
      docker ps --format '{{.Names}}' | grep -qx 'nginx' && docker exec nginx nginx -t >/dev/null 2>&1 && docker exec nginx nginx -s reload >/dev/null 2>&1
      echo "$MON_HASH" > /tmp/monitoring_config_total.md5
    fi
  fi
fi
```

## Hinweise
- Bei Änderungen an `/opt/docker/nginx/templates/*.template` wird `nginx` über den separaten Template-Hash gezielt per `docker restart nginx` neu gestartet (damit `envsubst` neu läuft); bei Änderungen nur an `nginx.conf` oder `includes/` genügt `nginx -s reload`.
- Für `proxy` prüft der OpenResty-Block Änderungen an `nginx.conf`, `includes/`, `sites/`, `templates/` und `scripts/`, startet erst `proxy-config-generator` (wartet auf `healthy`) und danach `openresty` neu (`logs/` und `sites-enabled/` sind bewusst aus dem Hash ausgeschlossen).
- Für `grafana` sind `./dashboards`, `./scripts/sync-dashboards.sh` und `./provisioning` bereits als relative `./`-Mounts in `applications/grafana/docker-compose.yml` eingebunden und brauchen keinen Kopier-Schritt nach `/opt/docker/`.
