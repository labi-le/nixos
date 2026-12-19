{
  files,
  lib,
  pkgs,
  user,
}:

let
  skillsDir = "${files.agentDir}/skills";
  fastembedRuntimeDir = "${dirOf files.agentDir}/cache/fastembed-runtime";
  declaredSkills = lib.concatMapStrings (name: " ${lib.escapeShellArg name}") files.skillNames;
  declaredRules = lib.concatMapStrings (name: " ${lib.escapeShellArg name}") [
    "code-comments.md"
    "commit-style.md"
    "project-naming.md"
  ];
  declaredExtensions = lib.concatMapStrings (name: " ${lib.escapeShellArg name}") [
    "comment-gate.ts"
    "commit-gate.ts"
    "content-filter-retry.ts"
    "file-edit-gate.ts"
    "git-upstream-gate.ts"
    "repo-register.js"
    "stream-dictation-native.tsx"
    "stream-dictation.ts"
  ];
  streamDictationDir = pkgs.runCommand "stream-dictation-extension" { } ''
    mkdir -p "$out"
    cp ${./extensions/stream-dictation.ts} "$out/stream-dictation.ts"
    cp ${./extensions/stream-dictation-native.tsx} "$out/stream-dictation-native.tsx"
  '';
in
{
  tmpfiles = [
    "d ${files.agentDir} 0700 ${user.name} ${files.userCfg.group} -"
    "d ${files.agentDir}/skills 0700 ${user.name} ${files.userCfg.group} -"
    "d ${files.agentDir}/rules 0700 ${user.name} ${files.userCfg.group} -"
    "d ${files.agentDir}/extensions 0700 ${user.name} ${files.userCfg.group} -"
    "L+ ${files.agentDir}/models.yml - - - - ${files.modelsYml}"
    "L+ ${files.agentDir}/mcp.json - - - - ${files.mcpJson}"
    "L+ ${files.agentDir}/keybindings.yml - - - - ${files.keybindingsYml}"
    "L+ ${files.agentDir}/lsp.json - - - - ${files.lspJson}"
    "L+ ${files.agentDir}/AGENTS.md - - - - ${./AGENTS.md}"
    "L+ ${files.agentDir}/RULES.md - - - - ${./RULES.md}"
    "L+ ${files.agentDir}/rules/commit-style.md - - - - ${./rules/commit-style.md}"
    "L+ ${files.agentDir}/rules/code-comments.md - - - - ${./rules/code-comments.md}"
    "L+ ${files.agentDir}/rules/project-naming.md - - - - ${./rules/project-naming.md}"
    "L+ ${files.agentDir}/extensions/commit-gate.ts - - - - ${./extensions/commit-gate.ts}"
    "L+ ${files.agentDir}/extensions/comment-gate.ts - - - - ${./extensions/comment-gate.ts}"
    "L+ ${files.agentDir}/extensions/file-edit-gate.ts - - - - ${./extensions/file-edit-gate.ts}"
    "L+ ${files.agentDir}/extensions/git-upstream-gate.ts - - - - ${./extensions/git-upstream-gate.ts}"
    "L+ ${files.agentDir}/extensions/content-filter-retry.ts - - - - ${./extensions/content-filter-retry.ts}"
    "L+ ${files.agentDir}/extensions/stream-dictation.ts - - - - ${streamDictationDir}/stream-dictation.ts"
    "L+ ${files.agentDir}/extensions/stream-dictation-native.tsx - - - - ${streamDictationDir}/stream-dictation-native.tsx"
    "L+ ${files.agentDir}/extensions/repo-register.js - - - - ${files.repoRegisterJs}"
  ]
  ++ lib.optional (
    files.telegramSecret != null
  ) "L+ ${files.agentDir}/telegram-mcp - - - - ${files.telegramCommand}"
  ++ files.skillLinks;

  activationScript = lib.stringAfter [ "users" ] ''
    install -d -m 0700 -o ${user.name} -g ${files.userCfg.group} ${files.agentDir}
    install -m 600 -o ${user.name} -g ${files.userCfg.group} ${files.configFile} ${files.agentDir}/config.yml
    for runtime in ${fastembedRuntimeDir}/*/; do
      [ -f "$runtime/node_modules/fastembed/package.json" ] || continue
      [ -f "$runtime/node_modules/onnxruntime-node/package.json" ] && continue
      rm -rf "$runtime"
    done
    ${pkgs.runtimeShell} ${./skills-prune.sh} ${lib.escapeShellArg skillsDir}${declaredSkills}
    ${pkgs.runtimeShell} ${./skills-prune.sh} ${lib.escapeShellArg "${files.agentDir}/rules"}${declaredRules}
    ${pkgs.runtimeShell} ${./skills-prune.sh} ${lib.escapeShellArg "${files.agentDir}/extensions"}${declaredExtensions}
  '';
}
