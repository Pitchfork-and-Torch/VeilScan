# v3.0.0

Bounded, fast hunt. Layered extraction. Case v2. A blind external set. Presence operating point unchanged.

Numbers: `docs/RESULTS_v3.0.md`. Plan: `docs/V3_UPGRADE_PLAN.md`.

Budget
- Every hunt runs under `configs/hunt.yaml`: input bytes, pixels, inflate per stream and per file, archive members, nesting depth, nested hunts, frames, and wall time
- A cap that stops work adds a named row to `budget.skipped` and sets `complete` to false. Nothing is dropped without a row
- `hunt --budget-ms`, `--max-pixels`, `--no-budget`. `case` takes the same
- A 1,486-byte JPEG that declares 64 x 34112 took 239.5 s and 1.3 GiB in 2.9.1. It takes 0.05 s
- All 11 hostile bench files finish in 0.71 s or less. PNG rows past the declared height are rebuilt up to a limit tied to the declared picture and the file size, so a 200 KB file cannot ask for a 22 megapixel hunt
- One pass that raises on a damaged file is recorded as a skip. The other passes still run

Speed
- PNG 4000 x 3000: 333.9 s and 3.3 GiB to 4.4 s and 0.25 GiB. JPEG 4000 x 3000: 174.8 s to 1.10 s. PNG 1024 x 1024: 25.3 s to 2.06 s
- Gym wall 23.5 s for 41 rows to 8.2 s for 75 rows
- `veilscan decode` on a clean 128 px PNG: 6.1 s to 1.28 s as a command, 0.82 s in process. The 1 s command bar is missed and reported
- Every speed change is exact. `tests/test_speed_equivalence.py` keeps the 2.9.1 loops as the reference

Hunt schema 3 (additive)
- Finding: `id`, `parent`, `chain`, `depth`, `tier` (`hit` or `info`)
- Result: `complete`, `budget`, `hit_count`, `info_count`
- `status` counts hits only. A clean standard JFIF JPEG is `empty`. 2.9.1 reported `findings` for every JPEG
- `finding_count` still counts every finding, and `info` findings stay in the list
- `docs/schema/findings.v3.json`

Layered extraction
- A decode ladder on extracted text: base64, base64url, base32, base85, hex, binary, decimal, percent, rot13, rot47, reversed, single-byte XOR. A rung is reported only when the flag pattern matches after it or the bytes are a file hunt can open
- zip, gzip, bzip2, xz, and tar are opened in memory, to depth 3. A member name is only ever a label
- A carved archive owns its members. Random bytes no longer produce carve hits

Structure, frames, metadata
- PNG: rows past the IHDR height, a stale IHDR CRC, and bytes after the image data
- JPEG: scan data past the declared height
- BMP: rows past the declared height
- Later frames and pages of GIF, APNG, WEBP, and TIFF
- EXIF by a bounded IFD walk: XP tags (UTF-16LE), UserComment by its character code, and the IFD1 thumbnail, in JPEG, PNG, TIFF, and WEBP
- LSB walks down the main diagonal. Readable text at the start of a bit stream is reported when it holds no flag
- PDF text drawn with a white fill is joined in drawing order. It is `info` unless it holds a flag

Case v2
- Files are chosen by content, not by name. A misnamed or extensionless carrier is hunted
- Every file gets a row: `flags`, `findings`, `empty`, `skipped` with the reason, or `failed` with the exception class
- `--workers`, `--include-text`, `--max-files`. Duplicate content is hunted once
- `case.json` schema 2. `docs/schema/case.v2.json`

Proof
- Gym: 75 required rows, TPR 1.0
- `veilscan gym --negatives`: 224 clean files, 0 with a flag, 0 with a hit. `--deep` is reported
- `scripts/bench_hunt.py` writes `docs/bench/hunt_latest.md`: latency, 11 hostile files, 2,400 mutated files, carve on random bytes
- Blind set: 15 files from ended public competitions, picked by a separate automated agent and run once on a frozen commit. 2 of 15 at default depth. Every miss is listed. Four techniques it showed are now gym rows. `docs/proof/`

Web app parity, engine side
- `tests/vectors/decode/`: 16 planted vectors, 24 clean covers, `manifest.json`, `constants.json`. The engine must match the manifest

