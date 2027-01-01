#!/bin/bash
# Pfad: /opt/docker/crowdsec-central/crowdsec_report.sh
set -euo pipefail

DB_CONTAINER="crowdsec-db"
CS_CONTAINER="crowdsec"
DB_USER="crowdsec"
DB_NAME="crowdsec"
DISCORD_URL="${REPORT_DISCORD_URL:-${CROWDSEC_DISCORD_WEBHOOK_URL:-}}"

if [[ -z "$DISCORD_URL" || ! "$DISCORD_URL" =~ ^https://(discord|discordapp)\.com/api/webhooks/ ]]; then
    echo "[!] FEHLER: REPORT_DISCORD_URL / CROWDSEC_DISCORD_WEBHOOK_URL fehlt oder ist ungueltig (via run-with-sops.sh starten)." >&2
    exit 1
fi

exec_sql() {
    docker exec "$DB_CONTAINER" psql -U "$DB_USER" -d "$DB_NAME" -t -A -c "$1"
}

truncate_field() {
    local val="$1"
    if [[ ${#val} -gt 950 ]]; then
        printf '%s\n… (gekürzt)' "${val:0:930}"
    else
        printf '%s' "$val"
    fi
}

# --- Datenbank-Statistiken ---
TOTAL_DECISIONS=$(exec_sql "SELECT count(*) FROM decisions WHERE until > now();")
HISTORY_DECISIONS=$(exec_sql "SELECT count(*) FROM decisions WHERE origin = 'crowdsec' AND until <= now();")
DB_SIZE=$(exec_sql "SELECT pg_size_pretty(pg_database_size('$DB_NAME'));")

ORIGIN_STATS=$(exec_sql "SELECT '• ' || origin || ': ' || count(*) FROM decisions WHERE until > now() GROUP BY origin ORDER BY count(*) DESC;")
TOP_SCENARIOS=$(exec_sql "SELECT '• ' || scenario || ' (' || count(*) || ')' FROM alerts WHERE created_at > now() - interval '24 hours' GROUP BY scenario ORDER BY count(*) DESC LIMIT 5;")
TOP_IPS=$(exec_sql "SELECT '• ' || value || ' (' || count(*) || ')' FROM decisions WHERE origin = 'crowdsec' AND until > now() GROUP BY value ORDER BY count(*) DESC LIMIT 5;")

ORIGIN_STATS=$(truncate_field "${ORIGIN_STATS:-• Keine aktiven Decisions}")
TOP_SCENARIOS=$(truncate_field "${TOP_SCENARIOS:-• Keine Alerts in den letzten 24h}")
TOP_IPS=$(truncate_field "${TOP_IPS:-• Keine aktiven CrowdSec-Bans}")

# --- Host- & Stack-Health (oc-arm2) ---
DISK_SUMMARY=$(df -hP / 2>/dev/null | awk 'NR==2 {printf "%s frei / %s (%s belegt)", $4, $2, $5}')
DISK_SUMMARY="${DISK_SUMMARY:-unbekannt}"

STACK_CONTAINERS=(crowdsec crowdsec-db crowdsec-nginx crowdsec-blocklist-import crowdsec-cf-ip-list-sync crowdsec-blocklist-mirror)
DOWN_OR_UNHEALTHY=()
for cname in "${STACK_CONTAINERS[@]}"; do
    cstate=$(docker inspect -f '{{.State.Status}}{{if .State.Health}}:{{.State.Health.Status}}{{end}}' "$cname" 2>/dev/null || echo "missing")
    case "$cstate" in
        running|running:healthy) ;;
        *) DOWN_OR_UNHEALTHY+=("${cname}=${cstate}") ;;
    esac
done
if [[ ${#DOWN_OR_UNHEALTHY[@]} -eq 0 ]]; then
    CONTAINER_STATUS="alle ${#STACK_CONTAINERS[@]} aktiv/healthy"
else
    CONTAINER_STATUS="Auffällig: ${DOWN_OR_UNHEALTHY[*]}"
fi

BOUNCER_SUMMARY="n/a"
MACHINE_SUMMARY="n/a"
if docker ps --format '{{.Names}}' | grep -Fxq "$CS_CONTAINER"; then
    BOUNCER_SUMMARY=$(docker exec "$CS_CONTAINER" cscli bouncers list -o json 2>/dev/null \
        | jq -r 'if length == 0 then "0" else ([.[] | select(.valid == true)] | length | tostring) + "/" + (length | tostring) + " aktiv" end' 2>/dev/null || echo "n/a")
    MACHINE_SUMMARY=$(docker exec "$CS_CONTAINER" cscli machines list -o json 2>/dev/null \
        | jq -r 'if length == 0 then "0" else ([.[] | select(.isValidated == true)] | length | tostring) + "/" + (length | tostring) + " validiert" end' 2>/dev/null || echo "n/a")
fi

HEALTH_BLOCK=$(truncate_field "• Disk (/): ${DISK_SUMMARY}
• Container: ${CONTAINER_STATUS}
• Bouncer: ${BOUNCER_SUMMARY} | Sensoren: ${MACHINE_SUMMARY}")

PAYLOAD=$(jq -n \
    --arg total "$TOTAL_DECISIONS" \
    --arg history "$HISTORY_DECISIONS" \
    --arg dbsize "$DB_SIZE" \
    --arg origins "$ORIGIN_STATS" \
    --arg scenarios "$TOP_SCENARIOS" \
    --arg ips "$TOP_IPS" \
    --arg health "$HEALTH_BLOCK" \
    --arg footer "Hausputz & Reporting aktiv | $(date '+%d.%m.%Y %H:%M')" \
    '{
      username: "CrowdSec-Reporter",
      embeds: [{
        title: "📊 Täglicher Statusbericht: oc-arm2",
        description: ("Die Datenbank belegt aktuell **" + $dbsize + "** Speicherkapazität (Historie abgelaufener CrowdSec-Bans: **" + $history + "**)."),
        color: 3447003,
        fields: [
          { name: ("📈 Aktive Decisions (" + $total + " Gesamt)"), value: $origins, inline: false },
          { name: "🔥 Top 5 Szenarien (24h)", value: $scenarios, inline: false },
          { name: "🎯 Top 5 Angreifer-IPs", value: $ips, inline: false },
          { name: "🩺 System- & Stack-Health", value: $health, inline: false }
        ],
        footer: { text: $footer }
      }]
    }')

# Senden an Discord
curl -fsS -H "Content-Type: application/json" -X POST -d "$PAYLOAD" "$DISCORD_URL" >/dev/null
