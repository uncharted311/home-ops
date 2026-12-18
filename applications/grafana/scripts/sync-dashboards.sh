#!/bin/sh
set -eu

SRC_DIR="${DASHBOARDS_SRC_DIR:-/src/dashboards}"
OUT_DIR="${DASHBOARDS_OUT_DIR:-/out/dashboards}"
READY_FILE="/tmp/.sync-ready"
SYNC_INTERVAL="${SYNC_INTERVAL_SECONDS:-60}"
VM_UID="${VM_DATASOURCE_UID:-victoriametrics}"
VL_UID="${VL_DATASOURCE_UID:-victorialogs}"

log() {
  printf '%s [grafana-dashboard-sync] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"
}

sync_dashboards() {
  mkdir -p "${OUT_DIR}"

  if [ ! -d "${SRC_DIR}" ]; then
    log "WARN: Quellverzeichnis ${SRC_DIR} nicht gefunden."
    touch "${READY_FILE}"
    return 0
  fi

  EXPECTED_LIST="/tmp/.expected-dashboards"
  : > "${EXPECTED_LIST}"

  # Alle .json-Dashboards rekursiv finden (Unterordner -> Grafana-Ordner)
  find "${SRC_DIR}" -type f -name '*.json' | sort | while IFS= read -r src; do
    rel="${src#${SRC_DIR}/}"
    out="${OUT_DIR}/${rel}"
    out_parent=$(dirname "${out}")
    mkdir -p "${out_parent}"

    if ! jq -e 'type == "object"' "${src}" >/dev/null 2>&1; then
      log "ERROR: Ungültiges Dashboard-JSON übersprungen: ${rel}"
      continue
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
      printf '%s\n' "${rel}" >> "${EXPECTED_LIST}"
    else
      rm -f "${tmp}"
      log "ERROR: Fehler beim Rendern von ${rel}"
    fi
  done

  # Veraltete Dashboards aus Zielverzeichnis entfernen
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
    log "Initial-Sync abgeschlossen (${COUNT} Custom-Dashboards aktiv)."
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
