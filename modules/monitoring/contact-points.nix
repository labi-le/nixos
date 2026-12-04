{ config, ... }:

# Shared Grafana notification channels. Every alert rule under
# modules/monitoring/ routes to a contact point defined here via its
# `notification_settings.receiver`, so the channel (and its secret) is declared
# once and never duplicated per service.
{
  # Telegram bot token as an agenix KEY=value env file (TELEGRAM_BOT_TOKEN=...),
  # mirroring modules/frp.nix's frp.age. owner=root because it is consumed via
  # the systemd EnvironmentFile below, which systemd reads as root before the
  # grafana service drops privileges (same pattern as modules/zerossl.nix) — the
  # grafana process never opens the file.
  #
  # NOTE: only the bot token is injected from the secret. The chat id is NOT:
  # Grafana 13's $__env{} expansion coerces a numeric-looking value into a JSON
  # number, but telegram's `chatid` is a string field, so every env form fails
  # provisioning with `cannot unmarshal number into ... chatid of type string`
  # (source quoting and !!str do not help — verified empirically against
  # grafana 13.0.3). A chat id is not a secret (useless without the bot token),
  # so it is hardcoded below; a leftover CHAT_ID= line in the age file is ignored.
  age.secrets.grafana-telegram = {
    file = ../../secrets/grafana-telegram.age;
    owner = "root";
    group = "root";
    mode = "0400";
  };

  # Inject the secret's KEY=value pairs into grafana's process environment;
  # services.grafana has no native environmentFile option, so wire the unit
  # directly (as in modules/zerossl.nix). Grafana then expands the
  # $__env{TELEGRAM_BOT_TOKEN} reference in the contact point below at
  # provisioning-load time.
  systemd.services.grafana.serviceConfig.EnvironmentFile = [
    config.age.secrets.grafana-telegram.path
  ];

  services.grafana.provision.alerting.contactPoints.settings =
    let
      template = ''
        {{ if eq .Status "resolved" }}<b>RESOLVED · {{ .GroupLabels.alertname }}</b>{{ else }}<b>FIRING · {{ .GroupLabels.alertname }}</b>{{ end }}
        {{ range .Alerts }}— {{ .Annotations.summary }}
        {{ if and (ne $.Status "resolved") .Labels.message }}<pre>{{ .Labels.message }}</pre>
        {{ end }}{{ if and (ne $.Status "resolved") .Annotations.command }}<pre>{{ .Annotations.command }}</pre>
        {{ end }}{{ if .Annotations.Error }}<pre>evaluation error: {{ .Annotations.Error }}</pre>
        {{ end }}{{ end }}'';
      telegram = name: chatids: disableResolveMessage: {
        orgId = 1;
        inherit name;
        receivers = map (chatid: {
          uid = "${name}-${chatid}";
          type = "telegram";
          inherit disableResolveMessage;
          settings = {
            bottoken = "$__env{TELEGRAM_BOT_TOKEN}";
            inherit chatid;
            message = template;
          };
        }) chatids;
      };
    in
    {
      apiVersion = 1;
      contactPoints = [
        (telegram "telegram-admin" [ "395448554" ] false)
        (telegram "telegram-admin-events" [ "395448554" ] true)
        (telegram "telegram-frp-users" [
          "395448554"
          "5423484768"
          "1504733669"
        ] false)
      ];
    };
}
