#!/bin/bash
# Build, sign, and package VeilScan.app for the Mac App Store.
#
# Usage:
#   macos/package_mas.sh [options]
#
# Required, as an environment variable or as a flag:
#   APP_SIGN_IDENTITY        --app-identity NAME
#       The app signing identity, for example
#       "Apple Distribution: Your Name (TEAMID)".
#   INSTALLER_SIGN_IDENTITY  --installer-identity NAME
#       The installer signing identity, for example
#       "3rd Party Mac Developer Installer: Your Name (TEAMID)".
#   PROVISIONING_PROFILE     --profile PATH
#       A Mac App Store distribution profile (.provisionprofile) for the
#       bundle identifier in macos/Info.plist.
#
# Options:
#   --build-number N   Set CFBundleVersion in the packaged copy. App Store
#                      Connect wants a higher number for every upload of the
#                      same version.
#   --skip-build       Reuse macos/dist/VeilScan.app. The default rebuilds it
#                      with macos/build_app.sh.
#   --dry-run          Print every step and every command. Nothing is built,
#                      signed, or written.
#   --verify           Check an existing macos/dist/mas/VeilScan.app and
#                      macos/dist/VeilScan-MAS.pkg. Needs no identities.
#   -h, --help         Show this text.
#
# What a normal run does:
#   1. Builds macos/dist/VeilScan.app, unless --skip-build is given.
#   2. Copies it to macos/dist/mas/VeilScan.app. The local build is left alone.
#   3. Embeds the profile as Contents/embedded.provisionprofile.
#   4. Removes the one piece of text in the bundled Python that the App Store
#      upload check rejects. See "App Store text check" in macos/README.md.
#   5. Signs inside out: every library, then every helper executable with
#      macos/VeilScanHelper.entitlements, then any nested framework, then
#      the app with macos/VeilScan.entitlements.
#   6. Builds the signed installer macos/dist/VeilScan-MAS.pkg.
#   7. Runs the same checks as --verify, including a scan for symbols App Review rejects.
#
# The script stops with a message when an identity or the profile is missing,
# when the profile does not match the app, or when an entitlements file would
# give the app network access.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
MACOS="$ROOT/macos"
DIST="$MACOS/dist"
SRC_APP="$DIST/VeilScan.app"
STAGE_DIR="$DIST/mas"
STAGE_APP="$STAGE_DIR/VeilScan.app"
PKG="$DIST/VeilScan-MAS.pkg"
APP_ENTITLEMENTS="$MACOS/VeilScan.entitlements"
HELPER_ENTITLEMENTS="$MACOS/VeilScanHelper.entitlements"
PLISTBUDDY="/usr/libexec/PlistBuddy"

APP_SIGN_IDENTITY="${APP_SIGN_IDENTITY:-}"
INSTALLER_SIGN_IDENTITY="${INSTALLER_SIGN_IDENTITY:-}"
PROVISIONING_PROFILE="${PROVISIONING_PROFILE:-}"
BUILD_NUMBER="${BUILD_NUMBER:-}"
MODE="package"
SKIP_BUILD=0

usage() {
  sed -n '2,44p' "$0" | sed 's/^# \{0,1\}//'
}

die() {
  echo "package_mas: $*" >&2
  exit 1
}

need_value() {
  [[ $# -ge 2 && -n "$2" ]] || die "$1 needs a value."
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --app-identity) need_value "$@"; APP_SIGN_IDENTITY="$2"; shift 2 ;;
    --installer-identity) need_value "$@"; INSTALLER_SIGN_IDENTITY="$2"; shift 2 ;;
    --profile) need_value "$@"; PROVISIONING_PROFILE="$2"; shift 2 ;;
    --build-number) need_value "$@"; BUILD_NUMBER="$2"; shift 2 ;;
    --skip-build) SKIP_BUILD=1; shift ;;
    --dry-run) MODE="dry-run"; shift ;;
    --verify) MODE="verify"; shift ;;
    -h|--help) usage; exit 0 ;;
    *) echo "package_mas: unknown argument: $1" >&2; echo >&2; usage >&2; exit 2 ;;
  esac
done

DRY_RUN=0
[[ "$MODE" == "dry-run" ]] && DRY_RUN=1

