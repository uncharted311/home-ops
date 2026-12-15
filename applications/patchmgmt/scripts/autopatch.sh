#!/bin/sh
set -eu

PATCHMON_URL="${PATCHMON_URL:-http://patchmon:3000}"
PATCHMON_USER="${AUTOPATCHING_USERNAME:-}"
PATCHMON_PASS="${AUTOPATCHING_USERPASSWORD:-}"
WEBHOOK_URL="${AUTOPATCHING_DISCORD_WEBHOOK:-}"
DRY_RUN="${AUTOPATCH_DRY_RUN:-false}"
FORCE_NOTIFY="${AUTOPATCH_FORCE_NOTIFY:-false}"

for arg in "$@"; do
  case "$arg" in
    --dry-run) DRY_RUN="true" ;;
    --notify)  FORCE_NOTIFY="true" ;;
  esac
done

log() {
  printf '%s [patchmon-autopatch] %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*"
}

send_webhook_payload() {
  _payload="$1"
  if [ -z "$WEBHOOK_URL" ]; then
    return 0
  fi

  _resp=$(curl -sS -m 15 -w '\n%{http_code}' \
    -H "Content-Type: application/json" \
    -d "$_payload" \
    "$WEBHOOK_URL" 2>&1 || printf '\n000')
  _code=$(printf '%s\n' "$_resp" | tail -n1)
  _body=$(printf '%s\n' "$_resp" | sed '$d')

  if [ "$_code" -ge 200 ] 2>/dev/null && [ "$_code" -lt 300 ] 2>/dev/null; then
    log "Discord-Webhook gesendet (HTTP ${_code})."
  else
    log "WARN: Discord-Webhook fehlgeschlagen (HTTP ${_code}): ${_body}"
  fi
}

send_error_webhook() {
  _err_msg="$1"
  if [ -z "$WEBHOOK_URL" ]; then
    return 0
  fi
  if [ "$DRY_RUN" = "true" ] && [ "$FORCE_NOTIFY" != "true" ]; then
    return 0
  fi
  _err_payload=$(jq -nc \
    --arg msg "$_err_msg" \
    --arg ts "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" \
    '{
      embeds: [{
        title: "❌ PatchMon Autopatch: Fehler",
        description: $msg,
        color: 15158332,
        footer: { text: "PatchMon Autopatch" },
        timestamp: $ts
      }]
    }')
  send_webhook_payload "$_err_payload"
}

if [ -z "$PATCHMON_USER" ] || [ -z "$PATCHMON_PASS" ]; then
  log "ERROR: AUTOPATCHING_USERNAME oder AUTOPATCHING_USERPASSWORD ist nicht gesetzt."
  exit 1
fi

COOKIE_JAR=$(mktemp /tmp/patchmon-cookies.XXXXXX)
HOSTS_FILE=$(mktemp /tmp/patchmon-hosts.XXXXXX)
PACKAGES_FILE=$(mktemp /tmp/patchmon-packages.XXXXXX)
POLICIES_FILE=$(mktemp /tmp/patchmon-policies.XXXXXX)
POST_RUNS_FILE=$(mktemp /tmp/patchmon-runs.XXXXXX)
TRIGGERED_FILE=$(mktemp /tmp/patchmon-triggered.XXXXXX)
FAILED_FILE=$(mktemp /tmp/patchmon-failed.XXXXXX)
trap 'rm -f "$COOKIE_JAR" "$HOSTS_FILE" "$PACKAGES_FILE" "$POLICIES_FILE" "$POST_RUNS_FILE" "$TRIGGERED_FILE" "$FAILED_FILE"' EXIT INT TERM

printf '[]\n' > "$HOSTS_FILE"
printf '[]\n' > "$PACKAGES_FILE"
printf '[]\n' > "$POLICIES_FILE"
printf '[]\n' > "$POST_RUNS_FILE"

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
LOGIN_RESP=$(call_curl login "/api/v1/auth/login" "$LOGIN_PAYLOAD" || true)

if [ -z "$LOGIN_RESP" ]; then
  log "ERROR: Leere Antwort bei /api/v1/auth/login."
  send_error_webhook "Leere Antwort beim Login an PatchMon (\`/api/v1/auth/login\`)."
  exit 1
fi

if printf '%s' "$LOGIN_RESP" | jq -e '.requiresTfa == true' >/dev/null 2>&1; then
  log "ERROR: Account '${PATCHMON_USER}' verlangt 2FA/TOTP – bitte für Service-User deaktivieren."
  send_error_webhook "Login für \`${PATCHMON_USER}\` verlangt 2FA/TOTP – bitte für den Service-User deaktivieren."
  exit 1
