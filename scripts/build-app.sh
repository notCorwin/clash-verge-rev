#!/bin/bash
# Builds a self-contained ClashVerge.app bundle without Xcode.
#
# Usage: scripts/build-app.sh [debug|release]
#
# Optional environment:
#   MIHOMO_BINARY=/path/to/mihomo
#   SIGN_IDENTITY="Developer ID Application: ... (TEAMID)"   (default: ad-hoc "-")
#   SIGNING_TYPE=developer-id|development|app-store|adhoc
#       Defaults to adhoc for "-", and is inferred from SIGN_IDENTITY otherwise.
#       Set it explicitly when SIGN_IDENTITY is a certificate hash or an
#       identity name that does not include the certificate type. An explicit
#       SIGNING_TYPE that contradicts the type in the identity name is rejected.
#   TEAM_ID=ABCDE12345
#       Optional explicit Apple Team ID used to validate both provisioning
#       profiles' TeamIdentifier. If omitted, the team ID must be parseable from
#       the trailing "(TEAMID)" in SIGN_IDENTITY. TEAM_ID is required when
#       SIGN_IDENTITY is a certificate hash or has no trailing "(TEAMID)".
#   APP_PROVISIONING_PROFILE=/path/to/app.provisionprofile
#   EXTENSION_PROVISIONING_PROFILE=/path/to/extension.provisionprofile
#   NOTARY_PROFILE=<notarytool keychain profile>    (or NOTARY_KEYCHAIN_PROFILE)
#       Only supported with SIGNING_TYPE=developer-id. The app is zipped,
#       submitted with `xcrun notarytool submit --wait`, stapled and verified.
#       Ignored (with a note) for ad-hoc builds; setting it for development or
#       app-store builds is an error.
#   APP_VERSION=2.6.1        (CFBundleShortVersionString)
#   BUILD_NUMBER=1           (CFBundleVersion)
#   ARCHS="arm64 x86_64"     (default: host architecture only; multi-arch needs
#                             a Swift toolchain that supports multiple --arch)
#
# python3 is required for provisioning profile validation and locale JSON checks.
# Provisioning profiles are decoded with `security cms -D -i` (which decodes CMS
# but does not verify the Apple signature chain); use valid Apple-issued profiles.
#
# Entitlements are chosen from SIGNING_TYPE: Developer ID uses the
# *-systemextension entitlement value (ClashVerge.entitlements and
# ClashVergeNetworkExtension.entitlements); Apple Development and App Store
# builds use app-proxy-provider (the *-AppleDevelopment.entitlements files).
# The app-store branch is limited to local signing/testing because the main app
# is not sandboxed and is not ready for direct App Store submission.
#
# Before signing, non-portable explicit LC_RPATH entries are removed from the
# embedded Mach-O binaries; the final bundle is checked to have no absolute
# rpaths and the system extension and app are independently verified.
#
# Ad-hoc builds launch locally (system proxy works) but cannot activate the
# Network Extension: macOS requires restricted entitlements to be authorized by
# provisioning profiles for both the app and the system extension.
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
if [[ $# -gt 1 ]]; then
  echo "usage: $0 [debug|release]" >&2
  exit 2
fi
CONFIG="${1:-release}"
cd "$ROOT"

if [[ "$CONFIG" != "debug" && "$CONFIG" != "release" ]]; then
  echo "usage: $0 [debug|release]" >&2
  exit 2
fi

if ! command -v python3 >/dev/null 2>&1; then
  echo "error: python3 is required to validate provisioning profiles and locale resources" >&2
  exit 1
fi

EXTENSION_BUNDLE_ID="io.github.clash-verge-rev.clash-verge-rev.network-extension"
APP_BUNDLE_ID="io.github.clash-verge-rev.clash-verge-rev"
EXTENSION_NAME="ClashVergeNetworkExtension"

APP_VERSION="${APP_VERSION:-2.6.1}"
BUILD_NUMBER="${BUILD_NUMBER:-1}"
if [[ ! "$APP_VERSION" =~ ^[0-9]+(\.[0-9]+)*$ ]]; then
  echo "error: APP_VERSION must be period-separated numbers (got '$APP_VERSION')" >&2
  exit 2
fi
if [[ ! "$BUILD_NUMBER" =~ ^[0-9]+(\.[0-9]+)*$ ]]; then
  echo "error: BUILD_NUMBER must be period-separated numbers (got '$BUILD_NUMBER')" >&2
  exit 2
fi

# Resolve target architectures. By default SwiftPM builds for the host only.
ARCH_LIST=()
BUILD_ARGS=(-c "$CONFIG")
if [[ -n "${ARCHS:-}" ]]; then
  for arch in ${ARCHS//,/ }; do
    [[ -n "$arch" ]] || continue
    case "$arch" in
      arm64|x86_64) ;;
      *)
        echo "error: unsupported architecture '$arch' in ARCHS (supported: arm64 x86_64)" >&2
        exit 2
        ;;
    esac
    duplicate=0
    if [[ ${#ARCH_LIST[@]} -gt 0 ]]; then
      for existing in "${ARCH_LIST[@]}"; do
        if [[ "$existing" == "$arch" ]]; then duplicate=1; break; fi
      done
    fi
    if [[ "$duplicate" == "0" ]]; then
      ARCH_LIST+=("$arch")
      BUILD_ARGS+=(--arch "$arch")
    fi
  done
  if [[ ${#ARCH_LIST[@]} -eq 0 ]]; then
    echo "error: ARCHS was set but did not contain any supported architecture" >&2
    exit 2
  fi
else
  host_arch="$(uname -m)"
  case "$host_arch" in
    arm64|x86_64) ;;
    *)
      echo "error: unsupported host architecture '$host_arch'; set ARCHS explicitly" >&2
      exit 1
      ;;
  esac
  ARCH_LIST=("$host_arch")
fi

build_product() {
  local product="$1"
  echo "==> Building $product ($CONFIG)"
  if ! swift build "${BUILD_ARGS[@]}" --product "$product"; then
    if [[ -n "${ARCHS:-}" && ${#ARCH_LIST[@]} -gt 1 ]]; then
      echo "error: swift build failed for $product with ARCHS='$ARCHS'. Multi-architecture builds require a Swift toolchain that supports multiple --arch flags (typically a full Xcode installation)." >&2
    else
      echo "error: swift build failed for $product" >&2
    fi
    exit 1
  fi
}

build_product "ClashVerge"
build_product "ClashVergeScriptRunner"
build_product "$EXTENSION_NAME"

if ! BIN_DIR="$(swift build "${BUILD_ARGS[@]}" --show-bin-path)"; then
  echo "error: unable to determine the SwiftPM build output directory" >&2
  exit 1
fi
if [[ -z "$BIN_DIR" || ! -d "$BIN_DIR" ]]; then
  echo "error: SwiftPM reported an invalid build directory: '$BIN_DIR'" >&2
  exit 1
fi

check_binary() {
  local path="$1"
  local label="$2"
  if [[ ! -f "$path" ]]; then
    echo "error: $label was not built: $path" >&2
    exit 1
  fi
  if [[ ! -x "$path" ]]; then
    echo "error: $label is not executable: $path" >&2
    exit 1
  fi
  local file_info
  if ! file_info="$(file "$path")"; then
    echo "error: unable to inspect file type of $label: $path" >&2
    exit 1
  fi
  case "$file_info" in
    *Mach-O*) ;;
    *)
      echo "error: $label is not a Mach-O executable: $path" >&2
      exit 1
      ;;
  esac
  local bin_archs
  if ! bin_archs="$(lipo -archs "$path" 2>/dev/null)"; then
    echo "error: unable to inspect architectures of $label: $path" >&2
    exit 1
  fi
  local arch
  for arch in "${ARCH_LIST[@]}"; do
    case " $bin_archs " in
      *" $arch "*) ;;
      *)
        echo "error: $label is missing required architecture '$arch' (found: ${bin_archs:-none}): $path" >&2
        exit 1
        ;;
    esac
  done
}

check_binary "$BIN_DIR/ClashVerge" "ClashVerge"
check_binary "$BIN_DIR/ClashVergeScriptRunner" "ClashVergeScriptRunner"
check_binary "$BIN_DIR/$EXTENSION_NAME" "$EXTENSION_NAME"

# Resolve optional mihomo core before creating the bundle so errors fail early.
# Resolution order: env var, repo Resources/, repo Resources/bin/, repo bin/.
CORE_SOURCE="${MIHOMO_BINARY:-}"
if [[ -z "$CORE_SOURCE" && -f "$ROOT/Resources/verge-mihomo" ]]; then CORE_SOURCE="$ROOT/Resources/verge-mihomo"; fi
if [[ -z "$CORE_SOURCE" && -f "$ROOT/Resources/bin/verge-mihomo" ]]; then CORE_SOURCE="$ROOT/Resources/bin/verge-mihomo"; fi
if [[ -z "$CORE_SOURCE" && -f "$ROOT/bin/verge-mihomo" ]]; then CORE_SOURCE="$ROOT/bin/verge-mihomo"; fi
if [[ -n "$CORE_SOURCE" ]]; then
  if [[ ! -f "$CORE_SOURCE" || ! -x "$CORE_SOURCE" ]]; then
    echo "error: $CORE_SOURCE must be an executable file" >&2
    exit 1
  fi
  check_binary "$CORE_SOURCE" "mihomo core"
fi

list_rpaths() {
  local binary="$1"
  otool -l "$binary" 2>/dev/null | awk '
    $1 == "cmd" && $2 == "LC_RPATH" { want_path = 1; next }
    want_path && $1 == "path" {
      line = $0
      sub(/^[[:space:]]*path[[:space:]]+/, "", line)
      sub(/[[:space:]]+\(offset [0-9]+\)$/, "", line)
      print line
      want_path = 0
    }
  '
}

strip_absolute_rpaths() {
  local binary="$1"
  local label="$2"
  local rpath
  while IFS= read -r rpath; do
    [[ -n "$rpath" ]] || continue
    case "$rpath" in
      @*) continue ;;
    esac
    echo "    Removing non-portable rpath '$rpath' from $label"
    install_name_tool -delete_rpath "$rpath" "$binary" >/dev/null 2>&1 || true
  done < <(list_rpaths "$binary")
}

check_no_absolute_rpaths() {
  local binary="$1"
  local label="$2"
  local rpath found=0
  while IFS= read -r rpath; do
    [[ -n "$rpath" ]] || continue
    case "$rpath" in
      @*) ;;
      *)
        echo "error: $label still contains non-portable rpath '$rpath': $binary" >&2
        found=1
        ;;
    esac
  done < <(list_rpaths "$binary")
  if [[ "$found" != "0" ]]; then
    exit 1
  fi
}

PRIVACY_MANIFEST="$ROOT/Sources/ClashVerge/Resources/PrivacyInfo.xcprivacy"
if [[ ! -f "$PRIVACY_MANIFEST" ]]; then
  echo "error: missing privacy manifest: $PRIVACY_MANIFEST" >&2
  exit 1
fi
if ! plutil -lint "$PRIVACY_MANIFEST" >/dev/null; then
  echo "error: invalid privacy manifest: $PRIVACY_MANIFEST" >&2
  exit 1
fi

APP="$ROOT/build/ClashVerge.app"
CONTENTS="$APP/Contents"
MACOS="$CONTENTS/MacOS"
RESOURCES="$CONTENTS/Resources"
SYSTEM_EXTENSIONS="$CONTENTS/Library/SystemExtensions"
EXTENSION="$SYSTEM_EXTENSIONS/$EXTENSION_BUNDLE_ID.systemextension"

rm -rf "$APP"
mkdir -p "$MACOS" "$RESOURCES" "$EXTENSION/Contents/MacOS" "$EXTENSION/Contents/Resources"

cp "$BIN_DIR/ClashVerge" "$MACOS/ClashVerge"
chmod 755 "$MACOS/ClashVerge"
cp "$BIN_DIR/ClashVergeScriptRunner" "$MACOS/ClashVergeScriptRunner"
chmod 755 "$MACOS/ClashVergeScriptRunner"
cp "$BIN_DIR/$EXTENSION_NAME" "$EXTENSION/Contents/MacOS/$EXTENSION_NAME"
chmod 755 "$EXTENSION/Contents/MacOS/$EXTENSION_NAME"

cat > "$EXTENSION/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>en</string>
  <key>CFBundleDisplayName</key>
  <string>Clash Verge Network Extension</string>
  <key>CFBundleExecutable</key>
  <string>$EXTENSION_NAME</string>
  <key>CFBundleIdentifier</key>
  <string>$EXTENSION_BUNDLE_ID</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>Clash Verge Network Extension</string>
  <key>CFBundlePackageType</key>
  <string>SYSX</string>
  <key>CFBundleShortVersionString</key>
  <string>$APP_VERSION</string>
  <key>CFBundleSupportedPlatforms</key>
  <array>
    <string>MacOSX</string>
  </array>
  <key>CFBundleVersion</key>
  <string>$BUILD_NUMBER</string>
  <key>LSMinimumSystemVersion</key>
  <string>13.0</string>
  <key>NSHumanReadableCopyright</key>
  <string>Copyright © Clash Verge contributors. Licensed under GNU General Public License v3.0.</string>
  <key>NSSystemExtensionUsageDescription</key>
  <string>Clash Verge Network Extension transparently proxies TCP, UDP and DNS traffic to the local mihomo core when TUN Mode is enabled.</string>
  <key>NetworkExtension</key>
  <dict>
    <key>NEProviderClasses</key>
    <dict>
      <key>com.apple.networkextension.app-proxy</key>
      <string>ClashVergeNetworkExtension.ClashVergeTransparentProxyProvider</string>
    </dict>
  </dict>
</dict>
</plist>
PLIST
if ! plutil -lint "$EXTENSION/Contents/Info.plist" >/dev/null; then
  echo "error: generated extension Info.plist is invalid" >&2
  exit 1
fi

# Verify the SwiftPM product bundles were actually produced and copied.
shopt -s nullglob
BUNDLES=("$BIN_DIR"/*.bundle)
shopt -u nullglob
if [[ ${#BUNDLES[@]} -eq 0 ]]; then
  echo "error: no SwiftPM resource bundles found in $BIN_DIR" >&2
  exit 1
fi
# SwiftPM resource bundles belong in Contents/Resources so the .app can be signed.
# AppResources.bundle resolves it there (SwiftPM's Bundle.module does not).
for bundle in "${BUNDLES[@]}"; do
  cp -R "$bundle" "$RESOURCES/"
done

APP_RESOURCE_BUNDLE="$RESOURCES/ClashVerge_ClashVerge.bundle"
if [[ ! -d "$APP_RESOURCE_BUNDLE" ]]; then
  echo "error: expected SwiftPM resource bundle was not copied: $APP_RESOURCE_BUNDLE" >&2
  exit 1
fi
if [[ ! -d "$APP_RESOURCE_BUNDLE/locales" ]]; then
  echo "error: resource bundle is missing locales/: $APP_RESOURCE_BUNDLE" >&2
  exit 1
fi
if [[ ! -d "$APP_RESOURCE_BUNDLE/locales/en" ]]; then
  echo "error: resource bundle is missing default locale locales/en: $APP_RESOURCE_BUNDLE" >&2
  exit 1
fi
if [[ ! -f "$APP_RESOURCE_BUNDLE/icon.png" ]]; then
  echo "error: resource bundle is missing icon.png: $APP_RESOURCE_BUNDLE" >&2
  exit 1
fi
if [[ ! -f "$APP_RESOURCE_BUNDLE/PrivacyInfo.xcprivacy" ]]; then
  echo "error: resource bundle is missing PrivacyInfo.xcprivacy: $APP_RESOURCE_BUNDLE" >&2
  exit 1
fi

shopt -s nullglob
LOCALE_JSONS=("$APP_RESOURCE_BUNDLE/locales"/*/*.json)
shopt -u nullglob
if [[ ${#LOCALE_JSONS[@]} -eq 0 ]]; then
  echo "error: no locale JSON files found in $APP_RESOURCE_BUNDLE/locales" >&2
  exit 1
fi
for json_file in "${LOCALE_JSONS[@]}"; do
  if ! python3 -c 'import json, sys; json.load(open(sys.argv[1], encoding="utf-8"))' "$json_file" >/dev/null 2>&1; then
    echo "error: invalid locale JSON: $json_file" >&2
    exit 1
  fi
done

# App icon and legacy-compatible resources.
if [[ ! -f "$ROOT/assets/icon.icns" ]]; then
  echo "error: missing app icon: $ROOT/assets/icon.icns" >&2
  exit 1
fi
cp "$ROOT/assets/icon.icns" "$RESOURCES/icon.icns"
cp "$PRIVACY_MANIFEST" "$RESOURCES/PrivacyInfo.xcprivacy"
chmod 644 "$RESOURCES/PrivacyInfo.xcprivacy"
if ! cmp -s "$PRIVACY_MANIFEST" "$RESOURCES/PrivacyInfo.xcprivacy" \
  || ! cmp -s "$PRIVACY_MANIFEST" "$APP_RESOURCE_BUNDLE/PrivacyInfo.xcprivacy"; then
  echo "error: privacy manifest was not copied consistently to the app bundle" >&2
  exit 1
fi

if [[ -n "$CORE_SOURCE" ]]; then
  echo "==> Embedding core binary: $CORE_SOURCE"
  cp "$CORE_SOURCE" "$MACOS/verge-mihomo"
  chmod 755 "$MACOS/verge-mihomo"
fi

cat > "$CONTENTS/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>en</string>
  <key>CFBundleDisplayName</key>
  <string>Clash Verge</string>
  <key>CFBundleExecutable</key>
  <string>ClashVerge</string>
  <key>CFBundleIconFile</key>
  <string>icon</string>
  <key>CFBundleIdentifier</key>
  <string>$APP_BUNDLE_ID</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>Clash Verge</string>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>$APP_VERSION</string>
  <key>CFBundleVersion</key>
  <string>$BUILD_NUMBER</string>
  <key>LSApplicationCategoryType</key>
  <string>public.app-category.utilities</string>
  <key>LSMinimumSystemVersion</key>
  <string>13.0</string>
  <key>LSMultipleInstancesProhibited</key>
  <true/>
  <key>NSHighResolutionCapable</key>
  <true/>
  <key>NSPrincipalClass</key>
  <string>NSApplication</string>
  <key>NSHumanReadableCopyright</key>
  <string>Copyright © Clash Verge contributors. Licensed under GNU General Public License v3.0.</string>
  <key>NSSystemExtensionUsageDescription</key>
  <string>Clash Verge installs a Network Extension to transparently proxy TCP, UDP and DNS traffic to the local mihomo core when TUN Mode is enabled.</string>
  <key>NSAppTransportSecurity</key>
  <dict>
    <key>NSAllowsArbitraryLoads</key>
    <true/>
  </dict>
  <key>CFBundleURLTypes</key>
  <array>
    <dict>
      <key>CFBundleURLName</key>
      <string>Clash Verge Subscription</string>
      <key>CFBundleURLSchemes</key>
      <array>
        <string>clash</string>
        <string>clash-verge</string>
      </array>
    </dict>
  </array>
  <key>CFBundleDocumentTypes</key>
  <array>
    <dict>
      <key>CFBundleTypeName</key>
      <string>Clash Profile</string>
      <key>CFBundleTypeRole</key>
      <string>Viewer</string>
      <key>LSHandlerRank</key>
      <string>Alternate</string>
      <key>LSItemContentTypes</key>
      <array>
        <string>public.yaml</string>
      </array>
    </dict>
  </array>
</dict>
</plist>
PLIST
printf 'APPL????' > "$CONTENTS/PkgInfo"
if ! plutil -lint "$CONTENTS/Info.plist" >/dev/null; then
  echo "error: generated app Info.plist is invalid" >&2
  exit 1
fi

if ! command -v codesign >/dev/null 2>&1; then
  echo "error: codesign is required to produce a valid app bundle" >&2
  exit 1
fi
if ! command -v otool >/dev/null 2>&1 || ! command -v install_name_tool >/dev/null 2>&1; then
  echo "error: otool and install_name_tool are required to normalize embedded binaries" >&2
  exit 1
fi

SIGN_IDENTITY="${SIGN_IDENTITY:--}"
SIGNING_TYPE="${SIGNING_TYPE:-}"
inferred_signing_type=""
if [[ "$SIGN_IDENTITY" != "-" ]]; then
  case "$SIGN_IDENTITY" in
    *"Developer ID Application"*) inferred_signing_type="developer-id" ;;
    *"Apple Development"*|*"Mac Developer"*) inferred_signing_type="development" ;;
    *"Apple Distribution"*|*"Mac App Distribution"*|*"3rd Party Mac Developer Application"*) inferred_signing_type="app-store" ;;
    *"Developer ID Installer"*|*"Mac Installer Distribution"*|*"3rd Party Mac Developer Installer"*)
      echo "error: SIGN_IDENTITY='$SIGN_IDENTITY' is an installer certificate and cannot sign the app; use a Developer ID Application, Apple Development, or Apple Distribution identity" >&2
      exit 2
      ;;
  esac
