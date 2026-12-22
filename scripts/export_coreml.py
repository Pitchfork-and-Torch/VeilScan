"""Export the two deep detectors to Core ML for the iOS app.

    python scripts/export_coreml.py                  # write both .mlpackage folders
    python scripts/export_coreml.py --verify         # also compare Core ML with PyTorch (macOS)
    python scripts/export_coreml.py --check          # compare the committed packages, write nothing
    python scripts/export_coreml.py --precision float16 --out /tmp/fp16 --verify

Needs `coremltools` and PyTorch next to the normal VeilScan install (`pip install -e ".[train]" coremltools`).
Conversion runs on any OS. Core ML prediction exists on macOS only, so `--verify`
prints the Core ML numbers there and only the graph check elsewhere.

What is exported
    Input  `pixels`  float32 [1, 3, 128, 128], planar R, G, B, values 0...255.
    Output `logit`   float32 [1]. The detector score is sigmoid(logit), averaged
                     over the windows of `veilscan.detectors.deep.native_windows`.

The exported graph computes the same function as the PyTorch model for whole
number pixels. Two rewrites keep it inside what Core ML offers:

    * `round(x * 255) % 2` becomes `pixels - 2 * floor(pixels / 2)`.
    * FSNet's FFT based DCT and inverse DCT become multiplications by constant
      128 x 128 matrices built from the same definition. The forward matrix is
      divided by 32 and the inverse one multiplied by 32 so that half precision
      cannot overflow; the product is unchanged.

Nothing is trained or tuned here: the weights are the ones in `checkpoints/`.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import math
import platform
import shutil
import sys
from pathlib import Path

import numpy as np
import torch
import torch.nn as nn
import torch.nn.functional as F

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "src"))

from veilscan.detectors.deep import native_windows  # noqa: E402
from veilscan.models.fsnet import FSNetLite  # noqa: E402
from veilscan.models.residual_cnn import ResidualCNN  # noqa: E402

SIZE = 128
DCT_SCALE = 32.0
MODELS = {
    "residual_cnn": ("ResidualCNN", "Residual CNN deep detector (RGB plus LSB planes)."),
    "fsnet_lite": ("FSNetLite", "FSNet-lite deep detector (frequency gate, backbone, attention)."),
}


def dct_matrix(n: int) -> torch.Tensor:
    """Matrix of `veilscan.models.fsnet._dct_1d` along one axis, in float64."""
    k = torch.arange(n, dtype=torch.float64).view(n, 1)
    i = torch.arange(n, dtype=torch.float64).view(1, n)
    scale = 4.0 * torch.cos(math.pi * k / (2.0 * n)) ** 2
    return scale * torch.cos(math.pi * k * (2.0 * i + 1.0) / (2.0 * n))


def idct_matrix(n: int) -> torch.Tensor:
    """Matrix of one axis of `veilscan.models.fsnet.idct2`, in float64."""
    k = torch.arange(n, dtype=torch.float64).view(1, n)
    i = torch.arange(n, dtype=torch.float64).view(n, 1)
    weight = 1.0 / (2.0 * torch.cos(math.pi * k / (2.0 * n)).clamp_min(1e-6))
    # Real part of the length 2n inverse FFT of [y, flip(y)], first n outputs.
    basis = torch.cos(math.pi * i * k / n) + torch.cos(math.pi * i * (2.0 * n - 1.0 - k) / n)
    return basis * weight / (2.0 * n)


def lsb_planes(pixels: torch.Tensor) -> torch.Tensor:
    return pixels - 2.0 * torch.floor(pixels * 0.5)


class ResidualCNNExport(nn.Module):
    def __init__(self, model: ResidualCNN) -> None:
        super().__init__()
        self.m = model

    def forward(self, pixels: torch.Tensor) -> torch.Tensor:
        m = self.m
        x = pixels / 255.0
        z = m.hp_bn(m.hp(torch.cat([x, lsb_planes(pixels)], dim=1)))
        z = m.block(z)
        mean = z.mean(dim=(2, 3))
        var = (z * z).mean(dim=(2, 3)) - mean * mean
        std = torch.sqrt(var.clamp_min(1e-6))
        return m.head(torch.cat([mean, std], dim=1)).reshape(-1)


class FSNetLiteExport(nn.Module):
    def __init__(self, model: FSNetLite) -> None:
        super().__init__()
        self.m = model
        d = dct_matrix(SIZE) / DCT_SCALE
        e = idct_matrix(SIZE) * DCT_SCALE
        self.register_buffer("dct", d.float())
        self.register_buffer("dct_t", d.t().contiguous().float())
        self.register_buffer("idct", e.float())
        self.register_buffer("idct_t", e.t().contiguous().float())
        mask = torch.sigmoid(model.aspm.gate.detach())
        mask = F.interpolate(mask, size=(SIZE, SIZE), mode="bilinear", align_corners=False)
        self.register_buffer("mask", mask.contiguous())
        side = SIZE // 8
        yy = torch.linspace(0, side - 1, side).view(1, 1, side, 1)
        xx = torch.linspace(0, side - 1, side).view(1, 1, 1, side)
        basis = []
        for u, v in model.dmsa.uv.tolist():
            basis.append(
                torch.cos(math.pi * yy / side * (u + 0.5)) * torch.cos(math.pi * xx / side * (v + 0.5))
            )
        self.register_buffer("basis", torch.cat(basis, dim=0))

    def forward(self, pixels: torch.Tensor) -> torch.Tensor:
        m = self.m
        x = pixels / 255.0
        blur = F.avg_pool2d(x, 5, stride=1, padding=2)
        stem = torch.cat([x, lsb_planes(pixels), (x - blur) * 16.0], dim=1)

        freq = torch.matmul(torch.matmul(self.dct, stem), self.dct_t)
        residual = torch.matmul(torch.matmul(self.idct, freq * self.mask), self.idct_t)
        mx = F.max_pool2d(residual, 3, stride=1, padding=1)
        fused = torch.cat([stem, residual, mx], dim=1)
        z = F.leaky_relu(m.aspm.fuse_bn(m.aspm.fuse(fused)), 0.1)
        z = m.backbone(z)

        feats = []
        for i in range(self.basis.shape[0]):
            proj = z * self.basis[i : i + 1]
            avg = proj.mean(dim=(2, 3))
            top = proj.amax(dim=(2, 3))
            low = proj.amin(dim=(2, 3))
            feats.append((avg + top + low) / 3.0)
        desc = torch.stack(feats, dim=0).mean(dim=0)
        z = z * m.dmsa.mlp(desc).unsqueeze(-1).unsqueeze(-1)

        mean = z.mean(dim=(2, 3))
        var = (z * z).mean(dim=(2, 3)) - mean * mean
        std = torch.sqrt(var.clamp_min(1e-6))
        return m.head(torch.cat([mean, std], dim=1)).reshape(-1)


def sha256(path: Path) -> str:
    return hashlib.sha256(path.read_bytes()).hexdigest()


def load_models(ckpt_dir: Path) -> dict[str, tuple[nn.Module, nn.Module]]:
    manifest = json.loads((ckpt_dir / "manifest.json").read_text(encoding="utf-8"))
    expected = {row["name"]: row["sha256"] for row in manifest["models"]}
    out: dict[str, tuple[nn.Module, nn.Module]] = {}
    for name, cls, wrap in (
        ("residual_cnn", ResidualCNN, ResidualCNNExport),
        ("fsnet_lite", FSNetLite, FSNetLiteExport),
    ):
        path = ckpt_dir / f"{name}.pt"
        digest = sha256(path)
        if digest != expected[name]:
            raise SystemExit(f"{path} does not match checkpoints/manifest.json ({digest})")
        model = cls()
        model.load_state_dict(torch.load(path, map_location="cpu", weights_only=True))
        model.eval()
        out[name] = (model, wrap(model).eval())
    return out


def parity_windows() -> tuple[np.ndarray, list[str]]:
    """uint8 windows [n, 128, 128, 3] cut from the repository's own images."""
    from PIL import Image

    paths = [ROOT / "examples" / "specimen-hello.png"]
    for pattern in ("*.png", "*.jpg", "*.jpeg", "*.bmp", "*.gif", "*.webp", "*.tif"):
        paths += sorted((ROOT / "tests" / "vectors" / "decode").glob(pattern))
    windows: list[np.ndarray] = []
    labels: list[str] = []
    for path in paths:
        with Image.open(path) as im:
            rgb = np.asarray(im.convert("RGB"))
        name = path.relative_to(ROOT).as_posix()
        for i, win in enumerate(native_windows(rgb)):
            windows.append(np.ascontiguousarray(win))
            labels.append(f"{name}#{i}")
        if path.parent.name == "examples":
            # The specimen is large enough for a full grid as well.
            for y in range(0, rgb.shape[0] - SIZE + 1, SIZE):
                for x in range(0, rgb.shape[1] - SIZE + 1, SIZE):
                    windows.append(np.ascontiguousarray(rgb[y : y + SIZE, x : x + SIZE]))
                    labels.append(f"{name}@{x},{y}")
    rng = np.random.default_rng(3)
    windows.append(rng.integers(0, 256, (SIZE, SIZE, 3), dtype=np.uint8))
    labels.append("uniform noise")
    windows.append(np.zeros((SIZE, SIZE, 3), dtype=np.uint8))
    labels.append("black")
    windows.append(np.full((SIZE, SIZE, 3), 255, dtype=np.uint8))
    labels.append("white")
    ramp = np.tile(np.arange(SIZE, dtype=np.uint8)[None, :, None] * 2, (SIZE, 1, 3))
    windows.append(ramp)
    labels.append("ramp")
    return np.stack(windows), labels


