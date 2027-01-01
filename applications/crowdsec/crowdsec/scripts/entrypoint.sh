#!/bin/bash
set -eu

discord_webhook="${CROWDSEC_DISCORD_WEBHOOK_URL:-}"
abuseipdb_key="${CROWDSEC_ABUSEIPDB_API_KEY:-}"

if [ -z "${discord_webhook}" ] || ! printf '%s' "${discord_webhook}" | grep -qE '^https://(discord|discordapp)\.com/api/webhooks/'; then
    echo "ERROR: CROWDSEC_DISCORD_WEBHOOK_URL ist nicht gesetzt oder ungueltig; starte aus Sicherheitsgruenden nicht." >&2
    exit 1
fi

if [ -z "${abuseipdb_key}" ] || printf '%s' "${abuseipdb_key}" | grep -qE '^(<.*>|__.*__)$'; then
    echo "ERROR: CROWDSEC_ABUSEIPDB_API_KEY ist nicht gesetzt; starte aus Sicherheitsgruenden nicht." >&2
    exit 1
fi

render_secret_template() {
    src="$1"
    dst="$2"
    placeholder="$3"
    secret_val="$4"
    tmp="${dst}.tmp"

    if [ ! -f "${src}" ]; then
        echo "ERROR: Template fehlt: ${src}" >&2
        exit 1
    fi

    (
        umask 077
        SECRET_VAL="${secret_val}" PLACEHOLDER="${placeholder}" awk '{
            val = ENVIRON["SECRET_VAL"]
            ph = ENVIRON["PLACEHOLDER"]
            pos = index($0, ph)
            if (pos > 0) {
                print substr($0, 1, pos - 1) val substr($0, pos + length(ph))
            } else {
                print $0
            }
        }' "${src}" > "${tmp}" && mv -f "${tmp}" "${dst}"
    )
    chmod 600 "${dst}"
}

mkdir -p /etc/crowdsec/notifications
render_secret_template \
    /etc/crowdsec/notifications/discord.yaml.template \
    /etc/crowdsec/notifications/discord.yaml \
    __CROWDSEC_DISCORD_WEBHOOK_URL__ \
    "${discord_webhook}"

render_secret_template \
    /etc/crowdsec/notifications/abuseipdb.yaml.template \
    /etc/crowdsec/notifications/abuseipdb.yaml \
    __CROWDSEC_ABUSEIPDB_API_KEY__ \
    "${abuseipdb_key}"

exec /bin/bash /docker_start.sh "$@"
