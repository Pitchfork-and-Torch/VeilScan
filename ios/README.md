# VeilScan for iPhone and iPad

A native app for VeilScan 3.1.0. It checks an image for an invisible watermark, hides a message in a new file, reads that message back, and hunts a file or a folder for hidden text. It does not remove a watermark.

Everything runs on the device. The app makes no network calls, has no analytics, and links no third-party code.

App Store (iPhone & iPad): https://apps.apple.com/app/veilscan-hidden-text-marks/id6849998770

| | |
|---|---|
| Bundle ID | `xyz.jonbailey.veilscan` |
| Team | `SUY22YBLJJ` |
| App Store Connect app | `6849998770` |
| Version / build | `3.1.0` / `3.1.0` |
| Minimum system | iOS 17, iPhone and iPad |
| Export compliance | `ITSAppUsesNonExemptEncryption = false` |

## Layout

```text
ios/
  VeilScanCore/           Swift package: the whole engine, no Apple-only dependencies
    Sources/VeilScanCore  scan, decode, hunt, case, report model
    Sources/veilscan-swift  command line tool that prints the same JSON as the Python CLI
    Tests/                unit tests, run on Linux and macOS
  VeilScan/               the SwiftUI app
    Sources/              views and the run session
    Models/               ResidualCNN.mlpackage, FSNetLite.mlpackage (Core ML)
    Assets.xcassets       app icon, accent and launch colors
    Info.plist
    PrivacyInfo.xcprivacy
  project.yml             XcodeGen spec
  VeilScan.xcodeproj      generated from project.yml and checked in
  export/                 export options for xcodebuild
  scripts/                icon, offline check, Swift against Python cross-check
```

iOS cannot start a Python process, so the engine is a Swift port of `src/veilscan`. It reads the same `configs/` values and reports the same JSON. The port is checked against the Python engine file by file (see Verify).

## What the app does

- **Scan** answers Present or Clean for one image, with the score, the threshold, and the detectors that contributed most. Several images or a folder give one row per image. The tier option is All, Fast, or Frequency.
- **Decode** recovers keyless plaintext from one image: sequential LSB layouts, bit-plane QR, JSteg on JPEG luma coefficients, PNG `tEXt` / `zTXt` / `iTXt`, JPEG `COM`, and EXIF text. It lists the ranked candidates with their layout and confidence.
- **Hunt** extracts hidden text and metadata from one file: images, WAV / FLAC / MP3, PDF, ZIP and other archives. It runs under the work budget of `configs/hunt.yaml`, or the millisecond budget you type. When a cap stops some work, the report says which step was skipped and why, and `complete` is false.
- **Case** hunts every file in a folder and reports each file's status, hit counts, and flags.
- **Hide** writes your own message into a new file. Pick a photo or any file, type the message, and choose low bits of a lossless PNG, a PNG text chunk, or a trailer with a header and a checksum. An optional passphrase seals the message. Decode and Hunt on this device open it with the same phrase. Share or export saves the new file. The original is left as it is.
- **Signal map** appears after a scan of one image. A heatmap sits on the picture and a chart shows hidden text, low-bit anomalies, and watermark energy. Each layer can be turned off.

Inputs come from the photo library or from Files. A photo is read as its original bytes; the app never re-encodes a picture before analysis, because re-encoding would destroy what it is looking for. Hide writes a separate file and does not replace the original. Every report can be copied, shared, or exported as JSON. The JSON has the same fields as `veilscan scan --json`, `decode --json`, `hunt --json`, and `case --json`.

Honest limits, which the app also states on its limits sheet:

- It never removes, weakens, or rewrites a watermark.
- Decode reads keyless plaintext, and a message sealed by Hide when you type the passphrase. It does not break an unknown key.
- Present means the statistics look like an embedded mark at the locked operating point. It is not proof, and Clean is not proof of absence.

## Build and run in Xcode

You need a Mac with Xcode 16 or later.

```bash
open ios/VeilScan.xcodeproj
```

Pick the `VeilScan` scheme and a simulator or a connected device, then Run. Signing is automatic under team `SUY22YBLJJ`.

The project file is generated. After adding, removing, or renaming a source file, regenerate it and commit the result:

```bash
# XcodeGen 2.49.1. A newer generator can rewrite the project file.
curl -fsSL -o /tmp/xcodegen.zip \
  https://github.com/yonaskolb/XcodeGen/releases/download/2.49.1/xcodegen.zip
unzip -q /tmp/xcodegen.zip -d /tmp
cd ios && /tmp/xcodegen/bin/xcodegen generate
```

## Archive and upload to App Store Connect

Sign in to Xcode once with the Apple ID that belongs to team `SUY22YBLJJ` (Xcode > Settings > Accounts). Then, from the repository root:

```bash
# 1. Archive a signed Release build for devices.
xcodebuild \
  -project ios/VeilScan.xcodeproj \
  -scheme VeilScan \
  -configuration Release \
  -destination 'generic/platform=iOS' \
  -archivePath build/VeilScan.xcarchive \
  -allowProvisioningUpdates \
  archive

# 2. Upload the archive to App Store Connect (app 6849998770).
xcodebuild -exportArchive \
  -archivePath build/VeilScan.xcarchive \
  -exportOptionsPlist ios/export/AppStoreUpload.plist \
  -exportPath build/export \
  -allowProvisioningUpdates
```

Step 2 signs with the distribution certificate, uploads, and leaves the processed build under TestFlight in App Store Connect. To get an `.ipa` file on disk instead of uploading, use the other options file and send the file with Transporter:

```bash
xcodebuild -exportArchive \
  -archivePath build/VeilScan.xcarchive \
  -exportOptionsPlist ios/export/AppStore.plist \
  -exportPath build/export \
  -allowProvisioningUpdates
# build/export/VeilScan.ipa
```

The same two steps work from the Xcode window: Product > Archive, then Distribute App > App Store Connect in the Organizer.

Without an Xcode account session, pass an App Store Connect API key to both commands:

```bash
  -authenticationKeyPath ~/.appstoreconnect/AuthKey_XXXXXXXXXX.p8 \
  -authenticationKeyID XXXXXXXXXX \
  -authenticationKeyIssuerID xxxxxxxx-xxxx-xxxx-xxxx-xxxxxxxxxxxx
```

App Store Connect refuses a second upload with the same version and build. For a resubmission, raise `CURRENT_PROJECT_VERSION` in `ios/project.yml`, regenerate the project, and archive again.

For the App Privacy questions in App Store Connect the answer is "Data Not Collected". `PrivacyInfo.xcprivacy` declares no tracking, no collected data, and one required-reason API: the system uptime clock, which the hunt budget uses to measure elapsed time.

## Verify

### Engine tests

The package has no Apple-only dependency, so the tests run on Linux and on macOS:

```bash
cd ios/VeilScanCore
swift test
```

On macOS the same command also compiles the two Core ML packages and compares their output with the pure-Swift reference networks.

### Swift against Python

```bash
pip install -e ".[dev,jpeg]"
cd ios/VeilScanCore && swift build -c release --product veilscan-swift && cd ../..
python ios/scripts/cross_check.py --swift ios/VeilScanCore/.build/release/veilscan-swift
```

The script runs both engines on `examples/`, on `tests/vectors/decode/`, and on the hunt gym (files with a planted flag, and clean files), and compares the JSON reports. Decode must match `tests/vectors/decode/manifest.json`.

The command line tool mirrors the Python CLI and is handy on its own:

```bash
ios/VeilScanCore/.build/release/veilscan-swift scan examples/specimen-hello.png --checkpoints checkpoints
ios/VeilScanCore/.build/release/veilscan-swift decode examples/specimen-hello.png
ios/VeilScanCore/.build/release/veilscan-swift hunt examples/specimen-hello.png --deep --budget-ms 5000
ios/VeilScanCore/.build/release/veilscan-swift case tests/vectors/decode
```

### Offline check

```bash
ios/scripts/check_offline.sh
ios/scripts/check_offline.sh build/VeilScan.xcarchive/Products/Applications/VeilScan.app
```

The first form fails if any Swift source names a networking or tracking API or contains a URL. Format markers the engine compares inside a file, such as the XMP namespace, are not treated as network use. The second form also inspects the built binary's imported symbols and linked frameworks.

## Core ML models

The two deep detectors ship as Core ML packages exported from `checkpoints/residual_cnn.pt` and `checkpoints/fsnet_lite.pt`. The export does not retrain or change the weights. Each package records the SHA-256 of the checkpoint it came from, and the export refuses a checkpoint that does not match `checkpoints/manifest.json`.

```bash
python -m venv /tmp/coreml && /tmp/coreml/bin/pip install -e ".[train]" coremltools
/tmp/coreml/bin/python scripts/export_coreml.py --verify          # export, then compare with PyTorch
/tmp/coreml/bin/python scripts/export_coreml.py --check           # compare the committed packages, write nothing
```

Both models take one 128 x 128 RGB window (`pixels`, values 0 to 255) and return one `logit`. The window grid, the mean over windows, and the calibration stay in Swift, so the numbers follow the Python detector.

Core ML prediction needs macOS. On Linux the script still exports and compares the rewritten graph with the original PyTorch modules; the Core ML comparison runs in the macOS CI job. Parity is measured on the native windows of `examples/specimen-hello.png` and the images under `tests/vectors/decode/`, plus noise and flat windows.

If a device cannot load a model, the deep detectors are skipped and the report lists them as skipped, exactly as the Python engine does when a checkpoint is missing.

## App icon

```bash
python ios/scripts/make_icon.py
```

The icon is drawn by `macos/scripts/make_icon.py`, the same mark the Mac app uses, flattened onto the slate background as a 1024 x 1024 opaque PNG.
