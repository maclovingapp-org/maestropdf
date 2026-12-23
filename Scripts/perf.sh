#!/bin/bash
# Frame-time measurements of everyday interactions, on an optimized build with the perf harness
# (MaestroPDF/App/PerfHarness.swift, compiled in only here).
#   Scripts/perf.sh build                        build the perf app (Release settings + PERF_HARNESS)
#   Scripts/perf.sh run <pdf> <scenario> [runs]  run a scenario (scroll, thumbs, zoom, panels,
#                                                panels-text, resize, idle) and print one line per run:
#                                                the JSON report, WindowServer CPU seconds, 1-min load
#   PERF_TRACE=<template> Scripts/perf.sh run …  also record an Instruments trace (e.g. "Time Profiler")
#   PERF_ARGS="-key value" Scripts/perf.sh run … extra launch arguments (user defaults)
# The app comes to the front while a scenario runs; leave the Mac alone for those seconds.
# Frameworks/MaestroCore.xcframework is shared with Debug builds: if a Debug build ran last, the
# engine is unoptimized. The build phase rebuilds it in release first, but a Debug build started
# meanwhile replaces it; compare runs only against the same engine, and on a quiet Mac (load and
# other apps' work move the numbers a lot: interleave A/B runs and repeat them).
set -euo pipefail
cd "$(dirname "$0")/.."
DERIVED=build/PerfDerivedData
APP="$PWD/$DERIVED/Build/Products/Release/Maestro PDF.app"
OUT=build/perf

case "${1:-}" in
build)
  xcodebuild -project MaestroPDF.xcodeproj -scheme MaestroPDF -configuration Release -derivedDataPath "$DERIVED" \
    -destination 'platform=macOS,arch=arm64' -allowProvisioningUpdates -quiet \
    'SWIFT_ACTIVE_COMPILATION_CONDITIONS=$(inherited) PERF_HARNESS' build
  echo "$APP"
  ;;
run)
  PDF="$(cd "$(dirname "$2")" && pwd)/$(basename "$2")"; SCENARIO="$3"; RUNS="${4:-1}"
  mkdir -p "$OUT"
  for n in $(seq 1 "$RUNS"); do
    pkill -f "$DERIVED/Build/Products/Release/Maestro PDF.app" 2>/dev/null || true
    sleep 1
    RESULT="$PWD/$OUT/$SCENARIO-$n.json"; rm -f "$RESULT"
    WS_BEFORE=$(ps -o time= -p "$(pgrep -x WindowServer)" | awk -F'[:.]' '{print ($1*60+$2)+$3/100}')
    LOAD=$(sysctl -n vm.loadavg | awk '{print $2}')
    # PERF_ARGS: extra launch arguments (user defaults such as -show_page_edge_shadows NO).
    open -n "$APP" --args -MaclovingOnboardingShownVersion 99 ${PERF_ARGS:-} --open "$PDF" --perf "$SCENARIO" --perf-out "$RESULT"
    if [[ -n "${PERF_TRACE:-}" ]]; then
      sleep 2
      PID=$(pgrep -nf "$DERIVED/Build/Products/Release/Maestro PDF.app")
      xcrun xctrace record --template "$PERF_TRACE" --attach "$PID" --time-limit 16s --no-prompt \
        --output "$OUT/$SCENARIO-$n.trace" >/dev/null 2>&1 || true
    fi
    for _ in $(seq 1 40); do [[ -f "$RESULT" ]] && break; sleep 1; done
    WS_AFTER=$(ps -o time= -p "$(pgrep -x WindowServer)" | awk -F'[:.]' '{print ($1*60+$2)+$3/100}')
    # WindowServer CPU over the whole run (launch + settle + scenario), and the 1-minute load.
    echo "$(cat "$RESULT" 2>/dev/null || echo "{\"scenario\":\"$SCENARIO\",\"error\":\"no result\"}") ws_cpu_s=$(echo "$WS_AFTER - $WS_BEFORE" | bc) load=$LOAD"
  done
  ;;
*)
  sed -n 2,8p "$0"; exit 1
  ;;
esac
