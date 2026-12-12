#!/usr/bin/env bash
# Archive the capystore app signed for App Store Connect and upload it to TestFlight (iOS, Mac with --mac, or Apple TV with --tvos).
#
# Usage: deploy/apple/testflight.sh [--mac|--tvos] [--dry-run] [--build <n>] [--keep-archive] [--no-launch-gate]
#
#   --mac            the Mac app (sandboxed, a signed .pkg) instead of the iOS app; same app record (universal purchase)
#   --tvos           the Apple TV app (CobaltTV, a signed .ipa) instead of the iOS app; same app record (universal purchase)
#   --dry-run        archive and export a signed App Store ipa (or pkg) into apple/.build/testflight/; upload nothing
#   --build <n>      use this build number (default: one past the newest build of the Feather source, the TestFlight
#                    log and apple/project.yml, so both channels share one rising build number)
#   --keep-archive   keep the .xcarchive (default: deleted after the export to save disk; the dSYMs are copied first)
#   --no-launch-gate skip deploy/apple/launch-gate.sh (builds the Release app, launches it, fails if it dies or never
#                    shows a window); the gate also runs in --dry-run. Skipping prints a warning: use it only to ship a fix
#                    for the gate itself.
#
# Signing is automatic: xcodebuild signs in to the developer account with the App Store Connect API key below
# (-allowProvisioningUpdates), registers the bundle ids, the app group and push for the app and its extensions, and
# makes the distribution certificate and profiles itself. Nothing is installed in the keychain by hand.
#
# Needs: xcodegen, Xcode, jq, curl, plutil, and either the Apple ID of the team signed in to Xcode (Settings > Accounts)
# with "teamId" in the config or DEVELOPMENT_TEAM in apple/Config/Local.xcconfig, or a TEAM API key in
# ~/.config/cobalt/appstoreconnect.json (chmod 600, never committed):
#   {"keyId": "<key id>", "issuerId": "<uuid>", "keyPath": "~/.config/cobalt/AuthKey_<keyId>.p8", "teamId": "<10 chars>"}
# The key needs the Admin role (cloud-managed distribution signing). "teamId" may be left out when
# apple/Config/Local.xcconfig sets DEVELOPMENT_TEAM. Fork-only; see deploy/apple/README.md ("TestFlight").
# The Mac needs the macOS platform added to the app record once; see deploy/apple/README.md ("TestFlight for the Mac").
# Never prints the key or its path's contents.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
APPLE="$ROOT/apple"
ASC_CONFIG="${COBALT_ASC_CONFIG:-$HOME/.config/cobalt/appstoreconnect.json}"
FEATHER_CONFIG="${COBALT_FEATHER_CONFIG:-$HOME/.config/cobalt/feather.json}"
DSYM_ROOT="${COBALT_DSYM_DIR:-$HOME/cobalt-dsyms}"
IPA_ARCHIVE="${COBALT_IPA_ARCHIVE:-$HOME/cobalt-ipas}"
TF_LOG="$IPA_ARCHIVE/testflight.tsv"

DRY_RUN=0
KEEP_ARCHIVE=0
LAUNCH_GATE=1
PLATFORM=ios
BUILD_ARG=""

while [ $# -gt 0 ]; do
    case "$1" in
        --dry-run) DRY_RUN=1 ;;
        --mac|--macos) PLATFORM=mac ;;
        --tvos|--appletv) PLATFORM=tvos ;;
        --keep-archive) KEEP_ARCHIVE=1 ;;
        --no-launch-gate) LAUNCH_GATE=0 ;;
        --build)
            [ $# -ge 2 ] || { echo "testflight.sh: --build needs a number" >&2; exit 2; }
            BUILD_ARG="$2"
            shift
            ;;
        -h|--help)
            sed -n '2,26p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'
            exit 0
            ;;
        *)
            echo "testflight.sh: unknown argument: $1 (see --help)" >&2
            exit 2
            ;;
    esac
    shift
done

die() { echo "testflight.sh: $*" >&2; exit 1; }
need() { command -v "$1" >/dev/null 2>&1 || die "missing tool: $1"; }
step() { printf '\n==> %s\n' "$*"; }
for tool in xcodegen xcodebuild jq curl plutil ditto; do need "$tool"; done

# --- App Store Connect key and team ---------------------------------------------------------------

