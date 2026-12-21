#!/bin/sh
set -eu

replace_token() {
  in_file="$1"
  out_file="$2"
  shift 2
  awk '
    function replace_all(s, pat, val,    idx, out) {
      out = ""
      while ((idx = index(s, pat)) > 0) {
        out = out substr(s, 1, idx - 1) val
        s = substr(s, idx + length(pat))
      }
      return out s
    }
    BEGIN {
      n = ARGC - 1
      for (i = 2; i <= n; i += 2) {
        pats[i] = ARGV[i]
        vals[i] = ENVIRON[ARGV[i+1]]
        delete ARGV[i]
        delete ARGV[i+1]
      }
    }
    {
      line = $0
      for (i in pats) {
        line = replace_all(line, pats[i], vals[i])
      }
      print line
    }
  ' "$in_file" "$@" > "$out_file"
}

mkdir -p /out/alertmanager /out/mktxp /out/nginx-auth /out/victoria

if ! command -v openssl >/dev/null 2>&1; then
  apk add --no-cache openssl >/dev/null
fi

append_htpasswd_entry() {
  target_file="$1"
  entry_user="$2"
  entry_pass="$3"
  [ -n "$entry_user" ] && [ -n "$entry_pass" ] || return 1
  hash=$(printf '%s' "$entry_pass" | openssl passwd -6 -stdin)
  printf '%s:%s\n' "$entry_user" "$hash" >> "$target_file"
  return 0
}

finalize_auth_file() {
  tmp_file="$1"
  out_file="$2"
  owner="$3"
  mode="$4"
  mv -f "$tmp_file" "$out_file"
  chown "$owner" "$out_file"
  chmod "$mode" "$out_file"
}

write_htpasswd() {
  out_file="$1"
  user="$2"
  pass="$3"
  label="$4"
  tmp_file="${out_file}.tmp"
  : > "$tmp_file"
  if ! append_htpasswd_entry "$tmp_file" "$user" "$pass"; then
    echo "WARN: ${label} Credentials fehlen – erzeuge leere htpasswd (Zugriff gesperrt)." >&2
  fi
  finalize_auth_file "$tmp_file" "$out_file" "101:101" "640"
}

write_ingest_htpasswd() {
  out_file="$1"
  prefix="$2"
  tmp_file="${out_file}.tmp"
  ingest_entries=0
  : > "$tmp_file"

  eval "base_user=\${${prefix}_USER:-}"
  eval "base_pass=\${${prefix}_PASSWORD:-}"
  if append_htpasswd_entry "$tmp_file" "$base_user" "$base_pass"; then
    ingest_entries=$((ingest_entries + 1))
  fi

  for user_var in $(env | sed -n "s/^\\(${prefix}_[A-Za-z0-9_]*_USER\\)=.*/\\1/p" | sort -u); do
    pass_var="${user_var%_USER}_PASSWORD"
    eval "entry_user=\${${user_var}:-}"
    eval "entry_pass=\${${pass_var}:-}"
    if append_htpasswd_entry "$tmp_file" "$entry_user" "$entry_pass"; then
      ingest_entries=$((ingest_entries + 1))
    fi
  done

  if [ "$ingest_entries" -eq 0 ]; then
    echo "WARN: Keine ${prefix}* Credentials gesetzt – erzeuge leere htpasswd (Zugriff gesperrt)." >&2
  fi
  finalize_auth_file "$tmp_file" "$out_file" "101:101" "640"
}

