# VeilScan for Mac

VeilScan.app is a desktop window for VeilScan 3.0.0. It checks an image for an invisible watermark, reads keyless plaintext, and hunts a file or a folder for hidden text. It does not remove a watermark.

The window runs the same local commands as the terminal. Nothing is uploaded. The app does not open a network connection of its own, and the engine runs inside a no-network sandbox.

## What you need

- An Apple silicon Mac
- macOS 14 or later
- Xcode, so `swift` and `iconutil` are on your PATH
- The VeilScan checkout, with the package installed in `.venv` (Python 3.12)

## Build

From the repository root:

```bash
macos/build_app.sh
```

The script compiles the Swift app, draws the icon, and copies a standalone Python into the bundle along with the libraries VeilScan needs. Configs and checkpoints are copied too, so the app still finds them after you move it.

The finished app is:

```text
macos/dist/VeilScan.app
```

Double-click it, or drag it anywhere on this Mac. A Developer ID signature is not required. The build signs the app for local use only, so another Mac may still ask before opening it.

The first run of Scan or Hunt can take a little while. PyTorch loads on that first command.

## Verify

```bash
macos/verify_app.sh
```

This copies the app out of the repository and runs Scan, Decode, Hunt, Case, and a folder Scan through the app itself. It also opens the window and checks that the process stays up. The repository's `.venv` is not on `PATH` for those runs.

Build first. Verify does not rebuild.

## Using the window

Drop a file or folder, or use Open and Open Folder. Pick a mode:

- Scan asks whether an image contains an invisible watermark. A folder scans every image in it.
- Decode recovers keyless plaintext from one image.
- Hunt extracts hidden text and metadata from one file.
- Case hunts every file in a folder. If you give Case a single file, the window hunts that file and says so.

Run starts the job. Cancel stops it. The log shows the engine's progress. Export JSON saves the report the engine printed. Copy JSON puts that same text on the clipboard.

Deep hunt, a millisecond budget, plain-text inclusion, and the scan tier are the options that match the terminal flags. Decode and Hunt do not write a report folder next to your file.

## Privacy

Runs locally on this Mac. Nothing is uploaded.

The Python runtime lives inside the app at `Contents/Resources/python`. The app uses that copy. It asks you to choose a Python only when that copy is missing.
