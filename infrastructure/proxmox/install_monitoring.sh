#!/usr/bin/env bash
# Native Monitoring-Exporter auf Proxmox VE Hosts (ohne Docker-Container):
#   1. prometheus-node-exporter (Port 9100, Debian-Paket)
#   2. smartctl_exporter v0.14.0 (Port 9633, systemd-Binary; umgeht v0.15.0 SAS/SCSI-Bug)
set -euo pipefail

SMARTCTL_EXPORTER_VERSION="0.14.0"
SMARTCTL_EXPORTER_SHA256="875983cd27affc5a682401930e5a8eea3f06c325fe6d6a7228c5547d882685b3"
VICTORIAMETRICS_IP="${VICTORIAMETRICS_IP:-172.16.10.251}"

if [ "$(id -u)" -ne 0 ]; then
  echo "ERROR: Bitte als root ausfuehren." >&2
  exit 1
fi

ARCH=$(dpkg --print-architecture)
if [ "$ARCH" != "amd64" ]; then
  echo "ERROR: Dieses Skript unterstuetzt aktuell nur amd64 (gefunden: $ARCH)." >&2
  exit 1
fi

# Bevorzugt an die Management-IP im Subnetz Richtung VictoriaMetrics binden
LISTEN_IP="${LISTEN_IP:-$(ip -4 route get "$VICTORIAMETRICS_IP" 2>/dev/null | awk '{for (i=1; i<=NF; i++) if ($i == "src") {print $(i+1); exit}}' || true)}"
NODE_LISTEN="${LISTEN_IP:+${LISTEN_IP}:}9100"
SMARTCTL_LISTEN="${LISTEN_IP:+${LISTEN_IP}:}9633"

echo "[1/4] Pakete prometheus-node-exporter & smartmontools installieren..."
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq
apt-get install -y --no-install-recommends prometheus-node-exporter smartmontools curl ca-certificates tar

echo "[2/4] prometheus-node-exporter konfigurieren (${NODE_LISTEN})..."
cat << EOF > /etc/default/prometheus-node-exporter
ARGS="--web.listen-address=${NODE_LISTEN}"
EOF
mkdir -p /etc/systemd/system/prometheus-node-exporter.service.d
cat << 'EOF' > /etc/systemd/system/prometheus-node-exporter.service.d/10-listen-execstart.conf
[Service]
EnvironmentFile=-/etc/default/prometheus-node-exporter
ExecStart=
ExecStart=/usr/bin/prometheus-node-exporter $ARGS
EOF
systemctl daemon-reload
systemctl enable --now prometheus-node-exporter
systemctl restart prometheus-node-exporter

echo "[3/4] smartctl_exporter v${SMARTCTL_EXPORTER_VERSION} installieren (${SMARTCTL_LISTEN})..."
TMP_DIR=$(mktemp -d)
trap 'rm -rf "$TMP_DIR"' EXIT

TARBALL="smartctl_exporter-${SMARTCTL_EXPORTER_VERSION}.linux-amd64.tar.gz"
URL="https://github.com/prometheus-community/smartctl_exporter/releases/download/v${SMARTCTL_EXPORTER_VERSION}/${TARBALL}"

curl -fsSL -o "${TMP_DIR}/${TARBALL}" "$URL"
printf '%s  %s/%s\n' "$SMARTCTL_EXPORTER_SHA256" "$TMP_DIR" "$TARBALL" | sha256sum -c -

tar -xzf "${TMP_DIR}/${TARBALL}" -C "$TMP_DIR"
install -m 0755 "${TMP_DIR}/smartctl_exporter-${SMARTCTL_EXPORTER_VERSION}.linux-amd64/smartctl_exporter" /usr/local/bin/smartctl_exporter

cat << EOF > /etc/systemd/system/smartctl-exporter.service
[Unit]
Description=Prometheus smartctl_exporter
Documentation=https://github.com/prometheus-community/smartctl_exporter
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=root
ExecStart=/usr/local/bin/smartctl_exporter --web.listen-address=${SMARTCTL_LISTEN} --smartctl.interval=60s
Restart=on-failure
RestartSec=10s
NoNewPrivileges=yes
PrivateTmp=yes
ProtectHome=yes
ProtectKernelModules=yes
ProtectControlGroups=yes

[Install]
WantedBy=multi-user.target
EOF

systemctl daemon-reload
systemctl enable --now smartctl-exporter
systemctl restart smartctl-exporter

echo "[4/4] Lokale Metrik-Endpunkte pruefen..."
sleep 2
NODE_METRICS=$(curl -fsS "http://${NODE_LISTEN}/metrics")
SMARTCTL_METRICS=$(curl -fsS "http://${SMARTCTL_LISTEN}/metrics")
printf '%s\n' "$NODE_METRICS" | head -n 3
printf '%s\n' "$SMARTCTL_METRICS" | grep -E '^smartctl_(version|devices)' | head -n 5
echo "Fertig! Erreichbarkeit von ${VICTORIAMETRICS_IP} -> ${NODE_LISTEN} und ${SMARTCTL_LISTEN} sicherstellen."
