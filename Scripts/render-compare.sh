#!/bin/bash
# Render regression check against macOS: renders every page of each PDF with our engine
# (pdfcraft-cli render) and with PDFKit/CoreGraphics at the same size, prints the per-page pixel
# difference, and writes ours | PDFKit | difference images for the worst pages.
#
# Usage: Scripts/render-compare.sh [-d dpi] [-t threshold] [-w worst-per-file] <out-dir> <file.pdf>...
#   dpi        render resolution (default 72)
#   threshold  a pixel "differs" when a channel is off by more than this, 0-255 (default 40)
#   worst      side-by-side images written per file (default 3)
# Builds target/release/pdfcraft-cli when it is missing. Writes <out-dir>/report.tsv as well.
set -euo pipefail
cd "$(dirname "$0")/.."
DPI=72 THRESHOLD=40 WORST=3
while getopts "d:t:w:" opt; do
  case "$opt" in
    d) DPI="$OPTARG" ;;
    t) THRESHOLD="$OPTARG" ;;
    w) WORST="$OPTARG" ;;
    *) exit 2 ;;
  esac
done
shift $((OPTIND - 1))
if [[ $# -lt 2 ]]; then
  echo "usage: Scripts/render-compare.sh [-d dpi] [-t threshold] [-w worst] <out-dir> <file.pdf>..." >&2
  exit 2
fi
OUT="$1"; shift
mkdir -p "$OUT"
CLI=target/release/pdfcraft-cli
[[ -x "$CLI" ]] || cargo build --release -q -p pdfcraft-cli

REPORT="$OUT/report.tsv"
printf 'file\tpage\tmean_abs_diff\tpct_differing\tsize\n' >"$REPORT"
for pdf in "$@"; do
  stem="$(basename "${pdf%.*}")"
  pages="$("$CLI" info "$pdf" | sed -n 's/^  "pages": \([0-9]*\),*$/\1/p' | head -1)"
  ours="$OUT/$stem-ours"
  rm -rf "$ours" && mkdir -p "$ours"
  for ((p = 1; p <= pages; p++)); do
    "$CLI" render "$pdf" --page "$p" --dpi "$DPI" --out "$ours/page-$p.png" 2>/dev/null ||
      echo "$stem page $p: our renderer failed" >&2
  done
  swift Scripts/render-compare.swift "$pdf" "$ours" "$OUT" "$THRESHOLD" "$WORST" | tee -a "$REPORT"
done

echo
echo "Worst pages (by % of pixels differing by more than $THRESHOLD):"
tail -n +2 "$REPORT" | grep -v missing | sort -t$'\t' -k4,4 -gr | head -10 |
  awk -F'\t' '{ printf "  %-28s page %-4s %6s%% differ  mean %s\n", $1, $2, $4, $3 }'
echo "Side-by-side images (ours | PDFKit | difference): $OUT/*-compare.png"
