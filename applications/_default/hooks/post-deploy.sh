#!/bin/sh
set -eu

APP="$(basename "$PWD")"
COMPOSE_FILE="docker-compose.yml"
STATE_DIR="/var/tmp/komodo-hooks/$APP"
mkdir -p "$STATE_DIR"

[ -f "$COMPOSE_FILE" ] || exit 0

RUNNING_CONTAINERS="$(docker ps --format '{{.Names}}' 2>/dev/null || true)"
RESTARTED_LIST="$(mktemp)"
trap 'rm -f "$RESTARTED_LIST"' EXIT INT TERM

is_running() {
  printf '%s\n' "$RUNNING_CONTAINERS" | grep -Fxq "$1"
}

restart_if_running() {
  _c="$1"
  if is_running "$_c" && ! grep -Fxq "$_c" "$RESTARTED_LIST" 2>/dev/null; then
    docker restart "$_c" >/dev/null 2>&1 || true
    printf '%s\n' "$_c" >> "$RESTARTED_LIST"
  fi
}

wait_healthy() {
  _c="$1"
  _i=0
  while [ "$_i" -lt 30 ]; do
    [ "$(docker inspect -f '{{.State.Health.Status}}' "$_c" 2>/dev/null || true)" = "healthy" ] && return 0
    sleep 1
    _i=$((_i + 1))
  done
  return 0
}

hash_stdin() {
  _list="$(sort -u)"
  if [ -z "$_list" ]; then
    printf ''
    return 0
  fi
  printf '%s\n' "$_list" | while IFS= read -r _f; do
    if [ -n "$_f" ] && [ -f "$_f" ]; then
      md5sum "$_f"
    fi
  done | md5sum | cut -d' ' -f1
}

hash_changed() {
  _key="$1"
  _hash="$2"
  [ -n "$_hash" ] || return 1
  _prev="$(cat "$STATE_DIR/$_key.md5" 2>/dev/null || true)"
  [ "$_hash" != "$_prev" ]
}

save_hash() {
  printf '%s\n' "$2" > "$STATE_DIR/$1.md5"
}

