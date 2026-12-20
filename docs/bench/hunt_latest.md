# Hunt bench

VeilScan 3.0.0. Written by `scripts/bench_hunt.py`. Synthetic seeded covers.

Machine: 4 CPUs (Intel(R) Xeon(R) Processor), 15.6 GiB RAM, Linux-6.12.120+-x86_64-with-glibc2.39, Python 3.12.3, numpy 2.5.5, OpenCV 5.1.0, Pillow 13.0.0.

## Bars

| Bar | Measured | Limit | Result |
|-----|----------|-------|--------|
| required rows >= 70 | 75 | 70 | pass |
| required TPR 1.0 | 1 | 1 | pass |
| gym wall <= 15 s | 8.23 s | 15 s | pass |
| raster row median <= 0.3 s | 0.028 s | 0.3 s | pass |
| n >= 200 | 224 | 200 | pass |
| flag FPR 0 | 0 | 0 | pass |
| hit FPR <= 0.02 (default depth) | 0 | 0.02 | pass |
| flag FPR 0 with --deep | 0 | 0 | pass |
| hunt PNG 1024x1024 <= 3 s | 2.062 s | 3 s | pass |
| hunt PNG 4000x3000 <= 20 s | 4.424 s | 20 s | pass |
| hunt PNG 4000x3000 <= 1.5 GiB | 0.25 GiB | 1.5 GiB | pass |
| hunt JPEG 4000x3000 <= 15 s | 1.097 s | 15 s | pass |
| decode clean PNG 128x128 <= 1 s, in process | 0.824 s | 1 s | pass |
| decode clean PNG 128x128 <= 1 s, whole command with report | 1.276 s | 1 s | MISS |
| JPEG declaring 64x34112 <= 2 s | 0.053 s | 2 s | pass |
| JPEG declaring 64x34112 has a budget note | yes | yes | pass |
| zTXt 512 MiB <= 1 s | 0.12 s | 1 s | pass |
| zTXt 512 MiB <= 64 MiB extra RSS | 18.4 MiB | 64 MiB | pass |
| zTXt 512 MiB pixel passes run | yes | yes | pass |
| slowest hostile file <= 2 s | 0.714 s | 2 s | pass |
| every hostile file names its skips | 11 | 11 | pass |
| carve hits on 32 MiB random = 0 | 0 | 0 | pass |
| decode false finds 0 of 200 | 0 | 0 | pass |
| mutation n >= 2000 | 2400 | 2000 | pass |
| unhandled exceptions 0 | 0 | 0 | pass |
| runs over budget 0 | 0 | 0 | pass |

## Gym

Required rows 75, hits 75, TPR 1.000. Wall 8.2 s, hunt time 4.3 s, peak RSS 104.3 MiB.
Raster rows 43, median 27.6 ms, 90th percentile 261.7 ms, slowest 558.0 ms. All rows median 27 ms, slowest 558.0 ms.
Skipped (optional tool or extra missing): steghide-password.

## Negative set (clean files)

| Depth | n | Files with a flag | Files with a hit | Incomplete | Wall s | Slowest ms |
|-------|---|-------------------|------------------|------------|--------|------------|
| default | 224 | 0 | 0 | 0 | 10.4 | 411.2 |
| deep | 224 | 0 | 0 | 0 | 120.4 | 7895.4 |

| Kind | n | Hit files, default | Hit files, --deep |
|------|---|--------------------|-------------------|
| png | 16 | 0 | 0 |
| jpeg | 16 | 0 | 0 |
| bmp | 16 | 0 | 0 |
| gif | 16 | 0 | 0 |
| webp | 16 | 0 | 0 |
| tiff | 16 | 0 | 0 |
| wav | 16 | 0 | 0 |
| flac | 16 | 0 | 0 |
| mp3 | 16 | 0 | 0 |
| pdf | 16 | 0 | 0 |
| zip | 16 | 0 | 0 |
| gzip | 16 | 0 | 0 |
| text | 16 | 0 | 0 |
| random | 16 | 0 | 0 |

## Latency

Median of 3 fresh processes (12 MP rows: one fewer). Report folder written.

