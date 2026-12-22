# VeilScan

Local, algorithm-agnostic **invisible watermark presence detector**, **keyless plaintext** reader, and **forensic hunt** extractor.

`scan` answers: *does this image contain an invisible watermark?*
`decode` answers, when the payload is sequential LSB / PNG text / JPEG comments: *what does the text say?*
`hunt` extracts container text, trailing/embedded files, archive members, encoded text, WAV LSB, LIST/INFO, bext, and iXML text, spectrogram payloads, MP3/FLAC metadata, PDF hidden channels, and FLAG{} from authorized files. Every hunt runs under a work budget and says what it skipped.
`case` hunts a folder, choosing files by content, and writes one `case.json` with a row for every file.

It does not strip a mark. It does not break SynthID, Digimarc, encrypted stego, or neural watermarks.

Live site: https://veilscan.jonbailey.xyz/  
GitHub (public, source-available): https://github.com/Pitchfork-and-Torch/VeilScan  
App Store (iPhone & iPad): https://apps.apple.com/app/veilscan-hidden-text-marks/id6849998770

v3.0.0 bounds and speeds up `hunt`, and tests it on files it had never seen. A 12 MP PNG takes 4.4 s (it took 334 s). A crafted 1.5 KB JPEG that declares a huge frame takes 0.04 s (it took 240 s). Every cap is in `configs/hunt.yaml`, and a cap that stops work is named in the result with `complete = false`. Findings have a tier: a clean standard JFIF JPEG now reports `empty`, because a JFIF header is `info`, not a hit. Hunt undoes common encodings (base64, hex, rot13, XOR, and more), opens zip, gzip, bzip2, xz, and tar to depth 3, reads PNG, JPEG, and BMP rows past the declared height, later frames, EXIF XP tags, diagonal LSB, and white PDF text. `case` picks files by content and never drops one without a row. Gym: 75 required rows at TPR 1.0, and 0 hits in 224 clean files. Blind set: 15 challenge files from ended public competitions, run once on a frozen commit, 2 of 15 found at default depth. That number is small and it is the honest one: most of those files hide the flag in drawn pixels, audio codes, or outside knowledge, which hunt does not read. Tables and every miss: `docs/RESULTS_v3.0.md`.

v2.9.1 MP3 hunt reads an ID3v2.3 tag when the extended-header flag is set, and it reads text frames whose id contains a digit, such as TIT2. A title frame no longer hides a later comment. v2.9.0 WAV hunt reads RIFF iXML notes (UTF-8 or UTF-16). It does not expand XML entities. A non-PCM WAVE still yields that note. v2.8.0 WAV hunt reads RIFF LIST/INFO text, including UTF-16 comments, and the Broadcast Wave bext description. A non-PCM WAVE still yields that text. Sample LSB and the spectrogram still require PCM 8/16 mono or stereo. v2.7.0 PDF hunt expands object streams and xref streams. A free xref entry is not the current Info. It does not decrypt or dump ordinary visible page text. v2.6.0 hunts MP3 and FLAC: ID3 text, FLAC Vorbis comments, and PCM walks when the `audio` extra is installed. Spectrogram letter OCR runs when `tesseract` is on PATH. A normal MP3 encode does not keep sample LSB. v2.5.0 PDF hunt stays: info, JavaScript, URI and Launch actions, embedded files, rendering-mode-3 text, comments, bytes after %%EOF, superseded revisions, and one-level image or file recursion. It does not dump ordinary visible page text. v2.4.0 WAV PCM LSB, spectrogram still, tone bytes, QR, nested hunt, and `veilscan case` stay. v2.3.1 DCT-pair inspect and PNG zTXt/iTXt decode stay. Presence OP is unchanged: generator `present` ~0.67, BSDS camera sidecar `op-v1.4.0-camera-locked-n50` ~0.756. JPEG50 leftover stays parked. Do not retrain FSNet.

## Synthetic numbers

`py -3 -m veilscan selftest` is a fast n=6 @ 128px smoke, not an operating point.

