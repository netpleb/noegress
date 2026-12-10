{
  pkgs,
  noegress,
}:
let
  # Echo each datagram back to its sender.
  udpEcho = pkgs.writeText "noegress-udp-echo.py" ''
    import socket
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as server:
        server.bind(("0.0.0.0", 19095))
        while True:
            payload, sender = server.recvfrom(65535)
            server.sendto(payload, sender)
  '';
in
pkgs.testers.nixosTest {
  name = "noegress-test";

  nodes = {
    machine =
      { config, ... }:
      {
        users.users.alice = {
          isNormalUser = true;
        };
        networking.interfaces.eth1.ipv4.addresses = [
          {
            address = "192.168.1.1";
            prefixLength = 24;
          }
        ];
        # The caller resolves names for the session; no DNS server needed.
        networking.extraHosts = ''
          192.168.1.3 network.test
        '';
        environment.systemPackages = [
          pkgs.curl
          pkgs.socat
          noegress
        ];
        virtualisation.memorySize = 1024;
      };

    peer =
      { config, ... }:
      {
        networking.interfaces.eth1.ipv4.addresses = [
          {
            address = "192.168.1.3";
            prefixLength = 24;
          }
          # A second reachable destination makes denied-host probes meaningful.
          {
            address = "192.168.1.4";
            prefixLength = 24;
          }
        ];
        networking.firewall.allowedTCPPorts = [ 8080 443 ];
        networking.firewall.allowedUDPPorts = [ 19095 ];
        services.nginx = {
          enable = true;
          virtualHosts.default = {
            listen = [
              { addr = "0.0.0.0"; port = 8080; }
              { addr = "0.0.0.0"; port = 443; }
            ];
            default = true;
            locations."/".extraConfig = ''return 200 outbound-network-ok;'';
          };
        };
        systemd.services.noegress-udp-echo = {
          wantedBy = [ "multi-user.target" ];
          serviceConfig.ExecStart = "${pkgs.python3}/bin/python3 ${udpEcho}";
        };
        virtualisation.memorySize = 1024;
      };
  };

  testScript = /* python */ ''
    machine.wait_for_unit("multi-user.target")
    peer.wait_for_unit("nginx.service")
    peer.wait_for_unit("noegress-udp-echo.service")
    peer.wait_for_open_port(8080)

    def as_alice(script):
      script = script.replace("'", r"\'")
      script = "set -euo pipefail\n" + script
      return ( "su "
        "--login alice "
        "--shell ${pkgs.bash}/bin/bash "
        f"--command $'{script}'"
      )

    with subtest("--allow-tcp tunnels one resolved endpoint and denies everything else"):
      # Positive control: the second destination is genuinely reachable
      # before the allowlist is in play.
      machine.succeed(as_alice("""
        test "$(curl --noproxy "*" -fsS --max-time 3 http://192.168.1.4:8080)" = outbound-network-ok
      """))
      machine.succeed(as_alice("""
        baseline_uid="$(id -u)"
        baseline_gid="$(id -g)"
        export NOEGRESS_UID="$baseline_uid" NOEGRESS_GID="$baseline_gid"
        out=$(noegress --allow-tcp network.test:8080 bash -euo pipefail -c '
          printf "body:"
          curl --noproxy "*" -fsS --max-time 5 http://network.test:8080
          printf " hosts:"
          grep "^192\\.168\\.1\\.3 " /etc/hosts
          test "$(id -u)" = "$NOEGRESS_UID" && test "$(id -g)" = "$NOEGRESS_GID" && printf " ids-ok"
          touch "$HOME/noegress-owned"
          test "$(stat -c "%u" "$HOME/noegress-owned")" = "$NOEGRESS_UID" && printf " owner-ok"
          rm "$HOME/noegress-owned"
          printf " lo:"
          ip -4 addr show dev lo | grep -o "192\\.168\\.1\\.3"
          if curl --noproxy "*" --fail --silent --show-error --max-time 3 http://192.168.1.4:8080; then
            echo "leaked another address" >&2; exit 1
          fi
          if curl --noproxy "*" --fail --silent --show-error --max-time 3 http://network.test:8081; then
            echo "leaked another port" >&2; exit 1
          fi
          printf done
        ' 2>/tmp/nx.err) || true
        if [[ "$out" != *"body:outbound-network-ok"* || "$out" != *"hosts:192.168.1.3 network.test"* ||
              "$out" != *ids-ok* || "$out" != *owner-ok* || "$out" != *" lo:192.168.1.3"* ||
              "$out" != *done ]]; then
          echo "OBS:[$out]" >&2
          echo "ERR:[$(cat /tmp/nx.err)]" >&2
          exit 1
        fi
        test ! -e /home/alice/noegress-owned
      """))

    with subtest("an endpoint without a port means 443, and only 443"):
      machine.succeed(as_alice("""
        out=$(noegress --allow-tcp network.test bash -euo pipefail -c '
          test "$(curl --noproxy "*" -fsS --max-time 5 http://network.test:443)" = outbound-network-ok
          if curl --noproxy "*" --fail --silent --show-error --max-time 3 http://network.test:8080; then
            echo "the default port opened the whole host" >&2; exit 1
          fi
          echo port-ok
        ' 2>&1)
        [[ "$out" == *port-ok* ]]
      """))

    with subtest("--allow-udp carries one datagram flow and keeps TCP closed"):
      machine.succeed(as_alice("""
        out=$(noegress --allow-udp network.test:19095 bash -euo pipefail -c '
          printf probe | timeout 10 socat -t 3 - UDP-CONNECT:network.test:19095
          if timeout 2 socat -T 1 - TCP4:network.test:8080 </dev/null; then
            echo "udp allowance leaked tcp" >&2; exit 1
          fi
          printf " done"
        ' 2>/tmp/nxu.err) || true
        if [[ "$out" != *"probe done"* ]]; then
          echo "OBS:[$out]" >&2
          echo "ERR:[$(cat /tmp/nxu.err)]" >&2
          exit 1
        fi
      """))

    with subtest("inherited proxy env is dropped so the allowlist is used"):
      machine.succeed(as_alice("""
        out=$(all_proxy="socks://127.0.0.1:10888" https_proxy="http://127.0.0.1:10888" \\
          noegress --allow-tcp network.test:8080 bash -euo pipefail -c '
            test -z "''${all_proxy:-}" && test -z "''${https_proxy:-}" && printf " stripped"
            test "$(curl --noproxy "*" -fsS --max-time 5 http://network.test:8080)" = outbound-network-ok
            echo direct-ok
          ' 2>&1)
        [[ "$out" == *"dropped inherited proxy env"* ]]
        [[ "$out" == *stripped* ]]
        [[ "$out" == *direct-ok* ]]
      """))

    with subtest("caller loopback services can be allowed endpoints"):
      # A service on the caller's loopback, reachable through the
      # caller-side relay; the usual way to let a local proxy through.
      machine.succeed("systemd-run --unit=loopback-echo --collect ${pkgs.socat}/bin/socat TCP-LISTEN:17777,bind=127.0.0.1,reuseaddr,fork EXEC:${pkgs.coreutils}/bin/cat")
      machine.wait_for_unit("loopback-echo.service")
      machine.succeed(as_alice("""
        sleep 1
        out=$(noegress --allow-tcp localhost:17777 bash -euo pipefail -c '
          test "$(printf hi | timeout 5 socat -t 2 - TCP:localhost:17777)" = hi
          echo loopback-ok
        ' 2>/tmp/nxl.err) || true
        if [[ "$out" != *loopback-ok* ]]; then
          echo "OBS:[$out]" >&2
          echo "ERR:[$(cat /tmp/nxl.err)]" >&2
          exit 1
        fi
        out2=$(noegress --allow-tcp network.test:8080 bash -euo pipefail -c '
          if timeout 2 socat -T 1 - TCP:127.0.0.1:17777 </dev/null; then
            echo "unallowed loopback service reached" >&2; exit 1
          fi
          echo guarded
        ' 2>&1)
        [[ "$out2" == *guarded* ]]
      """))

    with subtest("sessions are repeatable and leave nothing behind"):
      # The loopback-echo fixture is a legitimate socat; take it out of the
      # process table so the leak check means something.
      machine.succeed("systemctl stop loopback-echo.service")
      machine.succeed(as_alice("""
        for _ in 1 2 3; do
          test "$(noegress --allow-tcp network.test:8080 \\
            curl --noproxy "*" -fsS --max-time 5 http://network.test:8080)" = outbound-network-ok
        done
        sleep 1
        # The caller-side relays and their sockets are gone after each exit.
        if pgrep -x socat >/dev/null; then
          echo "relays survived the session" >&2
          pgrep -a socat >&2
          exit 1
        fi
      """))
  '';
}
