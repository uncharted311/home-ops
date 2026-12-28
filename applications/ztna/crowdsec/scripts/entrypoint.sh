#!/bin/bash
set -eu

# AppSec Challenge Master-Secret fuer Cross-Host-Validierung (__crowdsec_challenge) dynamisch bereitstellen (Fail-Closed)
mkdir -p /etc/crowdsec/appsec-configs
secret="${CROWDSEC_CHALLENGE_MASTER_SECRET:-}"
if [ -z "${secret}" ]; then
    echo "ERROR: CROWDSEC_CHALLENGE_MASTER_SECRET ist nicht gesetzt; starte aus Sicherheitsgruenden nicht." >&2
    exit 1
fi
if [ "${#secret}" -lt 32 ]; then
    echo "ERROR: CROWDSEC_CHALLENGE_MASTER_SECRET ist zu kurz (mindestens 32 Bytes erforderlich)." >&2
    exit 1
fi
if printf '%s' "${secret}" | grep -Eq '^[0-9a-fA-F]+$' && [ "${#secret}" -lt 64 ]; then
    echo "ERROR: Hex-CROWDSEC_CHALLENGE_MASTER_SECRET benoetigt mindestens 64 Hex-Zeichen (32 Bytes)." >&2
    exit 1
fi

yaml_secret="$(printf '%s' "${secret}" | sed "s/'/''/g")"
(
    umask 077
    cat > /etc/crowdsec/appsec-configs/bot-challenge-shared.yaml <<EOF
name: custom/bot-challenge-shared
challenge:
  master_secret: '${yaml_secret}'
  key_rotation_interval: 5m
  cookie_ttl: 4h
EOF
)
chmod 600 /etc/crowdsec/appsec-configs/bot-challenge-shared.yaml

# AppSec Bot-Mode nur fuer emby.<domain> deaktivieren (native Apps/Web-Bilder ohne Challenge; WAF/Virtual-Patching & Rate-Limits bleiben aktiv)
domain="${SECRET_DOMAIN:-}"
if [ -z "${domain}" ] || ! printf '%s' "${domain}" | grep -Eq '^[A-Za-z0-9.-]+$'; then
    echo "ERROR: SECRET_DOMAIN ist nicht gesetzt oder ungueltig; starte aus Sicherheitsgruenden nicht." >&2
    exit 1
fi

cat > /etc/crowdsec/appsec-configs/bot-mode-control.yaml <<EOF
name: custom/bot-mode-control
inband:
  pre_eval:
    - filter: req.Host in ['emby.${domain}', 'emby.${domain}:443']
      apply:
        - ExemptFromChallenge("emby-botmode-disabled")
EOF
chmod 644 /etc/crowdsec/appsec-configs/bot-mode-control.yaml

exec /bin/bash /docker_start.sh "$@"
