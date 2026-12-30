#!/usr/bin/env bash
set -euo pipefail

# Custom Script hook for Sonarr/Radarr -> cross-seed /api/webhook (Usenet imports)
# Triggers only for download clients matching CROSS_SEED_USENET_PATTERN (default: *sabnzbd*).
# Secrets are injected via container environment variables (never hardcoded here).

EVENT_TYPE="${sonarr_eventtype:-${radarr_eventtype:-}}"
DOWNLOAD_CLIENT="${sonarr_download_client:-${radarr_download_client:-}}"
USENET_PATTERN="${CROSS_SEED_USENET_PATTERN:-*sabnzbd*}"
CROSS_SEED_URL="${CROSS_SEED_URL:-}"
CROSS_SEED_API_KEY="${CROSS_SEED_API_KEY:-}"

log() {
    printf '[xseed] %s\n' "$*" >&2
}

if [[ "$EVENT_TYPE" == "Test" ]]; then
    log "Test event received"
    exit 0
fi

case "$EVENT_TYPE" in
    Download|ImportComplete)
        ;;
    *)
        exit 0
        ;;
esac

if [[ -z "$DOWNLOAD_CLIENT" ]]; then
    log "No download client set, skipping"
    exit 0
fi

# Case-insensitive wildcard check (e.g. "SABnzbd - Serien", "SABnzbd-Trending")
client_lc="${DOWNLOAD_CLIENT,,}"
pattern_lc="${USENET_PATTERN,,}"
# shellcheck disable=SC2053
if [[ "$client_lc" != $pattern_lc ]]; then
    log "Skipping non-Usenet client: $DOWNLOAD_CLIENT"
    exit 0
fi

if [[ -z "$CROSS_SEED_URL" || -z "$CROSS_SEED_API_KEY" ]]; then
    log "ERROR: CROSS_SEED_URL or CROSS_SEED_API_KEY is not set"
    exit 1
fi

trigger_webhook() {
    local target_path="$1"
    if [[ -z "$target_path" ]]; then
        return 0
    fi

    local status
    status="$(
        printf 'header = "X-Api-Key: %s"\n' "$CROSS_SEED_API_KEY" \
            | curl -sS --show-error --max-time 30 -o /dev/null -w '%{http_code}' \
                -K - \
                -X POST \
                --data-urlencode "path=${target_path}" \
                "${CROSS_SEED_URL%/}/api/webhook"
    )"

    case "$status" in
        200|202|204)
            log "Webhook accepted (HTTP $status) for: $target_path"
            ;;
        *)
            log "ERROR: Webhook failed (HTTP $status) for: $target_path"
            return 1
            ;;
    esac
}

if [[ -n "${radarr_eventtype:-}" ]]; then
    target="${radarr_moviefile_path:-${radarr_movie_path:-}}"
    trigger_webhook "$target"
elif [[ -n "${sonarr_eventtype:-}" ]]; then
    if [[ -n "${sonarr_episodefile_paths:-}" && "$sonarr_episodefile_paths" == *"|"* ]]; then
        # Multi-episode / season pack import: trigger once on common parent directory
        first_file="${sonarr_episodefile_paths%%|*}"
        target="$(dirname "$first_file")"
        trigger_webhook "$target"
    else
        target="${sonarr_episodefile_path:-${sonarr_destinationpath:-${sonarr_series_path:-}}}"
        trigger_webhook "$target"
    fi
fi
