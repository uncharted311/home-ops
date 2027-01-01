#!/bin/bash
set -uo pipefail

# --- KONFIGURATION ---
CS_CONTAINER="crowdsec"
NGINX_CONTAINER="crowdsec-nginx"

ALLOWLIST_NAME="seifert_admin_allowlist"
ALLOWLIST_DESC="Zentrale Infrastruktur & Admin Home IPs"

NGINX_WHITELIST_FILE="/opt/docker/nginx/admin.conf/whitelist_admin.conf"
NGINX_MAP_FILE="/opt/docker/nginx/admin.conf/map_whitelist.conf"

CACHE_DIR="/var/lib/crowdsec-allowlist-cache"
LOCK_FILE="/var/run/crowdsec_allowlist.lock"

DOMAIN="${SECRET_DOMAIN:-}"
if [[ -z "$DOMAIN" ]]; then
    echo "[!] FEHLER: SECRET_DOMAIN ist nicht gesetzt (via run-with-sops.sh starten)." >&2
    exit 1
fi

# Dynamische Admin-Home-Hosts (für CrowdSec Allowlist UND Nginx-Dateien)
ADMIN_HOME_HOSTS=(
    "ipv4.${DOMAIN}"
    "ipv6.${DOMAIN}"
)

# Statische Infrastruktur-Hosts (nur für CrowdSec Allowlist)
INFRA_HOSTS=(
    "ztna.${DOMAIN}"
    "mail.${DOMAIN}"
    "oc-arm2.${DOMAIN}"
    "oc-arm1.${DOMAIN}"
    "oc-amd2.${DOMAIN}"
    "ts.${DOMAIN}"
)
# ---------------------

# 1. Lock-File: Verhindert doppelte Ausführung bei überlappenden Cronjobs
exec 200>"$LOCK_FILE"
if ! flock -n 200; then
    echo "[!] Skript läuft bereits in einer anderen Instanz. Breche ab."
    exit 1
fi

mkdir -p "$CACHE_DIR"

# 2. DNS-Abfrage mit Cloudflare -> Google Fallback
query_doh() {
    local dns=$1
    local type=$2
    local dtype=1
    [[ "$type" == "AAAA" ]] && dtype=28

    local res
    # Versuch 1: Cloudflare
    res=$(curl -sSf --max-time 4 -H "accept: application/dns-json" "https://1.1.1.1/dns-query?name=$dns&type=$type" 2>/dev/null \
        | jq -r ".Status as \$s | if \$s == 0 then (.Answer[]? | select(.type == $dtype) | .data) else empty end" 2>/dev/null)

    if [[ -n "$res" ]]; then
        echo "$res"
        return 0
    fi

    # Versuch 2: Google DNS Fallback
    res=$(curl -sSf --max-time 4 -H "accept: application/dns-json" "https://dns.google/resolve?name=$dns&type=$type" 2>/dev/null \
        | jq -r ".Status as \$s | if \$s == 0 then (.Answer[]? | select(.type == $dtype) | .data) else empty end" 2>/dev/null)

    if [[ -n "$res" ]]; then
        echo "$res"
        return 0
    fi

    return 1
}

is_valid_ip() {
    local candidate="$1"
    [[ "$candidate" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ || "$candidate" =~ ^[0-9A-Fa-f:]+$ ]]
}

