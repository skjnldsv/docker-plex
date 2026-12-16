#!/usr/bin/env bash

set -Eeuo pipefail

CONFIG="/run/secrets/wg0.conf"
MARK="0x51820"

log() {
    echo "[wireguard] $*"
}

die() {
    log "ERROR: $*"
    exit 1
}

# VPN is entirely optional
if [[ ! -e "$CONFIG" ]]; then
    [[ "${VPN_REQUIRED:-0}" != "1" ]] \
        || die "WireGuard configuration missing"

    log "No configuration found, skipping VPN"
    exec /init "$@"
fi

log "WireGuard configuration detected"

# Read a value from the configuration
get_value() {
    awk -F= -v key="$1" '
        tolower($1) ~ "^[[:space:]]*" tolower(key) "[[:space:]]*$" {
            sub(/#.*/, "", $2)
            gsub(/^[[:space:]]+|[[:space:]]+$/, "", $2)
            print $2
            exit
        }
    ' "$CONFIG"
}

ENDPOINT="$(get_value Endpoint)"

DNS="${VPN_DNS:-$(get_value DNS | tr ', ' '\n' |
    awk '/^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ { print; exit }')}"

[[ "$ENDPOINT" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}:[0-9]+$ ]] \
    || die "An IPv4 endpoint is required"

[[ "$DNS" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] \
    || die "An IPv4 DNS server is required: set DNS in the config or VPN_DNS"

VPN_IP="${ENDPOINT%:*}"
VPN_PORT="${ENDPOINT##*:}"

# Detect the original Docker gateway
ROUTE="$(ip -4 route get "$VPN_IP")"

GATEWAY="$(awk '{
    for(i=1;i<=NF;i++)
        if($i=="via") print $(i+1)
}' <<< "$ROUTE")"

UPLINK="$(awk '{
    for(i=1;i<=NF;i++)
        if($i=="dev") print $(i+1)
}' <<< "$ROUTE")"

[[ -n "$GATEWAY" && -n "$UPLINK" ]] \
    || die "Unable to detect Docker gateway"

log "Gateway: $GATEWAY ($UPLINK)"
log "VPN endpoint: $ENDPOINT"

# Keep the encrypted tunnel reachable
ip -4 route replace "$VPN_IP/32" \
    via "$GATEWAY" dev "$UPLINK"

# Reject custom WireGuard lifecycle hooks
if grep -Eiq \
    '^[[:space:]]*(PreUp|PostUp|PreDown|PostDown|SaveConfig)[[:space:]]*=' \
    "$CONFIG"; then
    die "Custom WireGuard hooks are not supported"
fi

# Prepare a temporary configuration without modifying the secret
umask 077
WORKDIR="$(mktemp -d -p /tmp)"
trap 'rm -rf "$WORKDIR"' EXIT

awk '
    { sub(/\r$/, "") }

    tolower($0) ~ /^[[:space:]]*(dns|table|fwmark)[[:space:]]*=/ {
        next
    }

    tolower($0) ~ /^[[:space:]]*\[interface\][[:space:]]*$/ {
        print
        print "Table = off"
        print "FwMark = 0x51820"
        next
    }

    tolower($0) ~ /^[[:space:]]*(address|allowedips)[[:space:]]*=/ {
        split($0, parts, "=")
        n = split(parts[2], values, ",")
        result = ""

        for (i = 1; i <= n; i++) {
            gsub(/[[:space:]]/, "", values[i])

            if (values[i] != "" && values[i] !~ /:/)
                result = result (result == "" ? "" : ", ") values[i]
        }

        if (result != "")
            print parts[1] "= " result

        next
    }

    { print }
' "$CONFIG" > "$WORKDIR/wg0.conf"

# IPv4 kill switch
iptables -N PLEX_VPN

# Prevent Docker embedded DNS leaks
iptables -A PLEX_VPN -d 127.0.0.11 -j DROP

# Local healthchecks
iptables -A PLEX_VPN -o lo -j ACCEPT

# Allow encrypted WireGuard packets
iptables -A PLEX_VPN \
    -o "$UPLINK" \
    -d "$VPN_IP" \
    -p udp --dport "$VPN_PORT" \
    -m mark --mark "$MARK" \
    -j ACCEPT

# Allow replies to incoming Plex connections (reverse proxy, ingress).
# Defaults to every directly connected subnet, as Swarm overlay subnets
# are assigned by Docker and can change when the network is recreated.
BYPASS_SUBNETS="${VPN_BYPASS_SUBNETS-$(ip -4 route show scope link |
    awk '$2 == "dev" { print $1 }')}"

for SUBNET in $BYPASS_SUBNETS; do
    ip -4 route show exact "$SUBNET" |
        grep -q 'scope link' \
        || die "Subnet $SUBNET is not directly connected"

    log "Allowing Plex replies to $SUBNET"

    iptables -A PLEX_VPN \
        -d "$SUBNET" \
        -p tcp --sport 32400 \
        -m conntrack \
        --ctstate ESTABLISHED \
        --ctdir REPLY \
        -j ACCEPT
done

# Allow tunneled traffic, block everything else
iptables -A PLEX_VPN -o wg0 -j ACCEPT
iptables -A PLEX_VPN -j DROP
iptables -I OUTPUT 1 -j PLEX_VPN

# IPv6 kill switch
ip6tables -N PLEX_VPN6
ip6tables -A PLEX_VPN6 -o lo -j ACCEPT
ip6tables -A PLEX_VPN6 -j DROP
ip6tables -I OUTPUT 1 -j PLEX_VPN6

# Start WireGuard
wg-quick up "$WORKDIR/wg0.conf"

wg show wg0 allowed-ips | grep -qw '0.0.0.0/0' \
    || die "WireGuard must support full IPv4 tunneling"

# Route outbound traffic through the VPN
ip -4 route replace default dev wg0

# Ensure DNS is routed through WireGuard
ip -4 route get "$DNS" | grep -Eq 'dev wg0( |$)' \
    || die "DNS is not routed through WireGuard"

printf 'nameserver %s\n' "$DNS" > /etc/resolv.conf

# Remove temporary private configuration
rm -rf "$WORKDIR"
trap - EXIT

log "WireGuard initialized"
log "DNS: $DNS"
log "Kill switch enabled"

# Resume normal LinuxServer initialization
exec /init "$@"

