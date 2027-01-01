"""Shrinks the text half of the scene model from 2.8 GB to what a phone can run.

    python quantize.py <directory of the model's textual/ files> <output directory>

Needs onnx, onnx_ir and onnxruntime. The weights become 4-bit numbers in
blocks of 32. They are in their own file, which a phone can map into memory
instead of copying it. The result already includes the projection, and only
depends on its inputs, so that anyone can repeat it.
"""
import hashlib
import json
from pathlib import Path
import sys

import numpy as np
import onnx
from onnx import helper, numpy_helper
from onnxruntime.quantization.matmul_nbits_quantizer import (
    DefaultWeightOnlyQuantConfig, MatMulNBitsQuantizer)

from common import projection

NAME = "siglip2-so400m-text-q4.onnx"


def prepare(model):
    graph = model.graph
    weights = {tensor.name: tensor for tensor in graph.initializer}
    nodes = []
    for node in graph.node:
        if node.op_type != "Gemm":
            nodes.append(node)
            continue
        # The quantizer only knows plain multiplications.
        options = {a.name: helper.get_attribute_value(a) for a in node.attribute}
        assert options.pop("transB") == 1 and not options.pop("transA", 0)
        assert all(value == 1 for value in options.values())
        value, weight, bias = node.input
        transposed = weight + ".T"
        if transposed not in weights:
            array = numpy_helper.to_array(weights[weight]).T.copy()
            weights[transposed] = numpy_helper.from_array(array, transposed)
            graph.initializer.append(weights[transposed])
        product = node.output[0] + ".product"
        nodes.append(helper.make_node("MatMul", [value, transposed], [product], node.name))
        nodes.append(helper.make_node("Add", [product, bias], node.output, node.name + ".bias"))
    output = graph.output[0].name
    for node in nodes:
        node.output[:] = ["full" if name == output else name for name in node.output]
    matrix = projection()
    graph.initializer.append(numpy_helper.from_array(matrix, "projection"))
    nodes.append(helper.make_node("MatMul", ["full", "projection"], [output], "projection"))
    del graph.node[:]
    graph.node.extend(nodes)
    used = {name for node in nodes for name in node.input}
    kept = [tensor for tensor in graph.initializer if tensor.name in used]
    del graph.initializer[:]
    graph.initializer.extend(kept)
    graph.output[0].type.tensor_type.shape.dim[1].dim_value = matrix.shape[1]


def words(tokenizer):
    """One piece of text in each line, in the order of the model's numbers."""
    model = json.loads(tokenizer.read_text(encoding="utf-8"))["model"]
    assert model["type"] == "BPE" and model["byte_fallback"]
    pieces = sorted(model["vocab"], key=model["vocab"].get)
    assert [model["vocab"][piece] for piece in pieces] == list(range(len(pieces)))
    return "".join(piece.replace("\\", "\\\\").replace("\n", "\\n") + "\n" for piece in pieces)


def main(source, target):
    source, target = Path(source), Path(target)
    target.mkdir(parents=True, exist_ok=True)
    model = onnx.load(source / "model.onnx")
    prepare(model)
    quantizer = MatMulNBitsQuantizer(
        model,
        algo_config=DefaultWeightOnlyQuantConfig(
            block_size=32, is_symmetric=True, accuracy_level=4, bits=4,
            op_types_to_quantize=("MatMul", "Gather"),
            quant_axes=(("MatMul", 0), ("Gather", 1))),
        nodes_to_exclude=["projection"])
    quantizer.process()
    model = quantizer.model.model
    model.producer_name = "ente-plus"
    for name in (NAME, NAME + ".data"):
        (target / name).unlink(missing_ok=True)
    onnx.save_model(model, target / NAME, save_as_external_data=True,
                    all_tensors_to_one_file=True, location=NAME + ".data", size_threshold=1024)
    (target / "siglip2-words.txt").write_text(words(source / "tokenizer.json"), encoding="utf-8")
    for path in sorted(target.iterdir()):
        digest = hashlib.sha256()
        with path.open("rb") as file:
            while chunk := file.read(1 << 22):
                digest.update(chunk)
        print(digest.hexdigest(), path.stat().st_size, path.name)


if __name__ == "__main__":
    main(*sys.argv[1:])
