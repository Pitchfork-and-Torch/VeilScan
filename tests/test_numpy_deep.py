from __future__ import annotations

import os
import subprocess
import sys
from pathlib import Path

import numpy as np
import pytest

from veilscan.api import analyze, analyze_path
from veilscan.generators import synthetic_cover
from veilscan.models.numpy_infer import fsnet_lite_logits, load_npz, residual_cnn_logits, sigmoid

ROOT = Path(__file__).resolve().parents[1]
CKPT = ROOT / "checkpoints"


def _nchw_from_rgb(rgb: np.ndarray) -> np.ndarray:
    x = rgb.astype(np.float32) / 255.0
    return np.transpose(x, (2, 0, 1))[None, ...]


def _images() -> list[np.ndarray]:
    rng = np.random.default_rng(20261221)
    zeros = np.zeros((128, 128, 3), dtype=np.uint8)
    ones = np.full((128, 128, 3), 255, dtype=np.uint8)
    noise = rng.integers(0, 256, size=(128, 128, 3), dtype=np.uint8)
    photo = synthetic_cover(128, 128, rng, style="photo")
    return [zeros, ones, noise, photo]


def test_npz_checkpoints_exist_and_match_manifest() -> None:
    import hashlib
    import json

    man = json.loads((CKPT / "manifest.json").read_text(encoding="utf-8"))
    by_name = {row["name"]: row for row in man["models"]}
    for name in ("residual_cnn", "fsnet_lite"):
        path = CKPT / f"{name}.npz"
        assert path.is_file()
        digest = hashlib.sha256(path.read_bytes()).hexdigest()
        assert digest == by_name[name]["npz_sha256"]
        assert (CKPT / f"{name}.pt").is_file()


def test_numpy_matches_torch_when_available() -> None:
    torch = pytest.importorskip("torch")
    from veilscan.models.fsnet import FSNetLite
    from veilscan.models.residual_cnn import ResidualCNN

    residual = ResidualCNN()
    residual.load_state_dict(torch.load(CKPT / "residual_cnn.pt", map_location="cpu", weights_only=True))
    residual.eval()
    fsnet = FSNetLite()
    fsnet.load_state_dict(torch.load(CKPT / "fsnet_lite.pt", map_location="cpu", weights_only=True))
    fsnet.eval()
    rw = load_npz(CKPT / "residual_cnn.npz")
    fw = load_npz(CKPT / "fsnet_lite.npz")
    for rgb in _images():
        batch = _nchw_from_rgb(rgb)
        xt = torch.from_numpy(np.ascontiguousarray(batch))
        with torch.no_grad():
            r_logit = residual(xt).detach().cpu().numpy().reshape(-1)
            f_logit = fsnet(xt).detach().cpu().numpy().reshape(-1)
            r_prob = torch.sigmoid(torch.from_numpy(r_logit)).numpy()
            f_prob = torch.sigmoid(torch.from_numpy(f_logit)).numpy()
        n_r = residual_cnn_logits(rw, batch)
        n_f = fsnet_lite_logits(fw, batch)
        assert float(np.max(np.abs(n_r - r_logit))) < 1e-4
        assert float(np.max(np.abs(n_f - f_logit))) < 1e-4
        assert float(np.max(np.abs(sigmoid(n_r) - r_prob))) < 1e-4
        assert float(np.max(np.abs(sigmoid(n_f) - f_prob))) < 1e-4


def test_scan_runs_deep_detectors_without_importing_torch() -> None:
    rgb = synthetic_cover(128, 128, np.random.default_rng(3), style="photo")
    result = analyze(rgb, detectors=["residual_cnn", "fsnet_lite"])
    names = {row.detector for row in result.detectors}
    assert names == {"residual_cnn", "fsnet_lite"}
    assert all(not row.skipped for row in result.detectors)


def test_scan_and_batch_without_torch_installed(tmp_path: Path) -> None:
    from PIL import Image

    image = tmp_path / "cover.png"
    folder = tmp_path / "batch"
    folder.mkdir()
    rgb = synthetic_cover(96, 80, np.random.default_rng(4), style="photo")
    Image.fromarray(rgb).save(image)
    Image.fromarray(rgb).save(folder / "a.png")
    Image.fromarray(rgb).save(folder / "b.png")
    blocker = tmp_path / "block_torch.py"
    blocker.write_text(
        "import sys\n"
        "class _Block:\n"
        "    def find_spec(self, name, path, target=None):\n"
        "        if name == 'torch' or name.startswith('torch.'):\n"
        "            raise ImportError('torch blocked')\n"
        "        return None\n"
        "sys.meta_path.insert(0, _Block())\n",
        encoding="utf-8",
    )
    env = os.environ.copy()
    env["PYTHONPATH"] = str(ROOT / "src") + os.pathsep + env.get("PYTHONPATH", "")
    scan = subprocess.run(
        [
            sys.executable,
            "-c",
            "import runpy, sys; runpy.run_path(sys.argv[1]); "
            "from veilscan.api import analyze_path; "
            "r = analyze_path(sys.argv[2], detectors=['residual_cnn','fsnet_lite']); "
            "assert all(not d.skipped for d in r.detectors); "
            "assert 'torch' not in sys.modules; "
            "print('scan-ok')",
            str(blocker),
            str(image),
        ],
        cwd=str(ROOT),
        env=env,
        capture_output=True,
        text=True,
        check=False,
    )
    assert scan.returncode == 0, scan.stdout + scan.stderr
    assert "scan-ok" in scan.stdout
    batch = subprocess.run(
        [
            sys.executable,
            "-c",
            "import runpy, sys; runpy.run_path(sys.argv[1]); "
            "from veilscan.api import analyze_path; "
            "from veilscan.decode import decode_path; "
            "from veilscan.hunt import hunt_path; "
            "from veilscan.image_io import iter_images; "
            "rows = [analyze_path(p) for p in iter_images(sys.argv[2])]; "
            "assert len(rows) == 2; "
            "assert all(any(d.detector=='residual_cnn' and not d.skipped for d in r.detectors) for r in rows); "
            "decode_path(sys.argv[2] + '/a.png'); "
            "hunt_path(sys.argv[2] + '/a.png'); "
            "assert 'torch' not in sys.modules; "
            "print('batch-ok')",
            str(blocker),
            str(folder),
        ],
        cwd=str(ROOT),
        env=env,
        capture_output=True,
        text=True,
        check=False,
    )
    assert batch.returncode == 0, batch.stdout + batch.stderr
    assert "batch-ok" in batch.stdout


def test_cli_scan_does_not_need_torch(tmp_path: Path) -> None:
    from PIL import Image
    from typer.testing import CliRunner

    from veilscan.cli import app

    path = tmp_path / "cover.png"
    Image.fromarray(synthetic_cover(64, 64, np.random.default_rng(5))).save(path)
    result = CliRunner().invoke(app, ["scan", str(path), "--json"])
    assert result.exit_code == 0, result.output
    loaded = analyze_path(path, detectors=["residual_cnn", "fsnet_lite"])
    assert all(not row.skipped for row in loaded.detectors)
