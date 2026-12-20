#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/../.."
dir=Toolkit/Features/PhoneIntegration
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
xcrun swiftc -swift-version 6 -module-cache-path "$work/modules" "$dir/PhoneBridgeModels.swift" \
  "$dir/BridgeSession.swift" "$dir/PhonePMVaultSync.swift" Tests/BridgeSession/main.swift -o "$work/check"
"$work/check"
echo 'Pairing, frame order and revoked vault grant checks passed'