PYTHON=""
for candidate in /usr/bin/python3 "$(command -v python3 || true)"; do
  if [[ -n "$candidate" && -x "$candidate" ]]; then
    PYTHON="$candidate"
    break
  fi
done
[[ -n "$PYTHON" ]] || die "python3 was not found. Install the Xcode command line tools."

# Prints a command. Runs it unless this is a dry run.
run() {
  if [[ $DRY_RUN -eq 1 ]]; then
    printf '+'
    printf ' %q' "$@"
    printf '\n'
  else
    "$@"
  fi
}

step() {
  echo
  echo "== $* =="
}

have() {
  command -v "$1" >/dev/null 2>&1
}

# plist_value FILE KEY prints the value, or nothing when the key is absent.
plist_value() {
  "$PLISTBUDDY" -c "Print :$2" "$1" 2>/dev/null || true
}

# code_entitlements PATH prints the entitlements in a signature as one line of JSON.
code_entitlements() {
  codesign -d --entitlements - --xml "$1" 2>/dev/null | plutil -convert json -o - - 2>/dev/null || true
}

json_has_true() {
  [[ "$1" == *"\"$2\":true"* ]]
}

json_has_key() {
  [[ "$1" == *"\"$2\""* ]]
}

# Stops when an entitlements file would open the network or weaken the sandbox.
check_entitlements_files() {
  local file key
  for file in "$APP_ENTITLEMENTS" "$HELPER_ENTITLEMENTS"; do
    [[ -f "$file" ]] || die "Missing $file."
  done
  if [[ ! -x "$PLISTBUDDY" ]] || ! have plutil; then
    echo "Skipping the entitlements checks. They need macOS."
    return
  fi
  for file in "$APP_ENTITLEMENTS" "$HELPER_ENTITLEMENTS"; do
    plutil -lint "$file" >/dev/null || die "$file is not a valid property list."
    [[ "$(plist_value "$file" com.apple.security.app-sandbox)" == "true" ]] \
      || die "$file does not turn on com.apple.security.app-sandbox."
    for key in com.apple.security.network.client com.apple.security.network.server; do
      [[ -z "$(plist_value "$file" "$key")" ]] \
        || die "$file contains $key. VeilScan ships with no network access. Remove the key."
    done
    for key in com.apple.security.cs.allow-jit com.apple.security.cs.allow-unsigned-executable-memory; do
      [[ -z "$(plist_value "$file" "$key")" ]] \
        || die "$file contains $key. VeilScan does not ship a JIT entitlement. Remove the key."
    done
    [[ -z "$(plist_value "$file" com.apple.security.get-task-allow)" ]] \
      || die "$file contains com.apple.security.get-task-allow, which the App Store rejects."
  done
  [[ "$(plist_value "$APP_ENTITLEMENTS" com.apple.security.files.user-selected.read-write)" == "true" ]] \
    || die "$APP_ENTITLEMENTS does not grant com.apple.security.files.user-selected.read-write."
  [[ "$(plist_value "$HELPER_ENTITLEMENTS" com.apple.security.inherit)" == "true" ]] \
    || die "$HELPER_ENTITLEMENTS does not set com.apple.security.inherit."
  echo "Entitlements files are valid, sandboxed, and have no network or JIT key."
}

require_inputs() {
  local missing=0
  if [[ -z "$APP_SIGN_IDENTITY" ]]; then
    echo "package_mas: APP_SIGN_IDENTITY is not set." >&2
    echo "  Set it, or pass --app-identity, to the app signing identity," >&2
    echo "  for example \"Apple Distribution: Your Name (TEAMID)\"." >&2
    missing=1
  fi
  if [[ -z "$INSTALLER_SIGN_IDENTITY" ]]; then
    echo "package_mas: INSTALLER_SIGN_IDENTITY is not set." >&2
    echo "  Set it, or pass --installer-identity, to the installer signing identity," >&2
    echo "  for example \"3rd Party Mac Developer Installer: Your Name (TEAMID)\"." >&2
    missing=1
  fi
  if [[ -z "$PROVISIONING_PROFILE" ]]; then
    echo "package_mas: PROVISIONING_PROFILE is not set." >&2
    echo "  Set it, or pass --profile, to the path of a Mac App Store" >&2
    echo "  distribution profile (.provisionprofile)." >&2
    missing=1
  elif [[ ! -f "$PROVISIONING_PROFILE" ]]; then
    echo "package_mas: the provisioning profile was not found: $PROVISIONING_PROFILE" >&2
    missing=1
  fi
  if [[ $missing -ne 0 ]]; then
    echo "package_mas: nothing was built or signed. Run with --help for the details." >&2
    exit 2
  fi
  if [[ -n "$BUILD_NUMBER" && ! "$BUILD_NUMBER" =~ ^[0-9]+(\.[0-9]+){0,2}$ ]]; then
    die "--build-number must look like 12 or 3.0.1, not \"$BUILD_NUMBER\"."
  fi
}

