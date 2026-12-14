#!/usr/bin/env bash
# Proxmox VM & LXC Freeze-Watchdog (v5.0 - Migration-Safe & abgestimmt auf i6300esb)
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"
export LC_ALL=C

# --- KONFIGURATION ---
# Optional: Webhook-URL in /etc/pve-watchdog.env (chmod 600) hinterlegen:
# DISCORD_WEBHOOK_URL="https://discord.com/api/webhooks/..."
DISCORD_WEBHOOK_URL="${DISCORD_WEBHOOK_URL:-}"
if [ -r /etc/pve-watchdog.env ]; then
    # shellcheck disable=SC1091
    . /etc/pve-watchdog.env
fi

MAX_FAILS=4                   # Fehlversuche bis zum Reset (~4 Min bei 1-Min-Cron; ueberbrueckt 60s i6300esb-Reboot)
MAX_RESETS_PER_HOUR=2         # Max. Resets pro Stunde, danach dauerhafte Pause + Warnung
MIN_UPTIME_SECS=240           # 4 Min Gnadenfrist nach Boot ODER Live-Migration auf dem Ziel-Node
MAINTENANCE_TAG="maintenance" # Proxmox-Tag zum Pausieren der Ueberwachung
CHECK_HOST_GATEWAY=true       # Pausiert Watchdog, wenn das Host-Gateway nicht pingbar ist

FAIL_DIR="/dev/shm/pve_watchdog"
LOCK_FILE="/dev/shm/pve_watchdog.lock"
NODE_NAME=$(hostname)

mkdir -p "$FAIL_DIR"

# 1. Ueberlappungsschutz (flock): Verhindert parallele Ausfuehrung
exec 9>"$LOCK_FILE"
if ! flock -n 9; then
    exit 0
fi

# 2. Netzwerk-Selbstschutz: Prueft, ob das Host-Gateway erreichbar ist
if [ "$CHECK_HOST_GATEWAY" = "true" ]; then
    DEFAULT_GW=$(ip route show default 2>/dev/null | awk '{print $3; exit}')
    if [ -n "$DEFAULT_GW" ]; then
        if ! ping -c 1 -W 2 "$DEFAULT_GW" >/dev/null 2>&1; then
            logger -t pve-watchdog "WARNUNG: Host-Gateway ($DEFAULT_GW) nicht erreichbar! Pausiere Watchdog."
            exit 0
        fi
    fi
fi

# Funktion: Discord Embed Alert
send_discord_alert() {
    local color="$1"
    local title="$2"
    local type="$3"
    local id="$4"
    local name="$5"
    local fails="$6"
    local action="$7"
    local reason="$8"
    local timestamp
    timestamp=$(date -u +"%Y-%m-%dT%H:%M:%SZ")

    name=$(printf '%s' "$name" | tr -d '"\\`\r\n')
    reason=$(printf '%s' "$reason" | tr -d '"\\`\r\n')
    action=$(printf '%s' "$action" | tr -d '"\\`\r\n')

    if [[ -z "$DISCORD_WEBHOOK_URL" || "$DISCORD_WEBHOOK_URL" == *"DEINE_NEUE_WEBHOOK_URL"* ]]; then
        return 0
    fi

    local payload
    payload=$(cat <<EOF
{
  "username": "Proxmox HA Watchdog",
  "embeds": [
    {
      "title": "${title}",
      "description": "Status-Update fuer Gast **${name}** (${type}-ID: \`${id}\`).",
      "color": ${color},
      "fields": [
        { "name": "Node", "value": "${NODE_NAME}", "inline": true },
        { "name": "Typ / ID", "value": "${type} ${id}", "inline": true },
        { "name": "Fehlversuche", "value": "${fails}", "inline": true },
        { "name": "Details", "value": "${reason}", "inline": false },
        { "name": "Aktion", "value": "\`${action}\`", "inline": false }
      ],
      "timestamp": "${timestamp}"
    }
  ]
}
EOF
)

    curl -s --max-time 10 -H "Content-Type: application/json" \
         -X POST \
         -d "$payload" \
         "$DISCORD_WEBHOOK_URL" >/dev/null 2>&1
}

# Liest nur die aktive Haupt-Konfiguration ohne [PENDING] oder [snapshot]-Sektionen
get_active_config() {
    local conf_file="$1"
    if [ -r "$conf_file" ]; then
        awk '/^\[/ {exit} {print}' "$conf_file" 2>/dev/null
    fi
}