def torch_logits(model: nn.Module, windows: np.ndarray) -> np.ndarray:
    """Logits the way `veilscan.detectors.deep._infer` feeds the model."""
    batch = torch.from_numpy(windows.astype(np.float32) / 255.0).permute(0, 3, 1, 2)
    with torch.no_grad():
        return model(batch).reshape(-1).double().numpy()


def wrapper_logits(wrapper: nn.Module, windows: np.ndarray) -> np.ndarray:
    pixels = torch.from_numpy(windows.astype(np.float32)).permute(0, 3, 1, 2)
    with torch.no_grad():
        return np.concatenate(
            [wrapper(pixels[i : i + 1]).reshape(-1).double().numpy() for i in range(pixels.shape[0])]
        )


def coreml_logits(package: Path, windows: np.ndarray) -> np.ndarray:
    import coremltools as ct

    model = ct.models.MLModel(str(package), compute_units=ct.ComputeUnit.CPU_ONLY)
    out = []
    for win in windows:
        pixels = win.astype(np.float32).transpose(2, 0, 1)[None]
        out.append(float(np.asarray(model.predict({"pixels": pixels})["logit"]).reshape(-1)[0]))
    return np.asarray(out, dtype=np.float64)


def sigmoid(x: np.ndarray) -> np.ndarray:
    return 1.0 / (1.0 + np.exp(-x))