require_tools() {
  local tool
  for tool in codesign productbuild pkgutil security plutil ditto xattr; do
    have "$tool" || die "$tool was not found. This step needs macOS with Xcode installed."
  done
  [[ -x "$PLISTBUDDY" ]] || die "$PLISTBUDDY was not found. This step needs macOS."
}

require_identities() {
  security find-identity -v -p codesigning | grep -F -- "$APP_SIGN_IDENTITY" >/dev/null \
    || die "No signing identity named \"$APP_SIGN_IDENTITY\" is in your keychain. List what you have with: security find-identity -v -p codesigning"
  security find-identity -v | grep -F -- "$INSTALLER_SIGN_IDENTITY" >/dev/null \
    || die "No installer identity named \"$INSTALLER_SIGN_IDENTITY\" is in your keychain. List what you have with: security find-identity -v"
}

# Reads the team and app identifier from the profile and writes the final app
# entitlements: the checked-in file plus the two identifiers the App Store
# expects in the signature.
prepare_profile() {
  local bundle_id profile_plist app_id team_id
  bundle_id="$(plist_value "$MACOS/Info.plist" CFBundleIdentifier)"
  [[ -n "$bundle_id" ]] || die "Could not read CFBundleIdentifier from $MACOS/Info.plist."
  profile_plist="$WORKDIR/profile.plist"
  security cms -D -i "$PROVISIONING_PROFILE" -o "$profile_plist" 2>/dev/null \
    || die "Could not read $PROVISIONING_PROFILE. Is it a .provisionprofile file?"
  app_id="$(plist_value "$profile_plist" Entitlements:com.apple.application-identifier)"
  team_id="$(plist_value "$profile_plist" Entitlements:com.apple.developer.team-identifier)"
  [[ -n "$app_id" && -n "$team_id" ]] \
    || die "The profile has no application identifier or team identifier. Use a Mac App Store distribution profile."
  if [[ -n "$(plist_value "$profile_plist" ProvisionedDevices)" ]]; then
    die "The profile is a development profile, because it lists devices. Use a Mac App Store distribution profile."
  fi
  if [[ -n "$(plist_value "$profile_plist" ProvisionsAllDevices)" ]]; then
    die "The profile is a Developer ID profile. Use a Mac App Store distribution profile."
  fi
  case "$app_id" in
    "$team_id.$bundle_id") ;;
    "$team_id.*") app_id="$team_id.$bundle_id" ;;
    *) die "The profile is for $app_id, but the app is $team_id.$bundle_id. Use a profile made for $bundle_id." ;;
  esac
  FINAL_APP_ENTITLEMENTS="$WORKDIR/VeilScan.entitlements"
  cp "$APP_ENTITLEMENTS" "$FINAL_APP_ENTITLEMENTS"
  "$PLISTBUDDY" -c "Add :com.apple.application-identifier string $app_id" "$FINAL_APP_ENTITLEMENTS" >/dev/null
  "$PLISTBUDDY" -c "Add :com.apple.developer.team-identifier string $team_id" "$FINAL_APP_ENTITLEMENTS" >/dev/null
  echo "Profile: $app_id, team $team_id"
}

# The App Store upload check rejects an app that contains this text anywhere.
# Python's urllib/parse.py lists it as a URL scheme.
STORE_REJECTED_TEXT="itms-services"

# Prints every file in bundle $1 that contains the rejected text.
files_with_rejected_text() {
  LC_ALL=C grep -rlF -- "$STORE_REJECTED_TEXT" "$1" 2>/dev/null || true
}

