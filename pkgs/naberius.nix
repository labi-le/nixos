{ lib, rustPlatform, fetchFromGitHub, cmake, pkg-config, protobuf, sentencepiece }:
let
  src = fetchFromGitHub {
    owner = "labi-le";
    repo = "naberius";
    rev = "1ee0e01";
    hash = lib.fakeHash;
  };
in
rustPlatform.buildRustPackage {
  pname = "naberius";
  version = "0.1.0";
  inherit src;
  cargoLock.lockFile = "${src}/Cargo.lock";
  nativeBuildInputs = [ cmake pkg-config protobuf ];
  buildInputs = [ sentencepiece ];
  cargoBuildFlags = [ "-p" "naberius" ];
  doCheck = false;
  meta = {
    description = "GigaAM v4 RNNT streaming transcription service";
    license = lib.licenses.gpl3Only;
    mainProgram = "naberius";
  };
}
