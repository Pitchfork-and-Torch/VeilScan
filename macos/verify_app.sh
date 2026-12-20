#!/bin/bash
# Run the bundled app from a copy outside the repo. The headless flag uses the
# same engine path as the window. The repo virtualenv is not on PATH.
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
SRC_APP="$ROOT/macos/dist/VeilScan.app"
BIN_NAME="VeilScan"

if [[ ! -x "$SRC_APP/Contents/MacOS/$BIN_NAME" ]]; then
  echo "Missing $SRC_APP. Run macos/build_app.sh first." >&2
  exit 1
fi

WORK="$(mktemp -d /tmp/veilscan-verify.XXXX)"
mkdir -p "$WORK/home" "$WORK/tmp" "$WORK/case"
cp "$ROOT/tests/vectors/decode/png-text-key-flag.png" "$WORK/case/"
cp "$ROOT/tests/vectors/decode/lsb-token.png" "$WORK/case/"
cp "$ROOT/tests/vectors/decode/wav-info-note.wav" "$WORK/case/"
cp "$ROOT/tests/vectors/decode/clean.png" "$WORK/case/"

echo "Copying the app to $WORK"
ditto "$SRC_APP" "$WORK/VeilScan.app"
xattr -cr "$WORK/VeilScan.app" || true

APP="$WORK/VeilScan.app"
BIN="$APP/Contents/MacOS/$BIN_NAME"
PY="$APP/Contents/Resources/python/bin/python3.12"
fail=0

run_headless() {
  local name="$1"
  shift
  local out="$WORK/$name.json"
  local err="$WORK/$name.err"
  echo
  echo "== $name =="
  set +e
  env -i \
    PATH="/usr/bin:/bin:/usr/sbin:/sbin" \
    HOME="$WORK/home" \
    TMPDIR="$WORK/tmp" \
    LANG="en_US.UTF-8" \
    LC_ALL="en_US.UTF-8" \
    USER="${USER:-veilscan}" \
    LOGNAME="${LOGNAME:-${USER:-veilscan}}" \
    "$BIN" --headless "$@" --output "$out" >"$WORK/$name.stdout" 2>"$err"
  local code=$?
  set -e
  if [[ $code -ne 0 ]]; then
    echo "FAILED exit $code"
    cat "$err"
    fail=1
    return
  fi
  if ! grep -F "$PY" "$err" >/dev/null; then
    echo "FAILED runtime is not the bundled Python"
    cat "$err"
    fail=1
    return
  fi
  if [[ ! -s "$out" ]]; then
    echo "FAILED empty report"
    fail=1
    return
  fi
  echo "exit 0"
}

cd /tmp

run_headless scan --mode scan --input "$ROOT/examples/specimen-hello.png"
run_headless decode --mode decode --input "$ROOT/tests/vectors/decode/png-text-key-flag.png"
run_headless hunt-png --mode hunt --input "$ROOT/tests/vectors/decode/png-text-key-flag.png"
run_headless hunt-wav --mode hunt --input "$ROOT/tests/vectors/decode/wav-info-note.wav"
run_headless case --mode case --input "$WORK/case"
run_headless batch --mode scan --input "$WORK/case"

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

echo
if [[ $fail -eq 0 ]]; then
  echo "VERIFY OK"
else
  echo "VERIFY FAILED"
fi
echo "Logs and reports: $WORK"
exit $fail
