#!/usr/bin/env python3
"""
Reproducible export script for converting MIT-licensed `ZhengPeng7/BiRefNet_lite`
into an FP16-compute / FP32-I/O CoreML `.mlpackage` for Floating-Char on macOS 14+.

Requirements (isolated venv recommended):
    python3.12 -m venv .venv-birefnet
    source .venv-birefnet/bin/activate
    pip install torch==2.5.1 torchvision coremltools==9.0 transformers safetensors huggingface_hub

Usage:
    python3 scripts/export-birefnet-coreml.py --out dist/BiRefNetLite-1024-FP16Compute-FP32IO.mlpackage

Note:
    Floating-Char downloads the verified pre-converted MIT artifact published at
    `metaclass/birefnet-lite-coreml` (commit 519543b900332b0fd834ab7a40a17099b2d2e7cb)
    whose source tooling is `https://github.com/miracle2k/birefnet-lite-coreml`.
    This script documents the exact contract expected by `BiRefNetMattingEngine`:
      - Input  `image`:       Float32 [1, 3, 1024, 1024] RGB in [0,1] ImageNet-normalized
                              mean=(0.485, 0.456, 0.406), std=(0.229, 0.224, 0.225)
      - Output `mask_logits`: Float32 [1, 1, 1024, 1024] logits (apply sigmoid for alpha)
"""

from __future__ import annotations

import argparse
from pathlib import Path
import sys

def main() -> int:
    parser = argparse.ArgumentParser(description="Export ZhengPeng7/BiRefNet_lite to CoreML .mlpackage")
    parser.add_argument(
        "--repo-id",
        default="ZhengPeng7/BiRefNet_lite",
        help="HuggingFace model repository ID (MIT license)",
    )
    parser.add_argument(
        "--revision",
        default="7838f1c3472f827cd8ce13ab5ccc2ce48077360f",
        help="Pinned upstream HuggingFace commit SHA",
    )
    parser.add_argument(
        "--resolution",
        type=int,
        default=1024,
        help="Static square input/output resolution (default: 1024)",
    )
    parser.add_argument(
        "--out",
        type=Path,
        default=Path("BiRefNetLite-1024-FP16Compute-FP32IO.mlpackage"),
        help="Output .mlpackage path",
    )
    args = parser.parse_args()

    try:
        import coremltools as ct
        import torch
        import torch.nn as nn
        from transformers import AutoModelForImageSegmentation
    except ImportError as exc:
        print(f"Missing dependency: {exc}", file=sys.stderr)
        print("See module docstring for exact pip requirements.", file=sys.stderr)
        return 1

    # NOTE: CoreML does not support torchvision.ops.deform_conv2d directly or rank > 5 tensors.
    # For full parity with the pinned SHA-256 artifact, use the upstream reproducible converter:
    #   https://github.com/miracle2k/birefnet-lite-coreml (commit 21bfc6879308f3b1efe5e356c4fa750a06ad1b7d)
    # which rewrites ASPPDeformable with grid_sample and Swin window ops to rank <= 5.
    print(f"Loading {args.repo_id}@{args.revision} ...")
    model = AutoModelForImageSegmentation.from_pretrained(
        args.repo_id,
        revision=args.revision,
        trust_remote_code=True,
    )
    model.eval()

    class LogitWrapper(nn.Module):
        def __init__(self, inner: nn.Module) -> None:
            super().__init__()
            self.inner = inner

        def forward(self, image: torch.Tensor) -> torch.Tensor:
            out = self.inner(image)
            return out[-1] if isinstance(out, (list, tuple)) else out

    wrapped = LogitWrapper(model).eval()
    example = torch.zeros(1, 3, args.resolution, args.resolution, dtype=torch.float32)

    print("Tracing model ...")
    with torch.no_grad():
        traced = torch.jit.trace(wrapped, example)

    print("Converting to CoreML ML Program (FP16 compute, FP32 I/O) ...")
    mlmodel = ct.convert(
        traced,
        convert_to="mlprogram",
        minimum_deployment_target=ct.target.macOS14,
        compute_precision=ct.precision.FLOAT16,
        inputs=[ct.TensorType(name="image", shape=example.shape, dtype=float)],
        outputs=[ct.TensorType(name="mask_logits", dtype=float)],
    )
    mlmodel.author = "ZhengPeng7 (BiRefNet_lite, MIT)"
    mlmodel.license = "MIT"
    mlmodel.short_description = "BiRefNet-Lite 1024 foreground segmentation (FP16 compute, FP32 I/O)."

    args.out.parent.mkdir(parents=True, exist_ok=True)
    mlmodel.save(str(args.out))
    print(f"Saved {args.out}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
