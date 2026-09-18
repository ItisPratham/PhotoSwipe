#!/usr/bin/env python3
"""Convert the official PE-Core-S16-384 OpenCLIP checkpoint into two Core ML towers."""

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
    parser.add_argument("--revision", default="3249a38eb1c432ec19231c6fe1774acb6a4e4efe")
    parser.add_argument("--image-output", type=Path, default=Path("PhotoSwipe/Resources/PECoreS16Image.mlpackage"))
    parser.add_argument("--text-output", type=Path, default=Path("PhotoSwipe/Resources/PECoreS16Text.mlpackage"))
    parser.add_argument("--provenance", type=Path, default=Path("PhotoSwipe/Resources/pe-core-s16-provenance.json"))
    args = parser.parse_args()
    for output in (args.image_output, args.text_output, args.provenance):
        if output.exists():
            raise RuntimeError(f"refusing to overwrite {output}")

    import coremltools as ct
    from huggingface_hub import hf_hub_download
    import numpy as np
    import open_clip
    import torch

    repo = "timm/PE-Core-S-16-384"
    checkpoint = Path(hf_hub_download(repo, "open_clip_pytorch_model.bin", revision=args.revision))
    model, _, _ = open_clip.create_model_and_transforms(
        "PE-Core-S-16-384", pretrained=str(checkpoint), device="cpu"
    )
    model.eval()

    class ImageTower(torch.nn.Module):
        def __init__(self, clip):
            super().__init__(); self.clip = clip
        def forward(self, image):
            return self.clip.encode_image(image, normalize=True).float()

    class TextTower(torch.nn.Module):
        def __init__(self, clip):
            super().__init__(); self.clip = clip
        def forward(self, tokens):
            return self.clip.encode_text(tokens, normalize=True).float()

    generator = torch.Generator().manual_seed(384)
    images = [torch.rand(1, 3, 384, 384, generator=generator) for _ in range(3)]
    tokenizer = open_clip.get_tokenizer("PE-Core-S-16-384", context_length=32)
    tokenInputs = [tokenizer([text]).to(torch.int32) for text in (
        "beach at sunset", "café 東京 family", " ".join(["overlength"] * 100),
    )]
    towers = [
        (ImageTower(model).eval(), images, "image", args.image_output),
        (TextTower(model).eval(), tokenInputs, "tokens", args.text_output),
    ]
    parity = []
    with tempfile.TemporaryDirectory(prefix="pe-core-") as temporary:
        completed = []
        for tower, validation_inputs, name, output in towers:
            example = validation_inputs[0]
            traced = torch.jit.trace(tower, example, strict=True)
            converted = ct.convert(
                traced, convert_to="mlprogram", minimum_deployment_target=ct.target.iOS17,
                compute_precision=ct.precision.FLOAT16,
                inputs=[ct.TensorType(name=name, shape=tuple(example.shape), dtype=example.numpy().dtype)],
                outputs=[ct.TensorType(name="embedding", dtype=np.float32)],
            )
            temporary_package = Path(temporary) / output.name
            converted.save(str(temporary_package))
            compiled = ct.utils.compile_model(
                str(temporary_package), destination_path=str(Path(temporary) / f"{name}.mlmodelc")
            )
            compiled_model = ct.models.CompiledMLModel(compiled)
            for index, validation_input in enumerate(validation_inputs):
                with torch.no_grad(): reference = tower(validation_input).numpy().ravel()
                actual = compiled_model.predict({name: validation_input.numpy()})["embedding"].ravel()
                if not np.isfinite(reference).all() or not np.isfinite(actual).all():
                    raise RuntimeError(f"{name} parity {index} produced non-finite values")
                if np.linalg.norm(reference) == 0 or np.linalg.norm(actual) == 0:
                    raise RuntimeError(f"{name} parity {index} produced a zero embedding")
                cosine = float(np.dot(reference, actual) /
                               (np.linalg.norm(reference) * np.linalg.norm(actual)))
                norm_error = float(abs(np.linalg.norm(reference) - np.linalg.norm(actual)))
                if cosine < 0.999 or norm_error >= 0.01:
                    raise RuntimeError(
                        f"{name} parity {index} failed: cosine={cosine}, norm error={norm_error}"
                    )
                parity.append({"tower": name, "case": index, "cosine": cosine,
                               "normError": norm_error,
                               "maxAbsoluteError": float(np.max(np.abs(reference - actual)))})
            completed.append((temporary_package, output))
        for temporary_package, output in completed:
            output.parent.mkdir(parents=True, exist_ok=True)
            os.replace(temporary_package, output)

    provenance = {
        "model": "facebook/PE-Core-S16-384",
        "artifact": repo,
        "sourceCommit": args.revision,
        "checkpointSHA256": sha256(checkpoint),
        "embeddingDimension": 512,
        "imageSide": 384,
        "contextLength": 32,
        "preprocessing": "bilinear squash; RGB; (pixel/255 - 0.5) / 0.5",
        "preprocessingVersion": "squash384-rgb-half-bilinear-v1",
        "precision": "Float16 internals; Float32 I/O",
        "conversionParity": parity,
    }
    args.provenance.write_text(json.dumps(provenance, indent=2) + "\n")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
