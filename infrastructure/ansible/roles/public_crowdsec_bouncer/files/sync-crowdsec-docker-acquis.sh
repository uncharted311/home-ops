#!/bin/sh
set -eu

SRC_DIR="${1:-/opt/docker/crowdsec/acquis.d}"
DST_DIR="/etc/crowdsec/acquis.d"
PREFIX="gitops-"

[ -d "$DST_DIR" ] || exit 0

BACKUP_DIR="$(mktemp -d /tmp/crowdsec-acquis-backup.XXXXXX)"
cleanup() {
  rm -rf "$BACKUP_DIR"
}
trap cleanup EXIT

for old in "$DST_DIR/${PREFIX}"*.yml "$DST_DIR/${PREFIX}"*.yaml; do
  [ -f "$old" ] || continue
  cp -a "$old" "$BACKUP_DIR/"
done

CHANGED=0

# 1. Veraltete gitops-* Dateien entfernen, wenn Quelle fehlt
for old in "$DST_DIR/${PREFIX}"*.yml "$DST_DIR/${PREFIX}"*.yaml; do
  [ -f "$old" ] || continue
  base="$(basename "$old")"
  orig="${base#"$PREFIX"}"
  if [ ! -f "$SRC_DIR/$orig" ] || [ -L "$SRC_DIR/$orig" ]; then
    rm -f "$old"
    CHANGED=1
  fi
done

# 2. Neue/geaenderte regulaere YAML-Dateien sicher kopieren (keine Symlinks/Traversal)
if [ -d "$SRC_DIR" ]; then
  for src in "$SRC_DIR"/*.yml "$SRC_DIR"/*.yaml; do
    [ -f "$src" ] || continue
    [ -L "$src" ] && continue
    orig="$(basename "$src")"
    case "$orig" in
      *[!a-zA-Z0-9._-]*) continue ;;
    esac
    dst="$DST_DIR/${PREFIX}${orig}"
    if [ ! -f "$dst" ] || ! cmp -s "$src" "$dst"; then
      install -m 0644 -o root -g root "$src" "$dst"
      CHANGED=1
    fi
  done
fi

[ "$CHANGED" -eq 1 ] || exit 0

# 3. Fail-safe Validierung vor Reload
if command -v crowdsec >/dev/null 2>&1; then
  if ! crowdsec -t >/dev/null 2>&1; then
    echo "ERROR: crowdsec -t fehlgeschlagen – stelle vorherige gitops-acquis wieder her." >&2
    rm -f "$DST_DIR/${PREFIX}"*.yml "$DST_DIR/${PREFIX}"*.yaml
    for bak in "$BACKUP_DIR/${PREFIX}"*.yml "$BACKUP_DIR/${PREFIX}"*.yaml; do
      [ -f "$bak" ] || continue
      cp -a "$bak" "$DST_DIR/"
    done
    exit 1
  fi
fi

if systemctl is-active --quiet crowdsec.service 2>/dev/null; then
  systemctl reload-or-restart crowdsec.service
fi