# Removes the rejected text from the bundle. $1 is the bundle that is searched.
# $2 is the bundle the commands are written for. They differ only in a dry run.
# This is the edit Python makes to itself when it is built with
# --with-app-store-compliance. VeilScan does not use that URL scheme.
remove_rejected_text() {
  local listed="$1" target="$2" file path found=0
  while IFS= read -r file; do
    [[ -n "$file" ]] || continue
    found=$((found + 1))
    path="$target${file#"$listed"}"
    case "$file" in
      */urllib/parse.py)
        run sed -i '' "s/, '$STORE_REJECTED_TEXT'//" "$path"
        ;;
      */__pycache__/*.pyc)
        # A compiled copy of the file above. Python reads the source instead.
        run rm -f "$path"
        ;;
      *)
        die "$file contains the text \"$STORE_REJECTED_TEXT\", which the App Store rejects. This script only knows how to fix urllib/parse.py."
        ;;
    esac
  done < <(files_with_rejected_text "$listed")
  if [[ $found -eq 0 ]]; then
    echo "Nothing to remove."
    return
  fi
  if [[ $DRY_RUN -eq 1 ]]; then
    echo "A real run removes \"$STORE_REJECTED_TEXT\" from these $found files."
    return
  fi
  if [[ -n "$(files_with_rejected_text "$target")" ]]; then
    die "The text \"$STORE_REJECTED_TEXT\" is still inside $target."
  fi
  echo "Removed \"$STORE_REJECTED_TEXT\" from $found files."
}

sign_code() {
  run codesign --force --options runtime --timestamp --sign "$APP_SIGN_IDENTITY" "$@"
}

# Signs everything inside the app, then the app. $1 is the bundle whose files
# are listed. $2 is the bundle the commands are written for. They differ only
# in a dry run, which lists the local build and prints the staged paths.
sign_inside_out() {
  local listed="$1" target="$2" kind path count_lib=0 count_exe=0 count_fw=0
  while IFS=$'\t' read -r kind path; do
    [[ -n "$kind" ]] || continue
    path="$target${path#"$listed"}"
    case "$kind" in
      library)
        sign_code "$path"
        count_lib=$((count_lib + 1))
        ;;
      executable)
        sign_code --entitlements "$HELPER_ENTITLEMENTS" "$path"
        count_exe=$((count_exe + 1))
        ;;
      framework)
        sign_code "$path"
        count_fw=$((count_fw + 1))
        ;;
      *)
        die "Found a nested bundle this script does not know how to sign: $path"
        ;;
    esac
  done < <("$PYTHON" "$MACOS/scripts/macho_files.py" "$listed")
  echo "Inside the app: $count_lib libraries, $count_exe helper executables, $count_fw frameworks."
  [[ $count_exe -ge 1 ]] || die "No helper executable was found inside the app. The bundled Python is missing."
  sign_code --entitlements "$FINAL_APP_ENTITLEMENTS" "$target"
}

# Checks a signed app and package. Prints every problem and returns 1 if there is one.
verify_package() {
  local problems=0 app_json team kind path json file_team link target resolved key flags rejected
  problem() {
    echo "FAILED $*"
    problems=1
  }

  step "Verify the app signature"
  if codesign --verify --deep --strict --verbose=2 "$STAGE_APP"; then
    echo "codesign accepts the app and everything inside it"
  else
    problem "codesign rejected $STAGE_APP"
  fi

  step "Verify the app entitlements"
  app_json="$(code_entitlements "$STAGE_APP")"
  json_has_true "$app_json" com.apple.security.app-sandbox \
    && echo "app sandbox is on" || problem "the app is not sandboxed"
  json_has_true "$app_json" com.apple.security.files.user-selected.read-write \
    && echo "user-selected read and write is granted" || problem "the app lacks user-selected file access"
  for key in \
    com.apple.security.network.client \
    com.apple.security.network.server \
    com.apple.security.get-task-allow \
    com.apple.security.cs.allow-jit \
    com.apple.security.cs.allow-unsigned-executable-memory
  do
    json_has_key "$app_json" "$key" && problem "the app has $key" || echo "no $key"
  done
  for key in com.apple.application-identifier com.apple.developer.team-identifier; do
    json_has_key "$app_json" "$key" && echo "has $key" || problem "the app signature lacks $key"
  done
  [[ -f "$STAGE_APP/Contents/embedded.provisionprofile" ]] \
    && echo "embedded.provisionprofile is present" || problem "Contents/embedded.provisionprofile is missing"

  step "Verify the code inside the app"
  flags="$(codesign -dv "$STAGE_APP" 2>&1 | sed -n 's/^CodeDirectory .*flags=\([^ ]*\).*/\1/p' || true)"
  case "$flags" in
    *runtime*) echo "hardened runtime is on" ;;
    *) problem "the app is not signed with the hardened runtime" ;;
  esac
  team="$(codesign -dv "$STAGE_APP" 2>&1 | sed -n 's/^TeamIdentifier=//p' || true)"
  echo "team ${team:-not set}"
  if [[ -z "$team" || "$team" == "not set" ]]; then
    problem "the app is not signed by a developer team"
  elif [[ "$app_json" != *"\"com.apple.developer.team-identifier\":\"$team\""* ]]; then
    problem "the signing team $team is not the team in the provisioning profile"
  fi
  local libs=0 exes=0
  while IFS=$'\t' read -r kind path; do
    [[ -n "$kind" ]] || continue
    file_team="$(codesign -dv "$path" 2>&1 | sed -n 's/^TeamIdentifier=//p' || true)"
    if [[ -z "$file_team" || "$file_team" != "$team" ]]; then
      problem "$path is signed by \"${file_team:-nobody}\", not by team ${team:-not set}"
    fi
    if [[ "$kind" == "executable" ]]; then
      exes=$((exes + 1))
      json="$(code_entitlements "$path")"
      json_has_true "$json" com.apple.security.app-sandbox || problem "$path is not sandboxed"
      json_has_true "$json" com.apple.security.inherit || problem "$path does not inherit the app sandbox"
      json_has_key "$json" com.apple.security.network.client && problem "$path has a network entitlement"
      json_has_key "$json" com.apple.security.network.server && problem "$path has a network entitlement"
      json_has_key "$json" com.apple.security.cs.allow-jit && problem "$path has a JIT entitlement"
      json_has_key "$json" com.apple.security.cs.allow-unsigned-executable-memory && problem "$path has a JIT entitlement"
    else
      libs=$((libs + 1))
    fi
  done < <("$PYTHON" "$MACOS/scripts/macho_files.py" "$STAGE_APP")
  echo "checked $libs libraries and frameworks, and $exes helper executables"
  [[ $exes -ge 1 ]] || problem "no helper executable was found inside the app"

  step "Verify the App Store symbol check"
  if "$PYTHON" "$MACOS/scripts/scan_store_symbols.py" "$STAGE_APP"; then
    echo "no rejected App Store symbols"
  else
    problem "the app imports a non-public or deprecated symbol App Review rejects"
  fi

  step "Verify the App Store text check"
  rejected="$(files_with_rejected_text "$STAGE_APP")"
  if [[ -z "$rejected" ]]; then
    echo "no file contains \"$STORE_REJECTED_TEXT\""
  else
    problem "these files contain \"$STORE_REJECTED_TEXT\", which the App Store rejects:"
    echo "$rejected"
  fi

  step "Verify the links inside the app"
  local links=0
  while IFS= read -r link; do
    links=$((links + 1))
    target="$(readlink "$link")"
    case "$target" in
      /*) problem "$link points to the absolute path $target" ; continue ;;
    esac
    resolved="$(cd "$(dirname "$link")" && cd "$(dirname "$target")" 2>/dev/null && pwd -P || true)"
    if [[ -z "$resolved" ]]; then
      problem "$link points to a folder that does not exist"
      continue
    fi
    case "$resolved/" in
      "$STAGE_APP_REAL"/*) ;;
      *) problem "$link points outside the app" ;;
    esac
  done < <(find "$STAGE_APP" -type l)
  echo "checked $links links"

  step "Verify the installer"
  if [[ -f "$PKG" ]]; then
    if pkgutil --check-signature "$PKG"; then
      echo "the installer is signed"
    else
      problem "the installer signature did not verify"
    fi
  else
    problem "$PKG is missing"
  fi

  echo
  if [[ $problems -eq 0 ]]; then
    echo "VERIFY OK"
  else
    echo "VERIFY FAILED"
  fi
  return $problems
}

# ---------------------------------------------------------------- verify only

if [[ "$MODE" == "verify" ]]; then
  require_tools
  [[ -d "$STAGE_APP" ]] || die "Missing $STAGE_APP. Run macos/package_mas.sh first."
  STAGE_APP_REAL="$(cd "$STAGE_APP" && pwd -P)"
  verify_package
  exit $?
fi

# ------------------------------------------------------- package, or dry run

require_inputs

if [[ $DRY_RUN -eq 1 ]]; then
  echo "Dry run. Nothing is built, signed, or written."
else
  require_tools
  require_identities
fi

step "Check the entitlements files"
check_entitlements_files

step "Build the app"
if [[ $SKIP_BUILD -eq 1 ]]; then
  echo "Skipped. Reusing $SRC_APP."
else
  run "$MACOS/build_app.sh"
fi
if [[ $DRY_RUN -eq 0 && ! -d "$SRC_APP" ]]; then
  die "Missing $SRC_APP. Run without --skip-build."
fi

step "Read the provisioning profile"
if [[ $DRY_RUN -eq 1 ]]; then
  echo "The team and app identifier are read from $PROVISIONING_PROFILE and added to a"
  echo "copy of $APP_ENTITLEMENTS. The copy is named below as <app entitlements>."
  FINAL_APP_ENTITLEMENTS="<app entitlements>"
else
  WORKDIR="$(mktemp -d "${TMPDIR:-/tmp}/veilscan-mas.XXXXXX")"
  trap 'rm -rf "$WORKDIR"' EXIT
  prepare_profile
fi

step "Stage a copy of the app"
run rm -rf "$STAGE_DIR" "$PKG"
run mkdir -p "$STAGE_DIR"
run ditto "$SRC_APP" "$STAGE_APP"
run xattr -cr "$STAGE_APP"
run cp "$PROVISIONING_PROFILE" "$STAGE_APP/Contents/embedded.provisionprofile"
if [[ -n "$BUILD_NUMBER" ]]; then
  run "$PLISTBUDDY" -c "Set :CFBundleVersion $BUILD_NUMBER" "$STAGE_APP/Contents/Info.plist"
fi

step "Remove the text the App Store rejects"
if [[ $DRY_RUN -eq 1 ]]; then
  if [[ -d "$SRC_APP" ]]; then
    remove_rejected_text "$SRC_APP" "$STAGE_APP"
  else
    echo "$SRC_APP is not built yet, so it cannot be searched."
    echo "A real run removes \"$STORE_REJECTED_TEXT\" from the bundled urllib/parse.py."
  fi
else
  remove_rejected_text "$STAGE_APP" "$STAGE_APP"
fi

step "Sign inside out"
if [[ $DRY_RUN -eq 1 ]]; then
  if [[ -d "$SRC_APP" ]]; then
    sign_inside_out "$SRC_APP" "$STAGE_APP"
  else
    echo "$SRC_APP is not built yet, so the files inside it cannot be listed."
    echo "A real run signs each library, then each helper executable, then the app:"
    sign_code "<each library>"
    sign_code --entitlements "$HELPER_ENTITLEMENTS" "<each helper executable>"
    sign_code --entitlements "$FINAL_APP_ENTITLEMENTS" "$STAGE_APP"
  fi
else
  sign_inside_out "$STAGE_APP" "$STAGE_APP"
fi

step "Build the installer package"
run productbuild --component "$STAGE_APP" /Applications --sign "$INSTALLER_SIGN_IDENTITY" "$PKG"

if [[ $DRY_RUN -eq 1 ]]; then
  step "Verify"
  echo "A real run now checks the signed app and the installer, the same as --verify."
  echo
  echo "Dry run finished. Nothing was built, signed, or written."
  exit 0
fi

STAGE_APP_REAL="$(cd "$STAGE_APP" && pwd -P)"
verify_package || die "The package did not pass verification. Do not upload it."

echo
echo "Ready to upload: $PKG"
echo "See \"Upload\" in macos/README.md."
