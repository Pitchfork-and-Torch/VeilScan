# VeilScan v3.0 upgrade plan

**Status:** proposal. Nothing in this document has shipped.
**Baseline:** package `2.9.1` at commit `5f938a1`. Written 2026-12-20.
**Identity:** unchanged. Presence score, keyless plaintext decode, and forensic
hunt extract on authorized files. No watermark remover.
**Companion contract:** `docs/NEXT_MASSIVE_UPGRADE.md` stays the record of what
shipped through v2.9.1. This file is the plan for what comes next.

Every number in sections 2 and 3 is marked **measured** (run for this plan on
the baseline commit) or **read** (taken from source or an existing results
file). Everything in sections 4 to 6 is proposed and has no result yet.

---

## 1. Summary

v2 made `hunt` wide: 41 required gym rows across PNG, JPEG, GIF, WEBP, BMP,
WAV, MP3, FLAC, and PDF, all at TPR 1.0. The probes run for this plan show
that the next limit is not another container. It is that `hunt` is unbounded
and slow on real-size or malformed files, stops at the first layer of
encoding or nesting, and has never been scored on clean files or on a file
somebody else planted.

v3.0 is therefore one theme: **a hunt you can point at a whole evidence
folder and trust the answer, the cost, and the miss list.**

Headline work, ranked by real-world impact (detail in section 4):

1. Bounded, fast hunt. Work caps, inflate caps, and a latency budget.
2. Layered extract. An encoding ladder and depth-bounded container recursion.
3. Web app parity. On 200 clean synthetic covers the public in-tab decoder
   returns 26 false hits where the Python decoder returns none (measured,
   section 3.11).
4. Structure, frames, and metadata encodings. Cut IHDR rows, animation
   frames, UTF-16 EXIF text.
5. Case v2. Magic sniff, hashes, isolation, no silent skips.
6. Measured proof. A clean negative set, latency bars, and the blind
   external set that `NEXT_MASSIVE_UPGRADE.md` still lists as item 6.
7. Declared-provenance read. Content Credentials and IPTC source type,
   reported as unverified metadata.
8. Carrier breadth. Wider PCM, more audio containers, text and document
   carriers.

The presence stack stays at v1.8. Every parked item stays parked (section 8).

---

## 2. Baseline

### 2.1 What exists (read)

| Area | Where | What it does |
|------|-------|--------------|
| Presence | `src/veilscan/engine.py`, `ensemble.py`, `detectors/`, `models/` | AWPD ensemble, scan schema 5, `--policy generator\|camera\|both`, native 128 windows. Generator OP `op-v0.4.0-locked-n50` at 0.669729. Camera sidecars at 0.75553 (BSDS) and 0.795951 (DIV2K). |
| Decode | `src/veilscan/decode/` | 12 sequential LSB layouts (`layouts.py`), PNG tEXt/zTXt/iTXt, JPEG COM, EXIF text, bit-plane QR, hotspot windows. `ACCEPT_SCORE = 0.85`. |
| Hunt | `src/veilscan/hunt/pipeline.py` | One ordered pass in `hunt_bytes`: chunks, carve, strings, raw flag harvest, then a per-kind branch (PDF, audio, JPEG), then pixels (palette, zsteg walks, QR, bit-plane sheet). One level of nested hunt. Schema 2. |
| Case | `src/veilscan/hunt/case.py` | Folder walk by file extension, 200 files, 8 MiB per file, sequential. `case.json` schema 1. |
| Gym | `src/veilscan/hunt/gym.py` | Self-planted fixtures. Required n must be at least 20 and required TPR 1.0. |
| Adapters | `src/veilscan/hunt/adapters.py` | Optional PATH tools (stegseek, steghide, outguess, jpseek), 20 s timeout, 64 passwords. Never required. |
| CLI | `src/veilscan/cli.py` | `scan`, `decode`, `inspect`, `hunt`, `case`, `gym`, eval and bench commands. |
| Tests | `tests/` | 152 tests in 24 files. CI: `.github/workflows/ci.yml`, Python 3.12, `pip install -e ".[dev,jpeg]"`, `pytest -q`. |

### 2.2 Measured on the baseline commit

Machine: 4 vCPU Linux VM, Python 3.12.3, torch 2.16.0 CPU, OpenCV 5.1.0,
Pillow 13.0.0, numpy 2.5.5, jpeglib 1.0.2, miniaudio 1.73. `tesseract` on
PATH. `steghide`, `stegseek`, `outguess` not on PATH.

| Check | Result |
|-------|--------|
| `pytest -q` | 151 passed, 1 skipped (ONNX export, `onnx` not installed). 100 s wall. |
| `veilscan gym --json` | Required n = 41, hits = 41, TPR 1.0. Optional `steghide-password` skipped (tool absent). |
| Gym wall time | 23.5 s. Sum of per-row hunt time 19.4 s. Median row 78 ms. Slowest row 2.0 s. |
| Gym raster rows | 15 rows that reach the pixel passes each take 0.96 to 2.0 s on fixtures of 128 x 128 px or smaller. PDF, ID3, and WAV text rows take under 2 ms. |
| Mutation run | 420 truncated or byte-flipped gym fixtures through `hunt_bytes`: 0 unhandled exceptions. One input ran 238 s (section 3.1). |

All latency numbers in this plan are from that one machine and from synthetic
`photo` covers (`veilscan.generators.synthetic_cover`). They rank the gaps.
They are not a benchmark of camera files.

### 2.3 Presence numbers that stay locked (read)

`docs/bench/latest.md`, protocol `veilscan-bench-v1`, n = 50, 128 px:
identity TPR at 5% FPR is 1.000 for lsb, dct, dwt, spread, 0.980 for
tree_ring, 0.640 for patchwork. Under JPEG 70, lsb falls to 0.100 and dwt to
0.700. JPEG50 DCT ensemble TPR at 128 px is 0.46. v3.0 does not touch any of
these, the score mix, the `present` cut, or a checkpoint.

---

## 3. Gaps

