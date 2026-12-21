# VeilScan hunt contract

**Identity:** `veilscan hunt` extracts hidden payloads from authorized
image, WAV, MP3, FLAC, PDF, archive, and container files. `veilscan scan` stays the AWPD presence module.
No watermark remover.

Package: `3.1.0`. Public, source-available repo (see `LICENSE`).

## Parked leftover (do not retrain)

JPEG50 DCT ensemble TPR at 128px is 0.46. Eval amp 14 vs Q50 luma steps
~51/56. v1.8 inspect prints those steps. Do not retrain FSNet. Do not flip
default `present` (~0.67). Do not replace the 128px BSDS camera lock
(~0.756). No from-scratch Q50. No `specialist_or` fusion. No LSB on FSNet.

## v2.0.0 shipped (Phase 0 + Phase 1)

- `veilscan hunt FILE [--json] [--out DIR] [--flag-re] [--stop-on-flag]`
- `veilscan gym` plants four eval fixtures and scores extract TPR
- Native carve: trailing after PNG IEND / JPEG EOI, ZIP/PDF/RAR/7z/gzip magics
- All PNG text and unknown ancillary chunks (no PREFERRED_KEYS drop on hunt)
- JPEG COM + APPn + EXIF; GIF comments; WEBP chunks
- strings + FLAG{} harvest
- Decode token rail: short photo LSB `TAG:VAL` (PTQ:B7C) no longer `found`

Gym bar for this slice: 4/4 unaided, no Linux binaries.

## v2.1.0 shipped (Phase 2)

- Native zsteg-class walks: r/g/b/a/rgb/bgr/rgba x bits 0-3 (0-7 with `--deep`) x msb/lsb x row/col/snake
- zlib / file-magic / OPENSTEGO / CAMOUFLAGE harvest on packed bitstreams
- Palette-index LSB before PIL expand
- Bitplane sheet (`bitplanes.png`) + OpenCV QR on bit planes
- Gym +4: `zsteg-rgb-bit0`, `alpha-lsb`, `palette-lsb`, `bitplane-qr` (8/8)

Ruby zsteg is not imported. No Java Stegsolve.

## v2.2.0 shipped (Phase 3)

- Native JSteg DCT AC LSB plant+extract via `jpeglib` (pip extra, not a PATH binary)
- `--wordlist` for PATH adapters: stegseek, steghide, outguess, jpseek
- Missing adapter = skip note; gym required TPR still 1.0
- Gym `jsteg-flag.jpg` when jpeglib present; `steghide-password.jpg` when steghide plants
- F5/nsF5 extract is a note, not a claim
- No rockyou in git. No 2^32 seed brute in Python (stegseek --seed if on PATH)

## v2.3.0 shipped (Phase 4)

- `hunt --out DIR` writes `report.png` (HUD) + `findings.json` (schema 2) + carved blobs
- JSON: `status`, `summary`, `flag_count`, `finding_count` so an agent can parse flags without the HUD
- CLI default out dir `{stem}-veilscan-hunt` next to the file; `--no-report` skips it
- `--stop-on-flag` already shipped in v2.0

## v2.3.1 shipped (inspect stamp + PNG compressed text)

- inspect JSON `jpeg.dct_pair_34_43` next to luma_q(3,4)/(4,3); CLI prints the pair
- Keyless decode plants/reads PNG zTXt and iTXt. Gym `png-zTXt-flag` + `png-iTXt-flag`
- Score mix and present cut unchanged. No stripper.

## v2.4.0 shipped (signal case)

Phase 5, plus two hunt surfaces the single-file image loop did not have.

- `veilscan hunt FILE.wav` reads PCM 8/16 mono and stereo sample LSB (per channel, interleaved, forward and reversed, bit 0; `--deep` adds bits 1-2)
- Spectrogram still: `spectrogram.png` in `--out`. Magnitude only. No OCR
- Automated frequency hits: `VSPEC1` exact-bin bytes, and a QR drawn as exact-bin tones
- One-level nested hunt: a zip member or trailing blob with no plaintext FLAG is hunted again when it is an image or WAV (compressed PNG zTXt inside a zip)
- `veilscan case DIRECTORY` writes `case.json` (schema 1) with one flag list across images and WAVs
- Gym required count is at least 20 and required TPR stays 1.0. New required rows: gif comment, webp XMP, BMP LSB, column LSB, four WAV LSB layouts, tone bytes, zip-wrapped zTXt. Spectrogram QR is required when OpenCV can encode it
- Flag harvest keeps printable ASCII matches only, so a noisy bit plane cannot mint a second binary FLAG{}
- Presence OP unchanged. No stripper. No FSNet retrain

