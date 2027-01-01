#!/bin/bash
# Pfad: /opt/docker/crowdsec-central/crowdsec_housekeeping.sh
set -euo pipefail

DB_CONTAINER="crowdsec-db"
DB_USER="crowdsec"
DB_NAME="crowdsec"
ALERT_RETENTION_DAYS="3" # Bei großen Listen auf 3 Tage verkürzt, um Ballast zu minimieren
CROWDSEC_HISTORY_DAYS="180" # Abgelaufene origin='crowdsec'-Decisions für progressive Bans behalten
MAX_DUP_CHUNKS="500"
LOG_MAX_LINES="2000"
LOG_FILE="/var/log/crowdsec_cleanup.log"
LOCK_FILE="/var/run/crowdsec_housekeeping.lock"

exec 200>"$LOCK_FILE"
if ! flock -n 200; then
    echo "[!] Housekeeping läuft bereits. Breche ab." >> "$LOG_FILE"
    exit 1
fi

log_syslog() {
    if command -v logger >/dev/null 2>&1; then
        logger -t crowdsec-housekeeping "$1" || true
    fi
}

trim_log_file() {
    if [[ -f "$LOG_FILE" ]]; then
        local tmp_log
        tmp_log=$(mktemp "${LOG_FILE}.XXXXXX")
        tail -n "$LOG_MAX_LINES" "$LOG_FILE" > "$tmp_log" && mv "$tmp_log" "$LOG_FILE"
        rm -f "$tmp_log"
    fi
}

exec_sql() {
    docker exec "$DB_CONTAINER" psql -U "$DB_USER" -d "$DB_NAME" -v ON_ERROR_STOP=1 -q -t -c "$1"
}

exec_sql_table() {
    docker exec "$DB_CONTAINER" psql -U "$DB_USER" -d "$DB_NAME" -v ON_ERROR_STOP=1 -c "$1"
}

trap 'trim_log_file' EXIT

