{
  lib,
  stdenv,
  fetchurl,
  patchelf,
  makeWrapper,
  alsa-lib,
  libpulseaudio,
  pipewire,
  zlib,
}:

let
  version = "19.8.11";
  sources = {
    x86_64-linux = {
      asset = "omp-linux-x64";
      hash = "sha256-nNM7NxQQ67/7NiuF/nJDFhNxp8OBDOZjoiFrxX6OGTY=";
    };
    aarch64-linux = {
      asset = "omp-linux-arm64";
      hash = "sha256-Q75Q12FO1Q4s2fj4BW0mmA7ALQ5oNqSq3PI/ptfXsD8=";
    };
    x86_64-darwin = {
      asset = "omp-darwin-x64";
      hash = "sha256-2m8q+8xlSp5aFFLTdSlRIhECRao0S+3fH2KI7UA8yYg=";
    };
    aarch64-darwin = {
      asset = "omp-darwin-arm64";
      hash = "sha256-9Fvhc4AMJTLt5OKgh8IxdDtAdWwVQbImw2IarDT4pkk=";
    };
  };
  sourceInfo =
    sources.${stdenv.hostPlatform.system}
      or (throw "Unsupported system for omp release binary: ${stdenv.hostPlatform.system}");
in
stdenv.mkDerivation (finalAttrs: {
  pname = "omp";
  inherit version;

  src = fetchurl {
    url = "https://github.com/can1357/oh-my-pi/releases/download/v${version}/${sourceInfo.asset}";
    inherit (sourceInfo) hash;
  };

  dontUnpack = true;
  dontStrip = true;
  dontPatchELF = stdenv.hostPlatform.isLinux;

  nativeBuildInputs = lib.optionals stdenv.hostPlatform.isLinux [
    patchelf
    makeWrapper
  ];

  installPhase = ''
    runHook preInstall
    ${lib.optionalString stdenv.hostPlatform.isLinux ''
      install -Dm755 $src $out/lib/omp/omp
      patchelf --set-interpreter ${stdenv.cc.bintools.dynamicLinker} $out/lib/omp/omp
      makeWrapper $out/lib/omp/omp $out/bin/omp \
        --prefix LD_LIBRARY_PATH : ${
          lib.makeLibraryPath [
            stdenv.cc.cc.lib
            zlib
            alsa-lib
            libpulseaudio
            pipewire
          ]
        }
    ''}
    ${lib.optionalString stdenv.hostPlatform.isDarwin ''
      install -Dm755 $src $out/bin/omp
    ''}
    runHook postInstall
  '';

  doInstallCheck = stdenv.hostPlatform.isLinux;

  installCheckPhase = ''
    runHook preInstallCheck
    [ "$(HOME=$TMPDIR $out/bin/omp --version)" = "omp/${version}" ]
    HOME=$TMPDIR $out/bin/omp --smoke-test | grep -q "smoke-test: ok"
    runHook postInstallCheck
  '';

  meta = {
    description = "OMP coding agent";
    homepage = "https://github.com/can1357/oh-my-pi";
    changelog = "https://github.com/can1357/oh-my-pi/releases/tag/v${version}";
    license = lib.licenses.mit;
    sourceProvenance = [ lib.sourceTypes.binaryNativeCode ];
    mainProgram = "omp";
    platforms = builtins.attrNames sources;
  };
})
