#!/bin/bash
# Pfad: /opt/docker/crowdsec-central/crowdsec_report.sh
set -euo pipefail

DB_CONTAINER="crowdsec-db"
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

# --- Daten sammeln ---
TOTAL_DECISIONS=$(exec_sql "SELECT count(*) FROM decisions WHERE until > now();")
HISTORY_DECISIONS=$(exec_sql "SELECT count(*) FROM decisions WHERE origin = 'crowdsec' AND until <= now();")
DB_SIZE=$(exec_sql "SELECT pg_size_pretty(pg_database_size('$DB_NAME'));")

# Statistiken aufbereiten (Original-Format mit Bulletpoints)
ORIGIN_STATS=$(exec_sql "SELECT '• ' || origin || ': ' || count(*) FROM decisions WHERE until > now() GROUP BY origin ORDER BY count(*) DESC;")
TOP_SCENARIOS=$(exec_sql "SELECT '• ' || scenario || ' (' || count(*) || ')' FROM alerts WHERE created_at > now() - interval '24 hours' GROUP BY scenario ORDER BY count(*) DESC LIMIT 5;")
TOP_IPS=$(exec_sql "SELECT '• ' || value || ' (' || count(*) || ')' FROM decisions WHERE origin = 'crowdsec' AND until > now() GROUP BY value ORDER BY count(*) DESC LIMIT 5;")

ORIGIN_STATS="${ORIGIN_STATS:-• Keine aktiven Decisions}"
TOP_SCENARIOS="${TOP_SCENARIOS:-• Keine Alerts in den letzten 24h}"
TOP_IPS="${TOP_IPS:-• Keine aktiven CrowdSec-Bans}"

PAYLOAD=$(jq -n \
    --arg total "$TOTAL_DECISIONS" \
    --arg history "$HISTORY_DECISIONS" \
    --arg dbsize "$DB_SIZE" \
    --arg origins "$ORIGIN_STATS" \
    --arg scenarios "$TOP_SCENARIOS" \
    --arg ips "$TOP_IPS" \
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
          { name: "🎯 Top 5 Angreifer-IPs", value: $ips, inline: false }
        ],
        footer: { text: $footer }
      }]
    }')

# Senden an Discord
curl -fsS -H "Content-Type: application/json" -X POST -d "$PAYLOAD" "$DISCORD_URL" >/dev/null
