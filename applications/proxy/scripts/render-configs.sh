#!/bin/sh
set -eu

TEMPLATE_DIR="/templates"
TARGET_DIR="/out/sites-enabled"

mkdir -p "${TARGET_DIR}"

DOMAIN="${SECRET_DOMAIN:-}"
CERT_NAME="${SECRET_CERT_NAME:-${DOMAIN}}"

if [ -z "${DOMAIN}" ] || [ -z "${CERT_NAME}" ]; then
    echo "FEHLER: SECRET_DOMAIN (und optional SECRET_CERT_NAME) muessen gesetzt sein!" >&2
    exit 1
fi

render_templates() {
    for src in "${TEMPLATE_DIR}"/*.conf "${TEMPLATE_DIR}"/*.conf.template; do
        [ -f "${src}" ] || continue
        base="$(basename "${src}")"
        case "${base}" in
            *.conf.template) out="${TARGET_DIR}/${base%.template}" ;;
            *.conf) out="${TARGET_DIR}/${base}" ;;
            *) continue ;;
        esac
        tmp="${out}.tmp"
        sed \
            -e "s|\${SECRET_DOMAIN}|${DOMAIN}|g" \
            -e "s|\${SECRET_CERT_NAME}|${CERT_NAME}|g" \
            "${src}" > "${tmp}"
        chmod 0644 "${tmp}"
        mv -f "${tmp}" "${out}"
    done
}

render_templates

trap 'exit 0' TERM INT
while :; do
    sleep 60 &
    wait $!
done
