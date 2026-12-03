#!/bin/bash
set -euo pipefail
project_root="$(cd "$(dirname "$0")/.." && pwd)"
cd "$project_root"
application_path="$project_root/dist/iCloudScheduler.app"
codesign --verify --strict "$application_path"
# TCC and Keychain identify an app through its designated code requirement.
# Ad-hoc signatures change identity on every build, even with the same bundle ID.
signing_details="$(codesign --display --verbose=4 "$application_path" 2>&1)"
if [[ "$signing_details" != *"Authority=Developer ID Application:"* ]]; then
  if [[ "${ALLOW_ADHOC_RELEASE:-0}" != "1" ]]; then
    echo "Public updates require Developer ID Application signing to preserve app identity." >&2
    echo "Rebuild with SIGNING_IDENTITY; ALLOW_ADHOC_RELEASE=1 is only for explicitly accepted unsigned distribution." >&2
    exit 1
  fi
  echo "WARNING: this archive does not preserve privacy/Keychain authorization across updates." >&2
  notarize=0
else
  signing_identity="$(sed -n 's/^Authority=\(Developer ID Application: .*\)$/\1/p' <<<"$signing_details" | head -n 1)"
  if [[ "${SKIP_NOTARIZATION:-0}" == "1" ]]; then
    echo "NOTE: SKIP_NOTARIZATION=1 set; keeping Developer ID signing ($signing_identity) without Apple notarization." >&2
    notarize=0
  else
    # Credentials are stored once with `xcrun notarytool store-credentials`; only the profile name is referenced here.
    notary_profile="${NOTARY_PROFILE:-iCloudScheduler-notary}"
    if ! xcrun notarytool history --keychain-profile "$notary_profile" >/dev/null 2>&1; then
      echo "Notary profile '$notary_profile' is missing. Run: xcrun notarytool store-credentials $notary_profile --apple-id <Apple ID> --team-id <TEAMID>" >&2
      exit 1
    fi
    notarize=1
  fi
fi
# Gatekeeper only opens downloads without prompts after Apple accepts them, so a rejection stops the release.
notarize_file() {
  local submission result status
  submission="$(xcrun notarytool submit "$1" --keychain-profile "$notary_profile" --wait --output-format json)" || true
  result="$(/usr/bin/python3 -c 'import json, sys
try: r = json.load(sys.stdin)
except ValueError: r = {}
print(r.get("status", "unknown"), r.get("id", ""))' <<<"$submission")"
  status="${result%% *}"
  if [[ "$status" != "Accepted" ]]; then
    echo "Notarization of $1 ended with status '$status'." >&2
    [[ -n "${result#* }" ]] && xcrun notarytool log "${result#* }" --keychain-profile "$notary_profile" >&2 || true
    exit 1
  fi
}
release_version="$(/usr/libexec/PlistBuddy -c 'Print CFBundleShortVersionString' "$application_path/Contents/Info.plist")"
release_arch="$(lipo -archs "$application_path/Contents/MacOS/iCloudScheduler")"
case "$release_arch" in
  "arm64 x86_64"|"x86_64 arm64") release_arch="universal" ;;
  arm64|x86_64) ;;
  *) echo "Unsupported binary architectures: $release_arch" >&2; exit 1 ;;
esac
archive_name="iCloudScheduler-${release_version}-macos-${release_arch}.zip"
dmg_name="iCloudScheduler-${release_version}-macos-${release_arch}.dmg"
if [[ "$notarize" == "1" ]]; then
  # The ticket is stapled into the app before archiving, so the ZIP, DMG and Sparkle
  # installs all carry it and first launch works offline.
  notary_upload="$(mktemp -d "$project_root/dist/notary-upload.XXXXXX")"
  ditto -c -k --keepParent "$application_path" "$notary_upload/iCloudScheduler.zip"
  notarize_file "$notary_upload/iCloudScheduler.zip"
  case "$notary_upload" in
    "$project_root"/dist/notary-upload.*) rm -rf -- "$notary_upload" ;;
  esac
  xcrun stapler staple "$application_path"
  xcrun stapler validate "$application_path"
  spctl --assess --type execute --verbose=2 "$application_path"
fi
ditto -c -k --sequesterRsrc --keepParent "$application_path" "$project_root/dist/$archive_name"
# Only this task-created staging directory is disposable. The .app and archives are deliverables.
dmg_stage="$(mktemp -d "$project_root/dist/dmg-staging.XXXXXX")"
cleanup() {
  case "$dmg_stage" in
    "$project_root"/dist/dmg-staging.*) [[ -d "$dmg_stage" && ! -L "$dmg_stage" ]] && rm -rf -- "$dmg_stage" ;;
  esac
}
trap cleanup EXIT
ditto "$application_path" "$dmg_stage/iCloudScheduler.app"
ln -s /Applications "$dmg_stage/Applications"
hdiutil create -volname "iCloudScheduler $release_version" -srcfolder "$dmg_stage" -format UDZO -ov "$project_root/dist/$dmg_name"
hdiutil verify "$project_root/dist/$dmg_name"
if [[ "$notarize" == "1" ]]; then
  # Stapling changes the DMG, so this must finish before the Sparkle signature is generated.
  codesign --force --sign "$signing_identity" --timestamp "$project_root/dist/$dmg_name"
  notarize_file "$project_root/dist/$dmg_name"
  xcrun stapler staple "$project_root/dist/$dmg_name"
  xcrun stapler validate "$project_root/dist/$dmg_name"
  spctl --assess --type open --context context:primary-signature --verbose=2 "$project_root/dist/$dmg_name"
elif [[ -n "${signing_identity:-}" ]]; then
  codesign --force --sign "$signing_identity" --timestamp "$project_root/dist/$dmg_name"
fi
cd "$project_root/dist"
shasum -a 256 "$dmg_name" "$archive_name" > SHA256SUMS
echo "$project_root/dist/$dmg_name"
echo "$project_root/dist/$archive_name"
