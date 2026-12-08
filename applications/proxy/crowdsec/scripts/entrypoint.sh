#!/bin/bash
set -eu

# Custom AppSec-Konfiguration fuer VHost-spezifisches Bot-Mode-Opt-Out bereitstellen
mkdir -p /etc/crowdsec/appsec-configs
cp -f /custom-scripts/bot-mode-control.yaml /etc/crowdsec/appsec-configs/bot-mode-control.yaml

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
