# Choosing a face model

Ente Plus uses the CPU service from Immich v4.0.1. The default `antelopev2` performed better than `buffalo_l` on our same-person comparisons. Both [model packs](https://github.com/deepinsight/insightface/blob/master/model_zoo/README.md) use the SCRFD-10GF detector. The larger pack uses a ResNet100 recognizer trained on Glint360K. The smaller one uses ResNet50 trained on WebFace600K. Changing the recognizer alone will not solve false detections. The detection threshold and the rules for forming and combining groups also matter.

The [Immich service](https://github.com/immich-app/immich/blob/v4.0.1/machine-learning/README.md#license-and-use-restrictions) downloads the chosen model on first use. These releases contain no model weights. Review the [InsightFace terms](https://github.com/deepinsight/insightface#license) for your use. Immich's permission does not grant third parties redistribution or commercial use rights.

## Local measurements

These are small, reproducible checks for choosing defaults. They do not predict accuracy on your library. The test data contains many frontal, centered faces of public figures and can overlap with recognition training data. Children, relatives, low light, old scans, side views and large group pictures can produce very different results.

### Recognizing the same person

We sampled 40 people with 10 portraits each from [funneled Labeled Faces in the Wild](https://scikit-learn.org/stable/modules/generated/sklearn.datasets.fetch_lfw_people.html). The direct Immich ML test selected the detection closest to the image center and discarded detections below 0.70. We used the directory name as the primary subject's label. We first compared every pair of selected faces at the original 0.50 distance threshold. Pairs with a missing detection were excluded.

| Pack | Portraits with a detection | Same-person pairs matched | Different-person pairs matched | Local model cache |
| --- | ---: | ---: | ---: | ---: |
| `antelopev2` | 395 / 400 | 1,716 / 1,756 (97.72%) | 0 / 76,059 | about 580 MiB |
| `buffalo_l` | 395 / 400 | 1,679 / 1,756 (95.62%) | 0 / 76,059 | about 416 MiB |

At the stricter **0.42** distance used in the release, `antelopev2` matched 1,632 of 1,756 same-person pairs (92.94%) and `buffalo_l` matched 1,471 (83.77%). Both matched zero of 76,059 different-person pairs in this small sample. The provided command produced identical counts twice.

Cache sizes are disk measurements. Processing requires additional RAM. The two sets of pair counts share many of the same photos. Pair matches alone do not measure clustering.

To repeat the direct comparison, use [the funneled archive](https://ndownloader.figshare.com/files/5976015) with SHA-256 `b47c8422c8cded889dc5a13418c4bc2abbda121092b3533a83306f90d900100a`. Run from `infra/immich` in a separate test environment. Set `LFW` to the absolute path of the extracted `lfw_funneled` directory. The dedicated project below exposes no ports and requires no Ente or Immich login. Its ML service may need a minute to start.

```sh
export DB_PASSWORD="$(openssl rand -hex 32)"
docker compose -p ente-face-evaluation up -d --wait immich-machine-learning
docker compose -p ente-face-evaluation run --rm --no-deps \
    -v "$LFW:/lfw:ro" -v "$PWD/compare-models.py:/compare.py:ro" \
    --entrypoint python immich-machine-learning /compare.py /lfw
docker compose -p ente-face-evaluation down
```

[The comparison script](compare-models.py) sorts the subject folders and JPEG filenames, then samples with Python's random seed 4920. It reports aggregate counts only.

### Avoiding false faces in food

We sampled 1,000 images with Python seed 4920 from the first validation shard of [ETH Zürich Food-101](https://huggingface.co/datasets/ethz/food101/tree/main/data), spanning 34 food classes. With `antelopev2`, eight detections met 0.55 confidence. Four met 0.60, one met 0.65 and **zero met 0.70**. Food-101 labels dishes and can include incidental people, so these are candidate counts. Raising confidence further to 0.80 reduced detections in the direct portrait test from 395 to 353 of 400. We kept 0.70.

### End-to-end grouping

In a first test at distance 0.50, we uploaded the same 400 portraits and 16 food and coffee photos to an isolated Ente account, then ran the real preview, external library, face detection, recognition, grouping and encrypted publication path. All 416 previews were indexed. Preview re-encoding changes some detector scores. Of 400 portraits, 395 had a detection and 392 received a group. None of the 16 food photos had a face detection.

Immich made 43 groups for the 40 primary identities. Three identities split across multiple groups. One additional group contained incidental faces outside the primary labels. Ente Plus proposed three reversible links, all within the correct primary identity. The resulting 40 primary groups contained no observed cross-identity merges. We verified that an Android correction survived another worker sync and appeared in the installed desktop Flatpak and the packaged web client. A second split from the browser remained visible on desktop after another sync.

A second upload used 1,100 more photos from 110 different subjects. With distance 0.50, Immich grouped the ten photos each of two siblings together. It also split three other identities. On the combined 1,500-photo sample, 20 different-person comparisons fell below 0.50. The closest was 0.427. Normalizing the two sibling group averages made them look even more alike, at distance 0.370. Based on these findings we tightened the Immich limit to 0.42 and required a stronger match between two established profiles.

### Results with the release settings

We tested fresh accounts and dedicated Immich databases with confidence 0.70 and distance 0.42. The first collection contained the 150 people used for tuning, with ten photos each. The second contained 200 other people, with five photos each. No identity appeared in both collections.

| Collection | Photos | Detected | Assigned | People with a profile | Split before links | Split after links | Mixed after links | Complete profiles after links |
| --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| Tuning | 1,500 | 1,482 | 1,469 | 150 / 150 | 11 | 0 | 0 | 129 / 150 |
| Validation | 1,000 | 987 | 970 | 199 / 200 | 13 | 0 | 0 | 175 / 200 |

We checked file IDs and profile membership in the packaged web client after encrypted sync against the database of the test Immich instance. For scoring we used the detection closest to the center of each portrait. A split means that the primary subject appeared in multiple groups. A mixed group contains more than one labeled primary subject. A complete profile has every labeled portrait for one subject in a single unmixed group. Incidental faces in the background were not labeled or scored. The amount of splitting can vary with import order and batch size.

On the tuning collection, Immich kept the two siblings separate. The worker published the first 1,000 photos before processing the remaining 500. The final index had 163 source groups and 12 reversible links. The client matched all 1,477 photo and group associations, including secondary faces. Of the 151 resulting profiles, 150 contained a labeled primary subject. Another sync made no edits.

In validation, the client received 213 source groups and 14 reversible links. Those links resolved all 13 split identities. The web client matched all 970 source assignments, and another sync made no edits. Of the 30 portraits without an assignment, 13 had no detection and 17 had a detection without a group. One of the 200 subjects never appeared in People. Zero observed mixed groups on these portraits does not guarantee that relatives or other similar faces will stay separate on a personal library.

## How grouping works

- [Immich](https://docs.immich.app/features/facial-recognition/) starts with minimum confidence 0.70, maximum recognition distance 0.42 and three matching faces to establish an identity. Some photos may stay unassigned. The worker does not turn every detection into a new profile.
- The [additional pass](../../rust/crates/photos/src/immich/consolidation.rs) scores an unnamed group against established profiles with at least three photos. It requires a normalized group-center distance of at most 0.42 for a one- or two-photo fragment, or 0.32 for two larger groups, and a lead of at least 0.065 over the next candidate. Groups sharing a photo are ineligible. Incomplete groups and invalid vectors are skipped.
- Suggested links are reversible. The worker leaves Immich's groups in place and sends an optional target ID inside the encrypted record. Raw face vectors stay on the worker host. The clients respect saved corrections and refuse conflicting links. Use the suggestions of a person on Android or **Review suggestions → Saved choices** on the web or desktop to undo a link.

For a new library, start with the defaults and inspect several recurring people before considering [Immich's tuning guide](https://docs.immich.app/guides/better-facial-clusters/). Losing the private Immich database or rebuilding groups under different IDs can make saved corrections inapplicable.

## Scene recognition

The worker describes photos with SigLIP 2 SO400M (`ViT-SO400M-16-SigLIP2-384__webli`), a far larger model than Ente's own MobileCLIP-S2, which has to fit on a phone. It takes about 7 CPU seconds per photo.

The first table uses 4,000 public test photos. The second uses 1,300 of them and includes Google's EmbeddingGemma 2 at 140 tokens per photo.

| | MobileCLIP-S2 | SigLIP 2 |
| --- | --- | --- |
| Photo is the first result for its caption | 54% | 63% |
| Photo is in the first ten results | 88% | 92% |
| Screenshots found, of 120 | 71 | 116 |
| Business cards found, of 100 | 90 | 100 |

| | MobileCLIP-S2 | SigLIP 2 | EmbeddingGemma 2 |
| --- | --- | --- | --- |
| Photo is the first result for a sentence | 72% | 76% | 81% |
| Single words (mean average precision) | 0.36 | 0.39 | 0.36 |

EmbeddingGemma 2 understands whole sentences best. It is no better than Ente's model at single words, and weaker than SigLIP 2 at receipts, business cards and telling near-duplicates apart, which Discover, memories and similar photos depend on. Immich 4.0.1 cannot run it either.

The app stores 511 numbers of one byte per photo, which fit Ente's existing index. Ente's built-in themes have a counterpart in the new model that selects about as many photos. See [the tools](../plus/scenes/README.md). Regular Ente apps cannot read these results and keep their own.
