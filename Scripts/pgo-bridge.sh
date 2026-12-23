#!/bin/bash
# Opt-in profile-guided optimization (PGO) of the release bridge.
#
#   Scripts/pgo-bridge.sh [more.pdf ...]   build an instrumented engine, train it, then build
#                                          Frameworks/MaestroCore.xcframework with the profile
#   Scripts/pgo-bridge.sh --off            go back to the plain release build
#
# Training opens Fixtures/showcase.pdf and any PDFs given, renders every page at 1x and 2x
# through the app's render pool (crates/bridge/examples/open_memory) and, on a scratch copy,
# rotates a page and saves. While target/pgo/enabled exists, Scripts/build-bridge.sh release
# (also run by Xcode's Release builds) keeps using target/pgo/merged.profdata; run this script
# again after engine changes, since a stale profile only helps the code it still matches.
#
# Needs an llvm-profdata that reads the profiles of rustc's LLVM: the rustup component
# (`rustup component add llvm-tools-preview`), or LLVM_PROFDATA=/path/to/llvm-profdata. Xcode's
# llvm-profdata is used when its version can read them.
set -euo pipefail
cd "$(dirname "$0")/.."
PGO=target/pgo
if [[ "${1:-}" == --off ]]; then
  rm -f "$PGO/enabled"
  echo "pgo: off; Scripts/build-bridge.sh release builds without a profile again"
  exit 0
fi
TARGET=aarch64-apple-darwin
export MACOSX_DEPLOYMENT_TARGET=26.0

profdata="${LLVM_PROFDATA:-}"
if [[ -z "$profdata" ]]; then
  host="$(rustc -vV | sed -n 's/^host: //p')"
  candidate="$(rustc --print sysroot)/lib/rustlib/$host/bin/llvm-profdata"
  if [[ -x "$candidate" ]]; then profdata="$candidate"; else profdata="$(xcrun --find llvm-profdata)"; fi
fi
echo "pgo: rustc $(rustc -vV | sed -n 's/^LLVM version: //p' | sed 's/^/LLVM /'), profdata $("$profdata" --version 2>&1 | grep -m1 -i 'llvm version' | sed 's/^ *//')"

raw="$PWD/$PGO/raw"
rm -rf "$raw" && mkdir -p "$raw"
echo "pgo: building the instrumented engine"
# Encoded flags: the checkout path may contain spaces ("Maestro PDF").
CARGO_ENCODED_RUSTFLAGS="-Cprofile-generate=$raw" CARGO_TARGET_DIR="$PGO/generate" \
  cargo build -q --release -p maestro-core --example open_memory --target "$TARGET"
trainer="$PGO/generate/$TARGET/release/examples/open_memory"

echo "pgo: training"
scratch="$(mktemp -d)"
trap 'rm -rf "$scratch"' EXIT
for pdf in Fixtures/showcase.pdf "$@"; do
  OPEN_MEMORY_RENDER_ALL=1,1 "$trainer" "$pdf" >/dev/null
  OPEN_MEMORY_RENDER_ALL=2,1 "$trainer" "$pdf" >/dev/null
  OPEN_MEMORY_SAVE_TO="$scratch/saved.pdf" "$trainer" "$pdf" >/dev/null
done

if ! compgen -G "$raw/*.profraw" >/dev/null; then
  # Seen with rustc 1.99 (LLVM 23) on macOS 27: "Runtime and instrumentation version mismatch".
  echo "pgo: the instrumented engine wrote no profile (see any LLVM Profile Error above)" >&2
  exit 1
fi
if ! "$profdata" merge -o "$PWD/$PGO/merged.profdata" "$raw" 2>"$scratch/merge.log"; then
  cat "$scratch/merge.log" >&2
  echo "pgo: $profdata cannot read rustc's profiles; install llvm-tools-preview or set LLVM_PROFDATA" >&2
  exit 1
fi
touch "$PGO/enabled"
echo "pgo: profile $PGO/merged.profdata; building the bridge with it"
Scripts/build-bridge.sh release
