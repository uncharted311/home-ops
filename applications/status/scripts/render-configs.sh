#!/bin/sh
set -eu

apk add --no-cache openssl >/dev/null

if [ -z "${SECRET_DOMAIN:-}" ]; then
  echo "FEHLER: SECRET_DOMAIN muss gesetzt sein!" >&2
  exit 1
fi

if [ -z "${STATUS_AUTH_USER:-}" ] || [ -z "${STATUS_AUTH_PASSWORD:-}" ]; then
  echo "FEHLER: STATUS_AUTH_USER und STATUS_AUTH_PASSWORD muessen gesetzt sein!" >&2
  exit 1
fi

replace_token() {
  file="$1"
  token="$2"
  value="$3"
  awk -v token="$token" -v value="$value" '
    {
      pos = index($0, token)
      while (pos > 0) {
        $0 = substr($0, 1, pos - 1) value substr($0, pos + length(token))
        pos = index($0, token)
      }
      print
    }
  ' "$file" > "${file}.tmp" && mv "${file}.tmp" "$file"
}

mkdir -p /out/gatus /out/nginx-auth

# 1. Nginx Basic Auth Datei erzeugen (UID/GID 101 = nginx in nginx:alpine)
HASH=$(printf '%s' "${STATUS_AUTH_PASSWORD}" | openssl passwd -6 -stdin)
printf '%s:%s\n' "${STATUS_AUTH_USER}" "${HASH}" > /out/nginx-auth/status.htpasswd.tmp
chown 101:101 /out/nginx-auth/status.htpasswd.tmp
chmod 640 /out/nginx-auth/status.htpasswd.tmp
mv -f /out/nginx-auth/status.htpasswd.tmp /out/nginx-auth/status.htpasswd

# 2. Gatus Konfiguration rendern
GATUS_OUT="/out/gatus/config.yaml"
cp /templates/config.yaml.template "${GATUS_OUT}.tmp"
replace_token "${GATUS_OUT}.tmp" "__SECRET_DOMAIN__" "${SECRET_DOMAIN}"

if [ -n "${STATUS_DISCORD_WEBHOOK_URL:-}" ]; then
  replace_token "${GATUS_OUT}.tmp" "__STATUS_DISCORD_WEBHOOK_URL__" "${STATUS_DISCORD_WEBHOOK_URL}"
  awk '
    /#DISCORD_START#|#DISCORD_END#/ { next }
    { gsub(/ *#DISCORD_LINE#/, ""); print }
  ' "${GATUS_OUT}.tmp" > "${GATUS_OUT}.tmp2" && mv "${GATUS_OUT}.tmp2" "${GATUS_OUT}.tmp"
else
  echo "Hinweis: STATUS_DISCORD_WEBHOOK_URL nicht gesetzt -> Discord-Alerting in Gatus deaktiviert."
  awk '
    /#DISCORD_START#/ { skip = 1; next }
    /#DISCORD_END#/ { skip = 0; next }
    skip { next }
    /#DISCORD_LINE#/ { next }
    { print }
  ' "${GATUS_OUT}.tmp" > "${GATUS_OUT}.tmp2" && mv "${GATUS_OUT}.tmp2" "${GATUS_OUT}.tmp"
fi

chmod 644 "${GATUS_OUT}.tmp"
mv -f "${GATUS_OUT}.tmp" "${GATUS_OUT}"

echo "Status-Konfigurationen erfolgreich gerendert."

trap 'exit 0' TERM INT
while :; do
  sleep 60 &
  wait $!
done