Each gap names the file that causes it and the evidence. Probes were small
eval-only plants built for this plan and hunted with default options. They
are not in the tree. Phase 0 rebuilds them as gym rows and bench scripts so
every number here can be reproduced.

### 3.1 Work is not bounded on malformed or hostile input (measured)

| Input | Result |
|-------|--------|
| 1,462-byte JPEG whose frame header declares 64 x 34112 px (one flipped height byte in a gym fixture) | `hunt` ran 239.5 s, peak RSS 1.3 GiB |
| 529 KB PNG with one zTXt chunk that inflates to 512 MiB | 25.4 s, about 0.5 GiB extra RSS, and `pixel load failed`, so the LSB, QR, and bit-plane passes never ran |
| 72 KB PNG, zTXt inflating to 64 MiB | 3.1 s, same `pixel load failed` |

Causes (read):

- `zlib.decompress` with no output limit in `hunt/chunks.py` (zTXt, iTXt),
  `hunt/payloads.py` (`_try_inflate`), `hunt/pdf.py` (`_inflate`), and
  `decode/container.py`.
- `hunt_path` reads the whole file. `hunt_bytes` has no input-size cap, no
  pixel cap at depth 0 (`_nested_ok` caps only nested images at 4096 px), and
  no wall-clock budget. Only the PATH adapters and `tesseract` have timeouts.
- `hunt/carve.py` `_unzip` caps member size at 8 MiB but not member count.
- A large text chunk makes Pillow refuse the file, and hunt then skips every
  pixel pass. A comment chunk can switch off the pixel hunt.

A tool that opens untrusted evidence has to cost a bounded amount per file.

### 3.2 Latency on real-size files (measured)

`veilscan hunt` with default options, report on:

| File | Size | Wall | Peak RSS |
|------|------|------|----------|
| PNG 512 x 512 | 0.37 MB | 8.9 s | 84 MiB |
| PNG 1024 x 1024 | 1.5 MB | 25.3 s | 136 MiB |
| PNG 2048 x 2048 | 5.9 MB | 91.7 s | 326 MiB |
| PNG 4000 x 3000 | 16.8 MB | 333.9 s | 3.3 GiB |
| JPEG 512 x 512 | 31 KB | 5.8 s | - |
| JPEG 1024 x 1024 | 105 KB | 16.2 s | - |
| JPEG 2048 x 2048 | 375 KB | 45.1 s | - |
| JPEG 4000 x 3000 | 1.0 MB | 174.8 s | - |
| 32 MiB random bytes, kind `unknown` | 32 MB | 3.2 s | - |

`veilscan decode` on a clean 128 x 128 PNG: 6.1 s (three runs, 6.08 to 6.17).

Where the time goes (profiled):

- **QR sweep.** `hunt/bitplanes.py` `qr_findings` calls
  `decode/bitplane_qr.py` `decode_lsb_qr` once per channel and bit with the
  plane copied into channel 0 of a blank RGB array. `decode_lsb_qr` then walks
  channels 0, 1, 2 and their OR. Channels 1 and 2 are blank and the OR equals
  channel 0 (checked), so 3 of every 4 detector calls on that path repeat or
  scan nothing. An 80 x 80 PNG costs 216 detector calls, 0.93 s of a 1.46 s
  hunt. One detector call on a 12 MP plane takes 2.5 s, and 5.5 s at 2x
  upscale. The same plane area-downscaled to 1000 x 750 takes 88 ms.
- **String walk.** `hunt/strings.py` `extract_strings` is a per-byte Python
  loop, called from `hunt/payloads.py` `inspect_payload` for every zsteg
  bitstream (168 payloads on a 1 MP PNG). A compiled byte regex returns the
  same list about 5x faster on 1 MiB of random bytes.
- **Decode.** `decode/__init__.py` `_collect_lsb` ran 9,853 times on the
  128 px cover, and `decode/score.py` `extract_run_candidates` builds strings
  one character at a time.

A 12 MP phone photo is the common case outside a CTF. Five and a half minutes
and 3.3 GiB per file rules out `case` on a real folder.

### 3.3 One layer of encoding hides a flag (measured)

`hunt/flags.py` matches `DEFAULT_FLAG_RE` on printable ASCII and nothing
else. A PNG tEXt comment that held the flag as base64, base32, hex, ROT13,
reversed text, or base64 applied twice: 0 of 6 found. The same flag XORed
with one byte and appended after IEND: not found. The container text is
extracted every time. Only the last decode step is missing.

### 3.4 Nesting stops early (measured)

| Probe | Found |
|-------|-------|
| PNG + trailing zip with a text member | yes |
| PNG + zip holding a PNG with its own trailing zip | yes |
| PNG + trailing zip that holds a zip | no |
| PNG + trailing gzip member | no |

`_recurse` in `hunt/pipeline.py` returns at `_depth >= 1`, and
`_RECURSE_KINDS` has no archive kinds. gzip, bzip2, xz, and tar are never
opened. `sniff_kind` returns `unknown` for a bare zip, so an OOXML document
is hunted only through the carve fallback.

### 3.5 Structure edits and extra frames are invisible (measured)

| Probe | Found |
|-------|-------|
| PNG whose IHDR height hides the lower rows (QR in the cut rows), CRC fixed | no, 0 findings, no note |
| Same with the CRC left stale | no, 0 findings |
| GIF with a QR in frame 2 (frame 1 control: found) | no |
| APNG with a QR in frame 2 | no. `acTL`, `fcTL`, `fdAT` are listed as chunks and not decoded |

`hunt/image.py` `load_hunt_image` reads one frame. Nothing compares the IDAT
inflate size with the declared height, checks chunk CRCs, or looks for bytes
after the end of the IDAT zlib stream.

### 3.6 UTF-16 metadata is missed outside WAV and ID3 (measured)

EXIF `XPComment` (UTF-16LE) in JPEG, PNG, and TIFF: 0 of 3 found. EXIF
`UserComment` with the `UNICODE` prefix (UTF-16BE) in JPEG: not found. An
ASCII TIFF `ImageDescription` is found, through the raw byte harvest and not
through a tag walk. v2.6 to v2.9 fixed this class for ID3, LIST/INFO, bext,
and iXML. Images still have it.

