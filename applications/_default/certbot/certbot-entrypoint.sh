#!/bin/sh
set -e
#
# -------------------------------------------- README --------------------------------------------
# Standard-Variablen (für einfache Single-Domain-Stacks ausreichend):
#   SECRET_DOMAIN                => Hauptdomain (Fallback, falls SECRET_CERT_NAME nicht gesetzt ist)
#   SECRET_CERT_NAME (optional)  => Zertifikats-Domain/Subdomain und /live/<SECRET_CERT_NAME> Pfad
#   SECRET_ADMIN_EMAIL           => Admin E-Mail
#   SECRET_CLOUDFLARE_API_TOKEN  => Cloudflare DNS API Token
#
# Optional (nur für Multi-Domain-/Wildcard-Zertifikate):
#   SECRET_CERT_DOMAINS          => Kommagetrennte Liste, z. B. "srv.example.com,*.srv.example.com"
# ------------------------------------------------------------------------------------------------

CERT_NAME="${CERT_NAME:-${SECRET_CERT_NAME:-${SECRET_DOMAIN:-}}}"
DOMAINS_LIST="${SECRET_CERT_DOMAINS:-${SECRET_DOMAIN:-$CERT_NAME}}"

EMAIL="${SECRET_ADMIN_EMAIL:-}"
TOKEN="${CF_API_TOKEN:-${SECRET_CLOUDFLARE_API_TOKEN:-}}"

if [ -z "$CERT_NAME" ] || [ -z "$DOMAINS_LIST" ] || [ -z "$EMAIL" ]; then
  echo "FEHLER: SECRET_CERT_NAME (oder SECRET_DOMAIN) und SECRET_ADMIN_EMAIL müssen gesetzt sein!" >&2
  exit 1
fi

if [ -z "$TOKEN" ]; then
  echo "FEHLER: CF_API_TOKEN (bzw. SECRET_CLOUDFLARE_API_TOKEN) muss gesetzt sein!" >&2
  exit 1
fi

CF_INI="/tmp/cloudflare.ini"
umask 077
printf 'dns_cloudflare_api_token = %s\n' "$TOKEN" > "$CF_INI"

set --
OLD_IFS="$IFS"
IFS=','
for d in $DOMAINS_LIST; do
  d_clean=$(printf '%s' "$d" | tr -d ' ')
  if [ -n "$d_clean" ]; then
    set -- "$@" -d "$d_clean"
  fi
done
IFS="$OLD_IFS"

CERT_FILE="/etc/letsencrypt/live/${CERT_NAME}/fullchain.pem"
NEEDS_CERT=0

if [ ! -f "$CERT_FILE" ]; then
  NEEDS_CERT=1
else
  EXISTING_SANS=$(openssl x509 -in "$CERT_FILE" -noout -ext subjectAltName 2>/dev/null \
    | tr ',' '\n' \
    | sed -n 's/^[[:space:]]*DNS:\([^[:space:]]*\).*$/\1/p')
  for req_domain in "$@"; do
    if [ "$req_domain" = "-d" ]; then
      continue
    fi
    if ! printf '%s\n' "$EXISTING_SANS" | grep -Fxq "$req_domain"; then
      echo "Domain '${req_domain}' fehlt im Zertifikat '${CERT_NAME}' -> fordere erweitertes Zertifikat an."
      NEEDS_CERT=1
      break
    fi
  done
fi

if [ "$NEEDS_CERT" -eq 1 ]; then
  echo "Erstelle/Erweitere Zertifikat '${CERT_NAME}' für Domains: ${DOMAINS_LIST}"
  certbot certonly \
    --non-interactive \
    --agree-tos \
    --expand \
    --email "$EMAIL" \
    --dns-cloudflare \
    --dns-cloudflare-credentials "$CF_INI" \
    --dns-cloudflare-propagation-seconds 30 \
    --cert-name "$CERT_NAME" \
    "$@"
fi

while true; do
  certbot renew \
    --non-interactive \
    --dns-cloudflare \
    --dns-cloudflare-credentials "$CF_INI" \
    --dns-cloudflare-propagation-seconds 30
  sleep 12h
done
