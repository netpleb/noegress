# Noegress - No Network Egress Except What You Allow

Noegress is a command line utility that runs a command — or an interactive
shell — with no outgoing network access except for explicitly allowed
endpoints. It is built for the "this program may talk to exactly one server,
and nothing else may" use case: untrusted installs, agents pointed at a
single API, build sandboxes with a pinned package mirror.

Confinement is structural, not policy: the command runs in a fresh network
namespace that has no route, no DNS and no firewall rules — only loopback,
plus one address per allowed endpoint. Packets reach the outside world
through relays that run in your own namespace, as you. No root, no global
rules, nothing left behind when the command exits.

## Examples

### One API server, nothing else

> You want an agent to use your LAN-hosted model server, and to be unable to
> exfiltrate or fetch anything else.

```shell
noegress --allow-tcp brain.example.com curl https://brain.example.com/v1/models
```

### An interactive allowlisted shell

> You want a shell to work in, where every program is confined to the same
> allowlist.

```shell
noegress --allow-tcp brain.example.com --allow-udp mirror.example.com:53
```

The default command is an interactive shell that otherwise looks normal:
same uid and gid, same `$HOME`, same working directory.

### Through a local proxy

> Your egress goes through a proxy on this machine.

```shell
noegress --keep-proxy-env --allow-tcp localhost:10888 --allow-tcp api.example.com
```

The proxy is an endpoint like any other; `--keep-proxy-env` keeps your proxy
variables, which are dropped otherwise (a proxy the session cannot reach
would silently swallow every request).

## How to use

### General syntax:

```
noegress OPTION... [COMMAND...]
```

### Options

```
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
```

Everything after `--` is taken verbatim as the command.

### How it works

- Each endpoint's address is resolved by you, before the sandbox starts.
  IPv4 literals are accepted as-is; names are pinned in a generated
  `/etc/hosts`, so the session resolves exactly what was allowed and has no
  other way to look anything up.
- Resolved addresses are assigned to the session's loopback interface.
  Connecting to an allowed endpoint means connecting to a local listener.
- That listener bridges the connection over a unix socket to a relay running
  in your own network namespace, which opens the real connection. The
  session never has a socket that could reach anywhere else.
- TCP and UDP allowances are separate. Endpoints are fixed for the
  session's lifetime.
- A nested sandbox or container that joins the caller's network namespace
  instead of creating its own inherits the session's connectivity as is.
  One that builds its own `/etc` will miss the pinned names unless it mounts
  `$NOEGRESS_HOSTS` in as its `/etc/hosts`.

## Supported platforms

Noegress is at the moment tested exclusively on NixOS, even though the
concept should work in any distribution that ships a current kernel and
allows unprivileged user namespaces. It needs `socat` and `iproute2` on
PATH. IPv4 endpoints only for now.

## Installation

You need [NixOS](https://nixos.org/download/) with the `nix-command` and
`flakes` [experimental features enabled](https://nix.dev/manual/nix/stable/command-ref/conf-file.html#conf-experimental-features).

### Run without installing

```shell
nix run github:netpleb/noegress -- --allow-tcp example.org curl https://example.org
```

Get usage help:

```shell
nix run github:netpleb/noegress -- -h
```

### Add to a flake-based NixOS system

Add the `noegress` input to your system's `flake.nix` and include its
package in `environment.systemPackages`:

```nix
{
  inputs.noegress.url = "github:netpleb/noegress";

  outputs =
    { noegress, nixpkgs, ... }:
    {
      nixosConfigurations.myhost = nixpkgs.lib.nixosSystem {
        modules = [
          ({ ... }: {
            environment.systemPackages = [ noegress.packages.x86_64-linux.default ];
          })
        ];
      };
    };
}
```

## Acknowledgements

Noegress grew out of [Nixwrap](https://github.com/rti/nixwrap), where the
same confinement was first prototyped as a `--allowed-egress-*` option; it
is now its own thing and has no dependency on Nixwrap. It composes naturally with
Nixwrap's `wrap` and any other sandboxing tool that can be told to keep the
caller's network namespace: run the tool inside a noegress session and it
inherits exactly the allowlist. The outbound-relay design mirrors what
[pasta](https://passt.top/passt/about/) does for Nixwrap — the sandbox never
owns an egress socket; a helper outside it does — which is why no firewall
rules are needed anywhere.

## License

MIT, see [LICENSE](./LICENSE).
