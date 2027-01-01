# Scene model tools

These scripts connect Ente's photo features to SigLIP 2 SO400M, the model which the [People worker](../../immich/README.md) uses to describe photos. Run them again only for another model or after Ente adds a built-in theme.

- `themes.py` writes `rust/crates/photos/src/scenes/themes.bin`, the counterpart of each text embedding built into Ente. `themes.json` holds the texts and, for both models, how similar a photo has to be.
- `quantize.py SOURCE TARGET` makes the files for typed search on a phone from the `textual` folder of [Immich's copy of the model](https://huggingface.co/immich-app/ViT-SO400M-16-SigLIP2-384__webli). Upload them to the release named in `rust/crates/ml/src/assets.rs` and update the checksums there.

Both need Python with `numpy`, `onnx`, `onnx_ir`, `onnxruntime` and `tokenizers`.