### 3.7 Carrier coverage (measured and read)

- WAV PCM 24-bit sample LSB: not found. The note says sample LSB and the
  spectrogram are skipped (`hunt/audio.py` `parse_wav` accepts PCM 8/16 mono
  or stereo). 32-bit, float, and `WAVE_FORMAT_EXTENSIBLE` take the same path
  (read).
- `sniff_kind` returns `unknown` for OGG, plain text, SVG, and zip (measured).
  AIFF and MP4/M4A have no branch (read).
- Zero-width text and a base64 SVG comment: not found. There is no text or
  document pass, and no Morse or DTMF read of audio (read: no such code).
- PDF: LZW and RunLength filters return `None` in `_decode_stream`. Nested
  ObjStm, JBIG2, and decrypt are on the contract's No list and stay there.
- F5/nsF5 extract is still a note. It stays on "Still later".

### 3.8 Finding noise is unmeasured (measured)

The gym has no clean files, so `hunt` has no FPR. On 60 clean synthetic
covers (20 each PNG, JPEG, BMP): 0 files with a flag, and 20 of 60 with
status `findings`. All 20 are the JPEGs, for the standard JFIF `APP0`
segment, reported as `container/jpeg-APP0` at confidence 0.8. 32 MiB of
random bytes gave 6 `carve` findings at 0.85 (JPEG and gzip magics matched
by chance, `hunt/carve.py` `_MAGICS`, no validation of what follows).

`HuntResult.status()` is `findings` for any finding at all, so today a clean
JPEG and a JPEG with a planted payload and no flag look the same to a caller
that reads `status`.

### 3.9 Case is not yet a folder tool (measured and read)

A folder with a flagged PNG renamed `evidence.dat`, the same PNG with no
extension, and two identical PDFs: `file_count` 2, both PDFs hunted, the two
PNGs skipped, `notes` empty. Selection is by `CASE_EXTS`, not by magic. A
skip leaves no trace. Rows have no `sha256` and no finding count.
`hunt_path` is not wrapped, so one exception ends the run (read). Two files
with the same stem share one out directory (`_safe(path.stem)`, read).

Tests pin one behavior that v3 keeps: a `FLAG{}` in a `.txt` file is not
reported by `case` (`tests/test_pdf_hunt.py`,
`tests/test_compressed_audio.py`).

### 3.10 Pipeline shape (read)

`hunt_bytes` is one function with per-kind branches. `HuntFinding` has no id
and no parent, so a nested hit cannot be traced back through the carve that
produced it beyond a text label in `extra`. A new carrier means another
branch in the same function. Sections 3.3 to 3.7 add roughly ten passes. That
needs a pass registry first.

`scan` on a WAV or a text file prints a Pillow `UnidentifiedImageError`
traceback (measured). PDF, MP3, and FLAC are refused cleanly with a pointer
to `hunt`. `src/veilscan/api.py` `analyze_path` should refuse every
non-image kind the same way.

### 3.11 Web app parity: `veilscan-web` 2.7.0 against engine 2.9.1

The web app (`https://veilscan.jonbailey.xyz/`) is the public in-tab keyless
decoder. Its repo rule is that hunt extractors stay off the web app. This plan
keeps that rule.

Version state (read, and fetched from the live site):

- The `veilscan-web` repo holds one commit. `VERSION` and `public/VERSION`
  say 2.7.0. `public/index.html` carries 2.6.0 and 2.6.3 cache-bust strings
  beside the 2.7.0 mast.
- The deployed site reports 2.9.0. It serves `assets/wav-meta.js`, a WAV
  specimen, and edited `decode.js`, `site.js`, `index.html`, and `llms.txt`
  that are not in the repo.
- The repo deploys `public/` on a push to `main`. A push from the current
  tree would publish the older 2.7.0 files over the 2.9.0 site.
- The engine is 2.9.1. The web app rule says the mast matches the engine.
- The web `AGENTS.md` still calls the engine private. The engine repo is
  public and source-available.

Decode drift (measured). Ten vectors planted with the engine's eval plants,
decoded by `veilscan.decode.decode_bytes` and by the web app's
`VeilScanDecode.decodeBuffer` under node:

| Vector | Python 2.9.1 | Repo JS 2.7.0 | Deployed JS 2.9.0 |
|--------|--------------|---------------|-------------------|
| PNG tEXt key `Flag`, `Secret`, or `Hint` (3 vectors) | found | not found | not found |
| PNG tEXt key `Comment` | found | found | found |
| LSB short token `PTQ:B7C` | rejected | found | found |
| LSB framed 5-character message | rejected | rejected | rejected |
| LSB framed sentence | found | found | found |
| JPEG COM | found | found | found |
| WAV INFO note | not found | not found | found |
| Clean PNG | not found | not found | not found |

Causes (read): `decode.js` has `MIN_FRAMED = 4` where Python has
`MIN_FRAMED_CHARS = 6`. Its `TOKEN_RE` accepts a two-letter head and a
two-character body, where `decode/score.py` requires three letters and a
long or multi-part body. Its key allowlist lacks `flag`, `hint`, `secret`,
`payload`, `hidden`, `note`, and `key`. The WAV row is the reverse case: the
web app reads a WAV note that the engine reads only through `hunt`.

Clean-cover false hits (measured): 200 clean 128 x 128 synthetic covers.
Python `decode`: 0 of 200 found. Web app `decode.js` (repo and deployed copies
agree): 26 of 200 found, all short `TAG:VAL` strings minted by LSB noise
(`EU:3VN`, `KM:YL`, `GG:SV`). v2.0.0 closed exactly this class in the engine.
The web app's own check script covers four PNG specimens and cannot see it.

---

## 4. Headline features, ranked

Rank is by what changes for a real user first, then by cost. "Touches" says
how invasive the change is.

