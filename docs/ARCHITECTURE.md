# VeilScan architecture

## Layout

```
veilscan/
  src/veilscan/          importable package
    api.py               analyze() / analyze_path()
    types.py             DetectionResult, EnsembleResult
    registry.py          plugin discovery
    engine.py            tiered run + tiling
    ensemble.py          weighted fusion + uncertainty
    dsp.py               DCT / Haar / FFT / color / residuals
    image_io.py
    cli.py               typer entry
    config.py
    viz.py
    detectors/           one class per plugin, auto-registered
    generators/          eval-only embedders
    models/              FSNet-lite, residual CNN, WMD net, AE
    eval/                metrics, attacks, harness
  configs/default.yaml
  tests/
  examples/
  scripts/
  docs/
```

## Detector contract

Every detector subclasses `BaseDetector` and implements:

```
analyze(image: HxWxC uint8 RGB, context: AnalyzeContext) -> DetectionResult
```

`DetectionResult` fields:

- `detector`: stable slug
- `score`: [0, 1], higher => more likely watermarked
- `confidence`: [0, 1], how much to trust this score
- `heatmap`: optional HxW float
- `explanation`: one-paragraph human text
- `extras`: JSON-safe dict
- `skipped`: if true, ensemble weight is 0

`AnalyzeContext` carries config, device, optional clean reference images,
and whether deep checkpoints exist.

New detector: drop a module in `detectors/`, decorate with `@register`, done.

## Tiers

| Tier | Default members | When |
|------|-----------------|------|
| fast | chi-square, RS, SPA, bit-plane, histogram, patchwork, cheap DFT/DCT | always |
| frequency | DWT, hybrid, tree-ring spectral, Fourier-Mellin, block multi-scale | `--tier frequency` or `all` |
| residual | SRM-lite, color-space, reconstruction | `frequency` / `all` |
| deep | residual CNN, FSNet-lite | checkpoint on disk |
| blackbox | WMD | `--reference-dir` |
| foundation | patch-PCA / AE residual | `all` |

`veilscan scan` default tier is `all` but inactive modules skip themselves.

## Fusion

1. Drop skipped / zero-confidence results.
2. Mix score = `0.20*full_mean + 0.20*ok_mean + 0.20*top_mean + 0.40*peak`
   over `peak_ok` heads (chi-square, RS, bitplane, DCT, DWT, hybrid,
   tree-ring spectral, ResidualCNN, FSNet-lite). YAML weights still scale
   each head. Patchwork weight is 0 (unsupported on camera stills).
3. `jpeg_like` is true when the file is a JPEG container (`FF D8`) **or**
   8x8 blockiness >= 1.10. PNG / BMP / TIFF stay on pixel blockiness so
   a clean raster does not take the FSNet blend. When `jpeg_like` and
   FSNet ran, `score = (1-w)*mix + w*fsnet` where `w` is
   `jpeg_freq_weight` from JPEG quality (0.25 at Q90+, ~0.5 at Q70, 0.70
   at Q50). Schema 5 adds `jpeg_freq_weight`. Schema 4 fields stay.
4. `present = score >= threshold` from the generator operating point
   (`op-v0.4.0-locked-n50` ~0.67), not a hardcoded 0.55. Camera stills
   get a sidecar cut (~0.758) and do not replace default `present`.
5. Fusion mode stays `legacy`. `specialist_or` is measured, not default
   (nested OR FPR 0.20 vs legacy 0.12 on the v1.0 camera slice).
6. `uncertainty` = std of peak_ok scores. `confidence` =
   `clip(1 - uncertainty, 0, 1) * coverage`.
7. Combined heatmap: mean of resized per-detector maps.

## Image pipeline

Load (Pillow/OpenCV) -> RGB uint8 -> optional EXIF ignore (pixels only) ->
if `max(H,W) > tile_size`, overlapping tiles, per-tile detect, stitch heatmaps
by overlap-average, fuse tile scores by max (a mark in one tile is enough).
Deep heads (ResidualCNN, FSNet-lite) do not area-resize a large plate to
128 in one shot. They mean-score native 128 windows (four corners + center).
Exact 128 is one window. Smaller stills still area-resize. v1.6 256px TPR
collapsed because the whole plate was downscaled first.

## Generators (eval only)

LSB, DCT mid-band, Haar-HH, SVD, Patchwork, spread-spectrum, tree-ring-approx,
hidden-approx (fixed high-pass kernel). Not a steganography product.

## Deep training

