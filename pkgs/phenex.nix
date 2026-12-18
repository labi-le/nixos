{
  stdenv,
  fetchurl,
  autoPatchelfHook,
  rocmPackages,
}:
stdenv.mkDerivation (finalAttrs: {
  pname = "phenex";
  version = "0.1.0";
  src = fetchurl {
    url = "https://github.com/labi-le/phenex/releases/download/v${finalAttrs.version}/phenex-linux-x86_64-gfx1031.tar.gz";
    hash = "sha256-M4gd/2IjhXKgZyLkoCr2BsaTybI1LpnwwEHyMhWlQ04=";
  };
  sourceRoot = ".";
  nativeBuildInputs = [ autoPatchelfHook ];
  buildInputs = (with rocmPackages; [
    clr
    hipblas
    rocblas
  ]) ++ [ stdenv.cc.cc.lib ];
  installPhase = ''
    runHook preInstall
    install -Dm755 phenex "$out/bin/phenex"
    runHook postInstall
  '';
  meta = {
    description = "Qwen3-TTS speech synthesis server for HIP";
    homepage = "https://github.com/labi-le/phenex";
    mainProgram = "phenex";
  };
})