{
echo "===================================================="
echo "START CLEANUP: $(date '+%Y-%m-%d %H:%M:%S %Z')"
echo "===================================================="

if ! docker ps --format '{{.Names}}' | grep -Fxq "$DB_CONTAINER"; then
    echo "[!] FEHLER: Datenbank-Container '$DB_CONTAINER' läuft nicht! Abbruch."
    log_syslog "ERROR: DB container '$DB_CONTAINER' not running"
    exit 1
fi

# 1. ABGELAUFENE ENTSCHEIDUNGEN BEREINIGEN
# Hinweis: Kein 'cscli alerts flush', da dieser verknüpfte Decisions per Cascade löscht
# und die 180d-Wiederholungstäter-Historie zerstören würde. Schritt 3 bereinigt Alerts
# gezielt nur dann, wenn keine zugehörigen Decisions mehr existieren.
echo "[1/6] Bereinige abgelaufene Entscheidungen (origin='crowdsec' Historie: ${CROWDSEC_HISTORY_DAYS}d)..."
DEL_DEC=$(exec_sql "WITH deleted AS (
    DELETE FROM decisions
    WHERE (coalesce(origin, '') <> 'crowdsec' AND until < now() - interval '2 hours')
       OR (origin = 'crowdsec' AND until < now() - interval '${CROWDSEC_HISTORY_DAYS} days')
    RETURNING 1
) SELECT count(*) FROM deleted;" | xargs)
echo "    -> $DEL_DEC abgelaufene Decisions entfernt (inkl. 2h Bouncer-Sync-Puffer für Nicht-CrowdSec-Origins)."

# 2. SCHNELLERE DEDUPLIZIERUNG (In Chunks mit Guard, um RAM/Locking auf ARM zu schützen)
echo "[2/6] Entferne IP-Dubletten aus Blocklisten (schrittweise, max. ${MAX_DUP_CHUNKS} Chunks)..."
TOTAL_DUP_REMOVED=0
CHUNKS=0
while (( CHUNKS < MAX_DUP_CHUNKS )); do
    CHUNK_DEL=$(exec_sql "WITH duplicate_rows AS (
        SELECT id FROM (
            SELECT id, ROW_NUMBER() OVER (PARTITION BY value, type, scope ORDER BY until DESC) as row_num
            FROM decisions
            WHERE origin IN ('lists', 'blocklist-import', 'cscli-import')
        ) t WHERE t.row_num > 1
        LIMIT 10000
    ), deleted AS (
        DELETE FROM decisions WHERE id IN (SELECT id FROM duplicate_rows)
        RETURNING 1
    ) SELECT count(*) FROM deleted;" | xargs)

    [[ -z "$CHUNK_DEL" || "$CHUNK_DEL" -eq 0 ]] && break
    TOTAL_DUP_REMOVED=$((TOTAL_DUP_REMOVED + CHUNK_DEL))
    CHUNKS=$((CHUNKS + 1))
done
if (( CHUNKS >= MAX_DUP_CHUNKS )); then
    echo "    -> WARNUNG: MAX_DUP_CHUNKS ($MAX_DUP_CHUNKS) erreicht; Rest wird beim nächsten Lauf bereinigt."
fi
echo "    -> Insgesamt $TOTAL_DUP_REMOVED doppelte Decisions bereinigt ($CHUNKS Chunks)."

# 3. ALTE ALERTS BEREINIGEN (Sicherer Foreign-Key Schutz)
echo "[3/6] Bereinige alte Alerts & leere Import-Alerts..."
DEL_ALERTS=$(exec_sql "WITH deleted AS (
    DELETE FROM alerts a
    WHERE (
        a.created_at < now() - interval '$ALERT_RETENTION_DAYS days'
        OR a.scenario LIKE 'import %'
        OR a.scenario LIKE 'borestad%'
        OR a.scenario LIKE 'external/blocklist%'
    )
    AND NOT EXISTS (
        SELECT 1 FROM decisions d WHERE d.alert_decisions = a.id
    )
    RETURNING 1
) SELECT count(*) FROM deleted;" | xargs)
echo "    -> $DEL_ALERTS nicht mehr benötigte Alerts entfernt."

# 4. VERWAISTE EVENTS BEREINIGEN
echo "[4/6] Bereinige verwaiste Events..."
COL_NAME=$(exec_sql "SELECT column_name FROM information_schema.columns WHERE table_name='events' AND column_name IN ('alert_id', 'id_alert', 'alert_events') LIMIT 1;" | xargs || true)

DEL_EVENTS=0
if [[ -n "$COL_NAME" ]]; then
    DEL_EVENTS=$(exec_sql "WITH deleted AS (
        DELETE FROM events e
        WHERE e.$COL_NAME IS NULL
           OR NOT EXISTS (SELECT 1 FROM alerts a WHERE a.id = e.$COL_NAME)
        RETURNING 1
    ) SELECT count(*) FROM deleted;" | xargs)
    echo "    -> $DEL_EVENTS verwaiste Events entfernt."
else
    echo "    -> (INFO: Keine Referenzspalte in 'events' gefunden, überspringe.)"
fi

# 5. GEZIELTES VACUUM ANALYZE (Gibt Speicher an das Betriebssystem zurück)
echo "[5/6] Führe VACUUM ANALYZE aus..."
exec_sql "VACUUM ANALYZE decisions;"
exec_sql "VACUUM ANALYZE alerts;"
exec_sql "VACUUM ANALYZE events;"
echo "    -> Tabellen optimiert und Speicher freigegeben."

# 6. STATUS-BERICHT
echo "[6/6] Datenbank-Statistik:"
exec_sql_table "SELECT relname AS \"Tabelle\", pg_size_pretty(pg_total_relation_size(relid)) AS \"Gesamtgröße\", n_live_tup AS \"Aktive Zeilen\" FROM pg_stat_user_tables WHERE relname IN ('decisions', 'alerts', 'events') ORDER BY pg_total_relation_size(relid) DESC;"

DB_SIZE_NOW=$(exec_sql "SELECT pg_size_pretty(pg_database_size('$DB_NAME'));" | xargs)
log_syslog "Cleanup done: decisions=-${DEL_DEC}, duplicates=-${TOTAL_DUP_REMOVED}, alerts=-${DEL_ALERTS}, events=-${DEL_EVENTS}, db_size=${DB_SIZE_NOW}"

echo "===================================================="
echo "CLEANUP BEENDET: $(date '+%Y-%m-%d %H:%M:%S %Z')"
echo "===================================================="
echo ""

} >> "$LOG_FILE" 2>&1
