# Komodo Pre-Deploy & Post-Deploy Hooks

Generisches `Pre-Deploy`/`Post-Deploy`-Setup und UI-Konvention für `applications/`-Stacks.

## Stack-Konvention
- **Core:** `komodo.srv.${SECRET_DOMAIN}` (Version in [all.yml](../../infrastructure/ansible/inventory/group_vars/all.yml)), zentraler GitHub-Listener `https://cicd.${SECRET_DOMAIN}/listener/github/...`.
- **Standard-Felder je Stack:** Server `<host>.srv.${SECRET_DOMAIN}` laut [hosts.yml](../../infrastructure/ansible/inventory/hosts.yml) · Repo `uncharted311/home-ops` (`Reclone: DISABLED`) · Run Directory `applications/<stack>` · File Paths `docker-compose.yml` · Config Files leer (durch Hooks verwaltet) · Einzel-Webhooks `DISABLED` (inkl. `truenas-sync`; Auslösung zentral über Procedure `GitHub-Deploy` / [komodo_gitops_dispatcher.md](komodo_gitops_dispatcher.md)).
- **Tags & Stages:** `gitopsFirstStage` (Stage 1) → `gitops` (Stage 2).
- **Sonderfälle:** `victoriametrics` → `applications/victoriaMetrics` (Komodo-Lowercase, via `run_directory` aufgelöst) · `changeme` = Template · `honeypot64` = im Repo, nicht in Komodo angelegt · `sops exec-env secrets.sops.env '[[COMPOSE_COMMAND]]'` Wrapper bei Stacks mit `secrets.sops.env`.

## Default Pre-Deploy

```sh
APP="$(basename "$PWD")"
REPO_APPS="$(dirname "$PWD")"
DEFAULT_DIR="$REPO_APPS/_default"

mkdir -p /opt/docker
[ -f /opt/docker/.env ] || (touch /opt/docker/.env && chmod 600 /opt/docker/.env)

if grep -qE 'image:[[:space:]]*.*nginx' docker-compose.yml 2>/dev/null; then
  mkdir -p /opt/docker/nginx/includes /opt/docker/nginx/templates
  rm -f /opt/docker/nginx/*.conf /opt/docker/nginx/includes/* /opt/docker/nginx/templates/*
  if [ -f "./nginx/nginx.conf" ]; then
    cp -fL "./nginx/nginx.conf" /opt/docker/nginx/nginx.conf
  elif [ -f "$DEFAULT_DIR/nginx/nginx.conf" ]; then
    cp -fL "$DEFAULT_DIR/nginx/nginx.conf" /opt/docker/nginx/nginx.conf
  fi
  for inc_dir in "$DEFAULT_DIR/nginx/includes" "./nginx/includes"; do
    if [ -d "$inc_dir" ]; then
      for f in "$inc_dir"/*; do
        [ -f "$f" ] && cp -fL "$f" /opt/docker/nginx/includes/
      done
    fi
  done
  find ./nginx -maxdepth 1 -type f -name '*.conf' ! -name 'nginx.conf' -exec cp -fL {} /opt/docker/nginx/ \; 2>/dev/null || true
  if [ -d "./nginx/templates" ]; then
    for f in ./nginx/templates/*; do
      [ -f "$f" ] && cp -fL "$f" /opt/docker/nginx/templates/
    done
  fi
fi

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

if [ -d "./scripts" ] && grep -qE '/opt/docker/scripts' docker-compose.yml 2>/dev/null; then
  mkdir -p /opt/docker/scripts
  rm -f /opt/docker/scripts/*
  for f in ./scripts/*; do
    [ -f "$f" ] && cp -fL "$f" /opt/docker/scripts/
  done
  find /opt/docker/scripts -type f -name '*.sh' -exec chmod +x {} +
fi

if [ -d "./scripts" ] && grep -qE '/opt/docker/crowdsec-central' docker-compose.yml 2>/dev/null; then
  mkdir -p /opt/docker/crowdsec-central
  rm -f /opt/docker/crowdsec-central/*.sh
  for f in ./scripts/*.sh; do
    [ -f "$f" ] && cp -fL "$f" /opt/docker/crowdsec-central/
  done
  find /opt/docker/crowdsec-central -maxdepth 1 -type f -name '*.sh' -exec chmod +x {} +
fi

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
    for cs_file in ./crowdsec/*; do
      [ -f "$cs_file" ] && cp -fL "$cs_file" /opt/docker/crowdsec/config/
    done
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

if grep -qE '/opt/docker/grafana/data' docker-compose.yml 2>/dev/null; then
  if [ ! -d /opt/docker/grafana/data ]; then
    mkdir -p /opt/docker/grafana/data
    chown 472:472 /opt/docker/grafana/data
  elif [ "$(stat -c '%u:%g' /opt/docker/grafana/data 2>/dev/null)" != "472:472" ]; then
    chown -R 472:472 /opt/docker/grafana/data
  fi
fi
```

