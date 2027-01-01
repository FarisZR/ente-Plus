"""The text half of SigLIP 2, as Immich publishes it, and the projection."""
from pathlib import Path
import string

import numpy as np

ROOT = Path(__file__).resolve().parents[3]
PHOTOS = ROOT / "rust/crates/photos/src"
MODEL = "ViT-SO400M-16-SigLIP2-384__webli"
TOKENS = 64


def projection():
    """Turns the model's 1152 values into the 511 which are published."""
    raw = np.fromfile(PHOTOS / "scenes/projection.bin", np.int8).reshape(511, 1152)
    matrix = raw.T.astype(np.float32)
    return matrix / np.linalg.norm(matrix, axis=0)


def tokenizer(directory):
    from tokenizers import Tokenizer

    vocabulary = Tokenizer.from_file(str(Path(directory) / "tokenizer.json"))

    def encode(text):
        text = text.replace("_", " ").translate(str.maketrans("", "", string.punctuation))
        ids = vocabulary.encode(" ".join(text.lower().split())).ids
        ids = [token for token in ids if token]  # padding
        if len(ids) > TOKENS:
            ids = ids[:TOKENS - 1] + ids[-1:]
        return np.array([ids + [0] * (TOKENS - len(ids))], np.int32)

    return encode


def unit(vector):
    return vector / np.linalg.norm(vector)