fi
if [[ "$SIGN_IDENTITY" == "-" ]]; then
  if [[ -n "$SIGNING_TYPE" && "$SIGNING_TYPE" != "adhoc" ]]; then
    echo "error: SIGNING_TYPE=$SIGNING_TYPE conflicts with ad-hoc SIGN_IDENTITY='-'" >&2
    exit 2
  fi
  SIGNING_TYPE="adhoc"
else
  if [[ -z "$SIGNING_TYPE" ]]; then
    if [[ -n "$inferred_signing_type" ]]; then
      SIGNING_TYPE="$inferred_signing_type"
    else
      echo "error: cannot infer SIGNING_TYPE from SIGN_IDENTITY='$SIGN_IDENTITY'. Set SIGNING_TYPE=developer-id, development, or app-store." >&2
      exit 2
    fi
  elif [[ -n "$inferred_signing_type" && "$inferred_signing_type" != "$SIGNING_TYPE" ]]; then
    echo "error: SIGNING_TYPE='$SIGNING_TYPE' conflicts with SIGN_IDENTITY='$SIGN_IDENTITY' (the identity name indicates '$inferred_signing_type')" >&2
    exit 2
  fi
  if [[ "$SIGNING_TYPE" == "adhoc" ]]; then
    echo "error: SIGNING_TYPE=adhoc requires SIGN_IDENTITY='-'" >&2
    exit 2
  fi
