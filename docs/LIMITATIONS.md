# Limitations (honest)

## Detection

- **LSB and Patchwork** vs modern nets: AWPD/FSNet leave-one-out accuracy was
  below 0.60. VeilScan therefore keeps classical bit-plane tests. Those tests
  themselves fail on latent-only generative marks.
- **Tree-Ring / Gaussian Shading / SynthID** in pixel space without inversion
  or a vendor verifier is weak. The circular-FFT detector is an approximation
  of Tree-Ring, not a replacement for DDIM inversion.
- **Single-image WMD** is undefined. WMD needs a clean reference set.
- **Untrained CNNs** skip until `checkpoints/*.npz` exist. This tree currently
  ships ResidualCNN + FSNet-lite checkpoints. They are complementary: Residual
  for LSB, FSNet for frequency. Do not train FSNet on LSB.
- **Calibration** against UniFreq-100K is not done (dataset not bundled).
  Generator OP: `configs/operating_point.json`. Camera sidecar:
  `configs/operating_point.camera.json` (BSDS500 test-64, n=50). n<50 is
  `provisional`. Do not quote either as ImageNet FPR.
- **Decision threshold** for default `present` is still the generator lock
  ~0.67 (`op-v0.4.0-locked-n50`). BSDS camera FPR at that cut is 0.08.
  The camera sidecar cut is ~0.756 (`op-v1.4.0-camera-locked-n50`).
  DIV2K PNG confirmation ~0.796 with generator FPR 0.59. BSDS 256px TPR
  recovered in v1.7 via native 128 windows (identity DCT 0.06 -> 1.00);
  128px lock stays. LOAO holdout-dct still collapses. Schema 5
  `jpeg_freq_weight`. Default `present` is not flipped. JPEG50 DCT
  TPR@5%FPR at 128px is 0.46 (eval amp 14 vs Q50 luma steps ~51/56;
  v1.8 inspect prints those steps).
- Fusion mode stays `legacy`. specialist-OR FPR was 0.14 vs 0.05 in-sample.
  Nested even/odd holdout is reported under `ab.nested_holdout`; do not flip
  OR unless that nested FPR also holds.
- **JPEG70 LSB** dies on camera stills (TPR@5%FPR 0.08). Identity LSB on
  a JPEG raster is also not a field path after the container blend
  (TPR@5%FPR 0.06). PNG LSB is unchanged. Frequency JPEG70 DWT TPR is
  0.88. JPEG50 DCT TPR at 128px is 0.46. Quote `docs/RESULTS_v1.3.md`,
  `docs/RESULTS_v1.7.md`, and `docs/RESULTS_v1.8.md`.
- **Patchwork is unsupported** on camera stills. A keyless permutation-null
  pair-mean test (v0.9) is AUC 0.50 / TPR@5%FPR 0.08 on BSDS n=24. Camera
  ensemble TPR stays ~0.02-0.10. YAML weight is 0 so the head cannot pollute
  `full_mean`. A keyed specialist would be a new model, not this head.

## Robustness

JPEG, downscale, and diffusion regeneration destroy or hide many spatial marks.
A high score on a pristine PNG can collapse after social-media re-encode.
Spatial LSB usually dies at JPEG Q70 / Telegram recompress; frequency marks
may retain. The bench prints both numbers. Patchwork is measured; if TPR stays
weak it is labeled unsupported rather than given a fake YAML weight.

## Compute

Classical+frequency path: CPU, seconds per megapixel.
FSNet-lite / residual CNN training: needs CUDA PyTorch for comfort. The
machine has an RTX 4080; the default torch install at authoring was CPU-only.

## Decode

v0.5 recovers **keyless plaintext** and **localizes** LSB patches:

- sequential LSB in the full raster and in blindly found tiles
- PNG `tEXt` / `zTXt` / `iTXt`
- JPEG COM and common EXIF comment tags
- LSB-plane QR (OpenCV)
- optional JSteg (quantized DCT AC LSBs) when `jpeglib` is installed

A small LSB rectangle is sequential only inside that box. Short headers often
fit on one scanline (RGB interleaved). v0.3.2 scans each row for NUL-framed
tokens like `INV_WM:LEFT_EYE:2026` without coordinates. Tile autocorrelation
still localizes longer patches.

