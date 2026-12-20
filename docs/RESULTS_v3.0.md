# VeilScan v3.0.0

Bounded, fast `hunt`. Layered extraction. `case` v2. A blind external set.
Presence numbers are not rerun and did not move: generator lock
`op-v0.4.0-locked-n50` (~0.67), BSDS camera sidecar (~0.756), JPEG50 DCT TPR
0.46 at 128 px. No checkpoint, score mix, or `present` cut changed.

Package: `3.0.0`. Hunt schema 3. Case schema 2. Plan: `docs/V3_UPGRADE_PLAN.md`.

Every number below is from one machine: 4 CPUs (Intel Xeon), 15.6 GiB RAM,
Linux x86_64, Python 3.12.3, numpy 2.5.5, OpenCV 5.1.0, Pillow 13.0.0,
jpeglib and miniaudio installed, `tesseract` on PATH, `steghide` absent.
Covers are synthetic and seeded. The tables are written by
`scripts/bench_hunt.py` to `docs/bench/hunt_latest.md` and `.json`.

There are two kinds of evidence here and they are kept apart. The gym plants
a payload with the same code base that extracts it. The blind set is files
nobody on the hunt side had seen. The two numbers are never added together.

## Bars

| Bar (plan section 6) | v2.9.1 | v3.0.0 | Limit | Result |
|----------------------|--------|--------|-------|--------|
| Gym required rows | 41 | 75 | at least 70 | pass |
| Gym required TPR | 1.0 | 1.0 | 1.0 | pass |
| Gym wall, all rows | 23.5 s | 8.2 s | 15 s | pass |
| Gym raster row, median | about 1.05 s | 0.028 s | 0.3 s | pass |
| Negative set n | 60 | 224 | at least 200 | pass |
| Files with a false flag | 0 of 60 | 0 of 224 | 0 | pass |
| Files with a hit, default depth | 20 of 60 (all JPEG) | 0 of 224 | at most 0.02 | pass |
| Files with a false flag, `--deep` | not measured | 0 of 224 | reported | pass |
| Carve hits on 32 MiB random bytes | 6 | 0 (3 seeds) | 0 | pass |
| Keyless `decode` false finds | 0 of 200 | 0 of 200 | 0 | pass |
| `hunt` PNG 1024 x 1024 | 25.3 s | 2.06 s (slowest of 3 covers) | 3 s | pass |
| `hunt` PNG 4000 x 3000 | 333.9 s, 3.3 GiB | 4.42 s, 0.25 GiB | 20 s, 1.5 GiB | pass |
| `hunt` JPEG 4000 x 3000 | 174.8 s | 1.10 s | 15 s | pass |
| `decode` clean PNG 128 x 128, whole command | 6.1 s | 1.28 s | 1 s | **miss** |
| `decode` clean PNG 128 x 128, in process | - | 0.82 s | 1 s | pass |
| 1,486-byte JPEG declaring 64 x 34112 | 239.5 s, 1.3 GiB | 0.05 s, budget note | 2 s | pass |
| Slowest of 11 hostile files | - | 0.71 s | 2 s | pass |
| PNG zTXt inflating to 512 MiB | 25.4 s, pixel passes lost | 0.12 s, 18.4 MiB extra, pixel flag found | 1 s, 64 MiB | pass |
| Any file, default budget | unbounded | stops at the budget plus one pass, `complete = false`, skip named | - | pass |
| Mutation run | 0 unhandled in 420, one input ran 238 s | 0 unhandled in 2,400, 0 over budget, slowest 1.55 s | 0 in at least 2,000 | pass |
| Blind set | none | run once, n = 15, 2 default-depth hits, misses listed | n at least 10, one hit | pass |
| Blind set, in-scope TPR at default depth | - | 0.33 (2 of 6), or 0.13 (2 of 15) on the strict reading | target 0.5, not gated | **miss** |

Two misses, both reported as they are.

**The `decode` command.** The plan measured `veilscan decode` as a command:
interpreter start, imports, decode, and the report PNG. That is 1.28 s
against 1 s. The decode call itself is 0.82 s. The rest is about 0.2 s of
imports and about 0.2 s for the report. The command is 4.7 times faster than
2.9.1. The remaining cost is 58,536 small window reads that v1.8 behavior
requires one by one, so no further exact speed-up was found. The bar is not
edited.

**Blind in-scope TPR.** See the blind section.

## Gym

75 required rows, 75 hits, TPR 1.000. Wall 8.2 s, hunt time 4.3 s, peak RSS
104 MiB. 43 raster rows: median 28 ms, 90th percentile 262 ms, slowest
558 ms. One optional row is skipped (`steghide-password`, tool absent).

Rows added in 3.0.0:

| Group | Rows |
|-------|------|
| Encodings | enc-base64, enc-base32, enc-base85, enc-hex, enc-binary, enc-decimal, enc-url, enc-rot13, enc-rot47, enc-reversed, enc-base64-twice, enc-xor-trailing |
| Archives and depth | zip-in-zip, trailing-gzip, tar-member, xz-member, bzip2-member, depth3-chain |
| PNG structure | png-ihdr-height, png-ihdr-crc-stale, png-after-idat |
| Frames and pages | gif-frame2-qr, apng-frame2-qr, tiff-page2-qr |
| EXIF text | jpeg-exif-xpcomment, jpeg-exif-usercomment, png-exif-xpcomment, tiff-xpcomment, webp-exif-xpcomment, jpeg-exif-thumbnail |
| Burned from the blind set | lsb-diagonal-blue, lsb-diagonal-cycle, bmp-header-height, pdf-white-fill |

Each new plant checks that the ASCII flag is not in the file bytes. The
family, method, and flag of every 2.9.1 row are pinned in
`tests/golden/gym_v2_9_1.json` and did not change.

## Negative set (clean files)

224 files, 16 of each kind: PNG, JPEG, BMP, GIF, WEBP, TIFF, WAV, FLAC, MP3,
PDF, zip, gzip, text, random bytes. They include baseline and progressive
JPEGs at six qualities, camera EXIF, a PNG Software key, a stock GIMP
comment, an ImageMagick raw profile dump, palette and gray PNGs, two-frame
GIFs, two-page TIFFs, a PDF with a white title on a dark banner, and stored
and deflated archive members.

| Depth | n | Files with a flag | Files with a hit | Incomplete | Wall s | Slowest ms |
|-------|---|-------------------|------------------|------------|--------|------------|
| default | 224 | 0 | 0 | 0 | 10.4 | 411 |
| `--deep` | 224 | 0 | 0 | 0 | 120.4 | 7895 |

A clean standard JFIF JPEG reports `empty`. In 2.9.1, 20 of 20 clean JPEGs
reported `findings` because the JFIF header itself was listed as a hit. The
header is still listed, with tier `info`.

This set is synthetic. It holds the shapes that were known to cause a false
hit. The blind set found two more (below), and both are now in this set.

## Latency

Median of 3 fresh processes, report folder written. The 12 MP rows use 2.

| File | Time s | Peak RSS MiB | Status | Complete |
|------|--------|--------------|--------|----------|
| PNG 1024 x 1024, photo | 0.97 | 105 | empty | yes |
| PNG 1024 x 1024, sine | 2.06 | 105 | empty | yes |
| PNG 1024 x 1024, texture | 1.57 | 105 | empty | yes |
| PNG 4000 x 3000, photo | 3.36 | 256 | empty | yes |
| PNG 4000 x 3000, sine | 4.42 | 252 | empty | yes |
| JPEG 4000 x 3000, photo | 1.10 | 203 | empty | yes |
| JPEG 4000 x 3000, texture | 1.07 | 207 | empty | yes |
| `decode` PNG 128 x 128, in process | 0.82 | 63 | not found | - |
| `decode` PNG 128 x 128, whole command | 1.28 | - | not found | - |

## Hostile input

Each file is small on disk and large when opened without a cap. Every row
ends `complete = false` and names what was skipped.

| File | Bytes | Time s | Extra RSS MiB | Skip named |
|------|-------|--------|---------------|------------|
| JPEG declaring 64 x 34112 | 1,486 | 0.05 | 4.5 | pixel passes: scan data is too short for the declared size |
| JPEG declaring 65500 x 65500 | 1,486 | 0.04 | 4.4 | pixel passes: over `max_pixels` |
| PNG zTXt, 512 MiB inflated | 546,369 | 0.12 | 18.4 | zTXt chunk: inflate cap per stream. Pixel flag still found |
| PNG iTXt, 512 MiB inflated | 546,372 | 0.12 | 18.5 | iTXt chunk: inflate cap per stream. Pixel flag still found |
| PNG declaring 60000 x 60000 | 24,516 | 0.01 | 0.3 | pixel passes: over `max_pixels` |
| PNG with 200 MiB of surplus image data | 203,905 | 0.71 | 78 | image data past the declared rows: counted 65 MiB, the stream holds more. Hidden rows: rebuild limit 8 MiB, 155,116 of 176,904 rows not hunted |
| zip with a 256 MiB member | 261,028 | 0.03 | 8.5 | member: inflate cap per stream |
| zip with 5,000 members | 526,684 | 0.57 | 4.2 | member cap 256 of 5,000 |
| zip nested 12 deep | 1,135 | 0.01 | 0.1 | depth cap 3 |
| gzip, 512 MiB inflated | 521,844 | 0.04 | 16.9 | inflate cap per stream |
| PDF Flate stream, 512 MiB inflated | 522,293 | 0.08 | 17.8 | inflate cap per stream |

