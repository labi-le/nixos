{ fetchurl, nix, runCommand }:

let
  hash = "sha256-ZLuTteCJ+Do+37U93QXeM1CtONqy3IrQyB0QAFFKHOE=";
  nar = fetchurl {
    url = "https://cache.labile.cc/nar/1q8w998h040xr388mp5jv8wasl1kvq2xsgdmvwz3my49w2sr7fv4.nar?hash=gfcaxsphw76a1h7v9xpldi360lp9v1l7";
    inherit hash;
  };
in
runCommand "onnx" {
  outputHashMode = "recursive";
  outputHashAlgo = "sha256";
  outputHash = hash;
} ''
  ${nix}/bin/nix-store --restore "$out" < ${nar}
''
