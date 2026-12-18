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
#
# Optional (PKCS#12 / .pfx Export, z. B. für Technitium DNS):
#   CERT_EXPORT_PFX              => "true" aktiviert den automatischen .pfx-Export (Default: "false")
#   CERT_PFX_PASSWORD / SECRET_PFX_PASSWORD => Optionales Passwort für fullchain.pfx
# ------------------------------------------------------------------------------------------------

CERT_NAME="${CERT_NAME:-${SECRET_CERT_NAME:-${SECRET_DOMAIN:-}}}"
DOMAINS_LIST="${SECRET_CERT_DOMAINS:-$CERT_NAME}"

EMAIL="${SECRET_ADMIN_EMAIL:-}"
TOKEN="${CF_API_TOKEN:-${SECRET_CLOUDFLARE_API_TOKEN:-}}"
EXPORT_PFX="${CERT_EXPORT_PFX:-false}"
PFX_PASSWORD="${CERT_PFX_PASSWORD:-${SECRET_PFX_PASSWORD:-}}"

case "$EXPORT_PFX" in
  true|TRUE|1|yes|YES) EXPORT_PFX="true" ;;
  *) EXPORT_PFX="false" ;;
esac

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

SEEN_DOMAINS=","
set --
OLD_IFS="$IFS"
IFS=','
for d in $DOMAINS_LIST; do
  d_clean=$(printf '%s' "$d" | tr -d ' ')
  if [ -n "$d_clean" ]; then
    case "$SEEN_DOMAINS" in
      *",$d_clean,"*) ;;
      *)
        SEEN_DOMAINS="${SEEN_DOMAINS}${d_clean},"
        set -- "$@" -d "$d_clean"
        ;;
    esac
  fi
done
IFS="$OLD_IFS"

CERT_FILE="/etc/letsencrypt/live/${CERT_NAME}/fullchain.pem"
PFX_FILE="/etc/letsencrypt/live/${CERT_NAME}/fullchain.pfx"
PFX_HOOK="/tmp/export-pfx.sh"
NEEDS_CERT=0

if [ "$EXPORT_PFX" = "true" ]; then
  export CERT_NAME CERT_FILE PFX_FILE PFX_PASSWORD
  cat << 'EOF' > "$PFX_HOOK"
#!/bin/sh
set -e
echo "Erzeuge PKCS#12 (.pfx) Zertifikat unter '${PFX_FILE}'..."
openssl pkcs12 -export \
  -out "${PFX_FILE}.tmp" \
  -inkey "/etc/letsencrypt/live/${CERT_NAME}/privkey.pem" \
  -in "$CERT_FILE" \
  -passout "pass:${PFX_PASSWORD}"
chmod 600 "${PFX_FILE}.tmp"
mv "${PFX_FILE}.tmp" "$PFX_FILE"
EOF
  chmod 600 "$PFX_HOOK"
fi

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

if [ "$EXPORT_PFX" = "true" ] && [ -f "$CERT_FILE" ]; then
  if [ "$NEEDS_CERT" -eq 1 ] || [ ! -f "$PFX_FILE" ]; then
    /bin/sh "$PFX_HOOK"
  fi
fi

while true; do
  if [ "$EXPORT_PFX" = "true" ]; then
    certbot renew \
      --non-interactive \
      --dns-cloudflare \
      --dns-cloudflare-credentials "$CF_INI" \
      --dns-cloudflare-propagation-seconds 30 \
      --deploy-hook "/bin/sh $PFX_HOOK"
  else
    certbot renew \
      --non-interactive \
      --dns-cloudflare \
      --dns-cloudflare-credentials "$CF_INI" \
      --dns-cloudflare-propagation-seconds 30
  fi
  sleep 12h
done
