from __future__ import annotations

import argparse
import hashlib
import json
from pathlib import Path

import numpy as np

ROOT = Path(__file__).resolve().parents[1]


def sha256_file(path: Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as handle:
        for chunk in iter(lambda: handle.read(1024 * 1024), b""):
            digest.update(chunk)
    return digest.hexdigest()


def export_checkpoint(src: Path, dest: Path) -> None:
    from veilscan.torch_runtime import require_torch

    torch = require_torch()
    state = torch.load(src, map_location="cpu", weights_only=True)
    arrays = {name: tensor.detach().cpu().numpy() for name, tensor in state.items()}
    dest.parent.mkdir(parents=True, exist_ok=True)
    np.savez(dest, **arrays)


def update_manifest(ckpt_dir: Path) -> None:
    man_path = ckpt_dir / "manifest.json"
    payload = json.loads(man_path.read_text(encoding="utf-8"))
    for row in payload.get("models") or []:
        name = str(row.get("name") or "")
        npz_name = f"{name}.npz"
        npz_path = ckpt_dir / npz_name
        if not npz_path.is_file():
            continue
        row["npz"] = npz_name
        row["npz_sha256"] = sha256_file(npz_path)
    man_path.write_text(json.dumps(payload, indent=2) + "\n", encoding="utf-8")


def main() -> int:
    parser = argparse.ArgumentParser()
    parser.add_argument("--checkpoints", default=str(ROOT / "checkpoints"))
    args = parser.parse_args()
    ckpt_dir = Path(args.checkpoints)
    for name in ("residual_cnn", "fsnet_lite"):
        src = ckpt_dir / f"{name}.pt"
        dest = ckpt_dir / f"{name}.npz"
        if not src.is_file():
            raise SystemExit(f"missing {src}")
        export_checkpoint(src, dest)
        print(f"wrote {dest}")
    update_manifest(ckpt_dir)
    print(f"updated {ckpt_dir / 'manifest.json'}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
