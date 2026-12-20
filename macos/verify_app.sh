#!/bin/bash
# Run the bundled app from a copy outside the repo. The headless flag uses the
# same engine path as the window. The repo virtualenv is not on PATH.
#
# The app runs in App Sandbox. Without a file panel it can only read and write
# inside its own container, so the inputs and reports for the headless runs are
# staged there and removed at the end. macOS may ask once whether your terminal
# may access data from other apps. Choose Allow.
#
#   macos/verify_app.sh             every check, including the window
#   macos/verify_app.sh --no-gui    skip the window check, for a Mac with no desktop session
#   macos/verify_app.sh --hardened  sign the copy with the hardened runtime first, the way
#                                   the App Store build is signed, then run every check
set -u

GUI=1
HARDENED=0
for arg in "$@"; do
  case "$arg" in
    --no-gui) GUI=0 ;;
    --hardened) HARDENED=1 ;;
    -h|--help)
      sed -n '2,13p' "$0" | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *)
      echo "Unknown argument: $arg" >&2
      exit 2
      ;;
  esac
done

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SRC_APP="$ROOT/macos/dist/VeilScan.app"
BIN_NAME="VeilScan"

if [[ ! -x "$SRC_APP/Contents/MacOS/$BIN_NAME" ]]; then
  echo "Missing $SRC_APP. Run macos/build_app.sh first." >&2
  exit 1
fi

WORK="$(mktemp -d /tmp/veilscan-verify.XXXX)"

echo "Copying the app to $WORK"
ditto "$SRC_APP" "$WORK/VeilScan.app"
xattr -cr "$WORK/VeilScan.app" || true

APP="$WORK/VeilScan.app"
BIN="$APP/Contents/MacOS/$BIN_NAME"
PY="$APP/Contents/Resources/python/bin/python3.12"
PY_SUFFIX="$(basename "$WORK")/VeilScan.app/Contents/Resources/python/bin/python3.12"
fail=0

entitlements_json() {
  codesign -d --entitlements - --xml "$1" 2>/dev/null | plutil -convert json -o - - 2>/dev/null
}

has_true() {
  [[ "$1" == *"\"$2\":true"* ]]
}

expect_true() {
  if has_true "$2" "$3"; then
    echo "$1 has $3"
  else
    echo "FAILED $1 is missing $3"
    fail=1
  fi
}

expect_absent() {
  if [[ "$2" == *"\"$3\""* ]]; then
    echo "FAILED $1 has $3"
    fail=1
  else
    echo "$1 has no $3"
  fi
}

code_flags() {
  codesign -dv "$1" 2>&1 | sed -n 's/^CodeDirectory .*flags=\([^ ]*\).*/\1/p'
}

if [[ $HARDENED -eq 1 ]]; then
  echo
  echo "== hardened runtime =="
  # The local build has no developer team, and the hardened runtime only loads
  # libraries signed by the app's own team. The one extra key below lifts that
  # rule for this test copy. The App Store build is signed by one team and does
  # not carry it. No other key is added, so the engine runs here without
  # com.apple.security.cs.allow-unsigned-executable-memory and without
  # com.apple.security.cs.allow-jit.
  for name in VeilScan VeilScanHelper; do
    cp "$ROOT/macos/$name.entitlements" "$WORK/$name.entitlements"
    /usr/libexec/PlistBuddy -c "Add :com.apple.security.cs.disable-library-validation bool true" \
      "$WORK/$name.entitlements" >/dev/null
  done
  signed=0
  while IFS=$'\t' read -r kind path; do
    [[ -n "$kind" ]] || continue
    extra=()
    if [[ "$kind" == "executable" ]]; then
      extra=(--entitlements "$WORK/VeilScanHelper.entitlements")
    fi
    if ! codesign --force --options runtime --sign - ${extra[@]+"${extra[@]}"} "$path" 2>/dev/null; then
      echo "FAILED could not sign $path"
      fail=1
    fi
    signed=$((signed + 1))
  done < <(/usr/bin/python3 "$ROOT/macos/scripts/macho_files.py" "$APP")
  if ! codesign --force --options runtime --sign - --entitlements "$WORK/VeilScan.entitlements" "$APP" 2>/dev/null; then
    echo "FAILED could not sign the app"
    fail=1
  fi
  echo "signed $signed libraries and executables, then the app"
  for item in "$APP" "$PY"; do
    case "$(code_flags "$item")" in
      *runtime*) echo "hardened runtime is on for $(basename "$item")" ;;
      *) echo "FAILED hardened runtime is off for $(basename "$item")"; fail=1 ;;
    esac
  done
fi