`py -3 -m veilscan bench --n 50 --styles photo --attacks identity,jpeg_70 --write-operating-point` writes `docs/bench/latest.json` from `configs/bench_protocol.yaml`. That corpus is **generator-photo**, not ImageNet, not UniFreq-100K. Locked `op-v0.4.0-locked-n50`: ensemble threshold ~0.67 (FPR 0.05 on that slice). Camera sidecar `op-v1.4.0-camera-locked-n50`: ~0.756. DIV2K confirmation `op-v1.6.0-camera-div2k-locked-n50`: ~0.796 (PNG pack, generator FPR 0.59 at 0.67). Native 128 windows restore 256px identity DCT TPR 0.06 -> 1.00 (FPR 0.02 at 0.67). JPEG blend weight follows Q-table quality. `--policy generator|camera|both`. Numbers: `docs/RESULTS_v1.7.md`, `docs/RESULTS_v1.8.md`.

Complementary split (do not mix):

- ResidualCNN trains on LSB-plane cues. Do not strip bit planes.
- FSNet-lite must **not** see `--families lsb` (the training run exits 2 unless `--force`).

## Install

From the repository directory:

```powershell
py -3 -m pip install -e .
py -3 -m pytest
```

Optional extras: `pip install -e ".[dev,audio]"`. `audio` is miniaudio. `tesseract` on PATH is the spectrogram letter reader.

## Quick start

```powershell
py -3 -m veilscan list-detectors
py -3 -m veilscan scan path\to\image.png
py -3 -m veilscan scan path\to\image.png --json --heatmap out_overlay.png
py -3 -m veilscan batch path\to\folder --json
py -3 -m veilscan decode path\to\image.png
# writes path-veilscan-report.png (HUD overlay + executive brief) next to the file
py -3 -m veilscan hunt path\to\image.png --json --out hunt-out
# hunt-out/report.png  hunt-out/findings.json  (schema 3: flags, status, hit_count, complete, budget)
py -3 -m veilscan hunt path\to\image.png --flag-re "bcactf\{[^}]+\}"
py -3 -m veilscan hunt path\to\untrusted.bin --budget-ms 5000
py -3 -m veilscan hunt path\to\image.png --deep --out hunt-out
py -3 -m veilscan hunt path\to\clip.wav --out hunt-out
# hunt-out/spectrogram.png is a magnitude still. Letter OCR runs when tesseract is on PATH.
py -3 -m veilscan hunt path\to\clip.mp3 --out hunt-out
py -3 -m veilscan hunt path\to\clip.flac --out hunt-out
py -3 -m veilscan hunt path\to\image.jpg --wordlist wordlist.txt --out hunt-out
py -3 -m veilscan case path\to\folder --json --out case-out
# case-out/case.json  (schema 2: flags, complete, one row per file)
py -3 -m veilscan case path\to\folder --workers 4 --out case-out
py -3 -m veilscan gym
py -3 -m veilscan gym --negatives
py -3 scripts\bench_hunt.py
py -3 -m veilscan doctor
py -3 -m veilscan inspect path\to\image.jpg --policy both
py -3 -m veilscan selftest
py -3 -m veilscan selftest --per-detector
py -3 -m veilscan bench --n 50 --styles photo --attacks identity,jpeg_70 --write-operating-point
py -3 scripts\fetch_camera_covers.py --dry-run
py -3 scripts\fetch_camera_covers.py
py -3 scripts\fetch_camera_covers.py --manifest configs\camera_train_covers.manifest.json --out data\covers\camera-train
py -3 scripts\train_lite.py --only fsnet_lite --steps 250 --lr 0.0003 --families dct,spread,dwt,tree_ring --jpeg-prob 0.75 --jpeg-attacks jpeg_50,jpeg_50,jpeg_70,jpeg_90 --covers data\covers\camera-train --cover-mix 0.35 --out checkpoints\candidates
py -3 scripts\probe_fsnet.py --covers data\covers\camera --ckpt-a checkpoints\fsnet_lite.pt --ckpt-b checkpoints\candidates\fsnet_lite.pt
py -3 -m veilscan bench --covers data\covers\camera --n 50 --attacks identity,jpeg_70 --write-operating-point
py -3 scripts\fetch_camera_covers.py --manifest configs\camera_div2k_covers.manifest.json --out data\covers\camera-div2k
py -3 -m veilscan bench --covers data\covers\camera-div2k --corpus-id camera-div2k --n 50 --attacks identity,jpeg_70 --write-operating-point
py -3 -m veilscan loao --n 3
```

Python:

```python
from veilscan import analyze_path, decode_path
r = analyze_path("path/to/image.png")
print(r.present, r.score, r.explanation)
d = decode_path("path/to/image.png")
print(d.found, d.family, d.text)
```

## What it implements