`scripts/train_lite.py` builds synthetic pairs from generators and trains
`ResidualCNN` / `FSNetLite` / WMD. Checkpoints land in `checkpoints/`.
Scan reads `checkpoints/*.npz`. Until those files exist, deep detectors skip. Training still writes `checkpoints/*.pt`.

## Evaluation

- Metrics: AUC, TPR at FPR 0.001 / 0.01 / 0.05, F1, PR-AUC, heatmap IoU if GT.
- Attacks: JPEG, resize, crop, noise, blur, jitter.
- Protocol helper: leave-one-family-out over generators.

Living numbers: `docs/RESULTS_v1.7.md`. BSDS 128px camera OP: `docs/RESULTS_v1.4.md`.
Generator lock: `docs/RESULTS_v0.5.md`.
Historical maps: `docs/UPGRADE_PLAN.md`, `docs/NEXT_MASSIVE_UPGRADE.md`.

## Decode (v0.3+)

`veilscan.decode` is a separate walk from the presence ensemble. Container
comments first, then sequential LSB, then row scanlines and tile hotspots.
`veilscan inspect` runs scan then decode into one JSON and stamps the HUD.
JSON: `found`, `family` (`container` | `lsb` | `qr` | `jsteg` | `none`),
`text`, `layout`, `confidence`, optional `bbox`.

Eval planter: `veilscan embed-text` (not a hiding product).

## Hunt (v3.0)

`veilscan.hunt` is a third walk, separate from presence and from keyless
decode. Contract: `docs/NEXT_MASSIVE_UPGRADE.md`. Numbers:
`docs/RESULTS_v3.0.md`.

```
src/veilscan/hunt/
  pipeline.py        hunt_bytes / hunt_path: sniff, budget, run the passes
  passes/            the registry and the pass modules
    core.py          container text, carve, tar, strings, raw flag harvest
    structure.py     EXIF text, PNG structure, JPEG and BMP height, frames
    extract.py       PDF, audio, JSteg, PATH adapters
    pixels.py        palette LSB, zsteg-class walks, QR, bit-plane sheet
  context.py         HuntContext: emit, ladder, child, child_pixels, pixels
  budget.py          HuntBudget, bounded_inflate, the active-budget variable
  tiers.py           which findings are a standard part of a format
  transforms.py      decode ladder
  archives.py        zip, gzip, bzip2, xz, tar in memory
  case.py            folder hunt, case.json schema 2
  gym.py             eval-only plants and the required-row score
  negatives.py       clean files that must stay empty
  mutation.py        damaged copies of gym files
configs/hunt.yaml    every cap
docs/schema/         findings.v3.json, case.v2.json
```

**Pass.** A function registered with `@hunt_pass(name, kinds, order,
pixel=False)`. It reads one feature of a carrier and reports through the
context. Passes run in `order`. A pass that raises is recorded as a skip and
the next pass runs. A `pixel` pass reads decoded pixels only, so it also runs
on a later frame or on rows a structure pass rebuilt.

**Context.** `emit` adds a finding and, for text, runs the decode ladder on
it. `child` hunts extracted bytes as a new file one level down.
`child_pixels` runs the pixel passes on an array. Both record `parent`, and
`chain` is the path from the input file to the finding.

**Budget.** One `HuntBudget` per input file, shared by every nested hunt.
Each cap that stops work calls `budget.skip(what, why)`. The result then has
`complete = false` and the row in `budget.skipped`. The wall clock is checked
between passes and inside long loops, so a hunt ends within the budget plus
one pass.

**Tier.** A finding is a `hit` (extracted or anomalous content) or `info` (a
standard part of the format: a JFIF header, an ICC profile, a camera EXIF
tag, an ordinary PDF Info dictionary). `status` is `flags`, `findings`, or
`empty`, and counts hits only. A finding that carries a flag is always a hit.

**Adding a reader.** Write the pass, plant its technique in `gym.py` with a
check that the flag text is not in the file bytes, and add the clean shape
that must stay empty to `negatives.py`. `tests/test_hunt_proof.py` then holds
both: required TPR 1.0 and no false hit.

**Proof.** `scripts/bench_hunt.py` measures the bars in plan section 6 and
exits 1 on a miss. `scripts/run_blind_set.py` runs a blind external set once
and refuses to overwrite its result.

## Non-goals

- Matching a closed SynthID verifier
- Diffusion inversion backend
- Watermark removal
- Mandatory GPU / DINOv2 download
- Universal payload decode (encrypted / neural / vendor)