fi

if printf '%s' "$LOGIN_RESP" | jq -e '.tfaEnrolmentRequired == true or .passwordChangeRequired == true' >/dev/null 2>&1; then
  log "ERROR: Account '${PATCHMON_USER}' erfordert noch Initial-Setup/Passwortwechsel in der UI."
  send_error_webhook "Account \`${PATCHMON_USER}\` erfordert noch Initial-Setup oder Passwortwechsel in PatchMon."
  exit 1
fi

TOKEN=$(printf '%s' "$LOGIN_RESP" | jq -r '.token // .accessToken // empty' 2>/dev/null || printf '')
if [ -z "$TOKEN" ]; then
  ERR_MSG=$(printf '%s' "$LOGIN_RESP" | jq -r '.error // .message // "Unbekannter Login-Fehler"' 2>/dev/null || printf '%s' "$LOGIN_RESP")
  log "ERROR: Login fehlgeschlagen: ${ERR_MSG}"
  send_error_webhook "Login fehlgeschlagen: ${ERR_MSG}"
  exit 1
fi

# 2. Bereits geplante / laufende Runs laden (Duplikate vermeiden)
ACTIVE_RUNS_JSON=$(call_curl get "/api/v1/patching/runs/active" 2>/dev/null || printf '[]')
ALL_RUNS_JSON=$(call_curl get "/api/v1/patching/runs?limit=200" 2>/dev/null || printf '[]')

