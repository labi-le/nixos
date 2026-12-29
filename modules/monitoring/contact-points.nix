{ config, ... }:

{
  age.secrets.grafana-telegram = {
    file = ../../secrets/grafana-telegram.age;
    owner = "root";
    group = "root";
    mode = "0400";
  };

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