# Prueft auf das "maintenance"-Tag
has_maintenance_tag() {
    local conf_output="$1"
    local regex="^tags:[[:space:]]*([a-z0-9_+-]+[;, ])*${MAINTENANCE_TAG}([;, ].*|$)"
    if printf '%s\n' "$conf_output" | grep -iqE "$regex"; then
        return 0
    fi
    return 1
}

# Prueft, ob Backup, Snapshot, Migration oder Rollback aktiv ist
is_guest_locked() {
    local conf_output="$1"
    if printf '%s\n' "$conf_output" | grep -iqE "^lock:[[:space:]]*"; then
        return 0
    fi
    return 1
}

# Prueft, ob der QEMU Guest Agent in der aktiven Config eingeschaltet ist
is_agent_configured() {
    local conf_output="$1"
    local regex_off='^agent:[[:space:]]*(0|.*enabled=0)'
    local regex_on='^agent:[[:space:]]*(1|.*enabled=1)'

    if printf '%s\n' "$conf_output" | grep -qE "$regex_off"; then
        return 1
    fi
    if printf '%s\n' "$conf_output" | grep -qE "$regex_on"; then
        return 0
    fi
    return 1
}

# Berechnet effektive Uptime auf diesem Node (bei Live-Migration startet VM_PID bei 0)
get_effective_uptime() {
    local pid="$1"
    local last_reset_file="$2"
    local proc_uptime=0

    if [[ "$pid" =~ ^[0-9]+$ ]] && [ -r "/proc/$pid/stat" ]; then
        local sys_uptime clk_tck stat_content after_comm start_ticks
        sys_uptime=$(awk '{print int($1)}' /proc/uptime 2>/dev/null)
        clk_tck=$(getconf CLK_TCK 2>/dev/null || echo 100)

        stat_content=$(cat "/proc/$pid/stat" 2>/dev/null)
        after_comm="${stat_content##*) }"
        start_ticks=$(printf '%s\n' "$after_comm" | awk '{print $20}')

        if [[ "$sys_uptime" =~ ^[0-9]+$ ]] && [[ "$start_ticks" =~ ^[0-9]+$ ]] && [ "$clk_tck" -gt 0 ]; then
            proc_uptime=$(( sys_uptime - (start_ticks / clk_tck) ))
            if [ "$proc_uptime" -lt 0 ]; then
                proc_uptime=0
            fi
        fi
    fi

    if [ -f "$last_reset_file" ]; then
        local last_reset now since_reset
        last_reset=$(cat "$last_reset_file" 2>/dev/null | tr -d '[:space:]')
        now=$(date +%s)
        if [[ "$last_reset" =~ ^[0-9]+$ ]]; then
            since_reset=$(( now - last_reset ))
            if [ "$since_reset" -ge 0 ] && [ "$since_reset" -lt "$proc_uptime" ]; then
                proc_uptime="$since_reset"
            fi
        fi
    fi

    echo "$proc_uptime"
}

# Circuit Breaker: Prueft und protokolliert Resets der letzten 60 Minuten
can_reset_guest() {
    local reset_file="$1"
    local now cutoff
    now=$(date +%s)
    cutoff=$(( now - 3600 ))

    if [ -f "$reset_file" ]; then
        awk -v c="$cutoff" '$1 ~ /^[0-9]+$/ && $1 > c' "$reset_file" > "${reset_file}.tmp"
        mv -f "${reset_file}.tmp" "$reset_file"
    fi

    local count=0
    if [ -f "$reset_file" ]; then
        count=$(wc -l < "$reset_file" 2>/dev/null | tr -d '[:space:]')
        [[ "$count" =~ ^[0-9]+$ ]] || count=0
    fi

    if [ "$count" -ge "$MAX_RESETS_PER_HOUR" ]; then
        return 1
    fi

    echo "$now" >> "$reset_file"
    return 0
}

# Prueft, ob die VM via QEMU Guest Agent eine gueltige IP-Adresse liefert
check_vm_agent_ip() {
    local vmid="$1"
    local net_json
    local exclude_regex='^(127\.|::1|fe80:|169\.254\.)'

    if ! net_json=$(timeout 5 qm agent "$vmid" network-get-interfaces 2>/dev/null); then
        return 1
    fi
    if [ -z "$net_json" ]; then
        return 1
    fi

    local valid_ips
    valid_ips=$(printf '%s\n' "$net_json" | grep -oP '"ip-address"[[:space:]]*:[[:space:]]*"\K[^"]+' | grep -vE "$exclude_regex")

    if [ -n "$valid_ips" ]; then
        return 0
    fi
    return 1
}

