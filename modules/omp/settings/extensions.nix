{ inputs, pkgs }:

let
  repoRegisterJs = pkgs.replaceVars "${inputs.index-repo}/hooks/omp/repo-register.js" {
    index_repo_bin = "${pkgs.index-repo}/bin/index-repo";
  };
in
{
  inherit repoRegisterJs;
}