The slowest row is the PNG with surplus image data, 0.71 s. The plan's 2 s
bar names the crafted JPEG only. The bench holds every hostile file to 2 s.

The surplus row took 3.1 s and 322 MiB before a late fix: 200 KB on disk made
hunt rebuild and search about 22 megapixels of rows past the declared height.
The rows rebuilt are now limited to the largest of `max_inflate_bytes`, four
times the declared picture, and 32 times the file size. A cut photo or
screenshot stays under that and is rebuilt in full. A flat picture that
compresses more than 32 to 1 and is cut to under a fifth of its height can
reach the limit; the result then says how many rows were not hunted.

Wall budget on a PNG 1024 x 1024: `--budget-ms` 1, 50, 250, 1000 stopped at
1.1, 80, 471, and 1033 ms. The check runs between passes and inside the long
loops, so the overrun is at most one pass.

Mutation run: 2,400 damaged copies of 77 gym files (bit flips, truncation,
zero and 0xFF runs, duplicated, deleted, spliced, and inserted spans, edited
length fields), seed 3000. 0 unhandled exceptions, 0 passes that failed
inside the driver, 0 runs over budget, 42 incomplete, slowest 1.55 s.

## Blind external set

This closes contract item 6 ("one live unseen CTF image as external proof").

**What it is.** 15 challenge files from 11 ended public competitions
(2019 to 2024), stego and forensics categories: 7 PNG, 1 BMP, 3 WAV, 2 PDF,
1 zip, 1 file with no extension. `docs/proof/blind_manifest.json` lists each
file's source URL, SHA-256, event, the event's public flag prefix, and the
SHA-256 of the flag. The files and the flag text are not in the repository.

**Who picked it.** A separate automated agent with no access to the hunt code
or this branch. It is not a human third party, and the plan asked for
"someone who has not worked on the hunt code". Its rule: a seeded random
draw, stratified by file type, at most two files per event, from every
single-file stego or forensics challenge of 20 MB or less in a fixed list of
public organizer and participant archives. Files were not filtered by
technique, difficulty, or tool.

**How it was run.** Once, at commit `a1b0405`, before any hunt-side process
opened a file or the answer sheet. Three passes per file: default options,
`--deep`, and `--flag-re` set to the event's public flag format. A hit means
the SHA-256 of a flag that hunt reported equals the recorded hash.
Result: `docs/proof/blind_result.json`.

| Pass | Hits | n |
|------|------|---|
| default | 2 | 15 |
| `--deep` | 2 | 15 |
| event flag format | 2 | 15 |

Release gate (the run happened, n at least 10, published with misses, one
unaided default-depth hit): met.

Per file, at the frozen commit:

| # | Event | File kind | default | `--deep` | Time s (default, deep) | Status | In scope | How the flag is hidden |
|---|-------|-----------|---------|----------|------------------------|--------|----------|------------------------|
| 1 | BCACTF 4.0 | png | miss | miss | 0.73, 1.79 | findings | yes | Split in three: PNG Author text, a text file in an appended zip, LSB bits |
| 2 | picoCTF 2022 | png | **hit** | **hit** | 0.91, 0.52 | flags | yes | RGB LSB, row order |
| 3 | HeroCTF v3 | png | miss | miss | 0.05, 0.05 | findings | no | Chunks shuffled; the flag is drawn in the repaired picture |
| 4 | ImaginaryCTF 2024 | bmp | miss | miss | 1.99, 5.40 | empty | no | Header height cut; hidden rows hold a program that must be reversed |
| 5 | picoCTF 2019 | png | **hit** | **hit** | 0.45, 1.59 | flags | yes | RGB LSB, row order |
| 6 | HeroCTF v6 | png | miss | miss | 2.57, 10.45 | empty | yes | Blue LSB down the main diagonal |
| 7 | BCACTF 4.0 | png | miss | miss | 1.47, 18.31 | empty | yes | LSB down the diagonal, channel R, G, B in turn |
| 8 | HeroCTF v4 | png | miss | miss | 2.52, 8.35 | empty | no | Drawn in nearly the background color |
| 9 | TJCTF 2023 | wav | miss | miss | 1.44, 1.42 | findings | no | Morse code audio |
| 10 | BCACTF 5.0 | wav | miss | miss | 0.01, 0.01 | empty | no | A network capture behind a WAV header; part of the flag is drawn in a picture |
| 11 | BCACTF 5.0 | wav | miss | miss | 0.20, 0.20 | empty | no | Each musical note is a hex digit |
| 12 | UTCTF 2024 | pdf | miss | miss | 1.27, 15.73 | findings | no | An earlier revision holds the flag as a picture |
| 13 | HeroCTF v3 | pdf | miss | miss | 0.02, 0.02 | empty | yes | White characters scattered through the page text |
| 14 | BuckeyeCTF 2023 | zip | miss | miss | 24.72, 40.01 | flags | no | 18 bird photos; the answer needs outside knowledge and is not in the file |
| 15 | picoCTF 2019 | unknown | miss | miss | 0.03, 0.00 | empty | no | Damaged PNG that must be repaired; the flag is drawn in the picture |