# Hilfsfunktion: Löst A und AAAA für einen Host auf und nutzt bei DNS-Ausfall den lokalen Cache
resolve_host_ips() {
    local host=$1
    local ips=()

    while IFS= read -r ip4; do
        is_valid_ip "$ip4" && ips+=("$ip4")
    done < <(query_doh "$host" "A")

    while IFS= read -r ip6; do
        is_valid_ip "$ip6" && ips+=("$ip6")
    done < <(query_doh "$host" "AAAA")

    local cache_file="$CACHE_DIR/${host}.cache"
    if [[ ${#ips[@]} -gt 0 ]]; then
        printf "%s\n" "${ips[@]}" > "$cache_file"
    elif [[ -f "$cache_file" ]]; then
        echo "[!] Warnung: DNS-Auflösung für $host fehlgeschlagen. Nutze letzten bekannten Cache-Wert." >&2
        while IFS= read -r cached_ip; do
            is_valid_ip "$cached_ip" && ips+=("$cached_ip")
        done < "$cache_file"
    fi

    printf "%s\n" "${ips[@]}"
}

# 3. IPs für Admin-Home und Infrastruktur auflösen
declare -A DESIRED_CS_IPS
ADMIN_HOME_IPS=()

# 3a. Admin-Home-Hosts auflösen (für Nginx & CrowdSec)
for host in "${ADMIN_HOME_HOSTS[@]}"; do
    while IFS= read -r ip; do
        [[ -z "$ip" ]] && continue
        ADMIN_HOME_IPS+=("$ip")
        if [[ -n "${DESIRED_CS_IPS[$ip]:-}" && "${DESIRED_CS_IPS[$ip]}" != *"$host"* ]]; then
            DESIRED_CS_IPS["$ip"]+=", $host"
        else
            DESIRED_CS_IPS["$ip"]="$host"
        fi
    done < <(resolve_host_ips "$host")
done

# 3b. Infrastruktur-Hosts auflösen (nur für CrowdSec)
for host in "${INFRA_HOSTS[@]}"; do
    while IFS= read -r ip; do
        [[ -z "$ip" ]] && continue
        if [[ -n "${DESIRED_CS_IPS[$ip]:-}" && "${DESIRED_CS_IPS[$ip]}" != *"$host"* ]]; then
            DESIRED_CS_IPS["$ip"]+=", $host"
        else
            DESIRED_CS_IPS["$ip"]="$host"
        fi
    done < <(resolve_host_ips "$host")
done

# ==============================================================================
# TEIL 1: NGINX WHITELIST & MAP AKTUALISIEREN (Nur Admin-Home-IPs)
# ==============================================================================
if [[ ${#ADMIN_HOME_IPS[@]} -gt 0 ]]; then
    NEW_ALLOW_LINES=""
    NEW_MAP_LINES=""

    for ip in "${ADMIN_HOME_IPS[@]}"; do
        NEW_ALLOW_LINES+="allow ${ip};"$'\n'
        NEW_MAP_LINES+="${ip} 1;"$'\n'
    done
    # Letzten Zeilenumbruch entfernen für sauberen Vergleich
    NEW_ALLOW_LINES="${NEW_ALLOW_LINES%$'\n'}"
    NEW_MAP_LINES="${NEW_MAP_LINES%$'\n'}"

    # Aktuelle allow-Zeilen ohne Kommentar-Header auslesen
    CURRENT_ALLOW_LINES=""
    if [[ -f "$NGINX_WHITELIST_FILE" ]]; then
        CURRENT_ALLOW_LINES=$(grep -v '^#' "$NGINX_WHITELIST_FILE" | sed '/^[[:space:]]*$/d' || true)
    fi

    CURRENT_MAP_LINES=""
    if [[ -f "$NGINX_MAP_FILE" ]]; then
        CURRENT_MAP_LINES=$(cat "$NGINX_MAP_FILE" || true)
    fi

    if [[ "$NEW_ALLOW_LINES" != "$CURRENT_ALLOW_LINES" || "$NEW_MAP_LINES" != "$CURRENT_MAP_LINES" ]]; then
        echo "[*] Änderung der Admin-Home-IPs erkannt. Aktualisiere Nginx-Konfiguration..."
        mkdir -p "$(dirname "$NGINX_WHITELIST_FILE")"

        TIMESTAMP=$(date '+%Y-%m-%d %H:%M:%S %Z')
        {
            echo "# Automatisch generiert – Letzte Änderung: $TIMESTAMP"
            echo "$NEW_ALLOW_LINES"
        } > "$NGINX_WHITELIST_FILE"

        echo "$NEW_MAP_LINES" > "$NGINX_MAP_FILE"
        echo "    -> Dateien whitelist_admin.conf und map_whitelist.conf aktualisiert."

        # Nginx-Container prüfen, Konfiguration testen und neu laden
        if docker ps --format '{{.Names}}' | grep -Fxq "$NGINX_CONTAINER"; then
            if docker exec "$NGINX_CONTAINER" nginx -t >/dev/null 2>&1; then
                docker exec "$NGINX_CONTAINER" nginx -s reload >/dev/null 2>&1
                echo "[✓] Container '$NGINX_CONTAINER' erfolgreich neu geladen."
            else
                echo "[!] Fehler: 'nginx -t' in '$NGINX_CONTAINER' fehlgeschlagen! Kein Reload durchgeführt."
            fi
        else
            echo "[!] Warnung: Container '$NGINX_CONTAINER' läuft nicht. Nginx-Reload übersprungen."
        fi
    else
        echo "[✓] Nginx-Konfiguration ist bereits auf dem neuesten Stand."
    fi
else
    echo "[!] Warnung: Keine Admin-Home-IPs aufgelöst. Nginx-Dateien bleiben unangetastet."
fi

# ==============================================================================
# TEIL 2: CROWDSEC CENTRAL ALLOWLIST AKTUALISIEREN (Alle Hosts)
# ==============================================================================
if [[ ${#DESIRED_CS_IPS[@]} -eq 0 ]]; then
    echo "[!] Fehler: Keine einzige IP für CrowdSec konnte aufgelöst werden. Breche ab."
    exit 1
fi

if ! docker ps --format '{{.Names}}' | grep -Fxq "$CS_CONTAINER"; then
    echo "[!] Fehler: Der Container '$CS_CONTAINER' läuft nicht."
    exit 1
fi

# Prüfen ob Allowlist in CrowdSec existiert, sonst erstellen
if ! docker exec "$CS_CONTAINER" cscli allowlists inspect "$ALLOWLIST_NAME" >/dev/null 2>&1; then
    echo "[*] Erstelle neue Allowlist '$ALLOWLIST_NAME'..."
    docker exec "$CS_CONTAINER" cscli allowlists create "$ALLOWLIST_NAME" -d "$ALLOWLIST_DESC" >/dev/null
fi

# Aktuelle IPs direkt live aus der CrowdSec-LAPI abrufen (JSON)
EXISTING_IPS_RAW=$(docker exec "$CS_CONTAINER" cscli allowlists inspect "$ALLOWLIST_NAME" -o json 2>/dev/null \
    | jq -r '.items[]?.value // empty' 2>/dev/null)

declare -A EXISTING_IPS
while IFS= read -r ex_ip; do
    [[ -z "$ex_ip" ]] && continue
    EXISTING_IPS["$ex_ip"]=1
done <<< "$EXISTING_IPS_RAW"

# Differenz berechnen (Was muss neu rein, was muss gelöscht werden?)
IPS_TO_ADD=()
for ip in "${!DESIRED_CS_IPS[@]}"; do
    if [[ -z "${EXISTING_IPS[$ip]:-}" && -z "${EXISTING_IPS[${ip}/32]:-}" && -z "${EXISTING_IPS[${ip}/128]:-}" ]]; then
        IPS_TO_ADD+=("$ip")
    fi
done

IPS_TO_REMOVE=()
for ex_ip in "${!EXISTING_IPS[@]}"; do
    clean_ip="${ex_ip%/32}"
    clean_ip="${clean_ip%/128}"
    if [[ -z "${DESIRED_CS_IPS[$ex_ip]:-}" && -z "${DESIRED_CS_IPS[$clean_ip]:-}" ]]; then
        IPS_TO_REMOVE+=("$ex_ip")
    fi
done

if [[ ${#IPS_TO_ADD[@]} -eq 0 && ${#IPS_TO_REMOVE[@]} -eq 0 ]]; then
    echo "[✓] Allowlist in '$CS_CONTAINER' ist bereits synchron (${#DESIRED_CS_IPS[@]} Einträge aktiv)."
    exit 0
fi

echo "[*] Änderung erkannt. Synchronisiere Central LAPI ($CS_CONTAINER)..."

if [[ ${#IPS_TO_REMOVE[@]} -gt 0 ]]; then
    echo "    -> Entferne veraltete IP(s): ${IPS_TO_REMOVE[*]}"
    docker exec "$CS_CONTAINER" cscli allowlists remove "$ALLOWLIST_NAME" "${IPS_TO_REMOVE[@]}" >/dev/null
fi

for ip in "${IPS_TO_ADD[@]}"; do
    host_comment="${DESIRED_CS_IPS[$ip]}"
    echo "    -> Füge hinzu: $ip ($host_comment)"
    docker exec "$CS_CONTAINER" cscli allowlists add "$ALLOWLIST_NAME" "$ip" -d "$host_comment" >/dev/null
    docker exec "$CS_CONTAINER" cscli decisions delete --ip "$ip" >/dev/null 2>&1 || true
done

echo "[✓] Synchronisation erfolgreich abgeschlossen."