Changes to know about
- `scan` and `decode` refuse archives and WAV, and name `veilscan hunt`
- An agent that read `status == "findings"` as "something is hidden" now gets that meaning. One that counted findings should read `hit_count`
- The default flag pattern knows FLAG, CTF, picoCTF, HTB, and THM. An event prefix such as `bcactf{...}` is reported as `ctf{...}`. Pass `--flag-re` for the event's format

Not in this release
- No stripper. No F5 extract. No encrypted decrypt. No JBIG2
- No Content Credentials or IPTC provenance read, and no new carrier kinds (OGG, AIFF, MP4, SVG, office files, Morse, DTMF). Both are planned for 3.1
- Hunt does not read a flag that is drawn in pixels, and it does not join a flag split across findings

# v2.9.1

MP3 ID3 text that a normal tag uses. Presence operating point unchanged.

- Frame ids may contain digits. TIT2, TPE1, TALB, and TRCK are read. A title frame no longer stops the walk, so a later comment is still read
- An ID3v2.3 extended header stores a size that excludes its own 4-byte field. Those tags are skipped correctly. ID3v2.4 already included that field and still works
- `--json` prints plain JSON. The CLI does not insert highlight codes into versions, scores, flags, or decoded text
- No stripper. No F5 extract. No nested ObjStm. No JBIG2

# v2.9.0

Field-recorder iXML. Presence operating point unchanged.

- RIFF `iXML` text: UTF-8, a UTF-8 BOM, or UTF-16 with a BOM
- Element text is the finding. A DOCTYPE or ENTITY block is not expanded
- Broken XML still yields the decoded string when it is readable
- A non-PCM WAVE still returns that note. Sample LSB and the spectrogram still need PCM 8/16 mono or stereo
- Gym row: wav-ixml-utf16. Required TPR stays 1.0
- No stripper. No F5 extract. No nested ObjStm. No JBIG2

# v2.8.0

WAV container text. Presence operating point unchanged.

- LIST/INFO fields, including UTF-16 with a BOM and UTF-16LE or UTF-16BE without one
- Broadcast Wave `bext` description (first 256 bytes)
- A non-PCM WAVE still returns that text. Sample LSB and the spectrogram still need PCM 8/16 mono or stereo
- Gym rows: wav-info-utf16, wav-bext-desc. Required TPR stays 1.0
- No stripper. No F5 extract. No nested ObjStm. No iXML claim

# v2.7.0

PDF object streams and xref streams. Presence operating point unchanged.

- ObjStm children join the Info, JavaScript, and embedded-file walks
- XRef stream dictionaries are trailers. Predictor 1 and PNG predictors 10-15
- A free xref entry is not the current Info
- If the index does not decode, the note is `xref stream index skipped` and the dictionary keys still apply
- Structure evidence adds objstm= and xrefstream=. Hunt schema stays 2
- Gym rows: pdf-objstm-info, pdf-objstm-js, pdf-objstm-embed, pdf-xref-free
- No stripper. No F5 extract. No encrypted decrypt. No white-text claim. No JBIG2. No nested ObjStm

# v2.6.0

Compressed audio hunt. Presence OP unchanged.

- MP3 and FLAC are hunt targets. `scan` refuses them instead of a PIL traceback
- ID3 text, including UTF-16, and FLAC Vorbis comments
- Optional `audio` extra (`miniaudio`) decodes PCM into the existing LSB, tone, and QR walks
- Verbatim FLAC keeps 16-bit sample LSB. A normal MP3 encode does not, so MP3 LSB is not a gym row
- Spectrogram letter OCR when `tesseract` is on PATH. A missing binary skips that gym row
- `veilscan case` includes `.mp3` and `.flac`
- Gym required TPR stays 1.0
- No stripper. No F5 extract. No object-stream expander. No unseen CTF image in this cut

# v2.5.0

PDF hunt. Presence OP unchanged.

- A PDF is a hunt target. `scan` refuses it instead of a PIL traceback
- Info, JavaScript, URI, Launch, embedded files, rendering-mode-3 text, comments, bytes after `%%EOF`, superseded revisions
- One-level recursion into embedded images and files
- Visible page text is not dumped. Own `%PDF` header is not a carve hit
- `veilscan case` includes PDF
- Gym required TPR stays 1.0. New rows: pdf-info, pdf-js, pdf-embed, pdf-trail, pdf-comment, pdf-invisible, pdf-incremental, pdf-nested-png
- No stripper. No F5 extract. No MP3/FLAC. No spectrogram OCR