ACTIVE_HOST_IDS=$(printf '%s\n%s\n' "$ACTIVE_RUNS_JSON" "$ALL_RUNS_JSON" | jq -s -r '
  [ .[]
    | (if type == "array" then . else (.runs // .data // []) end)[]
    | select((.status // "" | ascii_downcase) | IN("scheduled", "pending", "queued", "running", "awaiting_approval", "pending_approval"))
    | (.host_id // .hosts.id // empty)
  ] | unique | .[]
')

has_active_run() {
  printf '%s\n' "$ACTIVE_HOST_IDS" | grep -Fxq "$1"
}

# 3. Hosts, ausstehende Pakete & Patching-Policies abfragen
HOSTS_JSON=$(call_curl get "/api/v1/dashboard/hosts")
printf '%s\n' "$HOSTS_JSON" > "$HOSTS_FILE"
if call_curl get "/api/v1/dashboard/packages" > "${PACKAGES_FILE}.tmp" 2>/dev/null && jq -e . "${PACKAGES_FILE}.tmp" >/dev/null 2>&1; then
  mv "${PACKAGES_FILE}.tmp" "$PACKAGES_FILE"
else
  rm -f "${PACKAGES_FILE}.tmp"
fi

POLICY_IDS=$(call_curl get "/api/v1/patching/policies" 2>/dev/null | jq -r '(if type == "array" then . else (.policies // .data // []) end)[].id // empty' 2>/dev/null || true)
if [ -n "$POLICY_IDS" ]; then
  : > "${POLICIES_FILE}.ndjson"
  for PID in $POLICY_IDS; do
    call_curl get "/api/v1/patching/policies/${PID}" >> "${POLICIES_FILE}.ndjson" 2>/dev/null || true
    printf '\n' >> "${POLICIES_FILE}.ndjson"
  done
  if jq -s '.' "${POLICIES_FILE}.ndjson" > "${POLICIES_FILE}.tmp" 2>/dev/null; then
    mv "${POLICIES_FILE}.tmp" "$POLICIES_FILE"
  else
    rm -f "${POLICIES_FILE}.tmp"
  fi
  rm -f "${POLICIES_FILE}.ndjson"
fi

if [ "$DRY_RUN" = "true" ]; then
  SAMPLE_KEYS=$(printf '%s' "$HOSTS_JSON" | jq -c '(if type == "array" then . else (.hosts // .data // []) end)[0] // {} | keys_unsorted')
  log "DRY-RUN aktiv (Host=${PATCHMON_HOST:-<default>}). Beispiel-Felder eines Hosts: ${SAMPLE_KEYS}"
fi

# Host-Zeilen als TSV: id | name | os_type | updates | security_updates | status
HOST_ROWS=$(printf '%s' "$HOSTS_JSON" | jq -r '
  (if type == "array" then . else (.hosts // .data // []) end)[]
  | {
      id: (.id // empty),
      name: (.friendly_name // .hostname // .id // "unknown"),
      os: ((.os_type // .osType // "linux") | ascii_downcase),
      updates: ((.updatesCount // .updates_count // .outdatedCount // .outdated_count // .pendingUpdates // .pending_updates // .stats.updatesCount // .stats.updates_count // 0) | tonumber? // 0),
      sec_updates: ((.securityUpdatesCount // .security_updates_count // .stats.securityUpdatesCount // .stats.security_updates_count // 0) | tonumber? // 0),
      status: ((.effectiveStatus // .effective_status // .status // "active") | ascii_downcase)
    }
  | select(.id != null and .id != "")
  | [.id, .name, .os, (.updates | tostring), (.sec_updates | tostring), .status]
  | @tsv
')

if [ -z "$HOST_ROWS" ]; then
  log "Keine Hosts gefunden."
  exit 0
fi

sanitize_tsv() {
  printf '%s' "$1" | tr '\t\r\n' '   '
}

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
  SEC_UPDATES=$(printf '%s' "$ROW" | cut -f5)
  STATUS=$(printf '%s' "$ROW" | cut -f6)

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
    log "DRY-RUN: würde patch_all triggern für ${HOST_NAME} (${HOST_ID}, ${UPDATES} Updates, ${SEC_UPDATES} Security)"
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' \
      "$(sanitize_tsv "$HOST_ID")" \
      "$(sanitize_tsv "$HOST_NAME")" \
      "$UPDATES" \
      "$SEC_UPDATES" \
      "dry-run" \
      "" >> "$TRIGGERED_FILE"
    TRIGGERED=$((TRIGGERED + 1))
    continue
  fi

  RESP_WITH_CODE=$(call_curl post "/api/v1/patching/trigger" "$TRIGGER_BODY" || printf '\n000')
  HTTP_CODE=$(printf '%s\n' "$RESP_WITH_CODE" | tail -n1)
  RESP_BODY=$(printf '%s\n' "$RESP_WITH_CODE" | sed '$d')

  if [ "$HTTP_CODE" -ge 200 ] 2>/dev/null && [ "$HTTP_CODE" -lt 300 ] 2>/dev/null; then
    RUN_ID=$(printf '%s' "$RESP_BODY" | jq -r '.runId // .id // .run.id // .job_id // "ok"' 2>/dev/null || printf 'ok')
    SCHEDULED_AT=$(printf '%s' "$RESP_BODY" | jq -r '.scheduled_at // .scheduledAt // .run.scheduled_at // .run.scheduledAt // ""' 2>/dev/null || printf '')
    log "TRIGGERED ${HOST_NAME} (${UPDATES} Updates) -> Run ${RUN_ID}${SCHEDULED_AT:+ (geplant: ${SCHEDULED_AT})}"
    printf '%s\t%s\t%s\t%s\t%s\t%s\n' \
      "$(sanitize_tsv "$HOST_ID")" \
      "$(sanitize_tsv "$HOST_NAME")" \
      "$UPDATES" \
      "$SEC_UPDATES" \
      "$(sanitize_tsv "$RUN_ID")" \
      "$(sanitize_tsv "$SCHEDULED_AT")" >> "$TRIGGERED_FILE"
    TRIGGERED=$((TRIGGERED + 1))
  else
    log "ERROR bei ${HOST_NAME} (HTTP ${HTTP_CODE}): ${RESP_BODY}"
    printf '%s\t%s\t%s\n' \
      "$(sanitize_tsv "$HOST_NAME")" \
      "$HTTP_CODE" \
      "$(sanitize_tsv "$RESP_BODY" | cut -c1-180)" >> "$FAILED_FILE"
    FAILED=$((FAILED + 1))
  fi
done
IFS="$OLD_IFS"

log "Zusammenfassung: triggered=${TRIGGERED}, bereits_geplant=${SKIPPED_ACTIVE}, aktuell=${SKIPPED_UPTODATE}, fehler=${FAILED}"

# 4. Geplante Ausführungszeiten aus aktiven Runs nachladen (falls Trigger-Antwort kein scheduled_at enthielt)
if [ "$DRY_RUN" != "true" ] && [ "$TRIGGERED" -gt 0 ]; then
  POST_ACTIVE=$(call_curl get "/api/v1/patching/runs/active" 2>/dev/null || printf '[]')
  POST_RECENT=$(call_curl get "/api/v1/patching/runs?limit=100" 2>/dev/null || printf '[]')
  printf '%s\n%s\n' "$POST_ACTIVE" "$POST_RECENT" | jq -s '
    [ .[]
      | (if type == "array" then . else (.runs // .data // []) end)[]
    ]
  ' > "$POST_RUNS_FILE" 2>/dev/null || printf '[]\n' > "$POST_RUNS_FILE"
fi

# 5. Discord-Benachrichtigung senden (nur bei neuen Patch-Jobs oder Fehlern)
if [ -n "$WEBHOOK_URL" ] && { [ "$TRIGGERED" -gt 0 ] || [ "$FAILED" -gt 0 ]; }; then
  if [ "$DRY_RUN" = "true" ] && [ "$FORCE_NOTIFY" != "true" ]; then
    log "DRY-RUN: Discord-Benachrichtigung übersprungen (zum Testen zusätzlich --notify angeben)."
  else
    DISCORD_PAYLOAD=$(jq -nc \
      --slurpfile hosts "$HOSTS_FILE" \
      --slurpfile pkgs "$PACKAGES_FILE" \
      --slurpfile policies "$POLICIES_FILE" \
      --slurpfile post_runs "$POST_RUNS_FILE" \
      --rawfile triggered "$TRIGGERED_FILE" \
      --rawfile failed "$FAILED_FILE" \
      --arg dry_run "$DRY_RUN" \
      --arg skipped_active "$SKIPPED_ACTIVE" \
      --arg skipped_uptodate "$SKIPPED_UPTODATE" \
      --arg origin "${PATCHMON_ORIGIN:-}" '
      def truncate_lines($limit; $label):
        if length == 0 then ""
        else
          . as $all
          | reduce range(0; $all | length) as $i (
              {txt: "", cut: 0};
              if .cut > 0 then
                .cut += 1
              else
                $all[$i] as $line
                | (if .txt == "" then $line else .txt + "\n" + $line end) as $cand
                | if (($cand | length) <= ($limit - 32)) then .txt = $cand
                  else .cut += 1
                  end
              end
            )
          | if .cut > 0 then
              (if .txt == "" then ($all[0][0:($limit - 32)]) else .txt end) + "\n… (+\(.cut) weitere \($label))"
            else .txt
            end
        end;

      def fmt_rel($mins):
        if $mins <= 1 then "sofort"
        elif $mins < 90 then "in ~\($mins)m"
        else
          (($mins / 60) | floor) as $hrs
          | ($mins - ($hrs * 60)) as $rem
          | if $rem >= 45 then "in ~\($hrs + 1)h"
            elif $rem <= 15 then "in ~\($hrs)h"
            else "in ~\($hrs)h \($rem)m"
            end
        end;

      def fmt_epoch_window($ep; $now_ep):
        ((($ep - $now_ep) / 60 + 0.5) | floor) as $mins
        | fmt_rel($mins) as $rel
        | ($now_ep | strflocaltime("%Y-%m-%d")) as $today
        | (($now_ep + 86400) | strflocaltime("%Y-%m-%d")) as $tomorrow
        | ($ep | strflocaltime("%Y-%m-%d")) as $day
        | ($ep | strflocaltime("%H:%M")) as $hm
        | (if $day == $today then "Heute, \($hm) Uhr"
           elif $day == $tomorrow then "Morgen, \($hm) Uhr"
           else ($ep | strflocaltime("%d.%m., %H:%M Uhr"))
           end) as $day_str
        | {label: "\($day_str) (\($rel))", sort: $ep};

      def resolve_policy($hid; $hosts_arr; $policies_arr):
        ([ $hosts_arr[] | select(.id == $hid) ][0] // {}) as $h
        | [ ($h.host_group_memberships // [])[] | (.host_groups.id // .host_group_id // .id // empty) ] as $gids
        | [ $policies_arr[]
            | . as $pol
            | (($pol.exclusions // []) | map(.target_id // .host_id // empty)) as $excl
            | select((($excl | index($hid)) == null) and (any($gids[]; . as $g | ($excl | index($g)) != null) | not))
            | [ ($pol.assignments // [])[]
                | select(
                    (.target_type == "host" and .target_id == $hid)
                    or (.target_type == "host_group" and ((.target_id as $tid | $gids | index($tid)) != null))
                  )
              ] as $hits
            | select(($hits | length) > 0)
            | {
                policy: $pol,
                prio: (if any($hits[]; .target_type == "host") then 0 else 1 end)
              }
          ]
        | sort_by(.prio)
        | .[0].policy // null;

      def fmt_policy_window($pol; $now_ep):
        if $pol == null then
          {label: (if ($dry_run == "true") then "Sofort / Keine Policy (Dry-Run)" else "Sofort / Warteschlange" end), sort: 0}
        elif ($pol.patch_delay_type == "delayed") then
          ($pol.delay_minutes // 0) as $d
          | fmt_epoch_window($now_ep + ($d * 60); $now_ep)
        elif ($pol.patch_delay_type == "fixed_time" and (($pol.fixed_time_utc // "") != "")) then
          ($pol.fixed_time_utc | split(":")) as $hm_parts
          | ($hm_parts[0] | tonumber? // 0) as $th
          | ($hm_parts[1] | tonumber? // 0) as $tm
          | (($now_ep | strflocaltime("%H") | tonumber) * 60 + ($now_ep | strflocaltime("%M") | tonumber)) as $cur_m
          | ($th * 60 + $tm) as $tgt_m
          | (if $tgt_m > $cur_m then ($tgt_m - $cur_m) else (1440 - $cur_m + $tgt_m) end) as $delta_m
          | fmt_epoch_window($now_ep + ($delta_m * 60); $now_ep)
        else
          {label: ($pol.name // "Gemäß Policy"), sort: 9999999998}
        end;

      def fmt_window($sched; $pol; $now_ep):
        if ($sched != null and $sched != "") then
          (try ($sched | sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601) catch null) as $ep
          | if $ep != null then fmt_epoch_window($ep; $now_ep)
            else {label: $sched, sort: 9999999999}
            end
        else
          fmt_policy_window($pol; $now_ep)
        end;

      def fmt_pkg:
        "• `\(.name)` (`\(.version)`) — " + (
          if .count <= 3 then (.hosts | map(split(".")[0]) | join(", "))
          else "\(.count) Hosts"
          end
        );

      (now | floor) as $now_ep
      | (($hosts[0] // []) | if type == "array" then . else (.hosts // .data // []) end) as $hosts_arr
      | ($policies[0] // []) as $policies_arr
      | ($post_runs[0] // []) as $runs_list
      | ($triggered
          | split("\n")
          | map(select(length > 0) | split("\t"))
          | map(
              . as $cols
              | ($cols[0]) as $hid
              | ($cols[4] // "") as $rid
              | ($cols[5] // "") as $sched_raw
              | (if ($sched_raw != "") then $sched_raw
                 else (
                   [ $runs_list[]
                     | select(
                         (($rid != "" and $rid != "ok" and $rid != "dry-run") and (.id == $rid or .job_id == $rid))
                         or (.host_id == $hid and ((.status // "" | ascii_downcase) | IN("scheduled", "pending", "queued", "running")))
                       )
                     | .scheduled_at // empty
                     | select(. != "")
                   ][0] // ""
                 )
                 end) as $sched
              | resolve_policy($hid; $hosts_arr; $policies_arr) as $pol
              | fmt_window($sched; $pol; $now_ep) as $win
              | {
                  host_id: $hid,
                  name: ($cols[1] // "unknown"),
                  updates: (($cols[2] // "0") | tonumber? // 0),
                  sec_updates: (($cols[3] // "0") | tonumber? // 0),
                  policy_name: ($pol.name // ""),
                  window_label: $win.label,
                  window_sort: $win.sort
                }
            )
        ) as $trig
      | ($failed
          | split("\n")
          | map(select(length > 0) | split("\t"))
          | map({name: .[0], code: (.[1] // "?"), msg: (.[2] // "")})
        ) as $errs
      | ($trig | map(.host_id)) as $t_ids
      | (($pkgs[0] // []) | if type == "array" then . else (.packages // .data // []) end) as $pkgs_arr
      | [ $pkgs_arr[]
          | . as $p
          | [ ($p.affectedHosts // [])[] | select(.hostId as $hid | $t_ids | index($hid)) ] as $matching
          | select(($matching | length) > 0)
          | {
              name: ($p.name // "unknown"),
              version: ($p.latestVersion // ($matching[0].availableVersion // "?")),
              is_sec: (($p.isSecurityUpdate == true) or any($matching[]; .isSecurityUpdate == true)),
              count: ($matching | length),
              hosts: ($matching | map(.friendlyName // .hostId) | sort)
            }
        ] as $matched_pkgs
      | ($matched_pkgs | map(select(.is_sec == true)) | sort_by(-.count, .name)) as $sec_pkgs
      | ($matched_pkgs | map(select(.is_sec != true)) | sort_by(-.count, .name)) as $norm_pkgs
      | ($sec_pkgs | map(fmt_pkg) | truncate_lines(980; "Security-Pakete")) as $sec_val
      | ($norm_pkgs | map(fmt_pkg) | truncate_lines(980; "Pakete")) as $norm_val
      | (
          $trig
          | sort_by(.window_sort, .policy_name, .name)
          | reduce .[] as $item (
              [];
              if (length > 0 and .[-1].label == $item.window_label and .[-1].policy == $item.policy_name) then
                .[-1].items += [$item]
              else
                . + [{label: $item.window_label, policy: $item.policy_name, sort: $item.window_sort, items: [$item]}]
              end
            )
          | .[0:12]
          | map(
              . as $grp
              | ($grp.items | sort_by(.name) | map(
                  "• `\(.name)` (\(.updates) " + (if .updates == 1 then "Pkg" else "Pkgs" end) + (if .sec_updates > 0 then ", 🛡️ \(.sec_updates) Sec" else "" end) + ")"
                ) | truncate_lines(980; "Hosts")) as $val
              | {
                  name: "🕒 \($grp.label)" + (if $grp.policy != "" then " • \($grp.policy)" else "" end) + " • \($grp.items | length) " + (if ($grp.items | length) == 1 then "Host" else "Hosts" end),
                  value: $val,
                  inline: false
                }
            )
        ) as $host_fields
      | ($errs | map("• `\(.name)`: HTTP \(.code)" + (if .msg != "" then " — \(.msg)" else "" end)) | truncate_lines(980; "Fehler")) as $err_val
      | ($trig | length) as $t_cnt
      | ($errs | length) as $e_cnt
      | ($sec_pkgs | length) as $sec_cnt
      | ($norm_pkgs | length) as $norm_cnt
      | (
          if ($dry_run == "true") then "🧪 [DRY-RUN] PatchMon: \($t_cnt) " + (if $t_cnt == 1 then "Host würde" else "Hosts würden" end) + " gepatcht"
          elif ($t_cnt == 0 and $e_cnt > 0) then "❌ PatchMon Autopatch: Fehler beim Einplanen"
          elif ($e_cnt > 0) then "⚠️ PatchMon: \($t_cnt) Hosts eingeplant (\($e_cnt) Fehler)"
          else "🔄 PatchMon: \($t_cnt) " + (if $t_cnt == 1 then "Host" else "Hosts" end) + " ins Patching eingeplant"
          end
        ) as $title
      | (
          (if $t_cnt > 0 then
            "**\($t_cnt)** " + (if $t_cnt == 1 then "Host" else "Hosts" end) + " für `patch_all` eingeplant"
            + (if ($sec_cnt + $norm_cnt) > 0 then " (**\($sec_cnt)** Security, **\($norm_cnt)** Normal)" else "" end)
           else "**\($e_cnt)** Fehler beim Auslösen der Patch-Läufe."
           end)
          + "\nBereits geplant: **\($skipped_active)** • Aktuell: **\($skipped_uptodate)**"
          + (if $origin != "" then " • [PatchMon öffnen](\($origin)/patching)" else "" end)
        ) as $desc
      | (
          if $e_cnt > 0 then 15158332
          elif ($dry_run == "true") then 9807270
          elif $sec_cnt > 0 then 15105570
          else 3447003
          end
        ) as $color
      | (
          (if $sec_val != "" then [{name: "🛡️ Security-Patches (\($sec_cnt))", value: $sec_val, inline: false}] else [] end)
          + (if $norm_val != "" then [{name: "📦 Normale Pakete (\($norm_cnt))", value: $norm_val, inline: false}] else [] end)
          + $host_fields
          + (if $err_val != "" then [{name: "⚠️ Fehler (\($e_cnt))", value: $err_val, inline: false}] else [] end)
        ) as $fields
      | {
          embeds: [{
            title: $title,
            description: $desc,
            color: $color,
            fields: $fields,
            footer: { text: "PatchMon Autopatch" },
            timestamp: ($now_ep | strftime("%Y-%m-%dT%H:%M:%SZ"))
          }]
        }
    ')
    send_webhook_payload "$DISCORD_PAYLOAD"
  fi
fi

if [ "$FAILED" -gt 0 ]; then
  exit 1
fi
