{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.external-ip;
  addressFile = lib.escapeShellArg cfg.addressFile;
  notifyUnits = lib.concatMapStringsSep "\n" (
    unit:
    "${pkgs.systemd}/bin/systemctl try-reload-or-restart --no-block ${lib.escapeShellArg unit} || true"
  ) cfg.reloadUnits;
in
{
  options.services.external-ip = {
    addressFile = lib.mkOption {
      type = lib.types.str;
      default = "/run/external-ip/address";
      description = "Runtime file holding the current external IPv4 address.";
    };
    reloadUnits = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      default = [ ];
      description = "Systemd units reloaded or restarted when the external IPv4 changes.";
    };
  };

  config = {
    systemd.services.external-ip = {
      description = "Resolve and publish the host external IPv4 address";
      after = [
        "network-online.target"
        "dnsmasq.service"
      ];
      wants = [
        "network-online.target"
        "dnsmasq.service"
      ];
      wantedBy = [ "multi-user.target" ];
      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        Restart = "on-failure";
        RestartSec = 30;
      };
      script = ''
        set -euo pipefail

        is_ipv4() {
          printf '%s\n' "$1" | ${pkgs.gnugrep}/bin/grep -qE '^[0-9]+(\.[0-9]+){3}$'
        }

        resolve_dns() {
          ${pkgs.dnsutils}/bin/dig +short +time=2 +tries=2 "$@" external.lan \
            | ${pkgs.gnugrep}/bin/grep -m1 -E '^[0-9]+(\.[0-9]+){3}$' || true
        }

        IP=$(${pkgs.getmyip}/bin/getmyip 2>/dev/null || true)
        if ! is_ipv4 "$IP"; then
          IP=$(resolve_dns)
        fi
        if [ -z "$IP" ]; then
          ROUTER=$(${pkgs.iproute2}/bin/ip -4 route show default \
            | ${pkgs.gawk}/bin/awk '{ print $3; exit }')
          if [ -n "$ROUTER" ]; then
            IP=$(resolve_dns "@$ROUTER")
          fi
        fi
        if [ -z "$IP" ] || ! is_ipv4 "$IP"; then
          if [ -s ${addressFile} ]; then
            echo "external IP unresolved via STUN and external.lan; keeping the current address" >&2
            exit 0
          fi
          echo "external IP unresolved via STUN and external.lan" >&2
          exit 1
        fi
        OLD=""
        if [ -r ${addressFile} ]; then
          OLD=$(${pkgs.coreutils}/bin/cat ${addressFile} || true)
        fi
        if [ "$IP" = "$OLD" ]; then
          exit 0
        fi
        ${pkgs.coreutils}/bin/install -d -m 0755 "$(${pkgs.coreutils}/bin/dirname ${addressFile})"
        TMP=${addressFile}.$$
        printf '%s\n' "$IP" > "$TMP"
        ${pkgs.coreutils}/bin/chmod 0644 "$TMP"
        ${pkgs.coreutils}/bin/mv "$TMP" ${addressFile}
        ${notifyUnits}
      '';
    };

    systemd.services.external-ip-refresh = {
      description = "Refresh the published external IPv4 address";
      serviceConfig = {
        Type = "oneshot";
        ExecStart = "-${pkgs.systemd}/bin/systemctl try-reload-or-restart external-ip.service";
      };
    };

    systemd.timers.external-ip-refresh = {
      wantedBy = [ "timers.target" ];
      timerConfig = {
        OnCalendar = "hourly";
        Persistent = true;
      };
    };
  };
}