# v2.4.0

Signal case. Presence OP unchanged.

- WAV PCM LSB: 8/16-bit, mono or stereo, per channel and interleaved, forward and reversed
- Spectrogram still (`spectrogram.png`). No OCR
- Exact-bin tone bytes (`VSPEC1`) and exact-bin QR
- One-level nested hunt for a zip member or trailing image/WAV that has no plaintext flag
- `veilscan case DIRECTORY` writes `case.json` (schema 1)
- Gym required n >= 20, required TPR 1.0
- No stripper. No FSNet retrain. F5/nsF5 still a note

# v2.3.1

DCT pair energy on inspect. PNG zTXt/iTXt decode plants. Presence OP unchanged.

- inspect JSON stamps `jpeg.dct_pair_34_43` next to luma_q(3,4)/(4,3)
- CLI prints `dct_pair(3,4)+(4,3)=` beside Q-table steps
- Keyless decode plants and reads PNG zTXt and iTXt (plus tEXt and JPEG COM)
- Gym required: `png-zTXt-flag`, `png-iTXt-flag`
- Score mix, present cut, and 128px lock unchanged. No stripper.

# v2.3.0

Hunt HUD. Presence OP unchanged.

- `report.png` two-pane hunt brief (source, bitplanes, flags, findings)
- `findings.json` schema 2: status, summary, flag_count, finding_count
- Default out dir `{stem}-veilscan-hunt`; `--no-report` skips it

# v2.2.0

JPEG known-tool hunt. Presence OP unchanged.

- Native JSteg DCT AC LSB extract via jpeglib (pip extra)
- `--wordlist` for PATH adapters (stegseek, steghide, outguess, jpseek)
- Gym `jsteg-flag.jpg` when jpeglib present; `steghide-password.jpg` skips without steghide
- F5/nsF5 is a note, not an extract
- No rockyou in git

# v2.1.0

zsteg-class hunt. Presence OP unchanged.

- Native channel/bit/order LSB walks (no Ruby zsteg)
- Palette-index LSB before RGB expand
- Bitplane sheet + QR on bit planes (`--out` writes bitplanes.png)
- `--deep` uses bits 0-7
- Gym 8/8: prior four plus zsteg-rgb-bit0, alpha-lsb, palette-lsb, bitplane-qr

# v2.0.0

Forensic hunt extract. Presence OP unchanged.

Public, source-available repo.

- `veilscan hunt FILE` carves trailing/embedded files, dumps PNG/JPEG/GIF/WEBP container text, harvests FLAG{}
- `veilscan gym` plants four eval fixtures (tEXt, JPEG COM, trailing zip, unknown PNG chunk)
- Decode token rail rejects short photo LSB TAG:VAL (PTQ:B7C). INV_WM:LEFT_EYE:2026 still scores
- JPEG50 leftover remains parked. No FSNet retrain. No remover

# v1.8.0

Q-table DCT inspect. No production retrain. JPEG50 DCT TPR leftover stays 0.46.

Live site: https://veilscan.jonbailey.xyz/

- `inspect_jpeg` / scan JSON / CLI print luma DQT steps at bins (3,4) and (4,3)
- DCT extras include `pair_34_43`. Score mix, present, and 128px lock unchanged
- Eval DCT amp 14 sits under Q50 luma steps ~51/56. No from-scratch Q50. No FSNet retrain

# v1.7.0

Native 128 windows on large stills. No production retrain.

Live site: https://veilscan.jonbailey.xyz/

- ResidualCNN and FSNet score four corners plus center at native 128, then mean. Exact 128 is one window.
- BSDS 256px identity DCT TPR 0.06 -> 1.00. JPEG70 DCT 0.08 -> 0.90. FPR at 0.67 stays 0.02.
- Do not replace the 128px camera sidecar. Generator present stays ~0.67.
- Stage D Q50 retrains from v1.3 rejected (FSNet-head jpeg_50 DCT 0.40 -> 0.30 / 0.34). 128px JPEG50 DCT ensemble TPR stays 0.46.

# v1.6.0

Confirmation. No production retrain. 128px BSDS camera sidecar unchanged.

Live site: https://veilscan.jonbailey.xyz/

