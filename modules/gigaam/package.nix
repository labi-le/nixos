{
  buildPythonPackage,
  fetchFromGitHub,
  hydra-core,
  numpy,
  omegaconf,
  sentencepiece,
  setuptools,
  soundfile,
  torch,
  torchaudio,
  tqdm,
}:

buildPythonPackage {
  pname = "gigaam";
  version = "1.0.0";
  pyproject = true;

  src = fetchFromGitHub {
    owner = "salute-developers";
    repo = "GigaAM";
    rev = "323ca6982c2238f9a7dd728e769dce09e1bcb908";
    hash = "sha256-ZcMRw/kif0dIvjNk/xEgOYfhdDo+qJJek744uSr0usw=";
  };

  build-system = [ setuptools ];

  dependencies = [
    hydra-core
    numpy
    omegaconf
    sentencepiece
    soundfile
    torch
    torchaudio
    tqdm
  ];

  doCheck = false;
  dontCheckRuntimeDeps = true;
}
