#!/bin/bash
set -eu

# Custom AppSec-Konfiguration fuer VHost-spezifisches Bot-Mode-Opt-Out bereitstellen
mkdir -p /etc/crowdsec/appsec-configs
cp -f /custom-scripts/bot-mode-control.yaml /etc/crowdsec/appsec-configs/bot-mode-control.yaml

# AppSec Challenge Master-Secret fuer Cross-Host-Validierung (__crowdsec_challenge) dynamisch bereitstellen (Fail-Closed)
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

# Updates CrowdSec Hub items (AppSec virtual patching, generic rules, CVEs) every 6 hours
# and cleanly exits PID 1 only when new signatures were actually downloaded so Docker
# restarts CrowdSec cleanly without hitting SIGHUP AppSec runner race conditions.
(
    while true; do
        sleep 21600 &
        wait $! || exit 0
        if cscli hub update >/dev/null 2>&1; then
            upgrade_out="$(cscli hub upgrade 2>&1 || true)"
            if printf '%s' "${upgrade_out}" | grep -qiE 'upgraded|updated|installing|downloaded'; then
                echo "CrowdSec Hub signatures updated; triggering clean daemon restart..."
                kill -TERM 1 2>/dev/null || true
            fi
        fi
    done
) &

exec /bin/bash /docker_start.sh "$@"
