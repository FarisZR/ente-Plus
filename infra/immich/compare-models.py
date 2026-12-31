"""Compare two Immich model packs on a local copy of funneled LFW.

Run inside the private Compose network with an isolated ML service. No network
route to an outside inference API is used. Individual embeddings and filenames
stay out of the report.
"""
import argparse
from concurrent.futures import ThreadPoolExecutor
import json
from pathlib import Path
import random

import numpy as np
import requests


def sample(root, seed, subjects, per_person):
    rng = random.Random(seed)
    groups = [sorted(p.glob("*.jpg")) for p in sorted(root.iterdir()) if p.is_dir()]
    eligible = [group for group in groups if len(group) >= per_person]
    return [
        path
        for group in rng.sample(eligible, subjects)
        for path in rng.sample(group, per_person)
    ]


def infer(path, model):
    entries = {
        "facial-recognition": {
            "recognition": {"modelName": model},
            "detection": {"modelName": model, "options": {"minScore": 0.55}},
        }
    }
    with requests.Session() as session:
        session.trust_env = False
        response = session.post(
            "http://immich-machine-learning:3003/predict",
            files={"image": path.read_bytes()},
            data={"entries": json.dumps(entries)},
            allow_redirects=False,
            timeout=180,
        )
        response.raise_for_status()
        return response.json()["facial-recognition"]


def centered(face):
    # LFW crops are 250 x 250. Other people can appear in the background.
    box = face["boundingBox"]
    return (box["x1"] + box["x2"] - 250) ** 2 + (box["y1"] + box["y2"] - 250) ** 2


def measure(paths, model):
    with ThreadPoolExecutor(2) as pool:
        detections = list(pool.map(lambda p: infer(p, model), paths))
    for score in [0.65, 0.7, 0.75, 0.8]:
        labels, vectors = [], []
        for path, group in zip(paths, detections):
            faces = [f for f in group if f["score"] >= score]
            if faces:
                labels.append(path.parent.name)
                vectors.append(json.loads(min(faces, key=centered)["embedding"]))
        if len(vectors) < 2:
            raise ValueError("Too few faces detected for a pair comparison")
        vectors = np.array(vectors)
        vectors /= np.linalg.norm(vectors, axis=1, keepdims=True)
        pairs = np.tril_indices(len(vectors), -1)
        same = np.equal.outer(labels, labels)[pairs]
        distance = (1 - vectors @ vectors.T)[pairs]
        for threshold in [0.42, 0.45, 0.5, 0.55]:
            matched = distance <= threshold
            print(
                model, score, threshold, len(vectors),
                f"{(matched & same).sum()}/{same.sum()}",
                f"{(matched & ~same).sum()}/{(~same).sum()}",
                flush=True,
            )


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path)
    args = parser.parse_args()
    paths = sample(args.directory, 4920, 40, 10)
    print("model minScore maxDistance detected sameMatched differentMatched")
    for pack in ["antelopev2", "buffalo_l"]:
        measure(paths, pack)
