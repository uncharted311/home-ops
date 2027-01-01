#!/bin/sh
set -eu

REPO_APPS="$(cd .. && pwd)"
DEFAULT_DIR="$REPO_APPS/_default"
COMPOSE_FILE="docker-compose.yml"

has_compose_match() {
  [ -f "$COMPOSE_FILE" ] && grep -qE "$1" "$COMPOSE_FILE" 2>/dev/null
}

clean_dir_files() {
  _dir="$1"
  _pat="${2:-*}"
  [ -d "$_dir" ] || return 0
  find "$_dir" -maxdepth 1 -name "$_pat" \( -type f -o -type l \) -exec rm -f {} +
}

# 1. Host-Basisverzeichnis & leere .env bei Erst-Deployment
mkdir -p /opt/docker
if [ ! -f /opt/docker/.env ]; then
  touch /opt/docker/.env
  chmod 600 /opt/docker/.env
fi

# 2. Nginx-Configs (/opt/docker/nginx)
if has_compose_match 'image:[[:space:]]*.*nginx|/opt/docker/nginx/'; then
  mkdir -p /opt/docker/nginx/includes /opt/docker/nginx/templates
  clean_dir_files /opt/docker/nginx '*.conf'
  clean_dir_files /opt/docker/nginx/includes
  clean_dir_files /opt/docker/nginx/templates

  if [ -f "./nginx/nginx.conf" ]; then
    cp -fL "./nginx/nginx.conf" /opt/docker/nginx/nginx.conf
  elif [ -f "$DEFAULT_DIR/nginx/nginx.conf" ]; then
    cp -fL "$DEFAULT_DIR/nginx/nginx.conf" /opt/docker/nginx/nginx.conf
  fi

  for inc_dir in "$DEFAULT_DIR/nginx/includes" "./nginx/includes"; do
    if [ -d "$inc_dir" ]; then
      for f in "$inc_dir"/*; do
        if [ -f "$f" ]; then
          cp -fL "$f" /opt/docker/nginx/includes/
        fi
      done
    fi
  done

  if [ -d "./nginx" ]; then
    find ./nginx -maxdepth 1 -type f -name '*.conf' ! -name 'nginx.conf' -exec cp -fL {} /opt/docker/nginx/ \; 2>/dev/null || true
  fi
  if [ -d "./nginx/templates" ]; then
    for f in ./nginx/templates/*; do
      if [ -f "$f" ]; then
        cp -fL "$f" /opt/docker/nginx/templates/
      fi
    done
  fi

  # Platzhalter fuer dynamische Admin-Whitelist bei Erststart (CrowdSec-Zentrale)
  if has_compose_match '/opt/docker/nginx/admin\.conf'; then
    mkdir -p /opt/docker/nginx/admin.conf
    [ -f /opt/docker/nginx/admin.conf/map_whitelist.conf ] || touch /opt/docker/nginx/admin.conf/map_whitelist.conf
    [ -f /opt/docker/nginx/admin.conf/whitelist_admin.conf ] || touch /opt/docker/nginx/admin.conf/whitelist_admin.conf
  fi
fi

# 3. OpenResty-Configs (/opt/docker/openresty)
if [ -d "./openresty" ] || has_compose_match 'image:[[:space:]]*.*openresty|/opt/docker/openresty/'; then
  mkdir -p /opt/docker/openresty/includes /opt/docker/openresty/sites /opt/docker/openresty/templates /opt/docker/openresty/sites-enabled /opt/docker/openresty/logs
  clean_dir_files /opt/docker/openresty '*.conf'
  clean_dir_files /opt/docker/openresty/includes
  clean_dir_files /opt/docker/openresty/sites
  clean_dir_files /opt/docker/openresty/templates
  if [ -f "./openresty/nginx.conf" ]; then
    cp -fL "./openresty/nginx.conf" /opt/docker/openresty/nginx.conf
  fi
  for sub in includes sites templates; do
    if [ -d "./openresty/$sub" ]; then
      for f in "./openresty/$sub"/*; do
        if [ -f "$f" ]; then
          cp -fL "$f" "/opt/docker/openresty/$sub/"
        fi
      done
    fi
  done
fi

# 4. Certbot-Entrypoint & Zertifikatsverzeichnis
if has_compose_match 'image:[[:space:]]*.*certbot|/opt/docker/certbot/'; then
  mkdir -p /opt/docker/certbot/certs
  if [ -f "./certbot/certbot-entrypoint.sh" ]; then
    cp -fL "./certbot/certbot-entrypoint.sh" /opt/docker/certbot/certbot-entrypoint.sh
    chmod +x /opt/docker/certbot/certbot-entrypoint.sh
  elif [ -f "$DEFAULT_DIR/certbot/certbot-entrypoint.sh" ]; then
    cp -fL "$DEFAULT_DIR/certbot/certbot-entrypoint.sh" /opt/docker/certbot/certbot-entrypoint.sh
    chmod +x /opt/docker/certbot/certbot-entrypoint.sh
  fi
fi

# 5. Host-Skripte (/opt/docker/scripts & /opt/docker/crowdsec-central)
if [ -d "./scripts" ] && has_compose_match '/opt/docker/scripts([:/]|$)'; then
  mkdir -p /opt/docker/scripts
  clean_dir_files /opt/docker/scripts
  for f in ./scripts/*; do
    if [ -f "$f" ]; then
      cp -fL "$f" /opt/docker/scripts/
    fi
  done
  find /opt/docker/scripts -type f -name '*.sh' -exec chmod +x {} +
fi

if [ -d "./scripts" ] && has_compose_match '/opt/docker/crowdsec-central'; then
  mkdir -p /opt/docker/crowdsec-central
  clean_dir_files /opt/docker/crowdsec-central '*.sh'
  for f in ./scripts/*.sh; do
    if [ -f "$f" ]; then
      cp -fL "$f" /opt/docker/crowdsec-central/
    fi
  done
  find /opt/docker/crowdsec-central -maxdepth 1 -type f -name '*.sh' -exec chmod 750 {} +
fi

# 6. CrowdSec-Verzeichnisse & Configs (additiv fuer /opt/docker/crowdsec/config)
if has_compose_match '/opt/docker/crowdsec/data'; then
  mkdir -p /opt/docker/crowdsec/data
fi
if has_compose_match '/opt/docker/crowdsec-db'; then
  mkdir -p /opt/docker/crowdsec-db
fi
if has_compose_match '/opt/docker/crowdsec/cf-sync'; then
  mkdir -p /opt/docker/crowdsec/cf-sync
  if [ "$(stat -c '%u:%g' /opt/docker/crowdsec/cf-sync 2>/dev/null || echo '')" != "65532:65532" ]; then
    chown -R 65532:65532 /opt/docker/crowdsec/cf-sync
  fi
fi

if [ -d "./crowdsec" ]; then
  if [ -d "./crowdsec/acquis.d" ] && has_compose_match '/opt/docker/crowdsec/acquis\.d'; then
    mkdir -p /opt/docker/crowdsec/acquis.d
    clean_dir_files /opt/docker/crowdsec/acquis.d '*.conf'
    clean_dir_files /opt/docker/crowdsec/acquis.d '*.yml'
    clean_dir_files /opt/docker/crowdsec/acquis.d '*.yaml'
    for f in ./crowdsec/acquis.d/*; do
      if [ -f "$f" ]; then
        cp -fL "$f" /opt/docker/crowdsec/acquis.d/
      fi
    done
  fi

  if [ -d "./crowdsec/scripts" ] && has_compose_match '/opt/docker/crowdsec/scripts'; then
    mkdir -p /opt/docker/crowdsec/scripts
    clean_dir_files /opt/docker/crowdsec/scripts
    for f in ./crowdsec/scripts/*; do
      if [ -f "$f" ]; then
        cp -fL "$f" /opt/docker/crowdsec/scripts/
      fi
    done
    find /opt/docker/crowdsec/scripts -type f -name '*.sh' -exec chmod +x {} +
  fi

  if has_compose_match '/opt/docker/crowdsec/config'; then
    mkdir -p /opt/docker/crowdsec/config
    for cs_file in ./crowdsec/*; do
      if [ -f "$cs_file" ]; then
        cp -fL "$cs_file" /opt/docker/crowdsec/config/
      fi
    done
    for cs_dir in ./crowdsec/*; do
      [ -d "$cs_dir" ] || continue
      cs_name="$(basename "$cs_dir")"
      if [ "$cs_name" = "scripts" ]; then
        continue
      fi
      if [ "$cs_name" = "acquis.d" ] && has_compose_match '/opt/docker/crowdsec/acquis\.d'; then
        continue
      fi
      mkdir -p "/opt/docker/crowdsec/config/$cs_name"
      cp -rfL "$cs_dir/." "/opt/docker/crowdsec/config/$cs_name/"
    done
  elif [ -d "./crowdsec/acquis.d" ] && ! has_compose_match '/opt/docker/crowdsec/acquis\.d'; then
    mkdir -p /opt/docker/crowdsec/acquis.d
    clean_dir_files /opt/docker/crowdsec/acquis.d '*.conf'
    clean_dir_files /opt/docker/crowdsec/acquis.d '*.yml'
    clean_dir_files /opt/docker/crowdsec/acquis.d '*.yaml'
    for f in ./crowdsec/acquis.d/*; do
      if [ -f "$f" ]; then
        cp -fL "$f" /opt/docker/crowdsec/acquis.d/
      fi
    done
  fi
fi

# 7. Grafana-Datenverzeichnis (UID 472)
if has_compose_match '/opt/docker/grafana/data'; then
  if [ ! -d /opt/docker/grafana/data ]; then
    mkdir -p /opt/docker/grafana/data
    chown 472:472 /opt/docker/grafana/data
  elif [ "$(stat -c '%u:%g' /opt/docker/grafana/data 2>/dev/null || echo '')" != "472:472" ]; then
    chown -R 472:472 /opt/docker/grafana/data
  fi
fi

# 8. Stack-spezifischen Repo-Pre-Deploy automatisch mit ausfuehren (z. B. gitops-dispatcher)
if [ -f "./scripts/pre-deploy.sh" ]; then
  sh ./scripts/pre-deploy.sh
fi