fi
case "$SIGNING_TYPE" in
  adhoc|developer-id|development|app-store) ;;
  *)
    echo "error: invalid SIGNING_TYPE='$SIGNING_TYPE' (expected developer-id, development, app-store or adhoc)" >&2
    exit 2
    ;;
esac
if [[ "$SIGNING_TYPE" == "app-store" ]]; then
  echo "note: SIGNING_TYPE=app-store uses the non-sandboxed main app entitlements in this repository; this build is for local signing/testing only and cannot be submitted to the App Store as-is. Additional App Sandbox work is required." >&2
fi

SIGN_ARGS=(--force --sign "$SIGN_IDENTITY")
NOTARY_ZIP=""
cleanup() {
  if [[ -n "$NOTARY_ZIP" ]]; then rm -f "$NOTARY_ZIP"; fi
}
trap cleanup EXIT

if [[ "$SIGNING_TYPE" == "developer-id" ]]; then
  EXPECTED_NE_ENTITLEMENT="app-proxy-provider-systemextension"
  APP_ENTITLEMENTS_FILE="$ROOT/scripts/entitlements/ClashVerge.entitlements"
  EXT_ENTITLEMENTS_FILE="$ROOT/scripts/entitlements/ClashVergeNetworkExtension.entitlements"
elif [[ "$SIGNING_TYPE" == "development" || "$SIGNING_TYPE" == "app-store" ]]; then
  EXPECTED_NE_ENTITLEMENT="app-proxy-provider"
  APP_ENTITLEMENTS_FILE="$ROOT/scripts/entitlements/ClashVerge-AppleDevelopment.entitlements"
  EXT_ENTITLEMENTS_FILE="$ROOT/scripts/entitlements/ClashVergeNetworkExtension-AppleDevelopment.entitlements"