write_ingest_token_map() {
  out_file="$1"
  token_user="${VM_INGEST_NODERED_USER:-}"
  token_pass="${VM_INGEST_NODERED_PASSWORD:-}"
  tmp_file="${out_file}.tmp"
  {
    echo 'map $http_authorization $vm_ingest_token_valid {'
    echo '    default 0;'
    if [ -n "$token_user" ] && [ -n "$token_pass" ]; then
      # Escape every byte as \xHH so PCRE/nginx never interprets $, quotes, or regex chars
      token_regex=$(printf '%s:%s' "$token_user" "$token_pass" | awk '
        BEGIN {
          for (i = 1; i < 256; i++) hex[sprintf("%c", i)] = sprintf("\\x%02x", i)
        }
        {
          out = ""
          n = length($0)
          for (i = 1; i <= n; i++) out = out hex[substr($0, i, 1)]
          printf "%s", out
        }
      ')
      printf "    '~^Token %s\\\\z' 1;\n" "$token_regex"
    fi
    echo '}'
  } > "$tmp_file"
  # Nginx master (UID 0 without CAP_DAC_OVERRIDE) reads included configs at startup
  finalize_auth_file "$tmp_file" "$out_file" "0:101" "640"
}

write_htpasswd /out/nginx-auth/vm_read.htpasswd "${VM_GRAFANA_USER:-}" "${VM_GRAFANA_PASSWORD:-}" "VM_GRAFANA"
write_ingest_htpasswd /out/nginx-auth/vm_ingest.htpasswd "VM_INGEST"
write_htpasswd /out/nginx-auth/vl_read.htpasswd "${VL_GRAFANA_USER:-}" "${VL_GRAFANA_PASSWORD:-}" "VL_GRAFANA"
write_ingest_htpasswd /out/nginx-auth/vl_ingest.htpasswd "VL_INGEST"
write_ingest_token_map /out/nginx-auth/ingest_token.conf
chown 101:101 /out/nginx-auth
chmod 755 /out/nginx-auth

if [ -n "${ALERTMANAGER_DISCORD_WEBHOOK_URL:-}" ]; then
  replace_token \
    /templates/alertmanager.yml.template \
    /out/alertmanager/alertmanager.yml \
    "__ALERTMANAGER_DISCORD_WEBHOOK_URL__" "ALERTMANAGER_DISCORD_WEBHOOK_URL"
else
  cat << 'EOF' > /out/alertmanager/alertmanager.yml
global:
  resolve_timeout: 5m

route:
  receiver: 'default'

receivers:
  - name: 'default'
EOF
fi
chown 65534:65534 /out/alertmanager/alertmanager.yml
chmod 755 /out/alertmanager
chmod 600 /out/alertmanager/alertmanager.yml

cp /templates/_mktxp.conf /out/mktxp/_mktxp.conf
if [ -n "${MKTXP_USER:-}" ] && [ -n "${MKTXP_PASSWORD:-}" ]; then
  MKTXP_ENABLED="True"
else
  MKTXP_ENABLED="False"
fi
export MKTXP_ENABLED
MKTXP_HOST="${MKTXP_HOST:-172.16.10.1}"
MKTXP_PORT="${MKTXP_PORT:-8728}"
export MKTXP_HOST MKTXP_PORT

replace_token \
  /templates/mktxp.conf.template \
  /out/mktxp/mktxp.conf \
  "__MKTXP_ENABLED__" "MKTXP_ENABLED" \
  "__MKTXP_HOST__" "MKTXP_HOST" \
  "__MKTXP_PORT__" "MKTXP_PORT" \
  "__MKTXP_USER__" "MKTXP_USER" \
  "__MKTXP_PASSWORD__" "MKTXP_PASSWORD"

chown -R 1000:1000 /out/mktxp
chmod 755 /out/mktxp
chmod 644 /out/mktxp/_mktxp.conf
chmod 600 /out/mktxp/mktxp.conf

PROMETHEUS_DOMAIN="${SECRET_DOMAIN:-seifert.dev}"
export PROMETHEUS_DOMAIN
replace_token \
  /templates/prometheus.yml.template \
  /out/victoria/prometheus.yml \
  "__SECRET_DOMAIN__" "PROMETHEUS_DOMAIN"
PIKVM_TARGET="${PIKVM_HOST:-}"
if [ -z "$PIKVM_TARGET" ] && [ -n "${SECRET_DOMAIN:-}" ]; then
  PIKVM_TARGET="pikvm.mgmt.${SECRET_DOMAIN}"
fi
PIKVM_TARGET="${PIKVM_TARGET:-pikvm.mgmt.seifert.dev}"
PIKVM_INSECURE="${PIKVM_TLS_INSECURE_SKIP_VERIFY:-true}"

if [ -n "${PIKVM_USER:-}" ] && [ -n "${PIKVM_PASSWORD:-}" ]; then
  printf '%s' "$PIKVM_PASSWORD" > /out/victoria/pikvm.pass
  chmod 600 /out/victoria/pikvm.pass
  PIKVM_USER_ESC=$(printf '%s' "$PIKVM_USER" | sed "s/'/''/g")
  cat << EOF >> /out/victoria/prometheus.yml

  # PiKVM Prometheus-Metriken (/api/export/prometheus/metrics)
  - job_name: 'pikvm'
    metrics_path: /api/export/prometheus/metrics
    scheme: https
    basic_auth:
      username: '${PIKVM_USER_ESC}'
      password_file: /etc/prometheus/pikvm.pass
    tls_config:
      insecure_skip_verify: ${PIKVM_INSECURE}
    static_configs:
      - targets: ['${PIKVM_TARGET}']
        labels:
          host: pikvm
EOF
else
  rm -f /out/victoria/pikvm.pass
fi
chmod 755 /out/victoria
chmod 644 /out/victoria/prometheus.yml

stop_handler() {
  if [ -n "${sleep_pid:-}" ]; then
    kill "$sleep_pid" 2>/dev/null || true
  fi
  exit 0
}

trap stop_handler TERM INT

echo "Monitoring-Configs generiert, Container bleibt aktiv."
sleep infinity &
sleep_pid=$!
wait "$sleep_pid"