It will not print encrypted stego (Steghide / OpenStego with a password),
SynthID, Digimarc, Tree-Ring payloads, or HiDDeN-class neural marks.

`veilscan hunt` is a separate extractor: container text, trailing/embedded
files, archives, a decode ladder for common text encodings, FLAG{} harvest,
zsteg-class LSB, palette-index LSB, bitplane QR, later frames, structure
checks, native JSteg, optional PATH adapters with `--wordlist`, and a hunt
HUD PNG. Every hunt runs under the budget in `configs/hunt.yaml`.
Steghide/OutGuess/JPHide extract only if those binaries are on PATH.
F5/nsF5 extract is not implemented. Do not vendor rockyou.
PDF hunt expands Flate, ASCIIHex, and ASCII85 object streams and reads
xref-stream trailers (predictor 1 and PNG predictors 10-15). A free xref
entry is not the current Info. It does not decrypt, rebuild JBIG2, or
expand a nested object stream.
WAV hunt reads LIST/INFO text (including UTF-16), the bext description, and
iXML element text (UTF-8 or UTF-16). It does not expand XML entities, and it
does not read sample LSB from a non-PCM WAVE.
Short photo LSB tokens like PTQ:B7C are not decode hits.

v3.0 hunt limits, several of them shown by the blind set in
`docs/RESULTS_v3.0.md` (2 of 15 files at default depth):

- Hunt does not read a flag that is drawn in pixels: faint text, a picture
  in an old PDF revision, or a picture that shows only after a damaged file
  is repaired. It reports the structure (trailing bytes, hidden rows,
  superseded objects) and stops there.
- Hunt does not repair a PNG with a damaged signature or chunk names. Such a
  file is sniffed as `unknown`.
- Hunt does not join a flag that is split across several findings.
- PNG rows past the declared height are rebuilt up to the largest of
  `max_inflate_bytes`, four times the declared picture, and 32 times the
  file size. A flat picture cut to a small part of its height can reach
  that. The result then names the rows not hunted and `complete` is false.
  Raise `max_inflate_bytes` or pass `--no-budget` to hunt them all.
- No Morse, DTMF, or pitch decoder. No network capture reader. WAV sample
  LSB still needs PCM 8 or 16 bit.
- The default flag pattern knows FLAG, CTF, picoCTF, HTB, and THM. Another
  event's `name{...}` is reported as `ctf{...}` when the name ends in "ctf",
  and as plain text otherwise. Pass `--flag-re` for the event's format.
- Flag-shaped text is reported wherever it is stored. A README that shows
  the flag format with a placeholder yields a flag that is not the answer.
- LSB walks are row, column, snake, and main diagonal. Another order, a
  keyed order, or a stride is not read.
- PDF white-fill text is read from `g`, `rg`, and `k` fills with single-byte
  strings. Text in a two-byte font encoding, and text hidden by a matching
  non-white background, is not read. White text is tier `info` unless it
  holds a flag, because a white title on a dark banner is ordinary.
- Readable text at the start of a bit stream needs 24 printable bytes. A
  shorter hidden note with no flag is not reported.
- GIF and animated WEBP later frames are composited before the pixel
  passes. A TIFF page and an APNG frame are read as stored.
- MPF trailing images and free-text EXIF tags stay hits.
- The JPEG and BMP hidden-row findings are structural. They say the file
  holds more rows than it declares, not that the rows hold a payload.
- At default depth a large image ends `complete = false` when the bit-plane
  QR sweep meets its area cap. The skip is named. `--deep` runs every plane.
- Keyless `decode` reads a bit-plane QR only inside an LSB hotspot. `hunt`
  reads the whole plane.
- The negative set is synthetic. 0 hits in 224 files is a statement about
  those shapes, not about every editor's output.
- The blind set was picked by a separate automated agent, not by a human
  third party, and it is now spent.
An agent should read `findings.json` flags, not OCR the HUD.
Spatial LSB usually dies after JPEG / Telegram recompress. Hotspots can
still mark the patched region. A recovered string is not proof of authorship.

## Legal

A VeilScan score is not a copyright determination and not evidence of a
specific generator.
