#!/bin/bash
#
# regen-client-configs.sh
# Regenerates xray-client.json and singbox-client.json for an existing client.
# Called by `swizguard regen` — reuses existing WG keys and tunnel IPs.
#
# Environment variables expected (sourced from credentials.env + client dir):
#   CLIENT_NAME, CLIENT_IPV4, CLIENT_IPV6, CLIENT_WG_PRIVKEY, CLIENT_DIR
#   SERVER_IP, XRAY_PORT, WG_PORT, CLIENT_UUID, CAMOUFLAGE_DEST
#   REALITY_PUBLIC_KEY, SERVER_WG_PUBLIC_KEY
#
# Optional (set in /etc/swizguard/credentials.env), for home-network hostnames
# that only your own DNS server knows about:
#   LAB_DOMAINS  space/comma-separated domains, e.g. "home.example lab.example"
#   LAB_DNS      IPv4 address of the DNS server that answers for them
#   LAB_SUBNETS  (optional) space/comma-separated IPv4 CIDRs to send through the
#                tunnel on sing-box clients; defaults to LAB_DNS's /24

set -euo pipefail

: "${CLIENT_NAME:?CLIENT_NAME required}"
: "${CLIENT_IPV4:?CLIENT_IPV4 required}"
: "${CLIENT_IPV6:?CLIENT_IPV6 required}"
: "${CLIENT_WG_PRIVKEY:?CLIENT_WG_PRIVKEY required}"
: "${CLIENT_DIR:?CLIENT_DIR required}"
: "${SERVER_IP:?SERVER_IP required}"
: "${XRAY_PORT:?XRAY_PORT required}"
: "${WG_PORT:?WG_PORT required}"
: "${CLIENT_UUID:?CLIENT_UUID required}"
: "${CAMOUFLAGE_DEST:?CAMOUFLAGE_DEST required}"
: "${REALITY_PUBLIC_KEY:?REALITY_PUBLIC_KEY required}"
: "${SERVER_WG_PUBLIC_KEY:?SERVER_WG_PUBLIC_KEY required}"

