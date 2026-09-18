#!/usr/bin/env python3
"""Convert fal/AuraFace-v1 glintr100.onnx into an fp16 Core ML tensor model."""

import argparse
import hashlib
import json
import os
from pathlib import Path
import tempfile


def sha256(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b""):
            digest.update(block)
    return digest.hexdigest()


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--revision", default="af6d057c9b0ec4071d4c49c80e3539258798b609")
    parser.add_argument("--output", type=Path, default=Path("PhotoSwipe/Resources/AuraFace.mlpackage"))
    parser.add_argument("--provenance", type=Path, default=Path("PhotoSwipe/Resources/auraface-provenance.json"))
    args = parser.parse_args()
    for output in (args.output, args.provenance):
        if output.exists(): raise RuntimeError(f"refusing to overwrite {output}")

    import coremltools as ct
    from huggingface_hub import hf_hub_download
    import numpy as np
    import onnx
    import onnxruntime as ort
    from onnx2torch import convert
    import torch

    checkpoint = Path(hf_hub_download("fal/AuraFace-v1", "glintr100.onnx", revision=args.revision))
    graph = onnx.load(str(checkpoint))
    operations = [node.op_type for node in graph.graph.node[:2]]
    baked = operations == ["Sub", "Mul"]
    onnx_model = convert(graph).eval()

    class AuraFace(torch.nn.Module):
        def __init__(self, model):
            super().__init__(); self.model = model
        def forward(self, normalized_rgb):
            value = normalized_rgb * 127.5 + 127.5 if baked else normalized_rgb
            return self.model(value).float()

    model = AuraFace(onnx_model).eval()
    torch.manual_seed(112)
    example = torch.rand(1, 3, 112, 112) * 2 - 1
    raw_example = example * 127.5 + 127.5 if baked else example
    onnx_reference = ort.InferenceSession(
        str(checkpoint), providers=["CPUExecutionProvider"]
    ).run(None, {graph.graph.input[0].name: raw_example.numpy()})[0]
    with torch.no_grad(): reference = model(example).numpy()
    np.testing.assert_allclose(reference, onnx_reference, rtol=1e-4, atol=1e-4)
    if reference.shape != (1, 512) or not np.isfinite(reference).all():
        raise RuntimeError("AuraFace reference output violates the 512-d contract")
    traced = torch.jit.trace(model, example, strict=True)
    converted = ct.convert(
        traced, convert_to="mlprogram", minimum_deployment_target=ct.target.iOS17,
        compute_precision=ct.precision.FLOAT16,
        inputs=[ct.TensorType(name="input", shape=tuple(example.shape), dtype=np.float32)],
        outputs=[ct.TensorType(name="embedding", dtype=np.float32)],
    )
    with tempfile.TemporaryDirectory(prefix="auraface-") as temporary:
        package = Path(temporary) / args.output.name
        converted.save(str(package))
        compiled = ct.utils.compile_model(
            str(package), destination_path=str(Path(temporary) / "AuraFace.mlmodelc")
        )
        prediction = ct.models.CompiledMLModel(compiled).predict({"input": example.numpy()})["embedding"]
        np.testing.assert_allclose(prediction, reference, rtol=3e-2, atol=3e-2)
        reference_flat = onnx_reference.ravel()
        prediction_flat = prediction.ravel()
        if not np.isfinite(reference_flat).all() or not np.isfinite(prediction_flat).all():
            raise RuntimeError("AuraFace parity produced non-finite values")
        if np.linalg.norm(reference_flat) == 0 or np.linalg.norm(prediction_flat) == 0:
            raise RuntimeError("AuraFace parity produced a zero embedding")
        cosine = float(np.dot(reference_flat, prediction_flat) /
                       (np.linalg.norm(reference_flat) * np.linalg.norm(prediction_flat)))
        max_error = float(np.max(np.abs(reference_flat - prediction_flat)))
        if cosine < 0.999 or max_error >= 0.03:
            raise RuntimeError(f"AuraFace Core ML parity failed: cosine={cosine}, max error={max_error}")
        args.output.parent.mkdir(parents=True, exist_ok=True)
        os.replace(package, args.output)
    args.provenance.write_text(json.dumps({
        "model": "fal/AuraFace-v1", "sourceCommit": args.revision,
        "checkpointSHA256": sha256(checkpoint), "preprocessingVersion": "rgb-arcface112-v1",
        "sourceGraphPreprocessing": "baked Sub/Mul" if baked else "external (pixel-127.5)/127.5; RGB",
        "precision": "Float16 internals; Float32 I/O",
        "conversionParity": {"onnxRuntimeCoreMLCosine": cosine, "maxAbsoluteError": max_error},
    }, indent=2) + "\n")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
