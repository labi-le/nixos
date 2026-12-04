{ pkgs, ... }:

let
  textfileDir = "/var/lib/prometheus-node-textfile-collector";
  stateDir = "/drive/state/pr-review/metrics";

  jqFilter = pkgs.writeText "pr-review-metrics.jq" ''
    (.repo | tojson) as $repo
    | "pr_review_last_run_timestamp_seconds{repo=\($repo)} \(.finished_at)",
      (if (.last_success_at // 0) > 0 then
        "pr_review_last_success_timestamp_seconds{repo=\($repo)} \(.last_success_at)"
       else empty end),
      "pr_review_last_run_duration_seconds{repo=\($repo)} \(.duration_seconds)",
      "pr_review_last_run_attempts{repo=\($repo)} \(.attempts)",
      "pr_review_consecutive_failures{repo=\($repo)} \(.consecutive_failures)",
      "pr_review_failed_last_run{repo=\($repo)} \(if .outcome == "failed" then 1 else 0 end)",
      (if (.error // "") == "" then empty
       else "pr_review_last_error_info{repo=\($repo),error=\(.error | tojson),head=\((.head // "")[0:8] | tojson),upstream=\(((.upstream // "") | gsub("[<>]"; "") | gsub("\\s+"; " ") | .[0:200]) | tojson)} 1" end)
  '';

  script = pkgs.writeShellScript "pr-review-metrics" ''
    set -euo pipefail

    outFile="${textfileDir}/pr-review.prom"
    tmpFile="$(${pkgs.coreutils}/bin/mktemp "${textfileDir}/.pr-review.prom.XXXXXX")"
    trap '"${pkgs.coreutils}/bin/rm" -f "$tmpFile"' EXIT

    {
      echo '# HELP pr_review_last_run_timestamp_seconds Unix timestamp of the last finished review run.'
      echo '# TYPE pr_review_last_run_timestamp_seconds gauge'
      echo '# HELP pr_review_last_success_timestamp_seconds Unix timestamp of the last review that was published; omitted until the first one.'
      echo '# TYPE pr_review_last_success_timestamp_seconds gauge'
      echo '# HELP pr_review_last_run_duration_seconds Wall-clock duration of the last review run.'
      echo '# TYPE pr_review_last_run_duration_seconds gauge'
      echo '# HELP pr_review_last_run_attempts Number of agent attempts the last review run used.'
      echo '# TYPE pr_review_last_run_attempts gauge'
      echo '# HELP pr_review_consecutive_failures Consecutive runs that ended without publishing a review.'
      echo '# TYPE pr_review_consecutive_failures gauge'
      echo '# HELP pr_review_failed_last_run 1 when the last review run failed to publish a review, 0 otherwise.'
      echo '# TYPE pr_review_failed_last_run gauge'
      echo '# HELP pr_review_last_error_info Error class of the last failed run; value is always 1.'
      echo '# TYPE pr_review_last_error_info gauge'

      for file in ${stateDir}/*.json; do
        [ -f "$file" ] || continue
        "${pkgs.jq}/bin/jq" -r -f "${jqFilter}" "$file"
      done

      echo '# HELP pr_review_exporter_last_run_timestamp_seconds Unix timestamp of the last successful run of the pr-review metrics exporter.'
      echo '# TYPE pr_review_exporter_last_run_timestamp_seconds gauge'
      echo "pr_review_exporter_last_run_timestamp_seconds $("${pkgs.coreutils}/bin/date" +%s)"
    } > "$tmpFile"

    "${pkgs.coreutils}/bin/chmod" 0644 "$tmpFile"
    "${pkgs.coreutils}/bin/mv" -f "$tmpFile" "$outFile"
  '';

  rule =
    {
      uid,
      title,
      expr,
      for ? "0s",
      severity ? "warning",
      receiver ? "telegram-admin",
      repeat_interval ? "1h",
      summary,
      command,
    }:
    {
      inherit
        uid
        title
        for
        ;
      condition = "C";
      data = [
        {
          refId = "A";
          relativeTimeRange = {
            from = 600;
            to = 0;
          };
          datasourceUid = "prometheus";
          model = {
            refId = "A";
            datasource = {
              type = "prometheus";
              uid = "prometheus";
            };
            editorMode = "code";
            inherit expr;
            instant = true;
            range = false;
            intervalMs = 1000;
            maxDataPoints = 43200;
          };
        }
        {
          refId = "B";
          relativeTimeRange = {
            from = 0;
            to = 0;
          };
          datasourceUid = "__expr__";
          model = {
            refId = "B";
            type = "reduce";
            datasource = {
              type = "__expr__";
              uid = "__expr__";
            };
            expression = "A";
            reducer = "last";
          };
        }
        {
          refId = "C";
          relativeTimeRange = {
            from = 0;
            to = 0;
          };
          datasourceUid = "__expr__";
          model = {
            refId = "C";
            type = "threshold";
            datasource = {
              type = "__expr__";
              uid = "__expr__";
            };
            expression = "B";
            conditions = [
              {
                type = "query";
                evaluator = {
                  type = "gt";
                  params = [ 0 ];
                };
              }
            ];
          };
        }
      ];
      noDataState = "OK";
      execErrState = "KeepLast";
      annotations = {
        inherit summary;
        inherit command;
      };
      labels = {
        inherit severity;
        service = "pr-review";
      };
      isPaused = false;
      notification_settings = {
        inherit receiver;
        group_by = [ "alertname" ];
        group_wait = "30s";
        group_interval = "5m";
        inherit repeat_interval;
      };
    };
in
{
  systemd.services.pr-review-metrics = {
    description = "Publish pull-request reviewer outcomes as node_exporter textfile-collector metrics";
    serviceConfig = {
      Type = "oneshot";
      ExecStart = "${script}";
    };
  };

  systemd.timers.pr-review-metrics = {
    description = "Run the pull-request reviewer metrics exporter every minute";
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnBootSec = "30s";
      OnUnitActiveSec = "60s";
      AccuracySec = "1s";
      Unit = "pr-review-metrics.service";
    };
  };

  services.grafana.provision.alerting.rules.settings = {
    apiVersion = 1;
    groups = [
      {
        orgId = 1;
        name = "pr-review";
        folder = "pr-review";
        interval = "1m";
        rules = [
          (rule {
            uid = "pr-review-exhausted";
            title = "The pull-request reviewer failed to publish a review";
            expr = "max by (repo, error, head, upstream) (pr_review_last_error_info) > 0";
            for = "2m";
            severity = "warning";
            summary = "The last review run for {{ $labels.repo }} at {{ $labels.head }} failed to publish ({{ $labels.error }}).{{ if $labels.upstream }} Reason: {{ $labels.upstream }}{{ end }} The pull request keeps its last review or has none.";
            command = "journalctl -u pr-review-hook -n 160 --no-pager; cat /drive/state/pr-review/metrics/*.json; curl -s 'http://127.0.0.1:3020/api/v1/query?query=pr_review_last_error_info'; https://logs.labile.cc/d/pr-review";
          })
        ];
      }
    ];
  };
}
