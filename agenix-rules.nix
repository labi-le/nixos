let
  notebook = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIPozMe3Gt6UIj00f/PD/vpWGnJvoF1N77GoQjeyBvZCE root@notebook";
  pc = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIMmj4DhtDs5bZhqTK6NiolqRgNCnGWyxty4LRixuU77Z labile@pc";
  server = "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIIrOmpc2RqBzvSgNAIr2FFQzteuHu9JsnSocX7tFnYPA labile@server";

  all = [
    notebook
    pc
    server
  ];

in
{

  "secrets/vaultwarden/env.age".publicKeys = [ server ];
  "secrets/awg/env.age".publicKeys = [ server ];
  "secrets/ngate-env.age".publicKeys = [ server ];
  "secrets/grafana.age".publicKeys = [ server ];
  "secrets/grafana-telegram.age".publicKeys = [ server ];
  "secrets/grafana-renderer-token.age".publicKeys = [ server ];
  "secrets/harmonia-key.age".publicKeys = [ server ];
  "secrets/frp.age".publicKeys = [ server ];
  "secrets/zerossl.age".publicKeys = [ server ];
  "secrets/tidal-syncer.age".publicKeys = [ server ];
  "secrets/bifrons.age".publicKeys = [ server ];

  "secrets/litellm-env.age".publicKeys = all;
  "secrets/llm-labile-env.age".publicKeys = all;
  "secrets/opencode-go-pool-env.age".publicKeys = [ server ];
  "secrets/xiaomi-mimo-env.age".publicKeys = [ server ];
  "secrets/litellm-db-env.age".publicKeys = [ server ];
  "secrets/naberius-env.age".publicKeys = [ server ];
  "secrets/tts-env.age".publicKeys = [ server ];
  "secrets/byesu-env.age".publicKeys = all;
  "secrets/plusvibe-env.age".publicKeys = all;
  "secrets/refuseless-env.age".publicKeys = all;
  "secrets/cache-push-key.age".publicKeys = all;
  "secrets/nix-access-tokens.age".publicKeys = all;

  "secrets/work/gitlab-work.age".publicKeys = [
    pc
    notebook
  ];
  "secrets/work/grafana-mcp.age".publicKeys = [
    pc
    notebook
  ];
  "secrets/work/google-docs-mcp.age".publicKeys = [
    pc
    notebook
  ];
  "secrets/work/jira-mcp.age".publicKeys = [
    pc
    notebook
  ];
  "secrets/mcp/telegram-mcp.age".publicKeys = [ server ];

  "secrets/work/portainer-mcp.age".publicKeys = [
    pc
    notebook
  ];

  "secrets/buer-env.age".publicKeys = [ server ];
  "secrets/pr-review-env.age".publicKeys = [ server ];
}
