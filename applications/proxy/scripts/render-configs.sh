#!/bin/sh
set -eu

TEMPLATE_DIR="/templates"
TARGET_DIR="/out/sites-enabled"

mkdir -p "${TARGET_DIR}"

DOMAIN="${SECRET_DOMAIN:-}"
CERT_NAME="${SECRET_CERT_NAME:-${DOMAIN}}"

case "${PROXY_INGEST_ACCESS_LOG:-false}" in
    true|TRUE|1|yes|YES)
        INGEST_ACCESS_LOG_DIRECTIVE="access_log /dev/stdout combined;"
        INGEST_ERROR_LOG_DIRECTIVE="error_log /dev/stderr warn;"
        ;;
    *)
        INGEST_ACCESS_LOG_DIRECTIVE="access_log off;"
        INGEST_ERROR_LOG_DIRECTIVE="error_log /dev/stderr crit;"
        ;;
esac

if [ -z "${DOMAIN}" ] || [ -z "${CERT_NAME}" ]; then
    echo "FEHLER: SECRET_DOMAIN (und optional SECRET_CERT_NAME) muessen gesetzt sein!" >&2
    exit 1
fi

render_templates() {
    expected=""
    for src in "${TEMPLATE_DIR}"/*.conf "${TEMPLATE_DIR}"/*.conf.template; do
        [ -f "${src}" ] || continue
        base="$(basename "${src}")"
        case "${base}" in
            *.conf.template) out_name="${base%.template}" ;;
            *.conf) out_name="${base}" ;;
            *) continue ;;
        esac
        out="${TARGET_DIR}/${out_name}"
        tmp="${out}.tmp"
        sed \
            -e "s|\${SECRET_DOMAIN}|${DOMAIN}|g" \
            -e "s|\${SECRET_CERT_NAME}|${CERT_NAME}|g" \
            -e "s|\${PROXY_INGEST_ACCESS_LOG_DIRECTIVE}|${INGEST_ACCESS_LOG_DIRECTIVE}|g" \
            -e "s|\${PROXY_INGEST_ERROR_LOG_DIRECTIVE}|${INGEST_ERROR_LOG_DIRECTIVE}|g" \
            "${src}" > "${tmp}"
        chmod 0644 "${tmp}"
        mv -f "${tmp}" "${out}"
        expected="${expected} ${out_name} "
    done

    # Veraltete VHost-Dateien entfernen, fuer die kein Template mehr existiert
    for existing in "${TARGET_DIR}"/*.conf; do
        [ -f "${existing}" ] || continue
        ex_name="$(basename "${existing}")"
        case "${expected}" in
            *" ${ex_name} "*) ;;
            *) rm -f "${existing}" ;;
        esac
    done
}

render_templates

trap 'exit 0' TERM INT
while :; do
    sleep 60 &
    wait $!
done
