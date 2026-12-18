#!/bin/sh
set -eu

SRC_DIR="${DASHBOARDS_SRC_DIR:-/src/dashboards}"
OUT_DIR="${DASHBOARDS_OUT_DIR:-/out/dashboards}"
MANIFEST_FILE="${SRC_DIR}/grafana-com.conf"
CACHE_DIR="/tmp/grafana-com-cache"
READY_FILE="/tmp/.sync-ready"
SYNC_INTERVAL="${SYNC_INTERVAL_SECONDS:-60}"
REMOTE_REFRESH="${REMOTE_REFRESH_SECONDS:-86400}"
VM_UID="${VM_DATASOURCE_UID:-victoriametrics}"
VL_UID="${VL_DATASOURCE_UID:-victorialogs}"

log() {
  printf '%s [grafana-dashboard-sync] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"
}

render_json() {
  src="$1"
  rel="$2"
  out="${OUT_DIR}/${rel}"
  out_parent=$(dirname "${out}")
  mkdir -p "${out_parent}"

  if ! jq -e 'type == "object"' "${src}" >/dev/null 2>&1; then
    log "ERROR: Ungültiges Dashboard-JSON übersprungen: ${rel}"
    return 1
  fi

  tmp="${out}.tmp"
  if jq \
    --arg vm_uid "${VM_UID}" \
    --arg vl_uid "${VL_UID}" '
    (
      {
        "DS_PROMETHEUS": $vm_uid,
        "DS_VICTORIAMETRICS": $vm_uid,
        "DS_VICTORIA_METRICS": $vm_uid,
        "DS_VICTORIALOGS": $vl_uid,
        "DS_VICTORIA_LOGS": $vl_uid
      } + (
        [ (.__inputs // [])[]?
          | select(.type == "datasource" and (.name // "") != "")
          | if (.pluginId == "prometheus" or .pluginId == "victoriametrics-metrics-datasource") then
              {(.name): $vm_uid}
            elif (.pluginId == "victoriametrics-logs-datasource" or .pluginId == "loki") then
              {(.name): $vl_uid}
            else empty
            end
        ] | add // {}
      )
    ) as $ds_map
    | .id = null
    | del(.__inputs, .__elements, .__requires)
    | walk(
        if (type == "string" and contains("${")) then
          reduce ($ds_map | to_entries[]) as $e (.; split("${\($e.key)}") | join($e.value))
        else .
        end
      )
  ' "${src}" > "${tmp}"; then
    chmod 0644 "${tmp}"
    chown 472:472 "${tmp}" 2>/dev/null || true
    if [ ! -f "${out}" ] || ! cmp -s "${tmp}" "${out}"; then
      mv -f "${tmp}" "${out}"
      log "SYNC: ${rel}"
    else
      rm -f "${tmp}"
    fi
    return 0
  else
    rm -f "${tmp}"
    log "ERROR: Fehler beim Rendern von ${rel}"
    return 1
  fi
}

fetch_remote_dashboard() {
  ref="$1"
  cache_file="$2"

  case "${ref}" in
    http://*|https://*) url="${ref}" ;;
    *) url="https://grafana.com/api/dashboards/${ref}/revisions/latest/download" ;;
  esac

  need_fetch="false"
  if [ ! -s "${cache_file}" ]; then
    need_fetch="true"
  else
    now_ep=$(date +%s)
    mtime_ep=$(stat -c %Y "${cache_file}" 2>/dev/null || echo 0)
    age=$((now_ep - mtime_ep))
    if [ "${age}" -ge "${REMOTE_REFRESH}" ]; then
      need_fetch="true"
    fi
  fi

  if [ "${need_fetch}" = "true" ]; then
    mkdir -p "$(dirname "${cache_file}")"
    tmp_dl="${cache_file}.dl"
    if curl -fsSL -m 30 "${url}" -o "${tmp_dl}" && jq -e 'type == "object"' "${tmp_dl}" >/dev/null 2>&1; then
      mv -f "${tmp_dl}" "${cache_file}"
      log "DOWNLOAD: ${ref}"
    else
      rm -f "${tmp_dl}"
      log "WARN: Download fehlgeschlagen für ${ref} (${url})"
    fi
  fi

  [ -s "${cache_file}" ]
}

sync_dashboards() {
  mkdir -p "${OUT_DIR}" "${CACHE_DIR}"

  if [ ! -d "${SRC_DIR}" ]; then
    log "WARN: Quellverzeichnis ${SRC_DIR} nicht gefunden."
    touch "${READY_FILE}"
    return 0
  fi

  EXPECTED_LIST="/tmp/.expected-dashboards"
  : > "${EXPECTED_LIST}"

  # 1. Lokale GitOps-Dashboards (.json) verarbeiten
  find "${SRC_DIR}" -type f -name '*.json' | sort | while IFS= read -r src; do
    rel="${src#${SRC_DIR}/}"
    if render_json "${src}" "${rel}"; then
      printf '%s\n' "${rel}" >> "${EXPECTED_LIST}"
    fi
  done

  # 2. Externe Grafana.com-Dashboards aus grafana-com.conf verarbeiten
  if [ -f "${MANIFEST_FILE}" ]; then
    while IFS= read -r raw_line || [ -n "${raw_line}" ]; do
      line=$(printf '%s' "${raw_line}" | sed -e 's/[[:space:]]*#.*$//' -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')
      [ -z "${line}" ] && continue

      rel=$(printf '%s' "${line}" | cut -d'=' -f1 | tr -d '[:space:]')
      ref=$(printf '%s' "${line}" | cut -d'=' -f2- | tr -d '[:space:]')
      [ -z "${rel}" ] || [ -z "${ref}" ] && continue

      cache_file="${CACHE_DIR}/${rel}"
      if fetch_remote_dashboard "${ref}" "${cache_file}"; then
        if render_json "${cache_file}" "${rel}"; then
          printf '%s\n' "${rel}" >> "${EXPECTED_LIST}"
        fi
      elif [ -f "${OUT_DIR}/${rel}" ]; then
        # Bereits vorhandenes Dashboard bei temporaerem Download-Fehler behalten
        printf '%s\n' "${rel}" >> "${EXPECTED_LIST}"
      fi
    done < "${MANIFEST_FILE}"
  fi

  # 3. Veraltete Dashboards aus Zielverzeichnis entfernen
  find "${OUT_DIR}" -type f -name '*.json' | while IFS= read -r existing; do
    ex_rel="${existing#${OUT_DIR}/}"
    if ! grep -Fxq "${ex_rel}" "${EXPECTED_LIST}"; then
      rm -f "${existing}"
      log "DELETE: ${ex_rel}"
    fi
  done

  # Leere Unterordner aufräumen
  find "${OUT_DIR}" -mindepth 1 -depth -type d -exec rmdir {} + 2>/dev/null || true

  chown -R 472:472 "${OUT_DIR}" 2>/dev/null || true
  chmod 0755 "${OUT_DIR}"
  COUNT=$(wc -l < "${EXPECTED_LIST}" | tr -d '[:space:]')
  rm -f "${EXPECTED_LIST}"

  if [ ! -f "${READY_FILE}" ]; then
    log "Initial-Sync abgeschlossen (${COUNT} Dashboards aktiv)."
  fi
  touch "${READY_FILE}"
}

sync_dashboards

trap 'exit 0' TERM INT
while :; do
  sleep "${SYNC_INTERVAL}" &
  wait $!
  sync_dashboards
done