# Two ways to sign in, picked by the config: a TEAM API key (keyId + issuerId + the .p8; works with nobody signed in to
# Xcode), or, when the config has no issuerId (no file, or an individual key, which xcodebuild cannot use), the Apple ID
# signed in under Xcode > Settings > Accounts, which signs and uploads the same way.
KEY_ID=""; ISSUER_ID=""; KEY_PATH=""; TEAM_ID=""
if [ -f "$ASC_CONFIG" ]; then
    KEY_ID="$(jq -r '.keyId // empty' "$ASC_CONFIG")"
    ISSUER_ID="$(jq -r '.issuerId // empty' "$ASC_CONFIG")"
    KEY_PATH="$(jq -r '.keyPath // empty' "$ASC_CONFIG")"
    TEAM_ID="$(jq -r '.teamId // empty' "$ASC_CONFIG")"
fi
case "$ISSUER_ID" in *[!0-9A-Fa-f-]*) ISSUER_ID="" ;; esac       # a placeholder left in is no issuer id
if [ -z "$TEAM_ID" ] && [ -f "$APPLE/Config/Local.xcconfig" ]; then
    TEAM_ID="$(sed -n 's/^[[:space:]]*DEVELOPMENT_TEAM[[:space:]]*=[[:space:]]*\([A-Z0-9]\{10\}\).*$/\1/p' \
        "$APPLE/Config/Local.xcconfig" | head -n 1)"
fi
case "$TEAM_ID" in [A-Z0-9][A-Z0-9][A-Z0-9][A-Z0-9][A-Z0-9][A-Z0-9][A-Z0-9][A-Z0-9][A-Z0-9][A-Z0-9]) ;;
    *) die "no team id: set \"teamId\" in $ASC_CONFIG or DEVELOPMENT_TEAM in apple/Config/Local.xcconfig" ;; esac
if [ -n "$ISSUER_ID" ]; then
    KEY_PATH="${KEY_PATH/#\~/$HOME}"
    [ -n "$KEY_PATH" ] || KEY_PATH="$HOME/.config/cobalt/AuthKey_$KEY_ID.p8"
    case "$KEY_ID" in ""|*[!A-Za-z0-9]*) die "$ASC_CONFIG: keyId must be the key id (letters and digits, from the file name)" ;; esac
    [ -f "$KEY_PATH" ] || die "the API key file is missing: $KEY_PATH"
    AUTH=(-allowProvisioningUpdates
          -authenticationKeyPath "$KEY_PATH"
          -authenticationKeyID "$KEY_ID"
          -authenticationKeyIssuerID "$ISSUER_ID")
    echo "signing in with the App Store Connect team key $KEY_ID"
else
    AUTH=(-allowProvisioningUpdates)
    echo "signing in with the Apple ID in Xcode > Settings > Accounts (no team key with an issuer id in ${ASC_CONFIG/#"$HOME"/\~})"
fi

# --- version and build number ---------------------------------------------------------------------

yml_setting() { # key
    sed -n "s/^[[:space:]]*$1:[[:space:]]*\"\{0,1\}\([0-9][0-9.]*\)\"\{0,1\}[[:space:]]*\$/\1/p" "$APPLE/project.yml" | head -n 1
}
VERSION="$(yml_setting MARKETING_VERSION)"
YML_BUILD="$(yml_setting CURRENT_PROJECT_VERSION)"
[ -n "$VERSION" ] || die "could not read MARKETING_VERSION from apple/project.yml"

if [ -n "$BUILD_ARG" ]; then
    case "$BUILD_ARG" in ""|*[!0-9]*) die "--build must be a whole number" ;; esac
    BUILD="$BUILD_ARG"
else
    step "build number"
    FEATHER_MAX=0
    if [ -f "$FEATHER_CONFIG" ]; then
        token="$(jq -r '.token // empty' "$FEATHER_CONFIG")"
        base="$(jq -r '.baseUrl // "https://media.capybaraharmony.com"' "$FEATHER_CONFIG")"
        if body="$(curl -fsS --max-time 20 -H 'Cache-Control: no-cache' \
                "${base%/}/apps/$token/source.json?cb=$(date +%s)" 2>/dev/null)"; then
            FEATHER_MAX="$(jq -r '[.apps[0].versions[].buildVersion | tonumber? // empty] | max // 0' <<<"$body" \
                2>/dev/null)" || FEATHER_MAX=0
        else
            echo "testflight.sh: warning: could not read the Feather source; counting TestFlight builds only" >&2
        fi
    fi
    FEATHER_MAX="${FEATHER_MAX:-0}"
    TF_MAX=0
    [ -f "$TF_LOG" ] && TF_MAX="$(awk -F'\t' '$2 ~ /^[0-9]+$/ && $2 > m { m = $2 } END { print m + 0 }' "$TF_LOG")"
    BUILD=$((FEATHER_MAX > TF_MAX ? FEATHER_MAX + 1 : TF_MAX + 1))
    [ "${YML_BUILD:-0}" -gt "$BUILD" ] && BUILD="$YML_BUILD"
    echo "build $BUILD (newest Feather $FEATHER_MAX, newest TestFlight $TF_MAX, project.yml ${YML_BUILD:-?})"
