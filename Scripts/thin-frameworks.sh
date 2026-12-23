#!/bin/bash
# Xcode build phase (DietPDF target, after the frameworks are embedded): strips
# every non-arm64 slice from the embedded frameworks and re-signs what it
# changed. Our own targets build arm64 only (Config/Base.xcconfig), but Sparkle
# ships as a universal binary; without this the app would still carry x86_64.
set -euo pipefail

FW="$TARGET_BUILD_DIR/$FRAMEWORKS_FOLDER_PATH"
[ -d "$FW" ] || exit 0

changed=()
for framework in "$FW"/*.framework; do
  thinned=false
  while IFS= read -r -d '' file; do
    archs=$(lipo -archs "$file" 2>/dev/null) || continue
    [ "$archs" = arm64 ] && continue
    lipo "$file" -thin arm64 -output "$file.arm64"
    mv "$file.arm64" "$file"
    thinned=true
  done < <(find "$framework" -type f -print0)
  [ "$thinned" = true ] && changed+=("$framework")
done
[ ${#changed[@]} -gt 0 ] || exit 0
[ "${CODE_SIGNING_ALLOWED:-YES}" = YES ] && [ -n "${EXPANDED_CODE_SIGN_IDENTITY:-}" ] || exit 0

# Thinning breaks the signatures: re-sign every piece of code in the changed
# frameworks, innermost first, keeping identifiers, entitlements and flags.
OPTIONS=()
[ "${ENABLE_HARDENED_RUNTIME:-NO}" = YES ] && OPTIONS=(--options runtime)
for framework in "${changed[@]}"; do
  find "$framework" \( -type d \( -name '*.app' -o -name '*.xpc' \) \) -o \( -type f -perm +111 \) \
    | awk -F/ '{ print NF "\t" $0 }' | sort -rn | cut -f2- | while IFS= read -r item; do
      [ -f "$item" ] && ! lipo -archs "$item" > /dev/null 2>&1 && continue
      codesign --force --sign "$EXPANDED_CODE_SIGN_IDENTITY" ${OPTIONS[@]+"${OPTIONS[@]}"} \
        --preserve-metadata=identifier,entitlements,flags --timestamp=none "$item"
    done
  codesign --force --sign "$EXPANDED_CODE_SIGN_IDENTITY" ${OPTIONS[@]+"${OPTIONS[@]}"} \
    --preserve-metadata=identifier,entitlements,flags --timestamp=none "$framework"
done