else
  EXPECTED_NE_ENTITLEMENT=""
  APP_ENTITLEMENTS_FILE=""
  EXT_ENTITLEMENTS_FILE=""
fi

resolve_expected_team() {
  local parsed_team=""
  if [[ "$SIGN_IDENTITY" =~ \(([A-Z0-9]{10})\)[[:space:]]*$ ]]; then
    parsed_team="${BASH_REMATCH[1]}"
  fi
  if [[ -n "${TEAM_ID:-}" ]]; then
    if [[ ! "$TEAM_ID" =~ ^[A-Z0-9]{10}$ ]]; then
      echo "error: TEAM_ID must be a 10-character Apple Team ID (got '$TEAM_ID')" >&2
      exit 2
    fi
    if [[ -n "$parsed_team" && "$parsed_team" != "$TEAM_ID" ]]; then
      echo "error: TEAM_ID='$TEAM_ID' conflicts with the team ID '$parsed_team' in SIGN_IDENTITY='$SIGN_IDENTITY'" >&2
      exit 2
    fi
    EXPECTED_TEAM_ID="$TEAM_ID"
    return
  fi
  if [[ -z "$parsed_team" ]]; then
    echo "error: unable to determine the Apple Team ID from SIGN_IDENTITY='$SIGN_IDENTITY'. Use a full certificate name ending with '(TEAMID)' or set TEAM_ID=<TEAMID> explicitly." >&2
    exit 2
  fi
  EXPECTED_TEAM_ID="$parsed_team"
}

