# VeilScan (folder rules)

Local watermark presence detector plus keyless decode plus forensic hunt extract.

- Package: `src/veilscan`
- Docs: `docs/RESEARCH.md`, `docs/ARCHITECTURE.md`, `docs/ETHICS.md`
- Do not add watermark removal.
- Generators, `embed-text`, and `gym` plants are eval-only.
- Deep detectors must skip when no checkpoint exists.
- Do not leave Gradio or uvicorn running as a background service.
- ASCII punctuation in public files. UTF-8 no BOM.
- Tests: `py -3 -m pytest` from this folder after `pip install -e .`
- CLI: `py -3 -m veilscan scan PATH`, `decode PATH`, `hunt PATH`, `gym`
- Science leftover (parked): JPEG50 DCT TPR 0.46. Do not recook FSNet. Do not
  flip `present`. Do not replace 128px BSDS lock. No from-scratch Q50.
- Hunt contract: `docs/NEXT_MASSIVE_UPGRADE.md`. v2.9.1 reads ID3 frames whose id contains a digit, and an ID3v2.3 extended header. v2.9.0 reads WAV iXML (UTF-8 or UTF-16, no entity expansion). v2.8.0 reads LIST/INFO (including UTF-16) and the bext description. v2.7.0 expands PDF object streams and xref streams. v2.6.0 hunts MP3 and FLAC
  (ID3, Vorbis comment, optional miniaudio PCM, tesseract spectrogram letters).
  v2.5.0 PDF hunt and the v2.4.0 signal case stay. Gym required n >= 20 and TPR 1.0.
- Fusion `peak_ok` lives in `configs/default.yaml`, not hardcoded.