echo
echo "== signature =="
app_ent="$(entitlements_json "$APP")"
py_ent="$(entitlements_json "$PY")"
expect_true "app" "$app_ent" "com.apple.security.app-sandbox"
expect_true "app" "$app_ent" "com.apple.security.files.user-selected.read-write"
expect_absent "app" "$app_ent" "com.apple.security.network.client"
expect_absent "app" "$app_ent" "com.apple.security.network.server"
expect_true "interpreter" "$py_ent" "com.apple.security.app-sandbox"
expect_true "interpreter" "$py_ent" "com.apple.security.inherit"
expect_absent "interpreter" "$py_ent" "com.apple.security.network.client"
expect_absent "interpreter" "$py_ent" "com.apple.security.network.server"
expect_absent "interpreter" "$py_ent" "com.apple.security.cs.allow-unsigned-executable-memory"
expect_absent "interpreter" "$py_ent" "com.apple.security.cs.allow-jit"

# The interpreter is signed to inherit a sandbox. macOS stops it when anything
# other than the sandboxed app starts it.
if { ( "$PY" -I -B -c 'print("ran")' ) >/dev/null 2>&1; } 2>/dev/null; then
  echo "FAILED the interpreter ran outside the app sandbox"
  fail=1
else
  echo "interpreter does not run outside the app sandbox"
fi

echo
echo "== container =="
BUNDLE_ID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' "$APP/Contents/Info.plist")"
CONTAINER="$HOME/Library/Containers/$BUNDLE_ID/Data"
# The first launch of a sandboxed app creates its container.
"$BIN" --help >/dev/null 2>&1 || true
STAGE=""
if [[ -d "$CONTAINER" ]]; then
  mkdir -p "$CONTAINER/tmp" 2>/dev/null
  STAGE="$(mktemp -d "$CONTAINER/tmp/veilscan-verify.XXXX" 2>/dev/null || true)"
fi
if [[ -z "$STAGE" || ! -d "$STAGE" ]]; then
  echo "FAILED could not stage files in $CONTAINER"
  echo "If macOS asked whether your terminal may access data from other apps, choose Allow and run this again."
  echo
  echo "VERIFY FAILED"
  echo "Logs: $WORK"
  exit 1
fi
trap 'rm -rf "$STAGE"' EXIT
echo "staging in $STAGE"

mkdir -p "$STAGE/in" "$STAGE/case"
cp "$ROOT/examples/specimen-hello.png" "$STAGE/in/"
cp "$ROOT/tests/vectors/decode/png-text-key-flag.png" "$STAGE/in/"
cp "$ROOT/tests/vectors/decode/wav-info-note.wav" "$STAGE/in/"
cp "$ROOT/tests/vectors/decode/png-text-key-flag.png" "$STAGE/case/"
cp "$ROOT/tests/vectors/decode/lsb-token.png" "$STAGE/case/"
cp "$ROOT/tests/vectors/decode/wav-info-note.wav" "$STAGE/case/"
cp "$ROOT/tests/vectors/decode/clean.png" "$STAGE/case/"

run_headless() {
  local name="$1"
  shift
  local out="$STAGE/$name.json"
  local err="$WORK/$name.err"
  echo
  echo "== $name =="
  env -i \
    PATH="/usr/bin:/bin:/usr/sbin:/sbin" \
    HOME="$HOME" \
    LANG="en_US.UTF-8" \
    LC_ALL="en_US.UTF-8" \
    USER="${USER:-veilscan}" \
    LOGNAME="${LOGNAME:-${USER:-veilscan}}" \
    "$BIN" --headless "$@" --output "$out" >"$WORK/$name.stdout" 2>"$err"
  local code=$?
  if [[ $code -ne 0 ]]; then
    echo "FAILED exit $code"
    cat "$err"
    fail=1
    return
  fi
  if ! grep -F "$PY_SUFFIX" "$err" >/dev/null; then
    echo "FAILED runtime is not the bundled Python"
    cat "$err"
    fail=1
    return
  fi
  if ! grep -E "^scratch (/private)?$CONTAINER/tmp/" "$err" >/dev/null; then
    echo "FAILED the engine's scratch folder is not inside the app container"
    grep -E "^scratch " "$err"
    fail=1
    return
  fi
  if [[ ! -s "$out" ]]; then
    echo "FAILED empty report"
    fail=1
    return
  fi
  cp "$out" "$WORK/$name.json"
  echo "exit 0"
}

cd /tmp || exit 1

run_headless scan --mode scan --input "$STAGE/in/specimen-hello.png"
run_headless decode --mode decode --input "$STAGE/in/png-text-key-flag.png"
run_headless hunt-png --mode hunt --input "$STAGE/in/png-text-key-flag.png"
run_headless hunt-wav --mode hunt --input "$STAGE/in/wav-info-note.wav"
run_headless case --mode case --input "$STAGE/case"
run_headless batch --mode scan --input "$STAGE/case"

# A file outside the container, with no panel to grant it, must stay out of reach.
echo
echo "== outside the container =="
env -i PATH="/usr/bin:/bin:/usr/sbin:/sbin" HOME="$HOME" \
  "$BIN" --headless --mode decode --input "$ROOT/examples/specimen-hello.png" --output "$STAGE/outside.json" \
  >"$WORK/outside.stdout" 2>"$WORK/outside.err"