- DIV2K PNG sidecar `op-v1.6.0-camera-div2k-locked-n50` ~0.796. Generator FPR 0.59 (identity PNG, no JPEG blend)
- BSDS 256px TPR collapsed. Do not replace 128px lock. FPR 0.02 at 0.67 is not a win
- LOAO holdout-dct: production DCT TPR 0.98 -> 0.08. Specialist is still real
- `--policy` and schema 5 blend unchanged. Default present stays generator

# v1.5.0

Camera policy CLI. Default present stays generator.

Live site: https://veilscan.jonbailey.xyz/

- `veilscan scan|inspect|batch --policy generator|camera|both`
- JSON `policy`. Camera sidecar still attached. Default generator even on JPEG files.
- Quality-aware blend from v1.4 unchanged. No retrain.

# v1.4.0

Quality-aware FSNet blend. Schema 5. No retrain.

Live site: https://veilscan.jonbailey.xyz/

- `jpeg_freq_weight` from Q-table: 0.25 at Q90+, ~0.48 at Q70, 0.70 at Q50
- JPEG50 DCT TPR holds 0.46. Identity LSB 0.06 -> 0.14 (lighter high-Q blend)
- Camera sidecar `op-v1.4.0-camera-locked-n50` ~0.756. Generator lock ~0.67 FPR 0.08
- Fusion `legacy`. Patchwork weight 0. No stripper.

# v1.3.0

DCT-heavy Q50 FSNet fine-tune. Web app lists inspect, JPEG container fields, and honest Q50 DCT limits.

Live site: https://veilscan.jonbailey.xyz/

- Fine-tuned v1.2 weights with `--families dct,dct,dct,dwt,spread,tree_ring`
- FSNet-head jpeg_50 DCT TPR 0.26 -> 0.40. Ensemble 0.32 -> 0.46
- Identity DCT and JPEG70 DWT held. Generator lock ~0.67 FPR on BSDS 0.08
- Camera sidecar `op-v1.3.0-camera-locked-n50` ~0.758
- Fusion `legacy`. Patchwork weight 0. ResidualCNN unchanged. No stripper.

# v1.2.0

Q50-aware FSNet fine-tune. Native JPEG path from v1.1 stays.

Live site: https://veilscan.jonbailey.xyz/

- Fine-tuned v1.0 FSNet on camera-train with `--jpeg-attacks jpeg_50,jpeg_50,jpeg_70,jpeg_90`
- From-scratch Q50 training run rejected (identity DCT TPR 0.96 -> 0.38)
- JPEG50 ensemble TPR@5%FPR: DCT 0.18 -> 0.32, DWT 0.42 -> 0.56, spread 0.30 -> 0.48, tree-ring 0.80 -> 0.94
- JPEG70 DWT 0.80 -> 0.88. Identity DCT held
- Camera sidecar `op-v1.2.0-camera-locked-n50` ~0.484. Generator lock ~0.67 FPR on BSDS 0.01
- Fusion `legacy`. Patchwork weight 0. ResidualCNN unchanged. No stripper. Source-available.

# v1.1.0

Native JPEG path. File bytes decide `jpeg_like`, not only 8x8 ringing.

Live site: https://veilscan.jonbailey.xyz/

- `jpeg_container` / `jpeg_quality_est` / `jpeg_subsampling` (schema 4)
- `jpeg_like` = JPEG SOI **or** blockiness >= 1.10
- Camera sidecar `op-v1.1.0-camera-locked-n50` ~0.739
- Generator 0.67 FPR on BSDS camera stills 0.66 -> **0.07** (lock not flipped)
- JPEG70 DWT TPR@5%FPR 0.30 -> **0.80** without retraining FSNet
- JPEG50 measured (DCT TPR 0.18). Not in the OP lock slice
- Identity LSB on JPEG rasters is no longer a field claim (PNG LSB unchanged)
- Fusion `legacy`. Patchwork weight 0. No stripper. Source-available.

# v1.0.0

First production cut. Presence ensemble plus keyless plaintext decode.

Live site: https://veilscan.jonbailey.xyz/

- JPEG-hardened FSNet (`jpeg_prob` 0.7, camera-train mix 0.35, no lsb)
- Honest JPEG70 camera DCT: FSNet TPR@5%FPR 0.75 (was 0.58). Ensemble 0.64 (was 0.44)
- JPEG-aware blend when `jpeg_like` (schema 3: `jpeg_like`, `jpeg_blockiness`)
- Camera sidecar `op-v1.0.0-camera-locked-n50` ~0.758. Generator lock ~0.67 unchanged
- LOAO holdout-dct: FSNet DCT TPR 0.94 -> 0.06. Specialist is real
- Patchwork still unsupported (weight 0). Fusion stays `legacy`
- Probe attacks covers as well as marked (v0.7 JPEG70 leak fixed)
- No stripper. Source-available.

