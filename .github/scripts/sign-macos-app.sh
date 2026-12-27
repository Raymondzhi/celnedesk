#!/usr/bin/env bash

set -euo pipefail

app_path=$1
identity=$2
entitlements=$3

if [[ "$identity" == "-" ]]; then
  # Ad hoc distribution: hardened runtime is unusable without a Developer ID.
  # AMFI rejects restricted entitlements ("adhoc signed app with restricted
  # entitlements") and library validation rejects our ad-hoc nested frameworks
  # because they have no shared Team ID. Sign without runtime/entitlements.
  sign_args=(--force --sign "$identity")
else
  sign_args=(--force --options runtime --sign "$identity" --timestamp)
fi

frameworks_path="$app_path/Contents/Frameworks"
if [[ -d "$frameworks_path" ]]; then
  while IFS= read -r -d '' code; do
    if file -b "$code" | grep -q 'Mach-O'; then
      codesign "${sign_args[@]}" "$code"
    fi
  done < <(find "$frameworks_path" -type f -print0)

  while IFS= read -r -d '' framework; do
    codesign "${sign_args[@]}" "$framework"
  done < <(find "$frameworks_path" -depth -type d -name '*.framework' -print0)
fi

service_path="$app_path/Contents/MacOS/service"
if [[ -f "$service_path" ]]; then
  codesign "${sign_args[@]}" "$service_path"
fi

if [[ "$identity" == "-" ]]; then
  codesign "${sign_args[@]}" "$app_path"
  codesign --verify --deep --strict --verbose=2 "$app_path"
else
  codesign "${sign_args[@]}" --generate-entitlement-der \
    --entitlements "$entitlements" "$app_path"
  codesign --verify --deep --strict --verbose=2 "$app_path"

  actual_entitlements=$(codesign -d --entitlements :- "$app_path" 2>/dev/null)
  audio_input=$(plutil -extract 'com\.apple\.security\.device\.audio-input' raw - \
    <<<"$actual_entitlements")
  if [[ "$audio_input" != "true" ]]; then
    echo "Missing com.apple.security.device.audio-input entitlement" >&2
    exit 1
  fi
fi
