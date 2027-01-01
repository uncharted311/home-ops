#!/bin/bash
# Pfad: /opt/docker/crowdsec-central/crowdsec_housekeeping.sh
set -uo pipefail

DB_CONTAINER="crowdsec-db"
CS_CONTAINER="crowdsec"
DB_USER="crowdsec"
DB_NAME="crowdsec"
ALERT_RETENTION_DAYS="3" # Bei großen Listen auf 3 Tage verkürzt, um Ballast zu minimieren
CROWDSEC_HISTORY_DAYS="180" # Abgelaufene origin='crowdsec'-Decisions für progressive Bans behalten
LOG_FILE="/var/log/crowdsec_cleanup.log"
LOCK_FILE="/var/run/crowdsec_housekeeping.lock"

exec 200>"$LOCK_FILE"
if ! flock -n 200; then
    echo "[!] Housekeeping läuft bereits. Breche ab." >> "$LOG_FILE"
    exit 1
fi

exec_sql() {
    docker exec "$DB_CONTAINER" psql -U "$DB_USER" -d "$DB_NAME" -q -t -c "$1"
}

exec_sql_table() {
    docker exec "$DB_CONTAINER" psql -U "$DB_USER" -d "$DB_NAME" -c "$1"
}

{
echo "===================================================="
echo "START CLEANUP: $(date '+%Y-%m-%d %H:%M:%S %Z')"
echo "===================================================="

if ! docker ps --format '{{.Names}}' | grep -Fxq "$DB_CONTAINER"; then
    echo "[!] FEHLER: Datenbank-Container '$DB_CONTAINER' läuft nicht! Abbruch."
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

# 2. SCHNELLERE DEDUPLIZIERUNG (In Chunks, um RAM/Locking auf ARM zu schützen)
echo "[2/6] Entferne IP-Dubletten aus Blocklisten (schrittweise)..."
TOTAL_DUP_REMOVED=0
while true; do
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
done
echo "    -> Insgesamt $TOTAL_DUP_REMOVED doppelte Decisions bereinigt."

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
COL_NAME=$(exec_sql "SELECT column_name FROM information_schema.columns WHERE table_name='events' AND column_name IN ('alert_id', 'id_alert', 'alert_events') LIMIT 1;" | xargs)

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

echo "===================================================="
echo "CLEANUP BEENDET: $(date '+%Y-%m-%d %H:%M:%S %Z')"
echo "===================================================="
echo ""

} >> "$LOG_FILE" 2>&1