| # | Feature | Why it ranks here | Touches |
|---|---------|-------------------|---------|
| 1 | **Bounded, fast hunt** | 3.1 and 3.2. Without it `hunt` cannot be run on a camera folder or on untrusted input. Every later feature adds passes and would make it worse. | New `hunt/budget.py`. Small edits in `chunks.py`, `payloads.py`, `pdf.py`, `carve.py`, `image.py`, `strings.py`, `bitplanes.py`, `decode/bitplane_qr.py`, `decode/container.py`. No output change on the gym. |
| 2 | **Layered extract** (encoding ladder, archive recursion) | 3.3 and 3.4. The most common second layer in practice. Today 7 of 7 encoded plants and 2 of 4 nesting plants are missed after the hard part (finding the container text) already worked. | New `hunt/transforms.py`, `hunt/archives.py`. Hook at one place once the registry exists. |
| 3 | **Web app parity** | 3.11. A 13% false-hit rate on clean covers on the public page, and a repo that would roll the site back on its next push. Small change, high visibility. | Companion repo. Engine adds shared vectors and one test. |
| 4 | **Structure, frames, metadata encodings** | 3.5 and 3.6. Classic and cheap to read once pixels and chunks are already parsed. | New `hunt/png_structure.py`, `hunt/frames.py`, `hunt/exif_text.py`. |
| 5 | **Case v2** | 3.9. Turns `case` from a demo loop into something a reviewer can attach to a report. | `hunt/case.py` rewrite, `CASE_SCHEMA = 2`. |
| 6 | **Measured proof** | 3.8 and contract item 6. Makes every claim above falsifiable: FPR on clean files, latency bars, a blind external set. | `hunt/gym.py`, new `scripts/bench_hunt.py`, `scripts/run_blind_set.py`, CI. |
| 7 | **Declared-provenance read** | Real-world signal for the presence use case: many generators now attach Content Credentials or an IPTC source type. Reading them is cheap and precise. It is a read of declared metadata, not a detector and not a validator. | New `src/veilscan/provenance.py`, `inspect` JSON block, one hunt pass. `score` and `present` untouched. |
| 8 | **Carrier breadth** | 3.7. Real misses, lower frequency than 2 and 4. | `hunt/audio.py`, new `hunt/audio_containers.py`, `hunt/text.py`, `hunt/documents.py`. |

Enabler, not a headline: the pass registry and hunt schema 3 (3.10). It ships
before features 2, 4, 7, and 8 so they land as files, not as branches.

---

## 5. Roadmap

Each phase is one reviewable change set with its own gym rows and bars. A
phase merges only when `pytest -q` passes, gym required TPR is 1.0, and its
"done when" line holds. Order is by dependency. Phases 6 and 7 can move
without blocking each other. Phase 8 runs in the companion repo and can start
at any time.

### Phase 0: baseline harness (no behavior change)

Goal: every number in section 3 becomes a command.

| Item | Where |
|------|-------|
| Per-row `elapsed_ms`, total wall, and peak RSS in gym JSON | `src/veilscan/hunt/gym.py` `run_gym` |
| Negative set writer: clean covers per kind, no plant | `src/veilscan/hunt/gym.py` `write_negatives(out_dir, n)` |
| Latency and hostile-input bench, writes `docs/bench/hunt_latest.md` and `.json` | new `scripts/bench_hunt.py` |
| Golden findings for the 41 rows (family, method, flag per row) | new `tests/golden/gym_v2_9_1.json`, new `tests/test_gym_golden.py` |
| Mutation smoke test, fixed seed, small n, no unhandled exception | new `tests/test_hunt_mutation.py` |

Interfaces:

```python
def write_negatives(out_dir: Path, n_per_kind: int = 20) -> list[Path]: ...
def run_negatives(out_dir: Path) -> dict:
    # {"n", "files_with_flags", "files_with_hits", "flag_fpr", "hit_fpr", "by_kind"}
```

`veilscan gym --negatives` prints that block. Plants stay eval-only.

Done when: `scripts/bench_hunt.py` reproduces the tables in 3.1, 3.2, and
3.8 within run-to-run noise, and the golden test passes on the untouched
pipeline.

### Phase 1: budget

Goal: cost per file is bounded and every skip is named.

New `src/veilscan/hunt/budget.py`:

```python
@dataclass
class HuntBudget:
    max_input_bytes: int      # whole file
    max_pixels: int           # width * height before any pixel pass
    max_inflate_bytes: int    # one stream
    max_total_inflate: int    # all streams in one file, nested included
    max_members: int          # archive members per archive
    max_depth: int            # nested hunts
    max_children: int         # nested hunts per file
    wall_ms: int              # checked between passes and inside long loops

    def take_inflate(self, n: int) -> bool: ...
    def expired(self) -> bool: ...
    def skip(self, what: str, why: str) -> None: ...   # one note per (what, why)

def bounded_inflate(data: bytes, budget: HuntBudget, wbits: int = 15) -> bytes | None:
    """zlib.decompressobj with max_length. None plus a budget note at the cap."""
```

- Defaults live in a new `configs/hunt.yaml`, not in code. CLI:
  `hunt --budget-ms`, `--max-pixels`, `--no-budget`. `case` passes the same.
- Replace every bare `zlib.decompress` listed in 3.1 with `bounded_inflate`.
- `hunt/image.py`: read the declared size from the header before Pillow
  decodes. Over `max_pixels`: skip pixel passes with a note, keep container,
  carve, and string passes.
- PNG text chunks are parsed by hunt's own chunk walk, so the pixel load must
  not depend on Pillow accepting them. Load pixels from a copy with oversized
  text chunks dropped in memory. The input file is never modified.
- `hunt/carve.py` `_unzip`: member-count cap and total-inflate cap.
- `HuntResult` gains `complete: bool` and a `budget` block (limits, spent,
  skipped). Additive, so schema 2 readers keep working until Phase 3 bumps it.

Tests: new `tests/test_hunt_budget.py`. Inflate bomb in zTXt, iTXt, a PDF
stream, and a zip member. Height-flipped JPEG and PNG. Member-count bomb.
Each asserts the wall bar, the note, and that unrelated passes still ran.

Done when: the hostile-input bars in 6.3 hold and the golden test is
unchanged.