fi

if [ "$PLATFORM" = mac ]; then
    DESTINATION='generic/platform=macOS'; SCHEME="Cobalt"; APP_NAME="cobalt.app"; LABEL="Mac"; KIND=pkg; TAG="mac-"
elif [ "$PLATFORM" = tvos ]; then
    DESTINATION='generic/platform=tvOS'; SCHEME="CobaltTV"; APP_NAME="CobaltTV.app"; LABEL="Apple TV"; KIND=ipa; TAG="tvos-"
else
    DESTINATION='generic/platform=iOS'; SCHEME="Cobalt"; APP_NAME="cobalt.app"; LABEL="iOS"; KIND=ipa; TAG=""
fi

OUT="$APPLE/.build/testflight"
ARCHIVE="$OUT/cobalt-$TAG$VERSION-$BUILD.xcarchive"
EXPORT_DIR="$OUT/export-$TAG$VERSION-$BUILD"
LOG="$OUT/xcodebuild.log"
mkdir -p "$OUT"
rm -rf "$ARCHIVE" "$EXPORT_DIR"

step "capystore $LABEL $VERSION ($BUILD) for TestFlight$([ "$DRY_RUN" -eq 1 ] && echo ", DRY RUN: nothing will be uploaded")"

# --- archive --------------------------------------------------------------------------------------

step "xcodegen generate"
(cd "$APPLE" && xcodegen generate)

# The gate builds and launches the Release app from the project xcodegen just wrote; a launch crash stops the upload.
if [ "$LAUNCH_GATE" -eq 1 ]; then
    if [ "$PLATFORM" = tvos ]; then
        step "Release build check (tvOS Simulator)"
        if ! xcodebuild \
            -project "$APPLE/Cobalt.xcodeproj" \
            -scheme "$SCHEME" \
            -configuration Release \
            -destination 'generic/platform=tvOS Simulator' \
            -derivedDataPath "$APPLE/.build/gate-tvos" \
            CODE_SIGNING_ALLOWED=NO \
            build >"$OUT/gate-tvos.log" 2>&1; then
            tail -n 40 "$OUT/gate-tvos.log" >&2
            die "Release tvOS Simulator build check failed; full log: $OUT/gate-tvos.log"
        fi
        tail -n 2 "$OUT/gate-tvos.log"
    else
        step "launch gate ($PLATFORM)"
        "$ROOT/deploy/apple/launch-gate.sh" "$PLATFORM" || die "the launch gate failed; nothing was archived (--no-launch-gate skips it)"
    fi
else
    echo "!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!" >&2
    echo "WARNING: --no-launch-gate: this build was NOT launched before archiving." >&2
    echo "         A launch crash (like 8.27's) would reach TestFlight." >&2
    echo "!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!" >&2
fi

ARCHIVE_SIGN_ARGS=(DEVELOPMENT_TEAM="$TEAM_ID" CODE_SIGN_STYLE=Automatic)
if [ "$PLATFORM" = tvos ]; then
    # Archive unsigned so tvOS builds don't require a registered Apple TV UDID for a Development profile;
    # xcodebuild -exportArchive applies automatic App Store Connect Distribution signing cleanly.
    ARCHIVE_SIGN_ARGS+=(CODE_SIGNING_REQUIRED=NO CODE_SIGNING_ALLOWED=NO)
fi

step "xcodebuild archive (Release, signed by team $TEAM_ID)"
if ! xcodebuild \
    -project "$APPLE/Cobalt.xcodeproj" \
    -scheme "$SCHEME" \
    -configuration Release \
    -destination "$DESTINATION" \
    -archivePath "$ARCHIVE" \
    "${AUTH[@]}" \
    "${ARCHIVE_SIGN_ARGS[@]}" \
    CURRENT_PROJECT_VERSION="$BUILD" \
    archive >"$LOG" 2>&1; then
    tail -n 40 "$LOG" >&2
    die "archive failed; full log: $LOG"
fi
tail -n 2 "$LOG"
APP="$ARCHIVE/Products/Applications/$APP_NAME"
[ -d "$APP" ] || die "archive finished but $APP_NAME is missing from it"