validate_profile() {
  local label="$1"
  local profile="$2"
  local expected_bundle="$3"
  local required_ne="$4"
  local require_sys_ext="$5"
  if [[ ! -f "$profile" ]]; then
    echo "error: $label provisioning profile not found: $profile" >&2
    exit 1
  fi
  PROFILE_LABEL="$label" PROFILE_PATH="$profile" PROFILE_BUNDLE="$expected_bundle" PROFILE_NE="$required_ne" PROFILE_SYS_EXT="$require_sys_ext" PROFILE_EXPECTED_TEAM="$EXPECTED_TEAM_ID" python3 <<'PY'
import datetime
import os
import plistlib
import subprocess
import sys

label = os.environ["PROFILE_LABEL"]
path = os.environ["PROFILE_PATH"]
bundle_id = os.environ["PROFILE_BUNDLE"]
required_ne = os.environ["PROFILE_NE"]
require_sys_ext = os.environ["PROFILE_SYS_EXT"] == "1"
expected_team = os.environ["PROFILE_EXPECTED_TEAM"]


def fail(message):
    print(f"error: {label} provisioning profile ({path}): {message}", file=sys.stderr)
    sys.exit(1)


try:
    result = subprocess.run(
        ["security", "cms", "-D", "-i", path],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        check=False,
    )
except OSError as error:
    fail(f"unable to run security cms: {error}")

if result.returncode != 0:
    detail = result.stderr.decode("utf-8", "replace").strip() or f"exit code {result.returncode}"
    fail(f"not a valid CMS provisioning profile ({detail})")

try:
    profile = plistlib.loads(result.stdout)
except Exception as error:
    fail(f"unable to parse decoded provisioning profile plist: {error}")

if not isinstance(profile, dict):
    fail("decoded provisioning profile is not a dictionary")

# Platform must identify a macOS profile.
platform_raw = profile.get("Platform")
if isinstance(platform_raw, str):
    platforms = [platform_raw]
elif isinstance(platform_raw, list):
    platforms = platform_raw
else:
    fail("missing Platform field; a macOS provisioning profile with Platform=OSX is required")
if not platforms or not all(isinstance(item, str) for item in platforms):
    fail(f"invalid Platform field {platform_raw!r}; expected Platform=OSX")
if "OSX" not in platforms:
    fail(f"Platform is not OSX (found {platforms!r}); a macOS provisioning profile is required")

team_raw = profile.get("TeamIdentifier")
if isinstance(team_raw, str):
    team_values = [team_raw]
elif isinstance(team_raw, list):
    team_values = team_raw
else:
    fail("missing TeamIdentifier")
if not team_values or not all(isinstance(item, str) and item.strip() for item in team_values):
    fail("TeamIdentifier is empty or invalid")
unique_teams = sorted({item.strip() for item in team_values})
if len(unique_teams) != 1:
    fail(f"TeamIdentifier must identify exactly one team (found {unique_teams!r})")
team_id = unique_teams[0]
if team_id != expected_team:
    fail(f"TeamIdentifier '{team_id}' does not match the signing team '{expected_team}'")

prefix_raw = profile.get("ApplicationIdentifierPrefix")
if isinstance(prefix_raw, str):
    prefixes = [prefix_raw]
elif isinstance(prefix_raw, list):
    prefixes = prefix_raw
else:
    fail("missing or invalid ApplicationIdentifierPrefix")
if not prefixes or not all(isinstance(item, str) and item.strip() for item in prefixes):
    fail("ApplicationIdentifierPrefix is empty or invalid")
prefixes = [item.strip() for item in prefixes]
if team_id not in prefixes:
    fail(f"ApplicationIdentifierPrefix {prefixes!r} does not include TeamIdentifier '{team_id}'")

entitlements = profile.get("Entitlements")
if not isinstance(entitlements, dict):
    fail("decoded provisioning profile has no Entitlements dictionary")

ent_team = entitlements.get("com.apple.developer.team-identifier")
if ent_team is not None and ent_team != team_id:
    fail(f"com.apple.developer.team-identifier '{ent_team}' does not match TeamIdentifier '{team_id}'")

app_ids = []
for key in ("application-identifier", "com.apple.application-identifier"):
    if key in entitlements:
        value = entitlements.get(key)
        if not isinstance(value, str) or not value:
            fail(f"invalid {key} in profile entitlements")
        app_ids.append(value)
if not app_ids:
    fail("profile has no application-identifier")
if len(set(app_ids)) > 1:
    fail(f"application-identifier values disagree: {app_ids!r}")
app_id = app_ids[0]
expected_app_id = f"{team_id}.{bundle_id}"
if app_id != expected_app_id:
    fail(
        f"application-identifier '{app_id}' does not match expected '{expected_app_id}' "
        f"(bundle ID '{bundle_id}' with TeamIdentifier '{team_id}')"
    )

ne_values = entitlements.get("com.apple.developer.networking.networkextension")
if not isinstance(ne_values, list):
    fail("missing com.apple.developer.networking.networkextension entitlement; enable Network Extensions for this App ID and regenerate the profile")
if required_ne not in ne_values:
    fail(
        f"com.apple.developer.networking.networkextension does not include '{required_ne}' "
        f"(profile has {ne_values!r}); enable the matching Network Extensions capability for this App ID"
    )

if require_sys_ext and entitlements.get("com.apple.developer.system-extension.install") is not True:
    fail("missing com.apple.developer.system-extension.install entitlement; enable System Extension for this App ID")

expiration = profile.get("ExpirationDate")
if not isinstance(expiration, datetime.datetime):
    fail("ExpirationDate is missing or is not a date/datetime; a valid Apple-issued profile is required")
if expiration.tzinfo is not None:
    expiration = expiration.astimezone(datetime.timezone.utc).replace(tzinfo=None)
now = datetime.datetime.now(datetime.timezone.utc).replace(tzinfo=None)
if expiration < now:
    fail(f"profile expired at {expiration.isoformat()}Z")

name = profile.get("Name")
if not isinstance(name, str) or not name.strip():
    fail("profile has no Name")
name = name.strip()
profile_uuid = profile.get("UUID")
if not isinstance(profile_uuid, str) or not profile_uuid.strip():
    fail("profile has no UUID")
profile_uuid = profile_uuid.strip()

print(
    f"    {label} profile OK: {name} (UUID {profile_uuid}, {app_id}, team {team_id}, Platform=OSX, {required_ne})",
    file=sys.stderr,
)
print(team_id)
PY
}

