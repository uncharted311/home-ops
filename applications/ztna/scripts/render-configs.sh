#!/bin/sh
set -eu

apk add --no-cache gettext >/dev/null

for var in \
  SECRET_DOMAIN \
  SECRET_ZTNA_DOMAIN \
  SECRET_ADMIN_EMAIL \
  POSTGRES_PASSWORD \
  REDIS_PASSWORD \
  PANGOLIN_SERVER_SECRET \
  PANGOLIN_SMTP_PASSWORD \
  PANGOLIN_TRAEFIK_CONFIG_TOKEN \
  TRAEFIK_CROWDSEC_LAPI_HOST \
  TRAEFIK_CROWDSEC_LAPI_KEY \
  TRAEFIK_CROWDSEC_CAPTCHA_SITE_KEY \
  TRAEFIK_CROWDSEC_CAPTCHA_SECRET_KEY \
  TRAEFIK_DASHBOARD_BASICAUTH_ADMIN
do
  eval "val=\${$var:-}"
  if [ -z "$val" ]; then
    echo "FEHLER: Umgebungsvariable ${var} muss gesetzt sein!" >&2
    exit 1
  fi
done

PANGOLIN_SMTP_HOST="${PANGOLIN_SMTP_HOST:-mail.${SECRET_DOMAIN}}"
PANGOLIN_SMTP_USER="${PANGOLIN_SMTP_USER:-notification@${SECRET_DOMAIN}}"
PANGOLIN_SMTP_NO_REPLY="${PANGOLIN_SMTP_NO_REPLY:-ztna-noreply@${SECRET_DOMAIN}}"

yaml_sq_escape() {
  printf '%s' "$1" | awk "{ gsub(/'/, \"''\"); printf \"%s\", \$0 }"
}

replace_token() {
  file="$1"
  token="$2"
  value="$3"
  REPLACE_VAL="$value" awk -v token="$token" '
    BEGIN { value = ENVIRON["REPLACE_VAL"] }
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

mkdir -p /out/traefik/dynamic /out/pangolin
chmod 700 /out/pangolin

# 1. Traefik Static Config rendern
TRAEFIK_STATIC_OUT="/out/traefik/traefik_config.yml"
cp /templates/traefik_config.yml.template "${TRAEFIK_STATIC_OUT}.tmp"
replace_token "${TRAEFIK_STATIC_OUT}.tmp" "__SECRET_ADMIN_EMAIL__" "$(yaml_sq_escape "${SECRET_ADMIN_EMAIL}")"
replace_token "${TRAEFIK_STATIC_OUT}.tmp" "__PANGOLIN_TRAEFIK_CONFIG_TOKEN__" "$(yaml_sq_escape "${PANGOLIN_TRAEFIK_CONFIG_TOKEN}")"
chmod 644 "${TRAEFIK_STATIC_OUT}.tmp"
mv -f "${TRAEFIK_STATIC_OUT}.tmp" "${TRAEFIK_STATIC_OUT}"

# 2. Traefik Dynamic Config rendern
TRAEFIK_DYN_OUT="/out/traefik/dynamic/dynamic_config.yml"
envsubst '$SECRET_DOMAIN $TRAEFIK_CROWDSEC_LAPI_HOST $TRAEFIK_CROWDSEC_LAPI_KEY $TRAEFIK_CROWDSEC_CAPTCHA_SITE_KEY $TRAEFIK_CROWDSEC_CAPTCHA_SECRET_KEY $REDIS_PASSWORD $TRAEFIK_DASHBOARD_BASICAUTH_ADMIN' \
  < /templates/dynamic_config.yml.template > "${TRAEFIK_DYN_OUT}.tmp"
chmod 644 "${TRAEFIK_DYN_OUT}.tmp"
mv -f "${TRAEFIK_DYN_OUT}.tmp" "${TRAEFIK_DYN_OUT}"

# 3. Pangolin Config rendern (privateConfig.yml in /out/pangolin bleibt unberuehrt)
PANGOLIN_OUT="/out/pangolin/config.yml"
cp /templates/pangolin_config.yml.template "${PANGOLIN_OUT}.tmp"
replace_token "${PANGOLIN_OUT}.tmp" "__SECRET_DOMAIN__" "$(yaml_sq_escape "${SECRET_DOMAIN}")"
replace_token "${PANGOLIN_OUT}.tmp" "__SECRET_ZTNA_DOMAIN__" "$(yaml_sq_escape "${SECRET_ZTNA_DOMAIN}")"
replace_token "${PANGOLIN_OUT}.tmp" "__POSTGRES_PASSWORD__" "$(yaml_sq_escape "${POSTGRES_PASSWORD}")"
replace_token "${PANGOLIN_OUT}.tmp" "__PANGOLIN_SERVER_SECRET__" "$(yaml_sq_escape "${PANGOLIN_SERVER_SECRET}")"
replace_token "${PANGOLIN_OUT}.tmp" "__PANGOLIN_TRAEFIK_CONFIG_TOKEN__" "$(yaml_sq_escape "${PANGOLIN_TRAEFIK_CONFIG_TOKEN}")"
replace_token "${PANGOLIN_OUT}.tmp" "__PANGOLIN_SMTP_HOST__" "$(yaml_sq_escape "${PANGOLIN_SMTP_HOST}")"
replace_token "${PANGOLIN_OUT}.tmp" "__PANGOLIN_SMTP_USER__" "$(yaml_sq_escape "${PANGOLIN_SMTP_USER}")"
replace_token "${PANGOLIN_OUT}.tmp" "__PANGOLIN_SMTP_PASSWORD__" "$(yaml_sq_escape "${PANGOLIN_SMTP_PASSWORD}")"
replace_token "${PANGOLIN_OUT}.tmp" "__PANGOLIN_SMTP_NO_REPLY__" "$(yaml_sq_escape "${PANGOLIN_SMTP_NO_REPLY}")"
chmod 600 "${PANGOLIN_OUT}.tmp"
mv -f "${PANGOLIN_OUT}.tmp" "${PANGOLIN_OUT}"

echo "ZTNA-Konfigurationen (Traefik & Pangolin) erfolgreich gerendert."

trap 'exit 0' TERM INT
while :; do
  sleep 60 &
  wait $!
done
