let
  readKey = name: builtins.head (builtins.split "\n" (builtins.readFile ./age-keys/${name}.pub));
  notebook = readKey "notebook";
  pc = readKey "pc";
  server = readKey "server";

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
  "secrets/tokenharbor-pool-env.age".publicKeys = [ server ];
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
    notebook
    pc
  ];
  "secrets/work/grafana-mcp.age".publicKeys = [
    notebook
    pc
  ];
  "secrets/work/google-docs-mcp.age".publicKeys = [
    notebook
    pc
  ];
  "secrets/work/jira-mcp.age".publicKeys = [
    notebook
    pc
  ];
  "secrets/mcp/telegram-mcp.age".publicKeys = [ server ];

  "secrets/work/portainer-mcp.age".publicKeys = [
    notebook
    pc
  ];

  "secrets/buer-env.age".publicKeys = [ server ];
  "secrets/pr-review-env.age".publicKeys = [ server ];
  "secrets/pr-review-llm-env.age".publicKeys = [ server ];
}
