#!/bin/sh
set -eu

TEMPLATE_FILE="/templates/cross-seed/config.js"
TARGET_DIR="/out/cross-seed"
TARGET_FILE="${TARGET_DIR}/config.js"
LINK_DIR="/data/torrents/cross-seed"

mkdir -p "${TARGET_DIR}" "${LINK_DIR}"

sync_config() {
    if [ ! -f "${TARGET_FILE}" ] || ! cmp -s "${TEMPLATE_FILE}" "${TARGET_FILE}"; then
        tmp_file="${TARGET_DIR}/.config.js.tmp"
        cp "${TEMPLATE_FILE}" "${tmp_file}"
        chmod 0644 "${tmp_file}"
        mv -f "${tmp_file}" "${TARGET_FILE}"
    fi
}

sync_config

trap 'exit 0' TERM INT
while :; do
    sleep 60 &
    wait $!
done
