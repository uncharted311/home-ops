#!/bin/sh
set -eu

apk add --no-cache gettext >/dev/null

for var in SECRET_DOMAIN TRAEFIK_CROWDSEC_LAPI_HOST TRAEFIK_CROWDSEC_LAPI_KEY TRAEFIK_CROWDSEC_CAPTCHA_SITE_KEY TRAEFIK_CROWDSEC_CAPTCHA_SECRET_KEY REDIS_PASSWORD TRAEFIK_DASHBOARD_BASICAUTH_ADMIN; do
  eval "val=\${$var:-}"
  if [ -z "$val" ]; then
    echo "FEHLER: Umgebungsvariable ${var} muss gesetzt sein!" >&2
    exit 1
  fi
done

mkdir -p /out
envsubst '$SECRET_DOMAIN $TRAEFIK_CROWDSEC_LAPI_HOST $TRAEFIK_CROWDSEC_LAPI_KEY $TRAEFIK_CROWDSEC_CAPTCHA_SITE_KEY $TRAEFIK_CROWDSEC_CAPTCHA_SECRET_KEY $REDIS_PASSWORD $TRAEFIK_DASHBOARD_BASICAUTH_ADMIN' \
  < /templates/dynamic_config.yml.template > /out/dynamic_config.yml.tmp
chmod 644 /out/dynamic_config.yml.tmp
mv -f /out/dynamic_config.yml.tmp /out/dynamic_config.yml

echo "Traefik dynamic_config.yml erfolgreich gerendert."

trap 'exit 0' TERM INT
while :; do
  sleep 60 &
  wait $!
done
