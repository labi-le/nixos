{ stdenv, fetchFromGitHub }:

stdenv.mkDerivation rec {
  pname = "mpv-prescalers";
  version = "2024-01-11";

  src = fetchFromGitHub {
    owner = "bjin";
    repo = "mpv-prescalers";
    rev = "b3f0a59d68f33b7162051ea5970a5169558f0ea2";
    sha256 = "1vi233fjjglzgajbsqqc6v6l28p4nyjaimcw3gwmmw6sfx9qbw19";
  };

  installPhase = ''
    mkdir -p $out/share/${pname}
    cp -r ./* $out/share/${pname}/
  '';
}