if [[ "$SIGNING_TYPE" == "adhoc" ]]; then
  APP_PROFILE=""
  EXT_PROFILE=""
else
  APP_PROFILE="${APP_PROVISIONING_PROFILE:-}"
  EXT_PROFILE="${EXTENSION_PROVISIONING_PROFILE:-}"
  if [[ -z "$APP_PROFILE" || ! -f "$APP_PROFILE" ]]; then
    echo "error: APP_PROVISIONING_PROFILE is required when SIGN_IDENTITY is not ad-hoc" >&2
    exit 1
  fi
  if [[ -z "$EXT_PROFILE" || ! -f "$EXT_PROFILE" ]]; then
    echo "error: EXTENSION_PROVISIONING_PROFILE is required when SIGN_IDENTITY is not ad-hoc" >&2
    exit 1
  fi
  if [[ ! -f "$APP_ENTITLEMENTS_FILE" || ! -f "$EXT_ENTITLEMENTS_FILE" ]]; then
    echo "error: missing entitlement files for signing type $SIGNING_TYPE" >&2
    exit 1
  fi
  if ! plutil -lint "$APP_ENTITLEMENTS_FILE" >/dev/null || ! plutil -lint "$EXT_ENTITLEMENTS_FILE" >/dev/null; then
    echo "error: entitlement plist failed plutil -lint" >&2
    exit 1
  fi

  resolve_expected_team
  echo "==> Validating provisioning profiles ($SIGNING_TYPE, team $EXPECTED_TEAM_ID)"
  APP_PROFILE_TEAM="$(validate_profile "App" "$APP_PROFILE" "$APP_BUNDLE_ID" "$EXPECTED_NE_ENTITLEMENT" "1")"
  EXT_PROFILE_TEAM="$(validate_profile "Extension" "$EXT_PROFILE" "$EXTENSION_BUNDLE_ID" "$EXPECTED_NE_ENTITLEMENT" "0")"
  if [[ "$APP_PROFILE_TEAM" != "$EXT_PROFILE_TEAM" ]]; then
    echo "error: App and Extension provisioning profiles belong to different teams ('$APP_PROFILE_TEAM' vs '$EXT_PROFILE_TEAM')" >&2
    exit 1
  fi

  cp "$APP_PROFILE" "$CONTENTS/embedded.provisionprofile"
  cp "$EXT_PROFILE" "$EXTENSION/Contents/embedded.provisionprofile"
  chmod 644 "$CONTENTS/embedded.provisionprofile" "$EXTENSION/Contents/embedded.provisionprofile"
  SIGN_ARGS+=(--options runtime --timestamp)