**Scope.** The plan excludes only a file that needs a password, a key, or F5.
None of the 15 does, so on that strict reading the in-scope TPR is 2 of 15,
0.13. "In scope" in the table is narrower and is this note's own reading: the
flag is stored in the file as text, bits, or an embedded file, and reaching
it needs no outside knowledge, no reverse engineering, no signal decoder hunt
does not have, and no reading of drawn pixels. Six files meet it. Hunt got 2
of 6, 0.33. Both readings miss the 0.5 target.

**What the misses showed.**

- Files 6 and 7: hunt had no diagonal walk. A reader that tries row, column,
  and snake order is not a reader for every order.
- File 13: hunt read rendering-mode-3 text and did not read white text.
- File 1: hunt reported two of the three parts (the Author text and the text
  file in the appended zip) as findings. It does not join parts, and the LSB
  part is a fragment with no flag prefix. Still a miss.
- File 4: hunt said `empty` for a BMP that holds 32 more rows than its header
  declares. The flag itself stays out of reach, but the structure finding was
  in scope and missing.
- File 14: hunt reported a flag that is not the answer. A README inside the
  zip shows the flag format with a placeholder. That is one false flag in 15
  files. Hunt reports flag-shaped text wherever it is stored; it does not
  know a placeholder from an answer.
- File 14 also listed 31 hits that were ordinary metadata: ImageMagick raw
  profile dumps and a stock GIMP comment. The synthetic negative set had
  neither shape.
- Files 2, 8, and 14 ended `complete = false` at default depth. The cause is
  the bit-plane QR area cap on a large image, which is named in the result.
- Nine files hide the flag in a way hunt does not attempt: drawn pixels that
  need a person or OCR after a repair, audio codes, a network capture,
  reverse engineering, outside knowledge.

**Burn.** Each in-scope technique is now a hand-planted gym row, and the two
false-hit shapes are in the negative set:

| Miss | Code | Gym or negative row |
|------|------|---------------------|
| 6, 7 | `diag` order on every LSB walk, plus a channel-cycling walk | lsb-diagonal-blue, lsb-diagonal-cycle |
| 6 | Readable text at the start of a bit stream is reported when it holds no flag | lsb-diagonal-blue |
| 13 | PDF text drawn with a white fill, joined in drawing order | pdf-white-fill |
| 4 | BMP rows past the declared height, reported and hunted | bmp-header-height |
| 14 | Stock PNG comments and raw profile dumps are tier `info` | negative PNG rows |

Not burned: joining a flag split across findings (file 1), and the nine
out-of-scope techniques. They are listed in `docs/LIMITATIONS.md`.

**After the burn, on the same files.** This is not a blind number. The set is
spent, and the code was written with these files open.
`docs/proof/blind_after_burn.json`, commit `45d8a1c`:

| Pass | Hits | Flag text present but not reported as a flag | n |
|------|------|----------------------------------------------|---|
| default | 2 | 3 (files 6, 7, 13) | 15 |
| `--deep` | 2 | 3 | 15 |
| event flag format | 5 | 0 | 15 |

At default depth the three recovered files are not hits because the default
flag pattern knows the prefixes FLAG, CTF, picoCTF, HTB, and THM. File 7's
`bcactf{...}` is reported as `ctf{...}`, and `Hero{...}` in files 6 and 13
is reported as text. With `--flag-re` set to the event's format, all three
are hits. A later claim about unseen files needs a new set.

## What did not change

- `scan`, the ensemble, every checkpoint, and both operating points.
- The v1.8 decode rails: accept score, token rule, minimum lengths, key
  lists, and window policy. `tests/vectors/decode/manifest.json` pins 16
  planted vectors and 24 clean covers, and the engine must match it.
- No watermark removal. Generators, `embed-text`, and gym plants stay
  eval-only.

## Deferred to 3.1

- Carrier breadth (plan Phase 7): 24-bit and float PCM, AIFF, OGG, MP4
  text, DTMF and Morse, zero-width text, SVG, and office documents. Blind
  file 9 (Morse) is one of these.
- Declared provenance (plan Phase 9): Content Credentials and IPTC read.
- The web app (`veilscan-web`) side of Phase 8. The engine side shipped: shared
  decode vectors and a constants export.
