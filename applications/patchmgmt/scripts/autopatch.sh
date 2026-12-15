#!/bin/sh
set -eu

PATCHMON_URL="${PATCHMON_URL:-http://patchmon:3000}"
PATCHMON_USER="${AUTOPATCHING_USERNAME:-}"
PATCHMON_PASS="${AUTOPATCHING_USERPASSWORD:-}"
DRY_RUN="${AUTOPATCH_DRY_RUN:-false}"

if [ "${1:-}" = "--dry-run" ]; then
  DRY_RUN="true"
fi

log() {
  printf '%s [patchmon-autopatch] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"
}

if [ -z "$PATCHMON_USER" ] || [ -z "$PATCHMON_PASS" ]; then
  log "ERROR: AUTOPATCHING_USERNAME oder AUTOPATCHING_USERPASSWORD ist nicht gesetzt."
  exit 1
fi

COOKIE_JAR=$(mktemp /tmp/patchmon-cookies.XXXXXX)
trap 'rm -f "$COOKIE_JAR"' EXIT INT TERM

resolve_public_origin() {
  if [ -n "${PATCHMON_ORIGIN:-}" ]; then
    printf '%s\n' "${PATCHMON_ORIGIN%/}"
    return
  fi

  if [ -n "${CORS_ORIGIN:-}" ]; then
    old_ifs="$IFS"
    IFS=','
    for entry in $CORS_ORIGIN; do
      entry=$(printf '%s' "$entry" | tr -d '[:space:]"')
      case "$entry" in
        ""|*"*"*) continue ;;
        http://*|https://*)
          IFS="$old_ifs"
          printf '%s\n' "${entry%/}"
          return
          ;;
        *)
          IFS="$old_ifs"
          printf 'https://%s\n' "${entry%/}"
          return
          ;;
      esac
    done
    IFS="$old_ifs"
  fi

  if [ -n "${SECRET_DOMAIN:-}" ]; then
    printf 'https://patchmgmt.%s\n' "$SECRET_DOMAIN"
    return
  fi
}

PATCHMON_ORIGIN=$(resolve_public_origin || true)
if [ -z "${PATCHMON_HOST:-}" ] && [ -n "${PATCHMON_ORIGIN:-}" ]; then
  PATCHMON_HOST=$(printf '%s' "$PATCHMON_ORIGIN" | sed -e 's|^https\{0,1\}://||' -e 's|/.*$||')
fi
PATCHMON_HOST="${PATCHMON_HOST:-}"
if [ -z "$PATCHMON_HOST" ]; then
  log "WARN: Weder CORS_ORIGIN noch SECRET_DOMAIN gesetzt; verwende Standard-Host aus PATCHMON_URL."
fi

call_curl() {
  _mode="$1"
  _path="$2"
  _body="${3:-}"

  set -- -sS -m 20
  if [ -n "$PATCHMON_HOST" ]; then
    set -- "$@" -H "Host: ${PATCHMON_HOST}" -H "X-Forwarded-Host: ${PATCHMON_HOST}"
  fi
  if [ -n "$PATCHMON_ORIGIN" ]; then
    set -- "$@" -H "Origin: ${PATCHMON_ORIGIN}"
  fi

  case "$_mode" in
    login)
      set -- "$@" -c "$COOKIE_JAR" \
        -H "Content-Type: application/json" \
        -H "X-Device-ID: patchmon-autopatch" \
        -d "$_body"
      ;;
    get)
      set -- "$@" -f -b "$COOKIE_JAR" \
        -H "Authorization: Bearer ${TOKEN}"
      ;;
    post)
      set -- "$@" -w '\n%{http_code}' -b "$COOKIE_JAR" \
        -H "Authorization: Bearer ${TOKEN}" \
        -H "Content-Type: application/json" \
        -d "$_body"
      ;;
  esac

  curl "$@" "${PATCHMON_URL}${_path}"
}

# 1. Login am internen PatchMon-Backend
LOGIN_PAYLOAD=$(jq -nc --arg u "$PATCHMON_USER" --arg p "$PATCHMON_PASS" '{username: $u, password: $p}')
LOGIN_RESP=$(call_curl login "/api/v1/auth/login" "$LOGIN_PAYLOAD")

if [ -z "$LOGIN_RESP" ]; then
  log "ERROR: Leere Antwort bei /api/v1/auth/login."
  exit 1
fi

if printf '%s' "$LOGIN_RESP" | jq -e '.requiresTfa == true' >/dev/null 2>&1; then
  log "ERROR: Account '${PATCHMON_USER}' verlangt 2FA/TOTP – bitte für Service-User deaktivieren."
  exit 1
fi

if printf '%s' "$LOGIN_RESP" | jq -e '.tfaEnrolmentRequired == true or .passwordChangeRequired == true' >/dev/null 2>&1; then
  log "ERROR: Account '${PATCHMON_USER}' erfordert noch Initial-Setup/Passwortwechsel in der UI."
  exit 1
fi

TOKEN=$(printf '%s' "$LOGIN_RESP" | jq -r '.token // .accessToken // empty')
if [ -z "$TOKEN" ]; then
  ERR_MSG=$(printf '%s' "$LOGIN_RESP" | jq -r '.error // .message // "Unbekannter Login-Fehler"' 2>/dev/null || printf '%s' "$LOGIN_RESP")
  log "ERROR: Login fehlgeschlagen: ${ERR_MSG}"
  exit 1
fi