### Phase 2: speed

Goal: same findings, a fraction of the time.

| Change | Where |
|--------|-------|
| `extract_strings` on a compiled byte regex. Same output, asserted against the old loop in a test | `hunt/strings.py` |
| QR sweep: pass the plane once (no blank or repeated channels). Size-aware scale list. For large planes, detect on an area-downscaled copy first and at native scale only on tiles that a cheap structure statistic marks | `hunt/bitplanes.py`, `decode/bitplane_qr.py` |
| zsteg walks: inspect each packed stream once for flags, then run the magic and string harvest only on streams that pass a printable-run gate | `hunt/zsteg.py`, `hunt/payloads.py` |
| Decode: vectorize `extract_run_candidates`, cap hotspot windows | `decode/score.py`, `decode/__init__.py` |
| Bit-plane sheet and HUD PNG encode without `optimize=True` (0.25 s of a 1.46 s hunt on an 80 x 80 PNG) | `hunt/bitplanes.py`, `hunt/hud.py` |

The QR policy is chosen by measurement in this phase. The candidates above
are the starting point. `--deep` keeps the full sweep.

Tests: golden test unchanged. New `tests/test_hunt_latency.py` with generous
CI ceilings (small files only, so a slow runner does not flake). The real
bars are checked by `scripts/bench_hunt.py` and recorded in
`docs/bench/hunt_latest.md`.

Done when: the latency bars in 6.3 hold and decode output is identical on
the shared vectors from Phase 8.

### Phase 3: pass registry and hunt schema 3

Goal: a carrier is a file, and a finding has a traceable origin.

New package `src/veilscan/hunt/passes/`:

```python
class HuntPass(Protocol):
    name: str                 # "png-structure"
    kinds: frozenset[str]     # {"png"}, or {"*"}
    order: int                # fixed sort key. Existing order is kept.
    def run(self, ctx: "HuntContext") -> None: ...

@dataclass
class HuntContext:
    data: bytes
    kind: str
    source: str | None
    cre: re.Pattern[str]
    budget: HuntBudget
    dest: Path | None
    depth: int
    deep: bool
    wordlist: Path | None
    result: HuntResult
    def emit(self, finding: HuntFinding, parent: str | None = None) -> str: ...
    def child(self, blob: bytes, label: str, parent: str) -> None: ...
```

- `hunt_bytes` becomes: sniff, build context, run registered passes in
  order, drain the child queue under the budget, finish. Existing modules
  (`chunks`, `carve`, `pdf`, `audio`, `compressed_audio`, `jpeg`, `palette`,
  `zsteg`, `bitplanes`) are wrapped, not rewritten.
- `hunt/types.py`: `HUNT_SCHEMA = 3`. `HuntFinding` gains `id`, `parent`,
  `chain` (the steps that produced the text, for example
  `["png-text:Comment", "base64"]`), `depth`, and `tier` (`hit` or `info`).
  `HuntResult.status()` counts `hit` findings only. Every schema 2 key keeps
  its name and meaning.
- Standard segments become `info`: JFIF `APP0`, Adobe `APP14`, an ICC
  profile, PNG animation control chunks.
- `hunt/carve.py`: a magic is a finding only when what follows validates
  (gzip header flags plus a bounded inflate that yields bytes, JPEG segment
  chain through SOF, zip local header plus central directory).
- Publish `docs/schema/findings.v3.json` and `docs/schema/case.v2.json`.
- `api.py` `analyze_path`: refuse every non-image kind with the same message
  that PDF, MP3, and FLAC get today.

Tests: golden test compares family, method, and flag for all 41 rows before
and after. New `tests/test_hunt_schema3.py` (ids unique, parents resolve,
schema 2 keys present). `tests/test_hunt_contract.py` moves to the new
schema number.

Done when: golden output is identical except for the documented `info`
tier, and the hit FPR bar in 6.2 holds.

Risk: this is the most invasive phase. It changes no extractor logic and
lands alone.

### Phase 4: layered extract

New `src/veilscan/hunt/transforms.py`:

```python
@dataclass(frozen=True)
class Decoded:
    data: bytes
    chain: tuple[str, ...]     # ("base64", "rot13")
    flags: tuple[str, ...]

def ladder(raw: bytes, cre, *, max_depth: int = 3, max_nodes: int = 64) -> list[Decoded]: ...
```

- Steps: base64 (standard and URL-safe, padding-tolerant), base32, base85,
  hex, binary and decimal byte lists, URL percent, ROT13, ROT47, reverse.
  Single-byte XOR only on raw buffers from trailing bytes, carved members,
  and unknown chunks, capped by size.
- Emission rule: a ladder result is a finding only when the flag regex
  matches after at least one step, or when the decoded bytes sniff as a
  known kind, in which case they go to `ctx.child`. No "reads like English"
  acceptance. That keeps the flag FPR bar at zero.
- `ctx.emit` runs the ladder on every text finding and on carved blobs.

New `src/veilscan/hunt/archives.py`:

```python
@dataclass
class Member:
    name: str
    data: bytes
    note: str | None

def expand(blob: bytes, kind: str, budget: HuntBudget) -> list[Member]: ...
```

- zip, gzip, bzip2, xz, tar through the stdlib, in memory, under the Phase 1
  caps. Member names are labels only and are never used as write paths.
- `sniff_kind` (`decode/container.py`) gains `zip`, `gzip`, `bzip2`, `xz`,
  `tar`. `_RECURSE_KINDS` gains them. Depth comes from the budget, default 3.
- Encrypted zip members: a note. With `--wordlist`, try the operator's list
  through the stdlib, capped like the PATH adapters. No wordlist in git.
- 7z and RAR stay a carve note. No new binary dependency.

Gym rows (required): `enc-base64`, `enc-base32`, `enc-hex`, `enc-rot13`,
`enc-reversed`, `enc-base64-twice`, `enc-url`, `enc-xor-trailing`,
`zip-in-zip`, `trailing-gzip`, `tar-member`, `xz-member`, `depth3-chain`.