## v2.5.0 shipped (PDF hunt)

The v2.4.0 loop sniffed a PDF as `unknown`, `scan` threw a PIL error, and `hunt` reported the file's own `%PDF` header as a carved PDF.

- `sniff_kind` returns `pdf`. `scan` refuses a PDF and names `veilscan hunt`. Keyless image `decode` does not pretend to read one
- `veilscan hunt FILE.pdf` reads Info, JavaScript, URI and Launch actions, embedded files, rendering-mode-3 text, comments, bytes after the last `%%EOF`, and objects replaced by a later revision
- Embedded images and files are handed to the existing one-level image/WAV/PDF hunt. Flate image samples are rebuilt when they are 8-bit gray or RGB
- Visible page text is not a finding. Carve skips the file's own PDF header and magics that sit inside PDF streams
- `veilscan case` includes `.pdf`
- Gym required rows added: info, flate JavaScript, flate embedded file, trailing bytes, comment, flate invisible text, incremental revision, nested PNG zTXt. Required TPR stays 1.0
- No stripper. No object-stream or xref-stream expander. No white-text claim. Presence OP unchanged

## v2.6.0 shipped (compressed audio)

- `sniff_kind` returns `mp3` and `flac`. `scan` refuses both and names `veilscan hunt`
- ID3 text and a FLAC Vorbis comment are read with the stdlib. UTF-16 ID3 is a real hit, not an ASCII strings hit
- Optional extra `audio` (`miniaudio`) decodes PCM into the v2.4.0 LSB, tone, and QR walks. Core gym TPR does not depend on it
- Verbatim FLAC keeps planted 16-bit sample LSB. MP3 sample LSB is not a gym row
- Letters painted into the spectrogram are read with `tesseract` when it is on PATH. The magnitude still is still written
- `veilscan case` includes `.mp3` and `.flac`
- Gym rows: `mp3-id3`, `flac-comment`, `flac-lsb` (when miniaudio imports), `wav-spectrogram-ocr` (when tesseract is on PATH). Required TPR stays 1.0
- No stripper. No F5 extract. No object-stream expander. No unseen CTF image. Presence OP unchanged

## v3.0.0 shipped (bounded hunt, layered extract, case v2, blind set)

Plan: `docs/V3_UPGRADE_PLAN.md`. Numbers: `docs/RESULTS_v3.0.md`.

- **Budget.** `configs/hunt.yaml` caps input bytes, pixels, inflate per stream and per file, archive members, depth, nested hunts, frames, and wall time. A cap adds a named row to `budget.skipped` and sets `complete` to false. `--budget-ms`, `--max-pixels`, `--no-budget`
- **Schema 3, additive.** Finding `id`, `parent`, `chain`, `depth`, `tier`. Result `complete`, `budget`, `hit_count`, `info_count`. `status` counts tier `hit` only, so a clean JFIF JPEG is `empty`. A finding with a flag is always a hit. Schema: `docs/schema/findings.v3.json`
- **Pass registry.** Each reader is a pass with a name, the kinds it reads, and an order. A pass that raises is a named skip and the rest still run
- **Decode ladder.** base64, base64url, base32, base85, hex, binary, decimal, percent, rot13, rot47, reversed, single-byte XOR, chained. Reported only on a flag match or when the bytes are a file hunt can open
- **Archives.** zip, gzip, bzip2, xz, tar in memory, to depth 3. A carved archive owns its members
- **Structure.** PNG rows past the IHDR height, stale IHDR CRC, bytes after the image data. JPEG and BMP rows past the declared height. A rebuilt image is a new copy; the input is never changed
- **Frames and EXIF.** Later frames and pages of GIF, APNG, WEBP, TIFF. EXIF XP tags, UserComment, and the IFD1 thumbnail
- **LSB.** Diagonal order on every walk. Readable text at the start of a bit stream is a finding when it holds no flag
- **PDF.** Text drawn with a white fill, joined in drawing order. Tier `info` unless it holds a flag
- **Case v2.** Files chosen by content. One row per file: `flags`, `findings`, `empty`, `skipped`, `failed`. `case.json` schema 2, `docs/schema/case.v2.json`
- **Gym.** 75 required rows, TPR 1.0. `veilscan gym --negatives` hunts 224 clean files: 0 flags, 0 hits
- **Blind set.** 15 files from ended public competitions, run once on a frozen commit: 2 of 15 at default depth. Published with every miss in `docs/proof/`. This closes the old item 6. The blind number is never merged with the gym number
- `scan` and `decode` refuse archives and WAV and name `veilscan hunt`
- No stripper. No F5 extract. No encrypted decrypt. No JBIG2. Presence OP unchanged

