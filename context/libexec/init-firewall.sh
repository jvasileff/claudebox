#!/bin/bash
set -euo pipefail

# Ignore terminal signals (sudo runs with use_pty) so a caller cannot
# interrupt setup partway through, and create state files mode 0600.
trap '' INT TERM HUP QUIT
umask 077

# -- Default policies -------------------------------------------------
# Set these before anything else: a no-op if already DROP, and ensures a
# failure anywhere below leaves traffic blocked in a surviving dev container.
iptables -P INPUT DROP
iptables -P FORWARD DROP
iptables -P OUTPUT DROP
ip6tables -P INPUT DROP
ip6tables -P FORWARD DROP
ip6tables -P OUTPUT DROP

# -- One-shot latch and saved allow-list ------------------------------
# Run at most once per network namespace, under a lock so concurrent sudo
# calls cannot race rule setup. /run lives on the overlay rootfs (not
# tmpfs) and is owned by root, so coder cannot pre-create /run/claudebox.
# Stopping and reopening a dev container (`docker stop` / `start`) keeps
# /run on disk while creating a fresh network namespace, which runs once
# using the FIREWALL_ALLOWED_DEST list recorded when the container was
# first created. Record both files before anything below can fail.
STATE_DIR=/run/claudebox
mkdir -p "$STATE_DIR"
if [ -L "$STATE_DIR" ] || [ "$(stat -c '%u:%a' "$STATE_DIR")" != "0:700" ]; then
    echo "init-firewall: $STATE_DIR must be a 0700 directory owned by root" >&2
    exit 1
fi

exec 9> "$STATE_DIR/lock"
flock -x 9

NETNS=$(readlink /proc/self/ns/net)
NETNS_FILE=$STATE_DIR/netns
if [ -e "$NETNS_FILE" ] && [ "$(cat "$NETNS_FILE")" = "$NETNS" ]; then
    echo "init-firewall: firewall is already initialized" >&2
    exit 1
fi
printf '%s\n' "$NETNS" > "$NETNS_FILE"

STATE_FILE=$STATE_DIR/firewall-allowed-dest
if [ -e "$STATE_FILE" ]; then
    ALLOWED=$(cat "$STATE_FILE")
    if [ "${FIREWALL_ALLOWED_DEST-$ALLOWED}" != "$ALLOWED" ]; then
        echo "init-firewall: ignoring FIREWALL_ALLOWED_DEST; the list saved at first run applies" >&2
    fi
else
    ALLOWED=${FIREWALL_ALLOWED_DEST:-}
    printf '%s\n' "$ALLOWED" > "$STATE_FILE"
fi

# -- Block IPv6 -------------------------------------------------------
# sysctl writes are blocked inside containers, so we rely on ip6tables.
# If ip6tables is unavailable the container must not start (fail-closed).
# The REJECT rules make failures fast rather than timing out.
ip6tables -F
ip6tables -A INPUT  -j REJECT
ip6tables -A OUTPUT -j REJECT

# -- Flush any existing rules -----------------------------------------
# Filter table only. Leave nat alone: Docker's embedded resolver
# (127.0.0.11, on user-defined networks) depends on its rules there.
iptables -F
iptables -X

# -- Loopback ---------------------------------------------------------
iptables -A INPUT  -i lo -j ACCEPT
iptables -A OUTPUT -o lo -j ACCEPT

