# VeilScan for Mac

VeilScan.app is a desktop window for VeilScan 3.1.0. It checks an image for an invisible watermark, reads keyless plaintext, hunts a file or a folder for hidden text, and can hide a message you can read back. It does not remove a watermark.

The window runs the same local commands as the terminal. Nothing is uploaded. The app runs in App Sandbox with no network entitlement, so macOS refuses every connection from the app and from the engine it starts.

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

The copied runtime is then prepared for the Mac App Store. Tcl/Tk, tkinter, IDLE, and turtle are removed, because VeilScan does not use them and older Tk builds import the private AppKit notification `NSWindowDidOrderOnScreenNotification` ([CPython issue 129247](https://github.com/python/cpython/issues/129247)). On macOS 14 and later, pip installs a SciPy wheel linked to Accelerate's legacy BLAS symbols, which App Review rejects. The build replaces that copy with the same SciPy version's `macosx_12_0_arm64` wheel, which bundles OpenBLAS ([SciPy issue 20893](https://github.com/scipy/scipy/issues/20893)). The first build may download that wheel into `macos/.cache/wheels`. The build then scans every Mach-O file and stops if a rejected symbol is still present.

The finished app is:

```text
macos/dist/VeilScan.app
```

Double-click it, or drag it anywhere on this Mac. A Developer ID signature is not required. The build signs the app for local use only, with the same sandbox entitlements the App Store build uses, so another Mac may still ask before opening it.

The first run of Scan or Hunt can take a little while. PyTorch loads on that first command.

## Verify

```bash
macos/verify_app.sh
```

This copies the app out of the repository and runs Scan, Decode, Hunt, Case, and a folder Scan through the app itself. It also opens the window and checks that the process stays up. The repository's `.venv` is not on `PATH` for those runs.

Verify also checks the sandbox:

- The app is signed with App Sandbox and user-selected file access, and with no network entitlement.
- The bundled Python is signed to inherit the app's sandbox, and macOS stops it when anything other than the app starts it.
- The engine's scratch folder is inside the app container.
- The app cannot read a file outside its container that nobody picked for it.

A sandboxed app with no file panel can only reach its own container, so verify stages its test files in `~/Library/Containers/xyz.jonbailey.veilscan/Data/tmp` and removes them at the end. macOS may ask once whether your terminal may access data from other apps. Choose Allow.

Two flags:

- `--no-gui` skips the window check. Use it on a Mac with no desktop session.
- `--hardened` signs the copy with the hardened runtime first, the way the App Store build is signed, and then runs every check.

Build first. Verify does not rebuild.

## Using the window

The window has two sections. Inspect checks a file. Hide writes a message into a copy you choose, then reads that copy back.

Drop a file or folder, or use Open and Open Folder. In Inspect, pick a mode:

- Scan asks whether an image contains an invisible watermark. A folder scans every image in it. On a single image, Location map draws where LSB mix, local detail, and readable hidden bytes sit, with a channel and region chart. Turn the map off with the toggle.
- Decode recovers keyless plaintext from one image. The same map is available, and orange frames mark decode windows from the report.
- Hunt extracts hidden text and metadata from one file.
- Case hunts every file in a folder. If you give Case a single file, the window hunts that file and says so.

Hide takes one image or file. Type a message, add a passphrase if you want the message sealed, and pick a method:

- Image LSB writes the message into the lowest pixel bits and saves a lossless PNG.
- PNG chunk stores the message in a text chunk. An existing PNG keeps its pixels.
- File trailer appends a block with a magic header and a checksum. The original bytes stay in place.

Save hidden file writes the copy, then reads it back and says whether the message matches. A passphrase uses AES-GCM. Leave it blank to store the message in the clear. Hide does not remove a watermark.

Run starts the job. Cancel stops it. The log shows the engine's progress. Export JSON saves the report the engine printed. Copy JSON puts that same text on the clipboard.

Deep hunt, a millisecond budget, plain-text inclusion, and the scan tier are the options that match the terminal flags. Decode and Hunt do not write a report folder next to your file.

## Sandbox

The app is signed with two entitlements files:

- `macos/VeilScan.entitlements` is for the app. App Sandbox is on. The one extra right is read and write access to the files and folders you pick, drop, or open. That covers reading an input and saving a report with Export JSON.
- `macos/VeilScanHelper.entitlements` is for the bundled Python. It inherits the sandbox of the app that starts it, so it can read what the app can read and nothing else.

Neither file has `com.apple.security.network.client` or `com.apple.security.network.server`. Do not add them. Without those keys macOS refuses every connection, including one to this Mac itself.

Before each run the app reads its own signature. If the sandbox is off, or a network entitlement is present, the app does not start the engine and says why.

Each run gets its own scratch folder under the temporary directory macOS gives the app, which is inside the app container. The engine's temporary files and library caches go there, and the folder is removed when the run ends. The log names the folder on the line that starts with `scratch`.

## Privacy

Runs locally on this Mac. Nothing is uploaded. The app collects no data and makes no network requests.

The Python runtime lives inside the app at `Contents/Resources/python`. The app uses that copy. It asks you to choose a Python only when that copy is missing.

## Mac App Store build

`macos/package_mas.sh` builds the app, signs a copy for the Mac App Store, and wraps it in a signed installer package. The local build above keeps working and is left untouched.

### What you need first

- Membership in the Apple Developer Program.
- An App ID for `xyz.jonbailey.veilscan`, the bundle identifier in `macos/Info.plist`.
- Two certificates in your keychain, each with its private key:
  - Apple Distribution, which signs the app.
  - Mac Installer Distribution, which signs the package. Keychain Access shows it as "3rd Party Mac Developer Installer".
- A Mac App Store Connect provisioning profile for that App ID, downloaded as a `.provisionprofile` file.
- An app record for that bundle identifier in App Store Connect.

List the exact names of your identities with:

```bash
security find-identity -v
```

### See the plan without signing

```bash
export APP_SIGN_IDENTITY="Apple Distribution: Your Name (TEAMID)"
export INSTALLER_SIGN_IDENTITY="3rd Party Mac Developer Installer: Your Name (TEAMID)"
export PROVISIONING_PROFILE="$HOME/Downloads/VeilScan_Mac_App_Store.provisionprofile"

macos/package_mas.sh --dry-run
```

A dry run prints every step and every command. It builds nothing, signs nothing, and writes nothing. Build the local app first, and the dry run lists the real files it would sign.

### Build, sign, and package

```bash
macos/package_mas.sh --build-number 3.1.0
```

The three values can also be flags: `--app-identity`, `--installer-identity`, and `--profile`. If one is missing the script says which, and stops before it builds or signs anything. It also stops when the profile is not a Mac App Store profile for this app, and when an entitlements file would give the app network access.

What the script does, in order:

1. Builds `macos/dist/VeilScan.app` with `macos/build_app.sh`. Pass `--skip-build` to reuse the one you have.
2. Copies it to `macos/dist/mas/VeilScan.app`.
3. Embeds the profile as `Contents/embedded.provisionprofile`.
4. Sets the build number, when `--build-number` is given. App Store Connect wants a higher number for every upload of the same version. The app's `CFBundleVersion` is `3.1.0`.
5. Removes one piece of text that the App Store upload check rejects. See "App Store text check" below.
6. Signs inside out with the hardened runtime and a secure timestamp. Every library is signed first. Then every helper executable, with `macos/VeilScanHelper.entitlements`. Then the app, with `macos/VeilScan.entitlements` plus the team and app identifiers read from the profile.
7. Builds `macos/dist/VeilScan-MAS.pkg` with `productbuild` and signs it with the installer identity.
8. Verifies the result, and stops if a check fails.

Signing asks Apple's timestamp server for a timestamp for each file, so this step needs a network connection and takes a few minutes. The app itself still has no network access.

### Verify a package again

```bash
macos/package_mas.sh --verify
```

This needs no identities. It checks that:

- `codesign` accepts the app and everything inside it.
- The app is sandboxed, has user-selected file access, has no network entitlement, and carries the team and app identifiers.
- The hardened runtime is on.
- Every library and helper executable inside the app is signed by the same team as the app.
- Every helper executable is sandboxed, inherits the app's sandbox, and has no network entitlement.
- No file contains the text the App Store rejects.
- No Mach-O file imports a symbol App Review lists as non-public or deprecated.
- No link inside the app points outside it.
- The installer package is signed.

It ends with `VERIFY OK` or `VERIFY FAILED`.

### Upload

With Transporter:

1. Install Transporter from the Mac App Store and sign in with your Apple Account.
2. Drag `macos/dist/VeilScan-MAS.pkg` into the Transporter window, or choose Add App and pick the file.
3. Wait for the checks to finish, then choose Deliver.
4. In App Store Connect, open the app. The build appears under TestFlight when Apple has processed it. Add it to the version and submit it for review.

From the terminal, with an App Store Connect API key saved as `~/.appstoreconnect/private_keys/AuthKey_KEYID.p8`:

```bash
xcrun altool --validate-app --type macos --file macos/dist/VeilScan-MAS.pkg \
  --apiKey KEYID --apiIssuer ISSUER_ID

xcrun altool --upload-app --type macos --file macos/dist/VeilScan-MAS.pkg \
  --apiKey KEYID --apiIssuer ISSUER_ID
```

Keep the key file out of the repository.

In App Store Connect:

- Privacy Policy URL: `https://veilscan.jonbailey.xyz/privacy`
- Support URL: `https://veilscan.jonbailey.xyz/support`
- App Privacy: Data Not Collected. The app collects no data and makes no network requests.

### Try the signed build

An app signed for the App Store does not open from Finder on your own Mac. Install it through TestFlight to try the exact build you uploaded.

To test sandbox behavior before you upload, use the local build. It carries the same entitlements:

```bash
macos/build_app.sh
macos/verify_app.sh --hardened
```

### Hardened runtime

`package_mas.sh` signs with the hardened runtime. The helper entitlements do not include `com.apple.security.cs.allow-unsigned-executable-memory` or `com.apple.security.cs.allow-jit`.

PyTorch's oneDNN library writes machine code at run time. On Apple silicon its allocator asks macOS for a JIT page. The hardened runtime refuses that call unless the process has `com.apple.security.cs.allow-jit`. Apple allows that entitlement for a Mac App Store app, and it permits one JIT region in the process. oneDNN asks for a region per kernel, so the entitlement does not cover a scan, and this app does not request it. `com.apple.security.cs.allow-unsigned-executable-memory` is not part of the App Store build.

Before a detector uses PyTorch, VeilScan tries to allocate one JIT page. When macOS refuses, oneDNN is turned off and PyTorch uses its other kernels. Scan and a folder scan still finish. Decode, hunt, and case do not load PyTorch.

`macos/verify_app.sh --hardened` is the check. It signs a copy of the app with the hardened runtime and without those keys, then runs Scan with every detector, Decode, Hunt, Case, and a folder Scan through it. Run it again when you change the bundled libraries.

The local build has no developer team, and the hardened runtime only loads libraries signed by the app's own team. So the check adds `com.apple.security.cs.disable-library-validation` to its test copy. The App Store build is signed by one team and does not carry that key.

### App Store text check

The App Store upload check rejects any app that contains the text `itms-services`. Python's `urllib/parse.py` lists it as one of the URL schemes it knows. `package_mas.sh` removes that one entry from the packaged copy and deletes the compiled copy of the file. This is the same edit Python makes to itself when it is built with `--with-app-store-compliance`. VeilScan does not use that URL scheme, and the local build is not changed.

If the text turns up anywhere else, the script stops and names the file.
