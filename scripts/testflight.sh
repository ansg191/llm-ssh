#!/usr/bin/env bash
# Archives Tern for iOS and uploads it to App Store Connect, where it shows up in TestFlight.
#
#   scripts/testflight.sh              # archive and upload
#   scripts/testflight.sh --archive    # archive only, to check that a Release build signs
#   BUILD_NUMBER=42 scripts/testflight.sh
#
# Signs with the Apple ID signed in to Xcode (Settings > Accounts). The build number defaults to
# the UTC time, so every upload gets a new one; the version (1.0) comes from MARKETING_VERSION.
#
# Export compliance: the app sets ITSAppUsesNonExemptEncryption=NO in project.xcproj so TestFlight
# uploads skip the encryption questionnaire. This holds only while Tern uses standard encryption
# and is not distributed in France (which requires a French encryption declaration first).
set -euo pipefail

cd "$(dirname "$0")/.."

upload=1
if [ "${1:-}" = "--archive" ]; then
  upload=0
fi

build_number="${BUILD_NUMBER:-$(date -u +%Y%m%d%H%M)}"
archive="build/Tern.xcarchive"

if [ -n "$(git status --porcelain)" ]; then
  echo "warning: the working tree has uncommitted changes; they go into this build" >&2
fi
echo "Archiving $(git rev-parse --short HEAD) as build $build_number"

rm -rf "$archive"
xcodebuild archive \
  -project llm-ssh.xcodeproj \
  -scheme llm-ssh \
  -configuration Release \
  -destination generic/platform=iOS \
  -archivePath "$archive" \
  -allowProvisioningUpdates \
  -quiet \
  CURRENT_PROJECT_VERSION="$build_number"

if [ "$upload" = 0 ]; then
  echo "Archived to $archive"
  exit 0
fi

# Xcode packs the .ipa with /usr/bin/rsync, which starts whichever rsync comes first on PATH as
# its other end. Homebrew's rsync 3.x doesn't speak Apple's dialect, so put the system one first.
PATH="/usr/bin:$PATH" xcodebuild -exportArchive \
  -archivePath "$archive" \
  -exportOptionsPlist scripts/ExportOptions.plist \
  -exportPath build/export \
  -allowProvisioningUpdates

echo "Uploaded build $build_number. It shows up in App Store Connect > TestFlight once it finishes processing."