# v0.9.0

Patchwork unsupported on camera stills.

- Keyless permutation-null pair-mean test (public pairing, not the secret key)
- Head AUC 0.50 / TPR@5%FPR 0.08 on BSDS n=24. YAML weight 0
- Generator lock, BSDS camera sidecar, and DIV2K confirmation unchanged
- Fusion stays `legacy`. No stripper

Source-available.

# v0.8.0

Second camera corpus (DIV2K valid-HR). Default `present` still not flipped.

- Fetch: `configs/camera_div2k_covers.manifest.json` (sha256 pinned). Extracted PNGs gitignored
- `--corpus-id` so a second pack cannot overwrite the BSDS camera OP
- DIV2K n=50 lock `op-v0.8.0-camera-div2k-locked-n50` threshold ~0.765
- FPR at generator 0.67 on DIV2K: 0.83. FPR at BSDS 0.753: 0.12
- Scan JSON `camera` sidecar stays BSDS. Fusion stays `legacy`
- Bench prints `fpr_at_locks` against existing generator and BSDS cuts

Source-available.

# v0.7.0

FSNet-lite retrain on BSDS500 train stills. Frozen test-64 stays the camera bench.

- Training run: `--covers data/covers/camera-train --cover-mix 0.4 --families dct,spread,dwt,tree_ring` (no lsb). Refuses the frozen test pack
- Camera sidecar `op-v0.7.0-camera-locked-n50` threshold ~0.753 (was ~0.817). `t_freq` 0.875 (was 1.0)
- Camera identity DCT TPR@5%FPR 0.96 (was 0.06). DWT 0.98. Spread 1.00. Tree-ring 0.90
- Generator lock unchanged (~0.67). Default `present` not flipped. Fusion stays `legacy`
- ResidualCNN unchanged. Patchwork on camera stills still unsupported
- `veilscan doctor` hash for FSNet is `6e45dbba4852c612679f3c1f957fc8040f0077c4826e0dfab9a9002b9472e580`
- Probe helper: `scripts/probe_fsnet.py`

Source-available.

# v0.6.0

Camera stills operating point. Default `present` still uses the generator lock.

- Sidecar `op-v0.6.0-camera-locked-n50` threshold ~0.817, FPR 0.05, n=50 BSDS500 test
- Generator lock unchanged (~0.67). Camera cover mean ~0.80, so 0.67 false-fires there
- Scan JSON `camera` sidecar; omitted only if the file is missing
- Fusion stays `legacy` (nested OR FPR 0.98 on camera). FSNet saturates on this pack
- LSB identity still separates (TPR@5%FPR 1.0). JPEG70 LSB and camera DCT do not
- `veilscan doctor` now reports the camera OP
- Extracted JPEGs stay gitignored. Archive sha256 pinned in the fetch manifest

Source-available.

# v0.5.1

Doctor, camera-cover fetch, optional scan-JSON camera sidecar.

- `veilscan doctor`: torch/cuda, checkpoint sha256 vs `checkpoints/manifest.json`, generator OP required, camera OP optional
- `scripts/fetch_camera_covers.py` + `configs/camera_covers.manifest.json` (BSDS500 test-64, extracted JPEGs gitignored)
- Scan JSON may include `camera` when `configs/operating_point.camera.json` exists; omitted otherwise
- Generator lock unchanged (`op-v0.4.0-locked-n50`). Camera FPR not measured until n>=50 bench
- `--covers --write-operating-point` writes the camera sidecar only; refuses to overwrite the generator lock

Source-available.

# v0.5.0

Local presence detector plus keyless plaintext reader.

- Locked generator-photo operating point (threshold ~0.67, FPR 0.05 on that slice)
- Scan JSON `family_hint` (schema 2)
- `veilscan inspect` (scan + decode + HUD)
- Scanline token hunt in CLI and on the web app
- Camera folder bench: `veilscan bench --covers DIR`
- Vectorized DCT / spread embeds
- FSNet `--families lsb` exits 2
- No stripper. Not a SynthID decoder.

Source-available.