## v2.9.1 shipped (ID3 text frames)

- `veilscan hunt FILE.mp3` reads ID3 text frames whose id contains a digit. TIT2 no longer stops the walk before a later comment
- An ID3v2.3 extended header is skipped by 4 plus the size field. ID3v2.4 still uses the syncsafe size that includes those 4 bytes
- `--json` is plain JSON. Terminal highlight codes are not mixed into the object
- No stripper. No F5 extract. No nested ObjStm. No JBIG2. Presence OP unchanged

## v2.9.0 shipped (iXML)

- `veilscan hunt FILE.wav` reads a top-level RIFF `iXML` chunk. UTF-8, a UTF-8 BOM, and UTF-16 with a BOM decode to element text. An ASCII strings walk does not see the UTF-16 plant
- A `<!DOCTYPE>` or `<!ENTITY>` block is not parsed. The decoded string is still harvested
- XML that does not parse still returns that string when it is readable
- A WAVE that is not PCM 8/16 mono or stereo still returns the note. Sample LSB and the spectrogram stay skipped
- Gym required row: wav-ixml-utf16. Required TPR stays 1.0
- No stripper. No F5 extract. No nested ObjStm. No JBIG2. Presence OP unchanged

## v2.8.0 shipped (WAV container text)

- `veilscan hunt FILE.wav` reads RIFF LIST/INFO text. UTF-16 with a BOM, and UTF-16LE or UTF-16BE without one, decode to a real string. An ASCII strings walk does not
- Broadcast Wave `bext` description is the first 256 bytes, cut at the first NUL
- A WAVE that is not PCM 8/16 mono or stereo still returns that text. The note stays: sample LSB and the spectrogram are skipped
- Gym required rows: wav-info-utf16, wav-bext-desc. Required TPR stays 1.0
- No stripper. No F5 extract. No nested ObjStm. No iXML claim. Presence OP unchanged

## v2.7.0 shipped (PDF object streams)

- `veilscan hunt FILE.pdf` expands `/ObjStm` (Flate, ASCIIHex, ASCII85). Child objects join the same Info, JavaScript, embed, and content walks
- `/XRef` stream dictionaries are trailers. The index is read for `/W` entries. Predictor 1 and PNG predictors 10-15. A type-0 entry is not the current Info
- If the index does not decode, the note is `xref stream index skipped` and the dictionary keys still apply
- Structure evidence adds `objstm=` and `xrefstream=`. Hunt schema stays 2
- Gym required rows: pdf-objstm-info, pdf-objstm-js, pdf-objstm-embed, pdf-xref-free. Required TPR stays 1.0
- No stripper. No F5 extract. No encrypted decrypt. No white-text claim. No JBIG2. No nested ObjStm. No unseen CTF image. Presence OP unchanged

## Still later (do not pretend they shipped)

- Carrier breadth (plan Phase 7): 24-bit and float PCM, AIFF, OGG, MP4 text, DTMF and Morse, zero-width text, SVG, office documents. Planned for 3.1
- Declared provenance (plan Phase 9): Content Credentials and IPTC read. Planned for 3.1
- Web app parity in `veilscan-web`. The engine side shipped as `tests/vectors/decode/`
- A flag drawn in pixels, and a flag split across findings
- A new blind set. The 3.0.0 set is spent
- F5/nsF5 extract (still a note)

## Rails

- Authorized files only. Extract is not strip.
- Generators / gym plants are eval-only.
- Optional PATH adapters never required for core gym.
- No unattended Gradio or uvicorn server.
- No Volatility, PCAP, or disk images.
- Every hunt is bounded by `configs/hunt.yaml`. A cap is named in the result, never silent.
- Gym required n >= 20 and TPR 1.0. The 3.0.0 bar is n >= 70.
- A gym number and a blind-set number are never reported as one number.