## Default Post-Deploy

```sh
if [ -d /opt/docker/nginx ] && docker ps --format '{{.Names}}' | grep -qx 'nginx'; then
  NGINX_FILES=$(find /opt/docker/nginx -maxdepth 2 -type f 2>/dev/null | sort)
  NGINX_HASH=$([ -n "$NGINX_FILES" ] && printf '%s\n' "$NGINX_FILES" | xargs md5sum | md5sum | cut -d' ' -f1 || echo "")
  if [ -n "$NGINX_HASH" ] && [ "$NGINX_HASH" != "$(cat /tmp/nginx_total.md5 2>/dev/null)" ]; then
    docker restart nginx >/dev/null 2>&1 && echo "$NGINX_HASH" > /tmp/nginx_total.md5
  fi
fi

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

if docker ps --format '{{.Names}}' | grep -qx 'crowdsec'; then
  CROWDSEC_FILES=$(find /opt/docker/crowdsec/acquis.d /opt/docker/crowdsec/config/acquis.d /opt/docker/crowdsec/config/notifications /opt/docker/crowdsec/config/profiles.yaml /opt/docker/crowdsec/scripts -maxdepth 2 -type f \( -name "*.conf" -o -name "*.yml" -o -name "*.yaml" -o -name "*.template" -o -name "*.sh" \) 2>/dev/null | sort)
  if [ -n "$CROWDSEC_FILES" ]; then
    CROWDSEC_HASH=$(printf '%s\n' "$CROWDSEC_FILES" | xargs md5sum | md5sum | cut -d' ' -f1)
    if [ "$CROWDSEC_HASH" != "$(cat /tmp/crowdsec_acquis_total.md5 2>/dev/null)" ]; then
      docker restart crowdsec >/dev/null 2>&1 && echo "$CROWDSEC_HASH" > /tmp/crowdsec_acquis_total.md5
    fi
  fi
fi

if docker ps --format '{{.Names}}' | grep -qx 'grafana-dashboard-sync'; then
  SYNC_FILES=$(find ./scripts ./dashboards -type f 2>/dev/null | sort)
  if [ -n "$SYNC_FILES" ]; then
    GRAFANA_SYNC_HASH=$(printf '%s\n' "$SYNC_FILES" | xargs md5sum | md5sum | cut -d' ' -f1)
    if [ "$GRAFANA_SYNC_HASH" != "$(cat /tmp/grafana_sync_total.md5 2>/dev/null)" ]; then
      docker restart grafana-dashboard-sync >/dev/null 2>&1 && echo "$GRAFANA_SYNC_HASH" > /tmp/grafana_sync_total.md5
    fi
  fi
fi

if [ -d ./provisioning ] && docker ps --format '{{.Names}}' | grep -qx 'grafana'; then
  PROV_FILES=$(find ./provisioning -type f 2>/dev/null | sort)
  if [ -n "$PROV_FILES" ]; then
    GRAFANA_PROV_HASH=$(printf '%s\n' "$PROV_FILES" | xargs md5sum | md5sum | cut -d' ' -f1)
    if [ "$GRAFANA_PROV_HASH" != "$(cat /tmp/grafana_prov_total.md5 2>/dev/null)" ]; then
      docker restart grafana >/dev/null 2>&1 && echo "$GRAFANA_PROV_HASH" > /tmp/grafana_prov_total.md5
    fi
  fi
fi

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
    [ "$NEED_PANGOLIN_RESTART" = "1" ] && docker restart pangolin >/dev/null 2>&1 && echo "$ZTNA_PANGOLIN_HASH" > /tmp/ztna_pangolin_total.md5
    [ "$NEED_TRAEFIK_RESTART" = "1" ] && docker restart traefik >/dev/null 2>&1 && echo "$ZTNA_TRAEFIK_HASH" > /tmp/ztna_traefik_total.md5
  fi
fi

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

- **Hinweise:** `nginx` braucht `docker restart nginx` (Einzel-Bind-Mount `nginx.conf` übernimmt sonst nach `rm -f`+`cp` keine neue Inode; zudem läuft `envsubst`). `proxy` exkludiert `logs/` & `sites-enabled/` vom Hash. `grafana` nutzt direkt relative `./`-Mounts (`dashboards`, `scripts`, `provisioning`).
