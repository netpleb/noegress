#!/usr/bin/env bash
#
# noegress - run a command (or an interactive shell) with no network egress
# except explicitly allowed endpoints.
#
#   noegress --allow-tcp DOMAIN[:PORT] [--allow-udp DOMAIN[:PORT]]... [COMMAND...]
#
# The command runs in a fresh network namespace that has only loopback. Each
# allowed endpoint's address - resolved by the caller (the host), never by the
# sandbox - is assigned to the namespace's lo, and the name is pinned in a
# generated /etc/hosts. Connections to it are bridged out through unix sockets
# to socat relays that run in the caller's own network namespace, so outbound
# sockets are the caller's own. Nothing else
# is reachable: no other address, no other port, and no DNS. No firewall rules
# are installed anywhere; the unreachability is structural. Inherited proxy
# variables are dropped, because a proxy running on the caller has no path
# from inside the session and would silently eat every request; keep them with
# --keep-proxy-env after allowing the proxy itself as an endpoint (host
# loopback services are allowed endpoints, reachable through the caller).
#
# With no COMMAND, an interactive bash is started that otherwise looks like a
# normal shell of the caller: same uid/gid, same HOME, same working directory.
# Any sandbox or container runtime that joins the caller's network namespace,
# rather than creating its own, inherits the session's connectivity as is:
# exactly the allowed endpoints, nothing else.
#
# IPv4 endpoints only; the port defaults to 443 when omitted. UDP datagram
# flows are carried one at a time.

set -euo pipefail

usage() {
  cat <<'END_OF_USAGE'
Usage: noegress OPTION... [COMMAND...]

OPTIONS
  --allow-tcp DOMAIN[:PORT] | ADDRESS[:PORT]
           Allow exactly this one TCP endpoint out; repeatable. A domain is
           resolved by the caller before the sandbox starts; the answer is
           pinned in a generated /etc/hosts and bound to loopback. The port
           defaults to 443. Alias: --allow. IPv4 only.
  --allow-udp DOMAIN[:PORT] | ADDRESS[:PORT]
           Same for one UDP endpoint (the port default fits HTTP/3); datagram
           boundaries are preserved and datagram flows are carried one at a
           time. Repeatable.
  --keep-proxy-env
           Keep inherited proxy variables (http_proxy, all_proxy, ...). By
           default they are dropped: a proxy on the caller is unreachable
           from the session and would swallow every request. To use one, keep
           the variables and allow the proxy as an endpoint, e.g.
           --keep-proxy-env --allow-tcp localhost:10888.
  -h, --help
           Show this help.

COMMAND (default: bash) runs with the caller's own uid and gid in a network
namespace with no egress except the allowed endpoints. Everything after -- is
taken verbatim as the command.

The pinned hosts file is exported as $NOEGRESS_HOSTS. A nested sandbox that
builds its own /etc will not see the pinned names unless it mounts that file
back in as its /etc/hosts.
END_OF_USAGE
}

allow_tcp=()
allow_udp=()
command=()
keep_proxy_env=0

while [[ $# -gt 0 ]]; do
  case "$1" in
  --allow-tcp | --allow)
    if [[ $# -lt 2 ]]; then
      echo "Option $1 requires an argument: $1 DOMAIN[:PORT]" >&2
      exit 1
    fi
    allow_tcp+=("$2")
    shift 2
    ;;
  --allow-udp)
    if [[ $# -lt 2 ]]; then
      echo "Option $1 requires an argument: $1 DOMAIN[:PORT]" >&2
      exit 1
    fi
    allow_udp+=("$2")
    shift 2
    ;;
  --allow-tcp=* | --allow=*)
    allow_tcp+=("${1#*=}")
    shift
    ;;
  --allow-udp=*)
    allow_udp+=("${1#*=}")
    shift
    ;;
  --keep-proxy-env)
    keep_proxy_env=1
    shift
    ;;
  -h | --help)
    usage
    exit 0
    ;;
  --)
    shift
    command=("$@")
    break
    ;;
  -?*)
    echo "Unknown option: $1 (see --help)" >&2
    exit 1
    ;;
  *)
    command=("$@")
    break
    ;;
  esac
done