# Prueft LXC-Netzwerk direkt ueber den Kernel-Namespace vom Host aus
check_lxc_ip() {
    local pid="$1"
    local exclude_regex='^(127\.|::1|fe80:|169\.254\.)'

    if [[ ! "$pid" =~ ^[0-9]+$ ]]; then
        return 1
    fi

    local ips
    ips=$(timeout 3 nsenter -t "$pid" -n ip -o addr show scope global 2>/dev/null | awk '{print $4}' | grep -vE "$exclude_regex")

    if [ -n "$ips" ]; then
        return 0
    fi
    return 1
}

ACTIVE_IDS=""

# ==========================================
# 1. PRUEFUNG DER VIRTUELLEN MASCHINEN (QEMU)
# ==========================================
for PID_FILE in /run/qemu-server/*.pid; do
    if [ ! -e "$PID_FILE" ]; then
        continue
    fi

    VMID=$(basename "$PID_FILE" .pid)
    if [[ ! "$VMID" =~ ^[0-9]+$ ]]; then
        continue
    fi

    VM_CONF_FILE="/etc/pve/qemu-server/${VMID}.conf"
    if [ ! -r "$VM_CONF_FILE" ]; then
        continue
    fi

    VM_PID=$(cat "$PID_FILE" 2>/dev/null | tr -d '[:space:]')
    if [[ ! "$VM_PID" =~ ^[0-9]+$ ]] || [ ! -d "/proc/$VM_PID" ]; then
        continue
    fi

    if ! qm status "$VMID" 2>/dev/null | grep -q "status: running"; then
        continue
    fi

    ACTIVE_IDS="$ACTIVE_IDS vm_${VMID}"
    FAIL_FILE="$FAIL_DIR/vm_${VMID}.fails"
    RESET_LOG="$FAIL_DIR/vm_${VMID}.resets"
    LAST_RESET_FILE="$FAIL_DIR/vm_${VMID}.last_reset"
    RECOVER_FILE="$FAIL_DIR/vm_${VMID}.recovering"
    STAGE_FILE="$FAIL_DIR/vm_${VMID}.reset_stage"
    PAUSED_FILE="$FAIL_DIR/vm_${VMID}.paused"

    VM_CONFIG=$(get_active_config "$VM_CONF_FILE")
    VM_NAME=$(printf '%s\n' "$VM_CONFIG" | awk '/^name:/ {print $2; exit}')
    VM_NAME=${VM_NAME:-"VM-${VMID}"}

    if has_maintenance_tag "$VM_CONFIG"; then
        rm -f "$FAIL_FILE" "$PAUSED_FILE" "$RECOVER_FILE" "$STAGE_FILE"
        continue
    fi

    if is_guest_locked "$VM_CONFIG"; then
        rm -f "$FAIL_FILE"
        continue
    fi

    if ! is_agent_configured "$VM_CONFIG"; then
        rm -f "$FAIL_FILE" "$PAUSED_FILE" "$RECOVER_FILE" "$STAGE_FILE"
        continue
    fi

    UPTIME=$(get_effective_uptime "$VM_PID" "$LAST_RESET_FILE")
    if [ "$UPTIME" -lt "$MIN_UPTIME_SECS" ]; then
        rm -f "$FAIL_FILE"
        continue
    fi

    if check_vm_agent_ip "$VMID"; then
        rm -f "$FAIL_FILE" "$PAUSED_FILE" "$LAST_RESET_FILE" "$STAGE_FILE"
        if [ -f "$RECOVER_FILE" ]; then
            rm -f "$RECOVER_FILE"
            logger -t pve-watchdog "INFO: VM $VMID ($VM_NAME) ist nach Reset wieder online und hat eine IP."
            send_discord_alert 3066993 "✅ VM wieder online" "VM" "$VMID" "$VM_NAME" "0" "Keine" "Gast liefert nach Neustart wieder eine gueltige IP-Adresse."
        fi
    else
        # Kein $ARMED_FILE-Gate mehr: auch direkt nach Live-Migration auf neuem Node aktiv!
        if [ -f "$PAUSED_FILE" ]; then
            continue
        fi

        FAILS=0
        if [ -f "$FAIL_FILE" ]; then
            FAILS=$(cat "$FAIL_FILE" 2>/dev/null | tr -d '[:space:]')
            [[ "$FAILS" =~ ^[0-9]+$ ]] || FAILS=0
        fi
        FAILS=$((FAILS + 1))
        echo "$FAILS" > "$FAIL_FILE"
        logger -t pve-watchdog "WARNUNG: VM $VMID ($VM_NAME) liefert keine IP (Fehlversuch $FAILS/$MAX_FAILS)."

        if [ "$FAILS" -ge "$MAX_FAILS" ]; then
            if can_reset_guest "$RESET_LOG"; then
                STAGE=0
                if [ -f "$STAGE_FILE" ]; then
                    STAGE=$(cat "$STAGE_FILE" 2>/dev/null | tr -d '[:space:]')
                    [[ "$STAGE" =~ ^[0-9]+$ ]] || STAGE=0
                fi

                date +%s > "$LAST_RESET_FILE"
                touch "$RECOVER_FILE"
                rm -f "$FAIL_FILE"

                if [ "$STAGE" -eq 0 ] && timeout 15 qm reset "$VMID" >/dev/null 2>&1; then
                    echo "1" > "$STAGE_FILE"
                    logger -t pve-watchdog "KRITISCH: VM $VMID ($VM_NAME) eingefroren. Fuehre qm reset aus."
                    send_discord_alert 15158332 "🚨 VM Notfall-Reset ausgeloest" "VM" "$VMID" "$VM_NAME" "${FAILS}/${MAX_FAILS}" "qm reset $VMID" "Keine IP-Adresse via QEMU Guest Agent"
                else
                    echo "2" > "$STAGE_FILE"
                    logger -t pve-watchdog "KRITISCH: VM $VMID ($VM_NAME) reagiert nicht auf Warm-Reset. Erzwinge qm stop && qm start."
                    send_discord_alert 15158332 "🚨 VM Harter Neustart ausgeloest" "VM" "$VMID" "$VM_NAME" "${FAILS}/${MAX_FAILS}" "qm stop $VMID && qm start $VMID" "Warm-Reset ohne Erfolg / QEMU blockiert"
                    timeout 25 qm stop "$VMID" --skiplock 1 >/dev/null 2>&1 || true
                    sleep 2
                    qm start "$VMID" >/dev/null 2>&1 || true
                fi
            else
                touch "$PAUSED_FILE"
                rm -f "$FAIL_FILE"
                logger -t pve-watchdog "ABBRUCH: VM $VMID ($VM_NAME) hat das Reset-Limit ($MAX_RESETS_PER_HOUR/Std.) erreicht! Ueberwachung dauerhaft pausiert."
                send_discord_alert 15105570 "⚠️ VM Watchdog pausiert (Reset-Limit)" "VM" "$VMID" "$VM_NAME" "${FAILS}" "Ueberwachung pausiert (Manueller Eingriff noetig)" "Gast wurde bereits ${MAX_RESETS_PER_HOUR}x in der letzten Stunde ohne Erfolg neu gestartet."
            fi
        fi
    fi
done

# ==========================================
# 2. PRUEFUNG DER LXC-CONTAINER (PCT)
# ==========================================
RUNNING_LXCS=$(pct list 2>/dev/null | awk '$2=="running" {print $1}')

for CTID in $RUNNING_LXCS; do
    if [[ ! "$CTID" =~ ^[0-9]+$ ]]; then
        continue
    fi

    CT_CONF_FILE="/etc/pve/lxc/${CTID}.conf"
    if [ ! -r "$CT_CONF_FILE" ]; then
        continue
    fi

    CT_PID=$(lxc-info -n "$CTID" -p -H 2>/dev/null | tr -d '[:space:]')
    if [[ ! "$CT_PID" =~ ^[0-9]+$ ]] || [ ! -d "/proc/$CT_PID" ]; then
        continue
    fi

    ACTIVE_IDS="$ACTIVE_IDS lxc_${CTID}"
    FAIL_FILE="$FAIL_DIR/lxc_${CTID}.fails"
    ARMED_FILE="$FAIL_DIR/lxc_${CTID}.armed"
    RESET_LOG="$FAIL_DIR/lxc_${CTID}.resets"
    LAST_RESET_FILE="$FAIL_DIR/lxc_${CTID}.last_reset"
    RECOVER_FILE="$FAIL_DIR/lxc_${CTID}.recovering"
    PAUSED_FILE="$FAIL_DIR/lxc_${CTID}.paused"

    CT_CONFIG=$(get_active_config "$CT_CONF_FILE")
    CT_NAME=$(printf '%s\n' "$CT_CONFIG" | awk '/^hostname:/ {print $2; exit}')
    CT_NAME=${CT_NAME:-"LXC-${CTID}"}

    if has_maintenance_tag "$CT_CONFIG"; then
        rm -f "$FAIL_FILE" "$ARMED_FILE" "$PAUSED_FILE" "$RECOVER_FILE"
        continue
    fi

    if is_guest_locked "$CT_CONFIG"; then
        rm -f "$FAIL_FILE"
        continue
    fi

    UPTIME=$(get_effective_uptime "$CT_PID" "$LAST_RESET_FILE")
    if [ "$UPTIME" -lt "$MIN_UPTIME_SECS" ]; then
        rm -f "$FAIL_FILE"
        continue
    fi

    if check_lxc_ip "$CT_PID"; then
        touch "$ARMED_FILE"
        rm -f "$FAIL_FILE" "$PAUSED_FILE" "$LAST_RESET_FILE"
        if [ -f "$RECOVER_FILE" ]; then
            rm -f "$RECOVER_FILE"
            logger -t pve-watchdog "INFO: LXC $CTID ($CT_NAME) ist nach Neustart wieder online."
            send_discord_alert 3066993 "✅ LXC wieder online" "LXC" "$CTID" "$CT_NAME" "0" "Keine" "Container liefert nach Neustart wieder eine gueltige IP-Adresse."
        fi
    else
        if [ ! -f "$ARMED_FILE" ] && [ ! -f "$RECOVER_FILE" ]; then
            continue
        fi
        if [ -f "$PAUSED_FILE" ]; then
            continue
        fi

        FAILS=0
        if [ -f "$FAIL_FILE" ]; then
            FAILS=$(cat "$FAIL_FILE" 2>/dev/null | tr -d '[:space:]')
            [[ "$FAILS" =~ ^[0-9]+$ ]] || FAILS=0
        fi
        FAILS=$((FAILS + 1))
        echo "$FAILS" > "$FAIL_FILE"
        logger -t pve-watchdog "WARNUNG: LXC $CTID ($CT_NAME) liefert keine IP (Fehlversuch $FAILS/$MAX_FAILS)."

        if [ "$FAILS" -ge "$MAX_FAILS" ]; then
            if can_reset_guest "$RESET_LOG"; then
                logger -t pve-watchdog "KRITISCH: LXC $CTID ($CT_NAME) haengt. Erzwinge Neustart."
                send_discord_alert 15158332 "🚨 LXC Notfall-Reset ausgeloest" "LXC" "$CTID" "$CT_NAME" "${FAILS}/${MAX_FAILS}" "pct stop $CTID && pct start $CTID" "Keine IP-Adresse / Namespace eingefroren"
                date +%s > "$LAST_RESET_FILE"
                touch "$RECOVER_FILE"
                timeout 20 pct stop "$CTID" --skiplock 1 >/dev/null 2>&1 || true
                sleep 2
                pct start "$CTID" >/dev/null 2>&1 || true
                rm -f "$FAIL_FILE"
            else
                touch "$PAUSED_FILE"
                rm -f "$FAIL_FILE"
                logger -t pve-watchdog "ABBRUCH: LXC $CTID ($CT_NAME) hat das Reset-Limit ($MAX_RESETS_PER_HOUR/Std.) erreicht! Ueberwachung dauerhaft pausiert."
                send_discord_alert 15105570 "⚠️ LXC Watchdog pausiert (Reset-Limit)" "LXC" "$CTID" "$CT_NAME" "${FAILS}" "Ueberwachung pausiert (Manueller Eingriff noetig)" "Container wurde bereits ${MAX_RESETS_PER_HOUR}x in der letzten Stunde ohne Erfolg neu gestartet."
            fi
        fi
    fi
done

# ==========================================
# 3. AUFRAEUMEN ALTER STATUS-DATEIEN
# ==========================================
for FILE in "$FAIL_DIR"/*.fails "$FAIL_DIR"/*.armed "$FAIL_DIR"/*.paused "$FAIL_DIR"/*.recovering "$FAIL_DIR"/*.last_reset "$FAIL_DIR"/*.reset_stage; do
    if [ ! -e "$FILE" ]; then
        continue
    fi
    FILENAME=$(basename "$FILE")
    ENTRY_ID="${FILENAME%.*}"
    if ! printf ' %s ' "$ACTIVE_IDS" | grep -q " $ENTRY_ID "; then
        rm -f "$FILE"
    fi
done

find "$FAIL_DIR" -maxdepth 1 -type f -name "*.resets" -mmin +120 -delete 2>/dev/null