def diff_stats(ref: np.ndarray, got: np.ndarray) -> dict[str, float]:
    logit = np.abs(ref - got)
    prob = np.abs(sigmoid(ref) - sigmoid(got))
    return {
        "max_abs_logit": float(logit.max()),
        "mean_abs_logit": float(logit.mean()),
        "max_abs_prob": float(prob.max()),
        "mean_abs_prob": float(prob.mean()),
    }


def convert(name: str, wrapper: nn.Module, out_dir: Path, precision: str, source_sha: str) -> Path:
    import coremltools as ct

    title, description = MODELS[name]
    example = torch.zeros(1, 3, SIZE, SIZE)
    if hasattr(torch.jit, "trace"):
        program = torch.jit.trace(wrapper, example, check_trace=False)
    else:
        program = torch.export.export(wrapper, (example,)).run_decompositions({})
    mlmodel = ct.convert(
        program,
        convert_to="mlprogram",
        inputs=[ct.TensorType(name="pixels", shape=(1, 3, SIZE, SIZE), dtype=np.float32)],
        outputs=[ct.TensorType(name="logit", dtype=np.float32)],
        compute_precision=ct.precision.FLOAT16 if precision == "float16" else ct.precision.FLOAT32,
        minimum_deployment_target=ct.target.iOS17,
    )
    mlmodel.short_description = description
    mlmodel.author = "Pitchfork-and-Torch"
    mlmodel.license = "LicenseRef-SourceAvailable-AllRightsReserved"
    mlmodel.version = "3.1.0"
    mlmodel.input_description["pixels"] = "One 128 x 128 window, planar R, G, B, values 0...255."
    mlmodel.output_description["logit"] = "Presence logit. The detector score is sigmoid(logit)."
    mlmodel.user_defined_metadata["veilscan.checkpoint"] = f"{name}.pt"
    mlmodel.user_defined_metadata["veilscan.checkpoint_sha256"] = source_sha
    mlmodel.user_defined_metadata["veilscan.precision"] = precision
    package = out_dir / f"{title}.mlpackage"
    if package.exists():
        shutil.rmtree(package)
    mlmodel.save(str(package))
    # Converter debug output; not part of the model and not listed in Manifest.json.
    for extra in package.glob("*debug_handle_mapping.json"):
        extra.unlink()
    for path in package.rglob("*"):
        path.chmod(0o755 if path.is_dir() else 0o644)
    return package