| File | Time s | Peak RSS MiB | Status | Complete |
|------|--------|--------------|--------|----------|
| png-1024-photo | 0.97 | 105.4 | empty | yes |
| png-1024-sine | 2.06 | 105.1 | empty | yes |
| png-1024-texture | 1.57 | 105.2 | empty | yes |
| png-4000x3000-photo | 3.36 | 256.1 | empty | yes |
| png-4000x3000-sine | 4.42 | 252.1 | empty | yes |
| jpeg-4000x3000-photo | 1.10 | 203.2 | empty | yes |
| jpeg-4000x3000-texture | 1.07 | 206.9 | empty | yes |
| decode-png-128 | 0.82 | 62.7 | not found | - |
| decode-png-128-command | 1.28 | - | not found | - |

## Hostile input

| File | Bytes | Time s | Extra RSS MiB | Complete | Pixel flag | Skips named |
|------|-------|--------|---------------|----------|------------|-------------|
| jpeg-declares-64x34112.jpg | 1486 | 0.05 | 4.5 | no | - | pixel passes: JPEG scan data is too short for the declared 64x34112 |
| jpeg-declares-65500x65500.jpg | 1486 | 0.04 | 4.4 | no | - | pixel passes: declared 65500x65500 is over max_pixels 64000000 |
| png-ztxt-512mib.png | 546369 | 0.12 | 18.4 | no | yes | PNG zTXt chunk: inflate cap 8388608 bytes per stream |
| png-itxt-512mib.png | 546372 | 0.12 | 18.5 | no | yes | PNG iTXt chunk: inflate cap 8388608 bytes per stream |
| png-declares-60000x60000.png | 24516 | 0.01 | 0.3 | no | - | pixel passes: declared 60000x60000 is over max_pixels 64000000 |
| png-idat-200mib-surplus.png | 203905 | 0.71 | 78.1 | no | - | PNG image data past the declared rows: counted 68157440 bytes, the stream holds more; PNG rows past the declared height: 155116 of 176904 hidden rows not hunted, rebuild limit 8388608 bytes (max_inflate_bytes, the declared size, or the file size) |
| zip-256mib-member.zip | 261028 | 0.03 | 8.5 | no | - | zip member big.bin: inflate cap 8388608 bytes per stream |
| zip-5000-members.zip | 526684 | 0.56 | 4.2 | no | - | zip members: member cap 256 of 5000 |
| zip-nested-12.zip | 1135 | 0.01 | 0.1 | no | - | nested zip in zip:level8.zip: depth cap 3 |
| gzip-512mib.gz | 521844 | 0.04 | 16.9 | no | - | gzip stream: inflate cap 8388608 bytes per stream |
| pdf-flate-512mib.pdf | 522293 | 0.08 | 17.8 | no | - | PDF Flate stream: inflate cap 8388608 bytes per stream |

## Wall budget

PNG 1024 x 1024 under a small `--budget-ms`. The hunt stops between passes.

| Budget ms | Elapsed ms | Over ms | Complete |
|-----------|------------|---------|----------|
| 1 | 1.1 | 0.1 | no |
| 50 | 80.1 | 30.1 | no |
| 250 | 470.9 | 220.9 | no |
| 1000 | 1033.3 | 33.3 | no |

## Carve on 32 MiB random bytes

| Seed | Time s | Carve hits | Carve findings, any tier | Hits | Flags |
|------|--------|------------|--------------------------|------|-------|
| 1 | 1.81 | 0 | 0 | 0 | 0 |
| 2 | 0.30 | 0 | 0 | 0 | 0 |
| 3 | 0.31 | 0 | 0 | 0 | 0 |

## Keyless decode on clean covers

0 false finds in 200 clean 128 x 128 covers (4 in 5 PNG, 1 in 5 JPEG). Median 821.9 ms, slowest 889.0 ms, in process.

## Mutation run

2400 mutated copies of 77 gym files, seed 3000. Unhandled exceptions 0, passes that failed inside the driver 0, runs over budget 0, incomplete 42. Slowest 1545.0 ms. Wall 54.6 s.
