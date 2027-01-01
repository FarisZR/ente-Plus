"""Translates Ente's built-in themes for the worker's scene model.

    python themes.py <directory of the model's textual/ files>

Ente compares photos with texts it ships as embeddings of its own model, and
with fixed cutoffs. themes.json has the same texts, and for each of Ente's
cutoffs the similarity which selects as many photos with the worker's model.
An extra dimension, constant in every photo, moves one onto the other. So the
engine keeps its cutoffs, and looks up the text with the hash of Ente's own.
Features can share a text but not its cutoff, so the hash includes the feature.
"""
import json
import re
import sys

import numpy as np
import onnxruntime

from common import PHOTOS, projection, tokenizer, unit
from pathlib import Path

# Keep in step with scenes/mod.rs
CONSTANT = 0.25
SOURCES = {
    "memories": "memories/text_embeddings.rs",
    "rewind": "rewind/queries.rs",
    "discover": "discover/text_embeddings.rs",
}


def constant_name(name):
    return re.sub(r"(?<=[a-z])(?=[A-Z])", "_", name).upper()


def built_in():
    result = {}
    for group, path in SOURCES.items():
        source = (PHOTOS / path).read_text()
        named = re.findall(r"static (\w+): TextEmbedding = \[([^\]]*)\]", source)
        quoted = re.findall(r'\(\s*"([^"]+)",\s*\[([^\]]*)\]', source)
        for name, values in named + quoted:
            vector = np.array([int(v) for v in values.split(",") if v.strip()], np.int8)
            assert vector.shape == (512,), name
            result[group, name] = vector
    return result


def fnv1a(data):
    value = 0xCBF29CE484222325
    for byte in data:
        value = (value ^ byte) * 0x100000001B3 % 2**64
    return value


def angle(ente, worker):
    """How much the constant has to add so that `worker` becomes `ente`."""
    a = (1 - CONSTANT**2) ** 0.5 * worker
    offset = np.arccos(ente / np.hypot(a, CONSTANT))
    middle = np.arctan2(CONSTANT, a)
    return min(middle - offset, middle + offset, key=abs)


def main(directory):
    model = onnxruntime.InferenceSession(str(Path(directory) / "model.onnx"))
    encode, matrix = tokenizer(directory), projection()
    source = model.get_inputs()[0].name

    def embed(text):
        return unit(model.run(None, {source: encode(text)})[0].reshape(-1) @ matrix)

    upstream = built_in()
    themes = json.loads((Path(__file__).parent / "themes.json").read_text())
    records = {}
    for theme in themes:
        vector = embed(theme["text"])
        if "minus" in theme:
            vector = unit(vector - unit(sum(embed(text) for text in theme["minus"])))
        # Without a cutoff Ente only ranks the photos, or compares themes.
        turn = angle(theme["ente"], theme["worker"]) if "ente" in theme else 0.0
        vector = np.append(np.cos(turn) * vector, np.sin(turn))
        name = theme["text"] if theme["group"] == "discover" else constant_name(theme["name"])
        ente = upstream.pop((theme["group"], name)).tobytes()
        key = fnv1a(theme["group"].encode() + ente)
        assert key not in records, name
        records[key] = np.rint(vector * 127 / np.abs(vector).max()).astype(np.int8)
    assert not upstream, f"themes.json lacks {list(upstream)}"
    with (PHOTOS / "scenes/themes.bin").open("wb") as file:
        for key, vector in sorted(records.items()):
            file.write(key.to_bytes(8, "little") + vector.tobytes())
    print(len(records), "themes")


if __name__ == "__main__":
    main(*sys.argv[1:])
