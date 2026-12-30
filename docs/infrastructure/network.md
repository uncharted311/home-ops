# Netzwerk-Infrastruktur

## 1. WAN & Router / Firewall
- **WAN:** Telekom FTTH `1000/500 Mbit/s` direkt über aktives **Luleey GPON-SFP-Modul** in `sfp-sfpplus1_wanDTAG` (`MTU 1508`, SFP-Management `10.254.66.0/30` via `10.254.66.2/30`) → `vlan_pppoe` → `pppoe-fiber-telekom` (`MTU 1492`).
- **Router & Firewall:** MikroTik **CCR2004** (`vlan-bridge`, GW `172.16.0.1` / `172.16.10.1`, VLAN-Routing, IPv4/IPv6-RA & Firewall). Monitoring via `mikrotik-mktxp` (`172.16.10.251` → `172.16.10.1:8729` `api-ssl`, [mktxp.conf.template](../../applications/victoriaMetrics/mktxp/mktxp.conf.template)).
- **WireGuard-Tunnel:** Admin-VPN (`10.254.250.0/24`), Offsite-Backup/Synology (`10.254.251.0/24`), Proton-VPN (`10.2.0.0/30`).

## 2. Core-/Access-Switching & LACP-Ring
Zwischen Router und Switches läuft ein **10 Gbit/s LACP-Ring mit Spanning Tree (STP)**:
`CCR2004` ↔ `CRS326-24S+2Q+` ↔ `ICX6450-48` ↔ `CCR2004`

| Gerät | Rolle / Mgmt-IP | Uplinks / Anbindung |
| --- | --- | --- |
| **CCR2004** | Router & Firewall (`172.16.0.1`) | `bonding_crs326` (`sfp-sfpplus11`+`12`, 2× 10G LACP) · `bonding_icx6450` (`sfp-sfpplus9`+`10`, 2× 10G LACP) |
| **CRS326-24S+2Q+** | Core-Switch (`172.16.0.40`) | Alle 10 Gbit/s Server-/Hypervisor-Links (u. a. `pve-hpe`, `pve-msa2` je 10G LACP-Bond, `nas`) + 10G LACP-Ring links/rechts |
| **ICX6450-48** | Access-Switch (`172.16.0.41`) | Clients & WLAN + 10G LACP-Uplinks zu `CCR2004` und `CRS326` (STP-geschützt) |

- **Proxmox-VM-Netzwerk:** Bridge `vmbr0` auf `pve-hpe` (`172.16.10.11`) & `pve-msa2` (`172.16.10.12`) mit VLAN-Tagging ([proxmox_clone.md](proxmox_clone.md)).

## 3. VLANs & Subnetze
| Interface / VLAN | IPv4-Subnetz / GW | Beschreibung |
| --- | --- | --- |
| `vlan_mgmt`(VLAN 99) | `172.16.0.0/24` (`.1`) | Switch- & Infrastruktur-Management |
| `vlan_srv` (VLAN 10) | `172.16.10.0/24` (`.1`) | Server-Netz (inkl. IPv6-ULA `fdab:b19:b00b:10::/64`) |
| `vlan_iot` (VLAN 20) | `172.16.20.0/24` (`.1`) | IoT-Geräte |
| `vlan_energy` (VLAN 21) | `172.16.21.0/24` (`.1`) | Energie / Smart-Metering |
| `vlan_clients` (VLAN 30) | `172.16.30.0/24` (`.1`) | Clients & WLAN |
| `vlan_dmz` (VLAN 66) | `172.16.66.0/24` (`.1`) | DMZ / Ingress |
| `ether1` (VLAN 88) | `192.168.88.0/24` (`.1`) | Lokaler Fallback-/Rescue-Port am CCR2004 |
| `vlan_testlab` (VLAN 253) | `192.168.253.0/24` (`.1`) | Testlab-Netz |
| `vlan_guest` (VLAN 254) | `192.168.254.0/24` (`.1`) | Gäste-WLAN/-Netz |

> Vollständige Host-/IP-Zuordnung siehe [`hosts.yml`](../../infrastructure/ansible/inventory/hosts.yml).