# 2. Bereits geplante / laufende Runs laden (Duplikate vermeiden)
ACTIVE_RUNS_JSON=$(call_curl get "/api/v1/patching/runs/active" 2>/dev/null || printf '[]')
ALL_RUNS_JSON=$(call_curl get "/api/v1/patching/runs?limit=200" 2>/dev/null || printf '[]')

ACTIVE_HOST_IDS=$(printf '%s\n%s\n' "$ACTIVE_RUNS_JSON" "$ALL_RUNS_JSON" | jq -s -r '
  [ .[]
    | (if type == "array" then . else (.runs // .data // []) end)[]
    | select((.status // "") | IN("scheduled", "pending", "queued", "running", "awaiting_approval", "pending_approval"))
    | (.host_id // .hosts.id // empty)
  ] | unique | .[]
')

has_active_run() {
  printf '%s\n' "$ACTIVE_HOST_IDS" | grep -Fxq "$1"
}

# 3. Hosts inkl. Update-Status abfragen
HOSTS_JSON=$(call_curl get "/api/v1/dashboard/hosts")

if [ "$DRY_RUN" = "true" ]; then
  SAMPLE_KEYS=$(printf '%s' "$HOSTS_JSON" | jq -c '(if type == "array" then . else (.hosts // .data // []) end)[0] // {} | keys_unsorted')
  log "DRY-RUN aktiv (Host=${PATCHMON_HOST:-<default>}). Beispiel-Felder eines Hosts: ${SAMPLE_KEYS}"
fi

# Host-Zeilen als TSV: id | name | os_type | updates | status
HOST_ROWS=$(printf '%s' "$HOSTS_JSON" | jq -r '
  (if type == "array" then . else (.hosts // .data // []) end)[]
  | {
      id: (.id // empty),
      name: (.friendly_name // .hostname // .id // "unknown"),
      os: ((.os_type // .osType // "linux") | ascii_downcase),
      updates: ((.updatesCount // .updates_count // .outdatedCount // .outdated_count // .pendingUpdates // .pending_updates // .stats.updatesCount // .stats.updates_count // 0) | tonumber? // 0),
      status: ((.effective_status // .status // "active") | ascii_downcase)
    }
  | select(.id != null and .id != "")
  | [.id, .name, .os, (.updates | tostring), .status]
  | @tsv
')

if [ -z "$HOST_ROWS" ]; then
  log "Keine Hosts gefunden."
  exit 0
fi

TRIGGERED=0
SKIPPED_ACTIVE=0
SKIPPED_UPTODATE=0
FAILED=0

OLD_IFS="$IFS"
IFS='
'
for ROW in $HOST_ROWS; do
  HOST_ID=$(printf '%s' "$ROW" | cut -f1)
  HOST_NAME=$(printf '%s' "$ROW" | cut -f2)
  HOST_OS=$(printf '%s' "$ROW" | cut -f3)
  UPDATES=$(printf '%s' "$ROW" | cut -f4)
  STATUS=$(printf '%s' "$ROW" | cut -f5)

  if [ "$STATUS" = "pending" ] || [ "$STATUS" = "inactive" ]; then
    continue
  fi

  if [ "$UPDATES" -le 0 ] 2>/dev/null; then
    SKIPPED_UPTODATE=$((SKIPPED_UPTODATE + 1))
    continue
  fi

  if has_active_run "$HOST_ID"; then
    log "SKIP ${HOST_NAME} (${UPDATES} Updates): bereits ein Run geplant/aktiv."
    SKIPPED_ACTIVE=$((SKIPPED_ACTIVE + 1))
    continue
  fi

  if [ "$HOST_OS" = "windows" ]; then
    TRIGGER_BODY=$(jq -nc --arg id "$HOST_ID" '{host_id: $id, patch_type: "patch_all", windows_scope: {updates: true, apps: true}}')
  else
    TRIGGER_BODY=$(jq -nc --arg id "$HOST_ID" '{host_id: $id, patch_type: "patch_all"}')
  fi

  if [ "$DRY_RUN" = "true" ]; then
    log "DRY-RUN: würde patch_all triggern für ${HOST_NAME} (${HOST_ID}, ${UPDATES} Updates)"
    TRIGGERED=$((TRIGGERED + 1))
    continue
  fi

  RESP_WITH_CODE=$(call_curl post "/api/v1/patching/trigger" "$TRIGGER_BODY")
  HTTP_CODE=$(printf '%s\n' "$RESP_WITH_CODE" | tail -n1)
  RESP_BODY=$(printf '%s\n' "$RESP_WITH_CODE" | sed '$d')

  if [ "$HTTP_CODE" -ge 200 ] && [ "$HTTP_CODE" -lt 300 ]; then
    RUN_ID=$(printf '%s' "$RESP_BODY" | jq -r '.runId // .id // .run.id // "ok"' 2>/dev/null || printf 'ok')
    log "TRIGGERED ${HOST_NAME} (${UPDATES} Updates) -> Run ${RUN_ID}"
    TRIGGERED=$((TRIGGERED + 1))
  else
    log "ERROR bei ${HOST_NAME} (HTTP ${HTTP_CODE}): ${RESP_BODY}"
    FAILED=$((FAILED + 1))
  fi
done
IFS="$OLD_IFS"

log "Zusammenfassung: triggered=${TRIGGERED}, bereits_geplant=${SKIPPED_ACTIVE}, aktuell=${SKIPPED_UPTODATE}, fehler=${FAILED}"

if [ "$FAILED" -gt 0 ]; then
  exit 1
fi
