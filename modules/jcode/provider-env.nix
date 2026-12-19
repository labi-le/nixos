{
  pkgs,
  configDir,
  userName,
  group,
}:

let
  providerEnvFiles = [
    {
      secret = "byesu-env";
      variable = "BYESU_API_KEY";
      file = "byesu.env";
    }
    {
      secret = "litellm-env";
      variable = "LITELLM_CLOSEROUTER";
      file = "closerouter.env";
    }
    {
      secret = "llm-labile-env";
      variable = "LLM_LABILE_API_KEY";
      file = "llm-labile.env";
    }
    {
      secret = "plusvibe-env";
      variable = "PLUSVIBE_API_KEY";
      file = "plusvibe.env";
    }
    {
      secret = "refuseless-env";
      variable = "REFUSELESS_API_KEY";
      file = "refuseless.env";
    }
  ];
in
{
  inherit providerEnvFiles;

  writeProviderEnv =
    entry:
    let
      source = "/run/agenix/${entry.secret}";
    in
    ''
      rm -f "${configDir}/${entry.file}"
      if [ -r ${source} ]; then
        value="$(${pkgs.gnused}/bin/sed -n 's/^${entry.variable}=//p' ${source} | ${pkgs.coreutils}/bin/head -n1)"
        if [ -n "$value" ]; then
          tmp="${configDir}/${entry.file}.tmp.$$"
          rm -f "$tmp"
          printf '%s=%s\n' '${entry.variable}' "$value" > "$tmp"
          chmod 600 "$tmp"
          chown ${userName}:${group} "$tmp"
          mv -f "$tmp" "${configDir}/${entry.file}"
        fi
      fi
    '';
}