| Pipeline | Plugins |
|----------|---------|
| Spatial | chi-square, RS, sample pairs, bit-plane entropy, histogram comb, patchwork-style pairs |
| Frequency | block DCT, DFT 1/f residual, Haar DWT, DWT-DCT-SVD hybrid, Tree-Ring circular FFT, Fourier-Mellin, multi-scale blocks |
| Residual | SRM-lite KV + co-occurrence, YCbCr/HSV, denoising reconstruction, higher-order / bispectrum proxy |
| Deep | ResidualCNN, FSNet-lite (ASPM + DMSA). **Skipped if `checkpoints/*.npz` missing.** |
| Black-box | WMD offset learning. **Skipped without `--reference-dir`.** |
| Foundation | patch-PCA residual (no mandatory DINOv2 download) |

Research notes: `docs/RESEARCH.md`. Architecture: `docs/ARCHITECTURE.md`. Limits: `docs/LIMITATIONS.md`. Ethics: `docs/ETHICS.md`.

## Train the tiny nets (optional)

```powershell
py -3 scripts\train_lite.py --only residual_cnn --steps 80
py -3 scripts\train_lite.py --only fsnet_lite --families dct,dwt,spread,tree_ring --steps 80
```

Needs PyTorch (`pip install -e ".[train]"`). CUDA is faster; CPU works. Checkpoints already live in this tree as `.pt` for training and `.npz` for scan. Passing `lsb` to the FSNet training run exits 2. Scan, batch, decode, hunt, and case do not import PyTorch.

## Eval watermarks

`veilscan embed`, `veilscan embed-text`, and `veilscan.generators` exist **only** to test the detector and decoder. This is not a steganography product. There is no remover.

## GUI / API

`py -3 -m veilscan.gui` starts a local Gradio UI. FastAPI extra is declared but not the default path.

## Honest limits

Leave-one-algorithm-out work (AWPD / FSNet, UniFreq-100K) shows LSB and Patchwork defeat frequency-centric nets. Latent-only marks (Gaussian Shading, some Tree-Ring / SynthID cases) are weak in pixel space without inversion or a vendor verifier. A VeilScan score is not a copyright ruling.

## Docs

- `docs/RESULTS_v3.0.md` -- hunt bars, negative set, hostile input, blind set with misses (latest results note)
- `docs/V3_UPGRADE_PLAN.md` -- the v3.0 plan and its acceptance bars
- `docs/bench/hunt_latest.md` -- hunt bench tables as written by `scripts/bench_hunt.py`
- `docs/proof/` -- blind set manifest and result
- `docs/schema/` -- JSON Schema for `findings.json` (3) and `case.json` (2)
- `docs/RESULTS_v1.8.md` -- Q-table DCT inspect (latest presence note)
- `docs/RESULTS_v1.7.md` -- native 128 windows on large stills
- `docs/RESULTS_v1.6.md` -- DIV2K confirmation (256px, LOAO)
- `docs/RESULTS_v1.4.md` -- quality-aware blend
- `docs/RESULTS_v1.3.md` -- DCT-Q50 FSNet training run
- `docs/RESULTS_v1.2.md` -- Q50-aware fine-tune
- `docs/RESULTS_v1.1.md` -- native JPEG path
- `docs/RESULTS_v1.0.md` -- JPEG-hardened FSNet training run and LOAO
- `docs/RESEARCH.md` -- AWPD survey
- `docs/ARCHITECTURE.md` -- plugin contract and fusion
- `docs/LIMITATIONS.md` / `docs/ETHICS.md`
- `docs/RESULTS_v0.5.md` -- generator lock `op-v0.4.0-locked-n50`
- `docs/UPGRADE_PLAN.md` -- v0.1.0 -> v0.2 map (historical)
- `docs/NEXT_MASSIVE_UPGRADE.md` -- hunt contract, v2.0 through v3.0
- `docs/PHASES_2_3_4.md` -- calibration, WMD prune, batch/ONNX (v0.2.0)
- `docs/RESULTS_v0.2.1.md` through `RESULTS_v0.9.md` -- training run notes (superseded)

`py -3 -m veilscan loao` and `selftest --per-detector` are the Phase 0 measurement CLI.

## License

Source-available. All rights reserved. (c) Jon Bailey. See `LICENSE`. The source is public to read; no open-source license is granted. Independent reimplementation of published ideas (RS, SRM, FSNet, WMD). Not the authors' official code.