fi

# Remove build-machine LC_RPATHs before signing so the signature covers the final load commands.
echo "==> Removing non-portable rpaths"
strip_absolute_rpaths "$MACOS/ClashVerge" "ClashVerge"
strip_absolute_rpaths "$MACOS/ClashVergeScriptRunner" "ClashVergeScriptRunner"
if [[ -f "$MACOS/verge-mihomo" ]]; then
  strip_absolute_rpaths "$MACOS/verge-mihomo" "mihomo core"
fi
strip_absolute_rpaths "$EXTENSION/Contents/MacOS/$EXTENSION_NAME" "$EXTENSION_NAME"
check_no_absolute_rpaths "$MACOS/ClashVerge" "ClashVerge"
check_no_absolute_rpaths "$MACOS/ClashVergeScriptRunner" "ClashVergeScriptRunner"
if [[ -f "$MACOS/verge-mihomo" ]]; then
  check_no_absolute_rpaths "$MACOS/verge-mihomo" "mihomo core"
fi
check_no_absolute_rpaths "$EXTENSION/Contents/MacOS/$EXTENSION_NAME" "$EXTENSION_NAME"

# Sign nested code first, then the app bundle itself, and fail loudly if signing fails.
codesign "${SIGN_ARGS[@]}" "$MACOS/ClashVergeScriptRunner"
if [[ -f "$MACOS/verge-mihomo" ]]; then
  codesign "${SIGN_ARGS[@]}" "$MACOS/verge-mihomo"
