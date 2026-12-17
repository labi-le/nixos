import os
import sys
from pathlib import Path

MODEL_DIR = Path(os.environ["TTS_MODEL_DIR"])
MODEL_REPO = os.environ["TTS_MODEL_REPO"]

REQUIRED = [
    MODEL_DIR / "config.json",
    MODEL_DIR / "generation_config.json",
    MODEL_DIR / "merges.txt",
    MODEL_DIR / "model.safetensors",
    MODEL_DIR / "preprocessor_config.json",
    MODEL_DIR / "speech_tokenizer" / "config.json",
    MODEL_DIR / "speech_tokenizer" / "configuration.json",
    MODEL_DIR / "speech_tokenizer" / "model.safetensors",
    MODEL_DIR / "speech_tokenizer" / "preprocessor_config.json",
    MODEL_DIR / "tokenizer_config.json",
    MODEL_DIR / "vocab.json",
]

if all(path.is_file() for path in REQUIRED):
    sys.exit(0)

from huggingface_hub import snapshot_download

MODEL_DIR.mkdir(parents=True, exist_ok=True)
snapshot_download(repo_id=MODEL_REPO, local_dir=str(MODEL_DIR))

missing = [str(path) for path in REQUIRED if not path.is_file()]
if missing:
    raise SystemExit(f"model download incomplete: {', '.join(missing)}")