# ─── Xray DNS (split DNS for LAB_DOMAINS, DoH for everything else) ─
# All DNS that apps send through socks-in is answered by Xray's DNS module;
# every query it makes goes through the tunnel (dns-internal -> wireguard-out).
XRAY_DNS_SERVERS='"https://1.1.1.1/dns-query"'
LAB_DOMAINS="${LAB_DOMAINS:-}"
LAB_DNS="${LAB_DNS:-}"
if [ -n "$LAB_DOMAINS" ] || [ -n "$LAB_DNS" ]; then
    [ -n "$LAB_DOMAINS" ] && [ -n "$LAB_DNS" ] || { echo "LAB_DOMAINS and LAB_DNS must be set together" >&2; exit 1; }
    [[ "$LAB_DNS" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || { echo "LAB_DNS must be an IPv4 address (got: $LAB_DNS)" >&2; exit 1; }
    lab_list=""
    for d in ${LAB_DOMAINS//,/ }; do
        [[ "$d" =~ ^[A-Za-z0-9.-]+$ ]] || { echo "Invalid domain in LAB_DOMAINS: $d" >&2; exit 1; }
        lab_list+="${lab_list:+, }\"domain:${d}\""
    done
    XRAY_DNS_SERVERS="{ \"address\": \"${LAB_DNS}\", \"domains\": [${lab_list}], \"skipFallback\": true },
            ${XRAY_DNS_SERVERS}"
fi

# ─── sing-box lab fragments (empty unless LAB_* is set) ──────────
# sing-box's TUN routes private addresses straight to the local network, and
# its DNS goes to 1.1.1.1, so lab names and lab IPs need explicit rules. The lab
# DNS server is reached through wg-out: the VPS's Xray refuses private
# destinations, so it can't go over the VLESS proxy directly.
SB_LAB_DNS_SERVER=""
SB_DNS_RULES=""
SB_LAB_ROUTE_RULE=""
SB_ROUTE_RESOLVER=""
if [ -n "$LAB_DOMAINS" ]; then
    LAB_SUBNETS="${LAB_SUBNETS:-${LAB_DNS%.*}.0/24}"
    sb_domains=""
    for d in ${LAB_DOMAINS//,/ }; do sb_domains+="${sb_domains:+, }\"${d}\""; done
    sb_cidrs=""
    for c in ${LAB_SUBNETS//,/ } "${LAB_DNS}/32"; do
        [[ "$c" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}/[0-9]{1,2}$ ]] || { echo "Invalid CIDR in LAB_SUBNETS: $c" >&2; exit 1; }
        sb_cidrs+="${sb_cidrs:+, }\"${c}\""
    done
    SB_LAB_DNS_SERVER=',
            {
                "type": "udp",
                "tag": "dns-lab",
                "server": "'"${LAB_DNS}"'",
                "detour": "wg-out"
            }'
    SB_DNS_RULES='"rules": [
            {
                "domain_suffix": ['"${sb_domains}"'],
                "action": "route",
                "server": "dns-lab"
            }
        ],
        '
    # With DNS rules present, sing-box 1.13+ requires an explicit resolver for
    # dialing hostnames; use the public DoH server (reached via the proxy).
    SB_ROUTE_RESOLVER='"default_domain_resolver": "dns-remote",
        '
    SB_LAB_ROUTE_RULE='{
                "ip_cidr": ['"${sb_cidrs}"'],
                "action": "route",
                "outbound": "wg-out"
            },
            '
fi

# ─── Xray client config ──────────────────────────────────────────
cat > "$CLIENT_DIR/xray-client.json" <<XCEOF
{
    "log": {
        "loglevel": "warning"
    },
    "dns": {
        "tag": "dns-internal",
        "queryStrategy": "UseIPv4",
        "servers": [
            ${XRAY_DNS_SERVERS}
        ],
        "disableFallbackIfMatch": true
    },
    "inbounds": [
        {
            "tag": "socks-in",
            "listen": "127.0.0.1",
            "port": 10808,
            "protocol": "socks",
            "settings": {
                "udp": true,
                "auth": "noauth"
            },
            "sniffing": {
                "enabled": true,
                "destOverride": ["http", "tls"],
                "routeOnly": true
            }
        },
        {
            "tag": "http-in",
            "listen": "127.0.0.1",
            "port": 10809,
            "protocol": "http"
        }
    ],
    "outbounds": [
        {
            "tag": "wireguard-out",
            "protocol": "wireguard",
            "settings": {
                "secretKey": "${CLIENT_WG_PRIVKEY}",
                "address": ["${CLIENT_IPV4}/32", "${CLIENT_IPV6}/128"],
                "peers": [
                    {
                        "publicKey": "${SERVER_WG_PUBLIC_KEY}",
                        "endpoint": "127.0.0.1:${WG_PORT}",
                        "allowedIPs": ["0.0.0.0/0", "::/0"],
                        "keepAlive": 25
                    }
                ],
                "mtu": 1280,
                "noKernelTun": true
            },
            "streamSettings": {
                "sockopt": {
                    "dialerProxy": "proxy"
                }
            }
        },
        {
            "tag": "proxy",
            "protocol": "vless",
            "settings": {
                "vnext": [
                    {
                        "address": "${SERVER_IP}",
                        "port": ${XRAY_PORT},
                        "users": [
                            {
                                "id": "${CLIENT_UUID}",
                                "encryption": "none",
                                "flow": "xtls-rprx-vision"
                            }
                        ]
                    }
                ]
            },
            "streamSettings": {
                "network": "tcp",
                "security": "reality",
                "realitySettings": {
                    "show": false,
                    "fingerprint": "chrome",
                    "serverName": "${CAMOUFLAGE_DEST}",
                    "publicKey": "${REALITY_PUBLIC_KEY}",
                    "shortId": "${SHORT_ID:-}",
                    "spiderX": ""
                }
            }
        },
        {
            "tag": "resolve-then-wg",
            "protocol": "freedom",
            "settings": {
                "domainStrategy": "ForceIPv4",
                "finalRules": [
                    {
                        "action": "allow",
                        "ip": ["10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16", "100.64.0.0/10", "fc00::/7"]
                    }
                ]
            },
            "streamSettings": {
                "sockopt": {
                    "dialerProxy": "wireguard-out"
                }
            }
        },
        {
            "tag": "dns-out",
            "protocol": "dns"
        },
        {
            "tag": "direct",
            "protocol": "freedom"
        }
    ],
    "routing": {
        "rules": [
            {
                "type": "field",
                "inboundTag": ["socks-in"],
                "network": "udp",
                "port": "53",
                "outboundTag": "dns-out"
            },
            {
                "type": "field",
                "inboundTag": ["dns-internal"],
                "outboundTag": "wireguard-out"
            },
            {
                "type": "field",
                "inboundTag": ["socks-in", "http-in"],
                "outboundTag": "resolve-then-wg"
            }
        ]
    }
}
XCEOF

# ─── Sing-box client config ──────────────────────────────────────
cat > "$CLIENT_DIR/singbox-client.json" <<SBEOF
{
    "log": {
        "level": "warning",
        "timestamp": true
    },
    "dns": {
        "servers": [
            {
                "type": "https",
                "tag": "dns-remote",
                "server": "1.1.1.1",
                "detour": "proxy"
            }${SB_LAB_DNS_SERVER}
        ],
        ${SB_DNS_RULES}"final": "dns-remote",
        "strategy": "prefer_ipv4"
    },
    "inbounds": [
        {
            "type": "tun",
            "tag": "tun-in",
            "address": ["172.19.0.1/30", "fdfe:dcba:9876::1/126"],
            "mtu": 9000,
            "auto_route": true,
            "stack": "system",
            "platform": {
                "http_proxy": {
                    "enabled": false
                }
            }
        }
    ],
    "outbounds": [
        {
            "type": "vless",
            "tag": "proxy",
            "server": "${SERVER_IP}",
            "server_port": ${XRAY_PORT},
            "uuid": "${CLIENT_UUID}",
            "flow": "xtls-rprx-vision",
            "network": "tcp",
            "packet_encoding": "xudp",
            "tls": {
                "enabled": true,
                "server_name": "${CAMOUFLAGE_DEST}",
                "utls": {
                    "enabled": true,
                    "fingerprint": "chrome"
                },
                "reality": {
                    "enabled": true,
                    "public_key": "${REALITY_PUBLIC_KEY}",
                    "short_id": "${SHORT_ID:-}"
                }
            }
        },
        {
            "type": "direct",
            "tag": "direct"
        }
    ],
    "endpoints": [
        {
            "type": "wireguard",
            "tag": "wg-out",
            "system": false,
            "mtu": 1280,
            "address": ["${CLIENT_IPV4}/32", "${CLIENT_IPV6}/128"],
            "private_key": "${CLIENT_WG_PRIVKEY}",
            "peers": [
                {
                    "address": "127.0.0.1",
                    "port": ${WG_PORT},
                    "public_key": "${SERVER_WG_PUBLIC_KEY}",
                    "allowed_ips": ["0.0.0.0/0", "::/0"],
                    "persistent_keepalive_interval": 25
                }
            ],
            "detour": "proxy"
        }
    ],
    "route": {
        "rules": [
            {
                "action": "sniff"
            },
            {
                "protocol": "dns",
                "action": "hijack-dns"
            },
            ${SB_LAB_ROUTE_RULE}{
                "ip_is_private": true,
                "action": "route",
                "outbound": "direct"
            },
            {
                "inbound": "tun-in",
                "action": "route",
                "outbound": "wg-out"
            }
        ],
        ${SB_ROUTE_RESOLVER}"final": "wg-out",
        "auto_detect_interface": true
    }
}
SBEOF

# Regenerate the launcher script too, so existing clients pick up upstream
# fixes (auto-detect interface, multi-network cleanup, safety checks) without
# requiring a fresh `swizguard add`.
SCRIPT_BASE_DIR="$(cd "$(dirname "$0")" && pwd)"
bash "$SCRIPT_BASE_DIR/_generate-launcher.sh"

# Defensive: ensure private.key is always 600 even if previously loosened.
if [ -f "$CLIENT_DIR/private.key" ]; then chmod 600 "$CLIENT_DIR/private.key"; fi