# -- DNS: allow only the container's configured resolvers -------------
# resolv.conf may list several resolvers, including IPv6 entries (which
# are useless here because IPv6 is blocked above). Allow port 53 to every
# IPv4 resolver so failover works. Fall back to Docker's embedded resolver
# only when there are no nameserver lines at all; if there are lines but
# none is IPv4, fail rather than start with DNS broken.
DNS_SERVERS=()
saw_nameserver=0
while read -r key addr _ || [ -n "${key:-}" ]; do
    [ "$key" = nameserver ] || continue
    saw_nameserver=1
    case $addr in
        *:*) continue ;;
    esac
    [[ $addr =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || continue
    DNS_SERVERS+=("$addr")
done < /etc/resolv.conf
if [ "$saw_nameserver" -eq 0 ]; then
    DNS_SERVERS=(127.0.0.11)
elif [ "${#DNS_SERVERS[@]}" -eq 0 ]; then
    echo "init-firewall: /etc/resolv.conf has no IPv4 nameserver" >&2
    exit 1
fi

for DNS_SERVER in "${DNS_SERVERS[@]}"; do
    iptables -A OUTPUT -p udp -d "$DNS_SERVER" --dport 53 -j ACCEPT
    iptables -A OUTPUT -p tcp -d "$DNS_SERVER" --dport 53 -j ACCEPT
    iptables -A INPUT  -p udp -s "$DNS_SERVER" --sport 53 -j ACCEPT
    iptables -A INPUT  -p tcp -s "$DNS_SERVER" --sport 53 -j ACCEPT
done

# -- Allowed private destinations (user-opted holes) ------------------
# FIREWALL_ALLOWED_DEST lists HOST[:PORT] entries separated by commas
# or whitespace, e.g. "ollama-box:11434, 192.168.1.20:5432, 10.0.0.1".
# Each host is resolved to its IPv4 addresses (IPv6 is blocked above)
# and ACCEPT rules per address are added ahead of the private-range
# block: ICMP echo-request for every entry, plus TCP and UDP on PORT
# when a port is given (replies return via ESTABLISHED,RELATED below).
# A malformed or unresolvable entry aborts the script, so the container
# fails to start rather than silently running without the hole asked
# for. Entries are split on whitespace but must not be glob-expanded.
set -f
for ENTRY in ${ALLOWED//,/ }; do
    if [[ $ENTRY =~ ^([^:/-][^:/]*):([0-9]{1,5})$ ]] \
        && [ "${BASH_REMATCH[2]}" -ge 1 ] && [ "${BASH_REMATCH[2]}" -le 65535 ]; then
        HOST=${BASH_REMATCH[1]} PORT=${BASH_REMATCH[2]}
    elif [[ $ENTRY =~ ^[^:/-][^:/]*$ ]]; then
        HOST=$ENTRY PORT=
    else
        echo "init-firewall: bad FIREWALL_ALLOWED_DEST entry '$ENTRY' (want HOST[:PORT])" >&2
        exit 1
    fi
    IPS=$({ getent ahostsv4 -- "$HOST" || true; } | awk '{print $1}' | sort -u)
    if [ -z "$IPS" ]; then
        echo "init-firewall: cannot resolve '$HOST' (FIREWALL_ALLOWED_DEST)" >&2
        exit 1
    fi
    for IP in $IPS; do
        iptables -A OUTPUT -p icmp --icmp-type echo-request -d "$IP" -j ACCEPT
        if [ -n "$PORT" ]; then
            iptables -A OUTPUT -p tcp -d "$IP" --dport "$PORT" -j ACCEPT
            iptables -A OUTPUT -p udp -d "$IP" --dport "$PORT" -j ACCEPT
        fi
    done
done
set +f

# -- Block all private/local IP ranges --------------------------------
# This prevents access to: the Docker host, other containers,
# LAN services, and cloud metadata endpoints (169.254.169.254).
# Multicast (224/4) and reserved/broadcast (240/4) can reach the local
# segment too, and have no use on the public internet. Some engines put
# the host or VM in "this network" (0/8) or benchmarking (198.18/15)
# space, for example OrbStack.
for RANGE in \
    "0.0.0.0/8" \
    "10.0.0.0/8" \
    "172.16.0.0/12" \
    "192.168.0.0/16" \
    "169.254.0.0/16" \
    "100.64.0.0/10" \
    "198.18.0.0/15" \
    "224.0.0.0/4" \
    "240.0.0.0/4" \
; do
    iptables -A OUTPUT -d "$RANGE" -j REJECT --reject-with icmp-admin-prohibited
done

# -- Allow all other outbound traffic (public internet) ---------------
iptables -A OUTPUT -j ACCEPT

# -- Allow established/related inbound --------------------------------
iptables -A INPUT -m state --state ESTABLISHED,RELATED -j ACCEPT