compose_containers() {
  awk '
    /^services:[[:space:]]*$/ { in_services = 1; next }
    /^[^[:space:]#]/ { in_services = 0 }
    !in_services { next }
    /^  [A-Za-z0-9_.-]+:[[:space:]]*(#.*)?$/ {
      if (cur_cname != "") print cur_cname
      svc = $1; sub(/:.*/, "", svc)
      cur_svc = svc; cur_cname = svc; next
    }
    cur_svc != "" && /^    container_name:[[:space:]]*/ {
      c = $0
      sub(/^[[:space:]]*container_name:[[:space:]]*/, "", c)
      sub(/[[:space:]]+#.*/, "", c)
      gsub(/["'\''[:space:]]/, "", c)
      if (c != "") cur_cname = c
      next
    }
    END { if (cur_cname != "") print cur_cname }
  ' "$COMPOSE_FILE"
}

compose_dependents() {
  awk -v target="$1" '
    /^services:[[:space:]]*$/ { in_services = 1; next }
    /^[^[:space:]#]/ { in_services = 0 }
    !in_services { next }
    /^  [A-Za-z0-9_.-]+:[[:space:]]*(#.*)?$/ {
      svc = $1; sub(/:.*/, "", svc)
      cur_svc = svc
      if (!(cur_svc in cname_of)) cname_of[cur_svc] = cur_svc
      in_dep = 0; next
    }
    cur_svc != "" && /^    container_name:[[:space:]]*/ {
      c = $0
      sub(/^[[:space:]]*container_name:[[:space:]]*/, "", c)
      sub(/[[:space:]]+#.*/, "", c)
      gsub(/["'\''[:space:]]/, "", c)
      if (c != "") {
        svc_of[c] = cur_svc
        cname_of[cur_svc] = c
      }
      next
    }
    cur_svc != "" && /^    depends_on:[[:space:]]*$/ { in_dep = 1; next }
    cur_svc != "" && /^    [A-Za-z0-9_-]+:/ { in_dep = 0; next }
    in_dep && /^      [A-Za-z0-9_.-]+:[[:space:]]*(#.*)?$/ {
      d = $1; sub(/:.*/, "", d)
      deps[cur_svc, d] = 1
      next
    }
    in_dep && /^      -[[:space:]]+/ {
      d = $0
      sub(/^      -[[:space:]]+/, "", d)
      sub(/[[:space:]]+#.*/, "", d)
      gsub(/["'\''[:space:]]/, "", d)
      deps[cur_svc, d] = 1
      next
    }
    END {
      t_svc = (target in svc_of) ? svc_of[target] : target
      for (k in deps) {
        split(k, a, SUBSEP)
        if (a[2] == t_svc) {
          print cname_of[a[1]]
        }
      }
    }
  ' "$COMPOSE_FILE"
}

compose_local_mounts() {
  awk '
    /^services:[[:space:]]*$/ { in_services = 1; next }
    /^[^[:space:]#]/ { in_services = 0 }
    !in_services { next }
    /^  [A-Za-z0-9_.-]+:[[:space:]]*(#.*)?$/ {
      svc = $1; sub(/:.*/, "", svc)
      cur_svc = svc; cur_cname = svc; in_vol = 0; next
    }
    cur_svc != "" && /^    container_name:[[:space:]]*/ {
      c = $0
      sub(/^[[:space:]]*container_name:[[:space:]]*/, "", c)
      sub(/[[:space:]]+#.*/, "", c)
      gsub(/["'\''[:space:]]/, "", c)
      if (c != "") cur_cname = c
      next
    }
    cur_svc != "" && /^    volumes:[[:space:]]*$/ { in_vol = 1; next }
    cur_svc != "" && /^    [A-Za-z0-9_-]+:/ { in_vol = 0; next }
    in_vol && /^      -[[:space:]]+/ {
      line = $0
      sub(/^      -[[:space:]]+/, "", line)
      sub(/[[:space:]]+#.*/, "", line)
      gsub(/["'\'']/, "", line)
      if (line ~ /^\.\//) {
        split(line, parts, ":")
        print cur_cname "\t" parts[1]
      }
    }
  ' "$COMPOSE_FILE"
}

STACK_CONTAINERS="$(compose_containers)"

# 1. Nginx (nginx oder crowdsec-nginx) bei Host-Config-Aenderung neu starten
if [ -d /opt/docker/nginx ] && grep -qE '/opt/docker/nginx/' "$COMPOSE_FILE" 2>/dev/null; then
  NGINX_HASH="$(find /opt/docker/nginx -maxdepth 2 -type f ! -path '/opt/docker/nginx/admin.conf*' 2>/dev/null | hash_stdin)"
  if hash_changed "nginx" "$NGINX_HASH"; then
    for _c in $STACK_CONTAINERS; do
      case "$_c" in
        nginx|*-nginx) restart_if_running "$_c" ;;
      esac
    done
    save_hash "nginx" "$NGINX_HASH"
  fi
fi

# 2. OpenResty bei Aenderung an /opt/docker/openresty oder /opt/docker/scripts neu laden
if [ -d /opt/docker/openresty ] && grep -qE '/opt/docker/openresty/' "$COMPOSE_FILE" 2>/dev/null; then
  OPENRESTY_HASH="$(find /opt/docker/openresty/nginx.conf /opt/docker/openresty/includes /opt/docker/openresty/sites /opt/docker/openresty/templates /opt/docker/scripts -type f 2>/dev/null | hash_stdin)"
  if hash_changed "openresty" "$OPENRESTY_HASH"; then
    for _c in $STACK_CONTAINERS; do
      case "$_c" in
        *-config-generator)
          if is_running "$_c"; then
            restart_if_running "$_c"
            wait_healthy "$_c"
          fi
          ;;
      esac
    done
    for _c in $STACK_CONTAINERS; do
      case "$_c" in
        openresty|*-openresty) restart_if_running "$_c" ;;
      esac
    done
    save_hash "openresty" "$OPENRESTY_HASH"
  fi
fi

# 3. CrowdSec bei Aenderung an acquis.d / notifications / profiles.yaml / scripts neu starten
if grep -qE '/opt/docker/crowdsec/' "$COMPOSE_FILE" 2>/dev/null && is_running "crowdsec"; then
  if printf '%s\n' "$STACK_CONTAINERS" | grep -Fxq "crowdsec"; then
    CROWDSEC_HASH="$(find /opt/docker/crowdsec/acquis.d /opt/docker/crowdsec/config/acquis.d /opt/docker/crowdsec/config/notifications /opt/docker/crowdsec/config/profiles.yaml /opt/docker/crowdsec/scripts -maxdepth 2 -type f \( -name "*.conf" -o -name "*.yml" -o -name "*.yaml" -o -name "*.template" -o -name "*.sh" \) 2>/dev/null | hash_stdin)"
    if hash_changed "crowdsec" "$CROWDSEC_HASH"; then
      restart_if_running "crowdsec"
      save_hash "crowdsec" "$CROWDSEC_HASH"
    fi
  fi
fi

# 4. Stack-Generatoren & Sync-Container generisch ueber Compose-Abhaengigkeiten neu starten
REPO_INPUT_HASH="$(find . -maxdepth 4 -type f ! -name 'docker-compose.yml' ! -name 'secrets.sops.env' ! -name '*.md' ! -path './.git*' ! -path '*/__pycache__/*' 2>/dev/null | hash_stdin)"
if hash_changed "repo_inputs" "$REPO_INPUT_HASH"; then
  for _c in $STACK_CONTAINERS; do
    case "$_c" in
      *-config-generator)
        if is_running "$_c" && ! grep -Fxq "$_c" "$RESTARTED_LIST" 2>/dev/null; then
          restart_if_running "$_c"
          wait_healthy "$_c"
          for _dep in $(compose_dependents "$_c"); do
            restart_if_running "$_dep"
          done
        fi
        ;;
      *-dashboard-sync)
        restart_if_running "$_c"
        ;;
    esac
  done
  save_hash "repo_inputs" "$REPO_INPUT_HASH"
fi

# 5. Container mit direkten ./-Bind-Mounts bei geaenderten Mount-Dateien neu starten
LOCAL_MOUNTS="$(compose_local_mounts)"
if [ -n "$LOCAL_MOUNTS" ]; then
  for _c in $STACK_CONTAINERS; do
    case "$_c" in
      *-config-generator|*-dashboard-sync) continue ;;
    esac
    is_running "$_c" || continue
    _paths="$(printf '%s\n' "$LOCAL_MOUNTS" | awk -F '\t' -v c="$_c" '$1 == c { print $2 }')"
    [ -n "$_paths" ] || continue
    _mhash="$(printf '%s\n' "$_paths" | while IFS= read -r _p; do
      [ -e "$_p" ] && find "$_p" -type f ! -path '*/__pycache__/*' 2>/dev/null
    done | hash_stdin)"
    _skey="mount_$(printf '%s' "$_c" | tr -cd 'A-Za-z0-9._-')"
    if hash_changed "$_skey" "$_mhash"; then
      restart_if_running "$_c"
      save_hash "$_skey" "$_mhash"
    fi
  done
fi

# 6. Optionalen stack-spezifischen Repo-Post-Deploy mit ausfuehren
if [ -f "./scripts/post-deploy.sh" ]; then
  sh ./scripts/post-deploy.sh
fi
