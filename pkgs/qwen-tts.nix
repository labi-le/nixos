{
  lib,
  buildPythonPackage,
  fetchurl,
  setuptools,
  accelerate,
  einops,
  huggingface-hub,
  librosa,
  numpy,
  soundfile,
  torch,
  transformers,
}:
buildPythonPackage {
  pname = "qwen-tts";
  version = "0.1.1";
  pyproject = true;

  src = fetchurl {
    url = "https://files.pythonhosted.org/packages/39/5d/b339c4f34f22ce838d39d1c015bbad103cd4003f6826ac3afaf1553973a0/qwen_tts-0.1.1.tar.gz";
    hash = "sha256-r7pfojWAamiD9Go4nmdUC0b4pV2kVyFr8dc0KQOBR4A=";
  };

  build-system = [ setuptools ];

  dependencies = [
    accelerate
    einops
    huggingface-hub
    librosa
    numpy
    soundfile
    torch
    transformers
  ];

  pythonRelaxDeps = [
    "accelerate"
    "transformers"
  ];

  pythonRemoveDeps = [
    "gradio"
    "onnxruntime"
    "sox"
    "torchaudio"
  ];

  postPatch = ''
    sed -i '/tokenizer_25hz/d' qwen_tts/core/__init__.py
    sed -i '/Qwen3TTSTokenizerV1/d' qwen_tts/inference/qwen3_tts_tokenizer.py
  '';

  doCheck = false;

  env.NUMBA_CACHE_DIR = "/build/numba-cache";

  pythonImportsCheck = [ "qwen_tts" ];

  meta = {
    description = "Qwen3-TTS speech generation library";
    homepage = "https://github.com/QwenLM/Qwen3-TTS";
    license = lib.licenses.asl20;
  };
}
