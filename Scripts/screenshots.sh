#!/bin/bash
# Capture the app window for visual checks.
# Usage: Scripts/screenshots.sh <app> <out-dir> <name> <light|dark> <WxH> [app args…]
# Example: Scripts/screenshots.sh "build/DerivedData/Build/Products/Debug/Maestro PDF.app" Screenshots/after doc light 1440x920 --open "$PWD/Fixtures/showcase.pdf" --panel comments
set -euo pipefail
APP="$1"; OUT="$2"; NAME="$3"; LOOK="$4"; SIZE="$5"; shift 5
mkdir -p "$OUT"
BIN="$APP/Contents/MacOS/Maestro PDF"
STYLE=(-theme "$LOOK")
"$BIN" -MaclovingOnboardingShownVersion 99 ${STYLE[@]+"${STYLE[@]}"} --window-size "$SIZE" "$@" >/dev/null 2>&1 &
PID=$!
sleep "${SHOT_DELAY:-6}"
WID=$(swift -e 'import CoreGraphics; let l = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as! [[String:Any]]; for w in l where (w[kCGWindowOwnerPID as String] as? Int32) == Int32(CommandLine.arguments[1])! && (w[kCGWindowLayer as String] as? Int) == 0 && ((w[kCGWindowName as String] as? String) ?? "") == CommandLine.arguments[2] { print(w[kCGWindowNumber as String]!); break }' "$PID" "${SHOT_WINDOW-Maestro PDF}")
if [ -n "$WID" ]; then screencapture -l "$WID" -o -x "$OUT/$NAME.png"; echo "$OUT/$NAME.png"; else echo "no window for $NAME" >&2; fi
kill "$PID" 2>/dev/null || true
wait "$PID" 2>/dev/null || true