if [[ $? -eq 0 || -s "$STAGE/outside.json" ]]; then
  echo "FAILED the app read a file it was not given"
  fail=1
else
  echo "the app could not read a file it was not given"
fi

/usr/bin/python3 - "$WORK" <<'PY' || fail=1
import json, sys
from pathlib import Path

work = Path(sys.argv[1])
ok = True

def load(name):
    path = work / name
    if not path.is_file():
        print(f"MISSING {name}")
        return None
    return json.loads(path.read_text())

scan = load("scan.json")
if isinstance(scan, dict) and scan.get("schema_version") == 5 and "present" in scan and "score" in scan and "threshold" in scan and scan.get("family_hint") and scan.get("explanation") and scan.get("detectors"):
    top = sorted(scan["detectors"], key=lambda row: row.get("score") or 0, reverse=True)[:3]
    tops = ", ".join(f"{row.get('detector')}={row.get('score')}" for row in top)
    print(f"scan present={scan['present']} score={scan['score']} threshold={scan['threshold']} family_hint={scan['family_hint']} detectors={len(scan['detectors'])} top={tops}")
else:
    print("FAILED scan shape")
    ok = False

decode = load("decode.json")
text = (decode or {}).get("text") if isinstance(decode, dict) else None
if isinstance(decode, dict) and decode.get("schema_version") == 1 and text == "meet at the north gate":
    print(f"decode found={decode.get('found')} family={decode.get('family')} text={text!r}")
else:
    print(f"FAILED decode text={text!r}")
    ok = False

hunt = load("hunt-png.json")
blob = json.dumps(hunt) if hunt is not None else ""
if isinstance(hunt, dict) and hunt.get("schema_version") == 3 and "meet at the north gate" in blob and hunt.get("hit_count", 0) >= 1:
    print(f"hunt png status={hunt.get('status')} hits={hunt.get('hit_count')} complete={hunt.get('complete')} summary={hunt.get('summary')}")
else:
    print("FAILED hunt png")
    ok = False

wav = load("hunt-wav.json")
wav_blob = json.dumps(wav) if wav is not None else ""
if isinstance(wav, dict) and wav.get("schema_version") == 3 and "a note in the wave header" in wav_blob:
    print(f"hunt wav status={wav.get('status')} hits={wav.get('hit_count')} complete={wav.get('complete')}")
else:
    print("FAILED hunt wav")
    ok = False

case = load("case.json")
names = {row.get("name") for row in (case or {}).get("files", [])} if isinstance(case, dict) else set()
need = {"png-text-key-flag.png", "lsb-token.png", "wav-info-note.wav", "clean.png"}
if isinstance(case, dict) and case.get("schema_version") == 2 and case.get("file_count", 0) >= 4 and need <= names:
    print(f"case status={case.get('status')} files={case.get('file_count')} complete={case.get('complete')} summary={case.get('summary')}")
    for row in case["files"]:
        print(f"  {row.get('name')} status={row.get('status')} hits={row.get('hit_count')} info={row.get('info_count')} complete={row.get('complete')}")
else:
    print(f"FAILED case names={sorted(names)}")
    ok = False

batch = load("batch.json")
if isinstance(batch, list):
    joined = " ".join(str(row.get("path", "")) for row in batch if isinstance(row, dict))
    images = ["png-text-key-flag.png", "lsb-token.png", "clean.png"]
    if all(name in joined for name in images) and len(batch) >= 3:
        present = sum(1 for row in batch if isinstance(row, dict) and row.get("present"))
        print(f"batch images={len(batch)} present={present}")
        for row in batch:
            if isinstance(row, dict):
                print(f"  {Path(row.get('path','')).name} present={row.get('present')} score={row.get('score')}")
    else:
        print("FAILED batch members")
        ok = False
else:
    print("FAILED batch is not a list")
    ok = False

sys.exit(0 if ok else 1)
PY

if [[ $GUI -eq 1 ]]; then
  echo
  echo "== gui =="
  open -g -n "$APP" || true
  sleep 2
  pattern="${BIN//./\\.}"
  pid="$(pgrep -f "$pattern" | head -1 || true)"
  if [[ -z "${pid}" ]]; then
    echo "FAILED gui process did not start"
    fail=1
  else
    sleep 3
    if kill -0 "$pid" 2>/dev/null; then
      wins="$(osascript -e "tell application \"System Events\" to count windows of (first process whose unix id is $pid)" 2>/dev/null || echo 0)"
      echo "gui alive pid $pid windows $wins"
      if [[ "${wins:-0}" -lt 1 ]]; then
        echo "FAILED gui has no window"
        fail=1
      fi
      kill -TERM "$pid" 2>/dev/null || true
      sleep 1
      kill -KILL "$pid" 2>/dev/null || true
    else
      echo "FAILED gui exited early"
      fail=1
    fi
  fi
fi

echo
if [[ $fail -eq 0 ]]; then
  echo "VERIFY OK"
else
  echo "VERIFY FAILED"
fi
echo "Logs and reports: $WORK"
exit $fail