if [ "$PLATFORM" = mac ]; then
    # DEBUG-only launch switches must not ship, and a Mac App Store build must be sandboxed (TestFlight refuses it
    # otherwise); the Movies entitlement is what lets the sandboxed app keep using ~/Movies/cobalt.
    if strings "$APP/Contents/MacOS/cobalt" | grep -q cobaltSandboxRoot; then
        die "Release binary still contains -cobaltSandboxRoot (DEBUG-only); refusing to upload"
    fi
    ents="$(codesign -d --entitlements - --xml "$APP" 2>/dev/null || true)"
    for want in com.apple.security.app-sandbox com.apple.security.assets.movies.read-write; do
        grep -q "$want" <<<"$ents" || die "the archived Mac app is not signed with $want"
    done
    [ -f "$APP/Contents/Resources/container-migration.plist" ] \
        || die "container-migration.plist is missing from the Mac app (the old unsandboxed data would not move)"
    grep -q "com.apple.security.application-groups" <<<"$ents" \
        || die "the archived Mac app is not signed with the app group (the Finder extension cannot share the server URL)"
    APPEX="$APP/Contents/PlugIns/CobaltFileProvider.appex"
    [ -d "$APPEX" ] || die "the archived Mac app is missing Contents/PlugIns/CobaltFileProvider.appex"
    ext_ents="$(codesign -d --entitlements - --xml "$APPEX" 2>/dev/null || true)"
    for want in com.apple.security.app-sandbox com.apple.security.network.client com.apple.security.application-groups keychain-access-groups; do
        grep -q "$want" <<<"$ext_ents" || die "the Finder extension is not signed with $want"
    done
    grep -q "group.com.capybaraharmony.cobalt" <<<"$ext_ents" \
        || die "the Finder extension is not signed with group.com.capybaraharmony.cobalt"
    point="$(/usr/libexec/PlistBuddy -c 'Print :NSExtension:NSExtensionPointIdentifier' "$APPEX/Contents/Info.plist" 2>/dev/null || true)"
    [ "$point" = "com.apple.fileprovider-nonui" ] \
        || die "the Finder extension point is '${point:-missing}', expected com.apple.fileprovider-nonui"
    echo "sandboxed, Movies folder entitlement, container migration manifest and Finder extension present"
fi

# --- dSYMs (they symbolicate MetricKit stacks later; TestFlight gets its own copy via uploadSymbols) ---

DSYM_DIR="$DSYM_ROOT/$TAG$VERSION-$BUILD"
mkdir -p "$DSYM_DIR"
count=0
for d in "$ARCHIVE"/dSYMs/*.dSYM; do
    [ -d "$d" ] || continue
    ditto "$d" "$DSYM_DIR/$(basename "$d")"
    count=$((count + 1))
done
echo "copied $count dSYM bundles to $DSYM_DIR"

# --- export (and upload) --------------------------------------------------------------------------

DEST=upload
[ "$DRY_RUN" -eq 1 ] && DEST=export
OPTIONS="$OUT/ExportOptions.plist"
cat >"$OPTIONS" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>method</key><string>app-store-connect</string>
    <key>destination</key><string>$DEST</string>
    <key>teamID</key><string>$TEAM_ID</string>
    <key>signingStyle</key><string>automatic</string>
    <key>uploadSymbols</key><true/>
    <key>manageAppVersionAndBuildNumber</key><false/>
    <key>testFlightInternalTestingOnly</key><true/>
</dict>
</plist>
PLIST
plutil -lint "$OPTIONS" >/dev/null || die "ExportOptions.plist is not valid"

step "xcodebuild -exportArchive (destination: $DEST)"
if ! xcodebuild -exportArchive \
    -archivePath "$ARCHIVE" \
    -exportPath "$EXPORT_DIR" \
    -exportOptionsPlist "$OPTIONS" \
    "${AUTH[@]}" >>"$LOG" 2>&1; then
    tail -n 40 "$LOG" >&2
    die "export$([ "$DEST" = upload ] && echo "/upload") failed; full log: $LOG"
fi
tail -n 3 "$LOG"

if [ "$DRY_RUN" -eq 1 ]; then
    file="$(ls "$EXPORT_DIR"/*."$KIND" 2>/dev/null | head -n 1 || true)"
    [ -n "$file" ] || die "export finished but no $KIND in $EXPORT_DIR"
    echo "signed App Store $KIND (not uploaded): $file"
else
    mkdir -p "$IPA_ARCHIVE"
    # One log for both platforms (column 5 says which), so iOS and the Mac share one rising build number.
    printf '%s\t%s\t%s\t%s\t%s\n' "$VERSION" "$BUILD" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
        "$(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null || echo -)" "$PLATFORM" >>"$TF_LOG"
    echo "uploaded capystore $LABEL $VERSION ($BUILD); App Store Connect takes about 5 to 15 minutes to process it,"
    echo "then it appears in TestFlight for the internal testing group. Logged in ${TF_LOG/#"$HOME"/\~}."
fi

if [ "$KEEP_ARCHIVE" -eq 0 ]; then
    rm -rf "$ARCHIVE"
    [ "$DRY_RUN" -eq 1 ] || rm -rf "$EXPORT_DIR"
fi
