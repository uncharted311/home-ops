#!/bin/bash
set -euo pipefail

if [[ $# -lt 1 ]]; then
    echo "Usage: $0 /opt/docker/crowdsec-central/<script.sh>" >&2
    exit 1
fi

SCRIPT_PATH="$1"
shift || true

if [[ ! -x "$SCRIPT_PATH" ]]; then
    echo "[!] FEHLER: Skript nicht ausfuehrbar oder fehlt: $SCRIPT_PATH" >&2
    exit 1
fi

SECRETS_FILE=""
for candidate in \
    /etc/komodo/repos/uncharted311/home-ops/applications/crowdsec/secrets.sops.env \
    /etc/komodo/stacks/crowdsec/applications/crowdsec/secrets.sops.env \
    /etc/komodo/stacks/crowdsec/secrets.sops.env; do
    if [[ -f "$candidate" ]]; then
        SECRETS_FILE="$candidate"
        break
    fi
done

if [[ -z "$SECRETS_FILE" ]]; then
    echo "[!] FEHLER: Keine secrets.sops.env fuer crowdsec unter /etc/komodo gefunden." >&2
    exit 1
fi

export SOPS_AGE_KEY_FILE="/etc/sops/age/keys.txt"
if [[ ! -r "$SOPS_AGE_KEY_FILE" ]]; then
    echo "[!] FEHLER: Age-Key fehlt oder nicht lesbar: $SOPS_AGE_KEY_FILE" >&2
    exit 1
fi

CMD_QUOTED=$(printf '%q ' "$SCRIPT_PATH" "$@")
exec sops exec-env "$SECRETS_FILE" "$CMD_QUOTED"