fi
if [[ "$SIGNING_TYPE" == "adhoc" ]]; then
  codesign "${SIGN_ARGS[@]}" "$EXTENSION"
else
  codesign "${SIGN_ARGS[@]}" --entitlements "$EXT_ENTITLEMENTS_FILE" "$EXTENSION"
fi

codesign --verify --strict --verbose=2 "$MACOS/ClashVergeScriptRunner"
if [[ -f "$MACOS/verge-mihomo" ]]; then
  codesign --verify --strict --verbose=2 "$MACOS/verge-mihomo"
fi
codesign --verify --strict --verbose=2 "$EXTENSION"

if [[ "$SIGNING_TYPE" == "adhoc" ]]; then
  codesign "${SIGN_ARGS[@]}" "$APP"
else
  codesign "${SIGN_ARGS[@]}" --entitlements "$APP_ENTITLEMENTS_FILE" "$APP"
fi
codesign --verify --deep --strict --verbose=2 "$APP"

NOTARY_PROFILE_NAME="${NOTARY_PROFILE:-${NOTARY_KEYCHAIN_PROFILE:-}}"
if [[ -n "$NOTARY_PROFILE_NAME" ]]; then
  case "$SIGNING_TYPE" in
    adhoc)
      echo "note: NOTARY_PROFILE/NOTARY_KEYCHAIN_PROFILE is ignored for ad-hoc builds" >&2
      ;;
    development|app-store)
      echo "error: NOTARY_PROFILE/NOTARY_KEYCHAIN_PROFILE is only supported with SIGNING_TYPE=developer-id (got $SIGNING_TYPE). Notarization is not used for development or App Store builds; unset it or use a Developer ID Application identity." >&2
      exit 2
      ;;
    developer-id)
      if ! command -v xcrun >/dev/null 2>&1 || ! xcrun --find notarytool >/dev/null 2>&1; then
        echo "error: xcrun notarytool is required when NOTARY_PROFILE is set (install Xcode)" >&2
        exit 1
      fi
      if ! command -v ditto >/dev/null 2>&1; then
        echo "error: ditto is required to zip the app for notarization" >&2
        exit 1
      fi
      echo "==> Notarizing $APP (profile: $NOTARY_PROFILE_NAME)"
      NOTARY_ZIP="$ROOT/build/ClashVerge-notarize.zip"
      rm -f "$NOTARY_ZIP"
      ditto -c -k --keepParent "$APP" "$NOTARY_ZIP"
      if ! xcrun notarytool submit "$NOTARY_ZIP" --keychain-profile "$NOTARY_PROFILE_NAME" --wait; then
        echo "error: notarization failed for $APP (profile: $NOTARY_PROFILE_NAME)" >&2
        exit 1
      fi
      rm -f "$NOTARY_ZIP"
      NOTARY_ZIP=""
      echo "==> Stapling notarization ticket"
      if ! xcrun stapler staple "$APP"; then
        echo "error: stapler failed for $APP" >&2
        exit 1
      fi
      xcrun stapler validate "$APP"
      codesign --verify --deep --strict --verbose=2 "$APP"
      if ! spctl --assess --type execute --verbose=2 "$APP"; then
        echo "error: Gatekeeper rejected $APP after notarization/stapling" >&2
        exit 1
      fi
      ;;
  esac
fi

echo "==> Verifying final bundle"
codesign --verify --strict --verbose=2 "$EXTENSION"
codesign --verify --deep --strict --verbose=2 "$APP"
check_no_absolute_rpaths "$MACOS/ClashVerge" "ClashVerge"
check_no_absolute_rpaths "$MACOS/ClashVergeScriptRunner" "ClashVergeScriptRunner"
if [[ -f "$MACOS/verge-mihomo" ]]; then
  check_no_absolute_rpaths "$MACOS/verge-mihomo" "mihomo core"
fi
check_no_absolute_rpaths "$EXTENSION/Contents/MacOS/$EXTENSION_NAME" "$EXTENSION_NAME"

echo "==> Built $APP"
if [[ "$SIGNING_TYPE" != "adhoc" ]]; then
  echo "    Signed with: $SIGN_IDENTITY ($SIGNING_TYPE, $EXPECTED_NE_ENTITLEMENT)"
  echo "    Entitlements: $(basename "$APP_ENTITLEMENTS_FILE") / $(basename "$EXT_ENTITLEMENTS_FILE")"
  case "$SIGNING_TYPE" in
    developer-id)
      if [[ -n "$NOTARY_PROFILE_NAME" ]]; then
        echo "    Notarized and stapled."
      else
        echo "    Not notarized: public distribution outside your team requires notarization and stapling."
        echo "    Re-run with NOTARY_PROFILE=<keychain profile> to notarize and staple automatically."
      fi
      ;;
    app-store)
      echo "    App Store note: the main app is not sandboxed; this build is for local signing/testing only and is not ready for App Store submission."
      ;;
    development)
      echo "    Development-signed build (not notarized; not for public distribution)."
      ;;
  esac
else
  echo "    Ad-hoc signed: system proxy works; TUN Mode needs a signed build with provisioning profiles."
fi
echo "    Run: open \"$APP\""
