#!/bin/bash
# Check the products we actually built, not just the runner's selected SDK.
set -euo pipefail
app=${1:?Expected the path to WhenReset.app}
for bundle in "$app" "$app/PlugIns/WhenResetWidgets.appex"; do
  plist="$bundle/Info.plist"
  sdk=$(plutil -extract DTSDKName raw "$plist")
  minimum=$(plutil -extract MinimumOSVersion raw "$plist")
  echo "$(basename "$bundle"): SDK $sdk, minimum iOS $minimum"
  if ! [[ $sdk =~ ^iphoneos([0-9]+)(\.[0-9]+)*$ ]] || (( BASH_REMATCH[1] < 27 )); then
    echo 'Expected an iOS device SDK of 27 or later.' >&2
    exit 1
  fi
  if ! [[ $minimum =~ ^17(\.0){0,2}$ ]]; then
    echo 'Expected the iOS 17.0 deployment target.' >&2
    exit 1
  fi
done

if ! plutil -type UILaunchScreen -expect dictionary "$app/Info.plist" >/dev/null; then
  echo 'Expected a UILaunchScreen dictionary in the built WhenReset.app/Info.plist.' >&2
  exit 1
fi
echo 'WhenReset.app: UILaunchScreen dictionary present'