if (( ! ${#allow_tcp[@]} && ! ${#allow_udp[@]} )); then
  echo "noegress: nothing to allow; refusing to start a fully unreachable session" >&2
  echo "use --allow-tcp/--allow-udp, or plain unshare for a bare netns" >&2
  exit 1
fi
if (( ! ${#command[@]} )); then
  command=(bash)
fi

for tool in getent ip setsid socat ss unshare; do
  if ! command -v "$tool" >/dev/null; then
    echo "noegress requires $tool on PATH" >&2
    exit 1
  fi
done

caller_uid="$(id -u)"
caller_gid="$(id -g)"

# A proxy inherited from the caller is a trap: the session cannot reach the
# caller's loopback or any listener it has not been given, and a proxy-aware
# application would quietly send everything into a dead socket instead of the
# allowlist. Drop the variables unless explicitly kept.
if (( ! keep_proxy_env )); then
  stripped=()
  for v in http_proxy https_proxy all_proxy ftp_proxy socks_proxy no_proxy \
           HTTP_PROXY HTTPS_PROXY ALL_PROXY FTP_PROXY SOCKS_PROXY NO_PROXY; do
    if [[ -v "$v" ]]; then
      stripped+=("$v")
      unset "$v"
    fi
  done
  if (( ${#stripped[@]} )); then
    echo "noegress: dropped inherited proxy env (${stripped[*]}); a proxy on the caller has no path from the session. Use --keep-proxy-env together with an allowlisted proxy endpoint to use one." >&2
  fi
fi

tmpdir="$(mktemp -d)"
socat_pids=()
cleanup() {
  for pgroup in "${socat_pids[@]}"; do
    kill -- "-$pgroup" 2>/dev/null || true
  done
  rm -rf "$tmpdir"
}
trap cleanup EXIT

session='set -e
pids=""
stop() { for p in $pids; do kill -- "-$p" 2>/dev/null || true; done; }
trap stop EXIT
trap "exit 130" INT
trap "exit 143" TERM
'
session+='ip link set lo up'$'\n'
# Ctrl-C belongs to the session, not to the relays.
session+="trap '' INT"$'\n'

hosts=""
added=()
tunnels=()
index=0

add_endpoint() {
  local proto="$1" endpoint="$2" host port address key seen
  if [[ "$endpoint" =~ ^(\[)?([^]:]+)(\])?(:([1-9][0-9]{0,4}))?$ ]]; then
    host="${BASH_REMATCH[2]}"
    port="${BASH_REMATCH[5]:-443}"
  elif [[ "$endpoint" == \[* || "$endpoint" == *::* ]]; then
    echo "noegress: $proto endpoint $endpoint: IPv6 is not supported; for a host:port typo, the form is DOMAIN[:PORT]" >&2
    exit 1
  else
    echo "noegress: invalid $proto endpoint: $endpoint (expected DOMAIN[:PORT] or ADDRESS[:PORT]; port defaults to 443)" >&2
    exit 1
  fi
  if (( port > 65535 )); then
    echo "noegress: invalid port in $proto endpoint: $endpoint" >&2
    exit 1
  fi
  if [[ "$host" =~ ^[0-9.]+$ ]]; then
    if [[ ! "$host" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] ||
      [[ "$host" =~ (^|\.)(25[6-9]|2[6-9][0-9]|[3-9][0-9][0-9]) ]]; then
      echo "noegress: not a valid IPv4 address: $host" >&2
      exit 1
    fi
    address="$host"
  else
    address="$(getent ahostsv4 "$host" 2>/dev/null | awk '{print $1; exit}' || true)"
    if [[ -z "$address" ]]; then
      echo "noegress: could not resolve an IPv4 address for $host" >&2
      exit 1
    fi
    if [[ "$host" != localhost || "$address" != 127.0.0.1 ]]; then
      hosts+="$address $host"$'\n'
    fi
  fi
  if [[ "$address" == 0.* ]]; then
    echo "noegress: $proto endpoint $endpoint resolves to an unusable address ($address)" >&2
    exit 1
  fi
  # A loopback endpoint is the caller's own loopback, reached by the
  # caller-side relay: it lets local services, including proxies, be allowed.

  key="$proto/$address/$port"
  for taken in "${tunnels[@]}"; do
    if [[ "$taken" == "$key" ]]; then
      return
    fi
  done
  tunnels+=("$key")

  # Caller-side half: accepts a unix socket here and reaches the real
  # endpoint from the caller's own network namespace. setsid gives it a
  # process group of its own, so the listener and its connection handlers
  # go down together.
  local socket="$tmpdir/egress-$index.sock"
  if [[ "$proto" == tcp ]]; then
    setsid socat "UNIX-LISTEN:$socket,fork,mode=0600" "TCP:$address:$port" >/dev/null 2>&1 &
  else
    # A seqpacket socket (socktype 5) gives each datagram flow its own
    # connection and keeps datagram boundaries; -T drops a flow whose peer
    # fell silent.
    setsid socat -T 10 "UNIX-LISTEN:$socket,socktype=5,fork,mode=0600" "UDP:$address:$port" >/dev/null 2>&1 &
  fi
  socat_pids+=($!)
  for _ in {1..100}; do
    if [[ -S "$socket" ]]; then
      break
    fi
    sleep 0.05
  done
  if [[ ! -S "$socket" ]]; then
    echo "noegress: failed to create $socket" >&2
    exit 1
  fi

  # Session-side half: the address is local to the session's namespace, so
  # the app connects to it on loopback and socat hands the connection over
  # to the unix socket. It runs in that namespace but outside the command,
  # which keeps the command free of forwarding duties.
  seen=0
  for a in "${added[@]}"; do
    if [[ "$a" == "$address" ]]; then
      seen=1
    fi
  done
  # 127.0.0.1 is already on lo in a fresh namespace; claiming it again would
  # fail and take the session down.
  if (( ! seen )) && [[ "$address" != 127.0.0.1 ]]; then
    session+="ip addr add $address/32 dev lo"$'\n'
    added+=("$address")
  fi
  if [[ "$proto" == tcp ]]; then
    session+="setsid socat TCP-LISTEN:$port,bind=$address,reuseaddr,fork UNIX-CONNECT:$socket >>$tmpdir/socat.log 2>&1 &"$'\n'
  else
    session+="setsid socat -T 10 UDP-LISTEN:$port,fork,bind=$address,reuseaddr UNIX-CONNECT:$socket,socktype=5 >>$tmpdir/socat.log 2>&1 &"$'\n'
  fi
  session+='pids="$pids $!"'$'\n'
  session_ports+=("$port")
  index=$((index + 1))
}

session_ports=()
for endpoint in "${allow_tcp[@]}"; do
  add_endpoint tcp "$endpoint"
done
for endpoint in "${allow_udp[@]}"; do
  add_endpoint udp "$endpoint"
done

# Pinned names, so the session resolves exactly what was firewalled without
# needing any DNS. The file always replaces the host's: whatever the caller's
# /etc/hosts said, the session resolves only localhost and the allowlist.
# Nested sandboxes often build their own /etc, so the file is also exported
# as $NOEGRESS_HOSTS for re-binding as their /etc/hosts.
printf '127.0.0.1 localhost\n::1 localhost\n%s' "$hosts" >"$tmpdir/hosts"
export NOEGRESS_HOSTS="$tmpdir/hosts"
# A mount point must exist. Normal systems have /etc/hosts; on the rare one
# that has none but a writable /etc, create it for the session and remove it
# again afterwards, so the caller's filesystem is left as it was.
session+="hosts_created=0"$'\n'
if [[ ! -e /etc/hosts ]]; then
  session+="if touch /etc/hosts 2>/dev/null; then hosts_created=1; fi"$'\n'
fi
session+="if [[ -e /etc/hosts ]]; then mount --bind $tmpdir/hosts /etc/hosts; else echo 'noegress: no /etc/hosts to pin names into; allowed domains will not resolve' >&2; fi"$'\n'

# Give the listeners a moment to reach listen() before the session starts;
# an app that connects first would otherwise see ECONNREFUSED. Refuse to
# launch at all if they never got there: a session that silently cannot use
# its only way out is worse than a failed launch.
listening=""
for port in "${session_ports[@]}"; do
  listening+="${listening:+ && }\$ready == *\":$port \"*"
done
session+="for _ in {1..40}; do"$'\n'
session+='  ready="$(ss -ln || true)"'$'\n'
session+='  if [[ '"$listening"' ]]; then break; fi'$'\n'
session+='done'$'\n'
session+='if [[ ! ( '"$listening"' ) ]]; then'$'\n'
session+="  echo 'noegress: egress listeners failed to start' >&2"$'\n'
session+="  cat $tmpdir/socat.log >&2 2>/dev/null"$'\n'
session+='  exit 1'$'\n'
session+='fi'$'\n'

# Run the command in one more user namespace that maps the caller's own uid
# and gid in, so the session is the caller: files it writes are its, id and
# prompts look normal, and it holds no capability over this network namespace.
# The exec is inside the session script, not here: both this script and the
# session script must survive the command long enough for their EXIT traps
# to take the relays down.
session+='status=0'$'\n'
session+='unshare -U --map-user='"$caller_uid"' --map-group='"$caller_gid"' -- "$@" || status=$?'$'\n'
session+='if [[ "$hosts_created" == 1 ]]; then umount /etc/hosts 2>/dev/null || true; rm -f /etc/hosts; fi'$'\n'
session+='exit "$status"'$'\n'

printf '%s' "$session" >"$tmpdir/session.sh"

# -m so only the session sees the pinned /etc/hosts; -Urn gives this script
# the authority to configure the namespace, and the command runs without it.
# Not exec'd: the EXIT trap must outlive the session to close the relays.
status=0
unshare --user --map-root-user --net --mount --propagation private \
  bash "$tmpdir/session.sh" "${command[@]}" || status=$?
exit "$status"