Tests: new `tests/test_hunt_transforms.py`, `tests/test_hunt_archives.py`.
Negative set rerun: flag FPR still 0.

### Phase 5: structure, frames, metadata encodings

| Pass | File | Reads |
|------|------|-------|
| `png-structure` | new `hunt/png_structure.py` | Chunk CRCs. IDAT inflate size against declared height and stride. Bytes after the zlib stream end. When rows are hidden, rebuilds the full-height image in memory, writes it to `--out` as an artifact, and hands it to the pixel passes. |
| `frames` | new `hunt/frames.py` | GIF and APNG frames (and multi-page TIFF) under the pixel and child caps. Each frame gets the QR pass and, for lossless kinds, the LSB walks. |
| `exif-text` | new `hunt/exif_text.py` | A TIFF IFD walk shared by JPEG APP1, PNG `eXIf`, TIFF, and WEBP `EXIF`. Decodes `XP*` tags (UTF-16LE) and `UserComment` by its character-code prefix. The EXIF thumbnail goes to `ctx.child`. |
| JPEG frame header | `hunt/jpeg.py` | A note when entropy-coded data continues past the declared height. Note only, not a claim. |

The rebuilt image is a copy written beside the report. The input is read,
never rewritten. This is extract, not repair of the evidence file.

Gym rows (required): `png-ihdr-height`, `png-ihdr-crc-stale`,
`png-after-idat`, `gif-frame2-qr`, `apng-frame2-qr`, `jpeg-exif-xpcomment`,
`jpeg-exif-usercomment`, `png-exif-xpcomment`, `tiff-xpcomment`,
`jpeg-exif-thumbnail`.

Tests: new `tests/test_png_structure.py`, `tests/test_frames.py`,
`tests/test_exif_text.py`. Each plant asserts the ASCII flag is not in the
file bytes, as the v2.6 to v2.9 tests do.

### Phase 6: case v2

`src/veilscan/hunt/case.py`, `CASE_SCHEMA = 2`:

```python
def hunt_case(folder, *, out_dir=None, flag_re=None, deep=False, wordlist=None,
              budget: HuntBudget | None = None, workers: int = 1,
              include_text: bool = False, max_files: int | None = None) -> dict: ...
```

- Select by `sniff_kind` on the first bytes, not by extension. Plain text
  stays out unless `--include-text`, which keeps the pinned test behavior.
- Every file that is seen gets a row: hunted, skipped (with the reason), or
  failed (with the exception class). No silent skip.
- Row fields: `sha256`, `kind`, `size`, `status`, `hit_count`,
  `info_count`, `flags`, `elapsed_ms`, `complete`, `duplicate_of`.
- Identical content is hunted once.
- Out directories are keyed by a hash prefix, so equal stems do not collide.
- One file failing never ends the run.
- `--workers N` uses a process pool. Default 1, so output order and CI stay
  deterministic. `case.jsonl` is written as rows finish.
- File and size caps move to `configs/hunt.yaml`.

Tests: extend `tests/test_signal_case.py`. Misnamed file, extensionless
file, duplicate pair, a file that raises, stem collision, text default.

### Phase 7: carrier breadth

| Pass | File | Reads |
|------|------|-------|
| Wider PCM | `hunt/audio.py` `parse_wav` | 24-bit, 32-bit, float, `WAVE_FORMAT_EXTENSIBLE`, more than two channels. LSB walks on the integer forms. |
| Audio containers | new `hunt/audio_containers.py` | AIFF PCM and text chunks, OGG and Opus comment headers, MP4/M4A `ilst` text. Stdlib parsers. PCM decode stays behind the existing optional `audio` extra. |
| Keyed tones | `hunt/audio.py` | DTMF and Morse read from PCM. Emits only on a flag match or a long clean decode. |
| Text | new `hunt/text.py` | Zero-width characters, trailing-whitespace bits, mixed-script lookalikes (reported, not decoded). |
| Documents | new `hunt/documents.py` | SVG comments, metadata, and off-canvas text. OOXML and ODF through `archives.expand`: core and custom properties, comments, hidden sheets and slides. |

`sniff_kind` gains `ogg`, `aiff`, `mp4`, `svg`, `text`. `scan` and `decode`
refuse each with the `hunt` pointer.

Gym rows (required): `wav-pcm24-lsb`, `aiff-pcm16-lsb`,
`ogg-comment`, `m4a-ilst`, `wav-dtmf`, `wav-morse`, `txt-zero-width`,
`txt-trailing-space`, `svg-comment-base64`, `docx-custom-prop`,
`xlsx-hidden-sheet`.

### Phase 8: web app parity (companion repo, with one engine change)

Engine side:

- New `scripts/export_decode_vectors.py` writes `tests/vectors/decode/`:
  small planted files plus `manifest.json` (name, sha256, expected `found`,
  `text`, `family`, `layout`), and a clean-cover list for the false-hit
  count. Includes the ten vectors from 3.11.
- New `tests/test_decode_vectors.py` asserts `decode_bytes` matches the
  manifest, so the engine cannot drift from the file the web app checks against.
- New `scripts/export_decode_constants.py` writes the accept score, minimum
  lengths, key lists, and token pattern as JSON for the web app check to read.

Web app side (separate changes in `veilscan-web`, reviewed there):

1. Commit the deployed 2.9.0 tree to the repo before anything else, so the
   next push cannot publish older files.
2. One version source. `VERSION` drives the mast, `llms.txt`, and the asset
   cache-bust strings. A check script fails on a mismatch.
3. Port the engine's token rule, `MIN_FRAMED = 6`, and key allowlist into
   `public/assets/decode.js`.
4. `scripts/verify_decode_js.mjs` walks the shared manifest and the clean
   list, and runs before deploy.
5. Refresh `AGENTS.md` (the engine is public) and the page copy for what the
   CLI does that the web app does not.

No hunt extractor moves to the web app. No new in-tab reader is planned.

### Phase 9: declared-provenance read

New `src/veilscan/provenance.py`:

```python
@dataclass
class ProvenanceReport:
    c2pa_present: bool
    containers: list[str]            # "jpeg-app11", "png-caBX"
    labels: list[str]                # JUMBF box labels
    claim_generator: str | None
    digital_source_type: str | None  # IPTC term from XMP or an assertion
    software: str | None
    verified: bool                   # always False in v3.0
    notes: list[str]

def read_provenance(data: bytes) -> ProvenanceReport: ...
```

- Reads JPEG APP11 JUMBF, the PNG `caBX` chunk, and XMP packets. Box walk
  and label read with the stdlib. No signature check and no trust list.
- Output: a `provenance` block in `inspect --json`, and one `info` finding
  in `hunt`. The text line is "Declared metadata. Not validated."
- `score`, `present`, the operating points, and scan schema 5 do not change.
- Absent metadata is reported as absent, never as evidence of anything.

Tests: new `tests/test_provenance.py` with synthetic boxes built in the
test. No third-party signed file is committed.

### Phase 10: proof and release

- Run the blind set (6.4) once on the frozen commit.
- Write `docs/RESULTS_v3.0.md`: gym, negative set, latency, hostile-input,
  and blind-set tables, with misses listed.
- Update `docs/NEXT_MASSIVE_UPGRADE.md`, `docs/ARCHITECTURE.md`,
  `docs/LIMITATIONS.md`, `README.md`, `RELEASE_NOTES.md`, `AGENTS.md`, and
  the version pins in `pyproject.toml`, `src/veilscan/__init__.py`,
  `tests/test_cli.py`, and `tests/test_hunt_contract.py`.
- Web app mast follows once Phase 8 has landed.

---

## 6. Evaluation and acceptance bars

### 6.1 Gym (positives)

The rail holds: required n at least 20 and required TPR 1.0. v3.0 raises its
own bar.

| Bar | Baseline (measured) | v3.0 |
|-----|---------------------|------|
| Required rows | 41 | at least 70 (41 + 13 in Phase 4 + 10 in Phase 5 + 11 in Phase 7, minus any that need an optional extra) |
| Required TPR | 1.0 | 1.0 |
| Rows that need a PATH tool | optional | optional, never required |
| Every new plant | - | asserts the ASCII flag is absent from the file bytes, unless the row is a plain-text control |

### 6.2 Negative set (clean files)

`write_negatives`: synthetic covers as PNG, JPEG, BMP, GIF, WEBP, and TIFF,
clean WAV, FLAC, and MP3, clean PDFs from `assemble_pdf`, clean archives and
text, and random byte blobs. An operator can add a folder of real camera
files with `--covers`, as `bench` already allows. Those files are never
written into git.

| Bar | Baseline (measured) | v3.0 |
|-----|---------------------|------|
| n | 60 (ad hoc, 3 kinds) | at least 200 in CI, all kinds |
| Flag FPR (files with any flag) | 0 of 60 | 0 of n. One false flag fails the build. |
| Hit FPR (files with status not `empty`) | 20 of 60 (all JPEG) | at most 0.02 at default depth |
| Carve hits on 32 MiB random bytes | 6 | 0 |
| `--deep` | not measured | reported, not gated |
| Keyless `decode` false finds, 200 clean covers | 0 of 200 | 0 of 200 |

### 6.3 Latency and hostile input

Reference: the 4 vCPU machine in 2.2, default options, report on.
`scripts/bench_hunt.py` records the machine with each run. A bar is judged
on the reference class, not on a developer laptop.

| Bar | Baseline (measured) | v3.0 |
|-----|---------------------|------|
| Gym wall, all rows | 23.5 s for 41 rows | at most 15 s for the v3.0 row set |
| Gym raster row, median | about 1.05 s | at most 0.3 s |
| `hunt` PNG 1024 x 1024 | 25.3 s | at most 3 s |
| `hunt` PNG 4000 x 3000 | 333.9 s, 3.3 GiB | at most 20 s, at most 1.5 GiB |
| `hunt` JPEG 4000 x 3000 | 174.8 s | at most 15 s |
| `decode` clean PNG 128 x 128 | 6.1 s | at most 1 s |
| 1,462-byte JPEG declaring 64 x 34112 | 239.5 s, 1.3 GiB | at most 2 s, with a budget note |
| PNG zTXt inflating to 512 MiB | 25.4 s, pixel passes lost | at most 1 s, at most 64 MiB extra RSS, pixel passes run |
| Any single file, default budget | unbounded | wall at most the configured budget plus one pass, `complete = false`, skips named |
| Mutation run | 0 unhandled in 420 | 0 unhandled in at least 2,000, none over budget |

The latency bars are targets set from the profile in 3.2, not results. If a
bar is missed after Phase 2, `RESULTS_v3.0.md` reports the miss and the
number. The bar is not edited to fit.

### 6.4 Blind external set (contract item 6)

`NEXT_MASSIVE_UPGRADE.md` still lists "one live unseen CTF image as external
proof". Every gym row is planted by the same code that extracts it. That
proves the extractor matches the planter and nothing more.

Protocol:

1. **Source.** Challenge files from ended public competitions, or files
   whose author agreed to the test. Stego and forensics categories. Never a
   running competition.
2. **Curation.** Someone who has not worked on the hunt code picks at least
   10 files and records, per file: sha256, event label, category, and the
   sha256 of the flag. Nobody runs `hunt` on them first.
3. **Freeze.** The manifest goes to `docs/proof/blind_manifest.json` in the
   same change that pins the engine commit. The files are never committed.
   The manifest holds hashes, so it is not an answer sheet.
4. **Run once.** New `scripts/run_blind_set.py MANIFEST --files DIR` runs
   `hunt` with default options, then once with `--deep`, and compares found
   flags to the recorded hashes. No code change between freeze and run.
5. **Report.** `docs/RESULTS_v3.0.md` gets hits over n, per-file status and
   time, and a miss table with the technique class filled in after the run.
   A file that needs a password, a key, or F5 is counted and listed as out
   of scope, not dropped.
6. **Burn.** Each miss becomes a self-planted gym row of the same technique.
   The set is then spent. A later claim needs a new set.

Bars:

- Release gate: the run happened, n is at least 10, the result is published
  with its misses, and at least one unaided default-depth hit exists. That
  closes item 6 as written.
- Target, reported and not gated: TPR at least 0.5 on in-scope files at
  default depth.
- The blind-set number is never merged with the gym number in any table or
  on the web app.

### 6.5 Regression guards that stay

Golden family, method, and flag per v2.9.1 gym row. Shared decode vectors.
Presence bench tables are not rerun by this plan, and a change that moves
them is out of scope.

---

## 7. Risks

| Risk | Control |
|------|---------|
| The registry refactor changes findings silently | Golden test from Phase 0. Phase 3 changes no extractor logic and lands alone. |
| The ladder turns noise into flags | Emit only on a flag-regex match or a sniffed file kind. Node and depth caps. Flag FPR bar of zero on the negative set in CI. |
| The QR gate drops a real bit-plane code | `bitplane-qr` and `wav-spectrogram-qr` stay required at default depth. `--deep` keeps the full sweep. |
| A budget cuts a legitimate large file short | `complete = false` and named skips in JSON and in the HUD. `--budget-ms` and `--no-budget`. Defaults in YAML. |
| Schema 3 breaks a parser | Additive. Every schema 2 key keeps its name and meaning. Published JSON Schema. |
| `status` semantics change with the `info` tier | Called out in release notes. `finding_count` keeps counting everything. `hit_count` is new. |
| New `sniff_kind` values change `scan` or `decode` behavior | Each new kind gets a refusal test beside the existing PDF, MP3, and FLAC tests. |
| Scope growth | Phases are independent after Phase 3. Anything can be cut at a phase boundary without blocking 3.0. |
| Dependency growth | Stdlib first. New extras are optional and a missing extra is a skip note, as with `jpeg` and `audio` today. |
| Dual use of wider extract | Extract reads and reports. It writes only beside the report. New plants are gym-only and labeled eval-only. Wordlists are operator-supplied. |
| Third-party challenge files | Never committed. Hashes only. Ended events or author consent. |
| Web app rollback on push | Phase 8 step 1 comes before any other web app change. |
| Numbers from one machine and synthetic covers | Stated beside every table. The bench script records the machine. Camera folders stay an operator option, as in `bench`. |

---

## 8. Non-goals

Carried forward unchanged from the contract and `AGENTS.md`:

- No watermark removal, purification, or "clean this file" mode. No write
  back to the input.
- No FSNet retrain. No flip of default `present`. No replacement of the
  128 px BSDS camera lock. No from-scratch Q50. No `specialist_or` fusion.
  No LSB on FSNet. JPEG50 DCT at 128 px stays recorded at 0.46.
- No SynthID decoder or verifier claim. No Gaussian Shading seed recovery.
- No encrypted PDF decrypt. No white-text claim. No JBIG2. No nested ObjStm.
- No F5/nsF5 extract in v3.0. It stays on "Still later".
- No wordlist in git. No seed brute force in Python.
- No required PATH tool. No required model download.
- No unattended Gradio or uvicorn server.
- No Volatility, PCAP, or disk images.

New for v3.0:

- No signature validation of provenance manifests, and no trust list.
  Declared metadata is reported as declared.
- No hunt extractor on the web app.
- No network access from `hunt`, `case`, or `decode`.
- No 7z or RAR extraction (would need a binary or a new required package).
- No change to scan schema 5, the score mix, or any operating point.

Possible later boundary, outside v3.0 and only with an explicit decision: a
read-only adapter that takes files already exported from a disk image or a
capture by another tool and hands them to `case`. VeilScan itself would
still not parse images, captures, or memory.

---

## 9. Rail compliance

| Rail | How this plan keeps it |
|------|------------------------|
| Authorized files only. Extract is not strip | Every new pass reads. Rebuilt images and carved blobs are written to the out directory. The input is never modified. |
| Generators, `embed-text`, and gym plants are eval-only | All new plants live in `hunt/gym.py` or beside their extractor with the eval-only docstring, and are reachable only through `gym` and tests. |
| Optional PATH adapters never required | No new PATH tool. Required gym rows use the stdlib and current core packages. |
| Deep detectors skip without a checkpoint | Untouched. |
| No unattended Gradio or uvicorn | No server work in this plan. `--workers` is a bounded process pool that exits with the command. |
| No Volatility, PCAP, or disk images | Not in scope (section 8). |
| Parked science stays parked | Section 8. No presence change in any phase. |
| Gym required n at least 20 and TPR 1.0 | Kept, and raised to at least 70 rows at 1.0. |
| Fusion `peak_ok` lives in `configs/default.yaml` | Untouched. New hunt knobs follow the same rule in `configs/hunt.yaml`. |
| ASCII punctuation, UTF-8 without BOM | This file and every planned public file. |
| Web app: keyless plaintext only, no stripper or SynthID claim | Phase 8 ports rules and adds checks. It adds no extractor. |

---

## 10. Decisions needed before Phase 1

1. **Release slicing.** Ship Phases 1 and 2 as 2.10 and 2.11 and tag 3.0.0
   at the schema bump in Phase 3, or hold everything for one 3.0.0.
2. **Budget defaults.** Proposed starting point: 60 s wall, 64 MP, 8 MiB per
   stream, 64 MiB per file, depth 3. These are the numbers the bars in 6.3
   assume.
3. **`status` and the `info` tier.** Accept that a clean JFIF JPEG becomes
   `empty`, or keep `status` as is and add a second field.
4. **Text in `case`.** Keep plain text out by default (current pinned
   behavior) with `--include-text`, or include it once Phase 7 lands.
5. **WAV notes in `decode`.** The deployed web app reads a WAV note that engine
   `decode` does not. Either `decode` gains the WAV text chunks, or the web app
   labels that reader as hunt-class.
6. **Web app mast rule.** Whether the mast tracks engine patch releases that do
   not change web app behavior (2.9.1 is one).
7. **Provenance read.** In 3.0 (Phase 9) or deferred to 3.1.
8. **Blind set.** Who curates it, and whether n = 10 is enough.