def package_checkpoint_sha(package: Path) -> str:
    import coremltools as ct

    model = ct.models.MLModel(str(package), skip_model_load=True)
    return str(model.user_defined_metadata.get("veilscan.checkpoint_sha256", ""))


def package_bytes(package: Path) -> int:
    return sum(p.stat().st_size for p in package.rglob("*") if p.is_file())


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    ap.add_argument("--checkpoints", default=str(ROOT / "checkpoints"))
    ap.add_argument("--out", default=str(ROOT / "ios" / "VeilScan" / "Models"))
    ap.add_argument("--precision", choices=("float32", "float16"), default="float32")
    ap.add_argument("--verify", action="store_true", help="compare with PyTorch after export")
    ap.add_argument("--check", action="store_true", help="compare the packages already in --out; write nothing")
    ap.add_argument("--tolerance", type=float, default=1e-3, help="largest allowed |logit| difference")
    ap.add_argument("--report", default="", help="write the parity numbers to this JSON file")
    args = ap.parse_args()

    ckpt_dir = Path(args.checkpoints)
    out_dir = Path(args.out)
    if not args.check:
        out_dir.mkdir(parents=True, exist_ok=True)
    models = load_models(ckpt_dir)
    windows, labels = parity_windows()
    report: dict[str, object] = {
        "precision": args.precision,
        "windows": len(labels),
        "torch": torch.__version__,
        "platform": platform.platform(),
        "models": {},
    }
    ok = True
    for name, (model, wrapper) in models.items():
        ref = torch_logits(model, windows)
        graph = diff_stats(ref, wrapper_logits(wrapper, windows))
        source_sha = sha256(ckpt_dir / f"{name}.pt")
        if args.check:
            package = out_dir / f"{MODELS[name][0]}.mlpackage"
            if not package.is_dir():
                raise SystemExit(f"{package} is missing; run this script without --check")
            if package_checkpoint_sha(package) != source_sha:
                raise SystemExit(f"{package} was exported from a different {name}.pt; export again")
        else:
            package = convert(name, wrapper, out_dir, args.precision, source_sha)
        row: dict[str, object] = {
            "package": package.name,
            "bytes": package_bytes(package),
            "export_graph_vs_pytorch": graph,
        }
        print(f"{name}: {'checked' if args.check else 'wrote'} {package} ({row['bytes']} bytes)")
        print(f"  export graph vs PyTorch   max |logit| {graph['max_abs_logit']:.3e}  max |p| {graph['max_abs_prob']:.3e}")
        if graph["max_abs_logit"] > args.tolerance:
            ok = False
        if args.verify or args.check:
            if sys.platform == "darwin":
                stats = diff_stats(ref, coreml_logits(package, windows))
                row["coreml_vs_pytorch"] = stats
                print(f"  Core ML vs PyTorch        max |logit| {stats['max_abs_logit']:.3e}  max |p| {stats['max_abs_prob']:.3e}")
                if stats["max_abs_logit"] > args.tolerance:
                    ok = False
            else:
                print("  Core ML prediction needs macOS; only the export graph was checked here")
        report["models"][name] = row  # type: ignore[index]
    report["within_tolerance"] = ok
    if args.report:
        Path(args.report).write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    print(f"windows: {len(labels)}  tolerance: {args.tolerance:g}  {'OK' if ok else 'FAILED'}")
    return 0 if ok else 1


if __name__ == "__main__":
    raise SystemExit(main())
