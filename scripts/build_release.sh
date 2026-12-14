#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# Reloc Release IPA Builder & Anti-Leakage Security Audit Script
# Builds an unsigned Release IPA (`build/Reloc-v<Version>.ipa`) with compile-time
# encrypted MFi-v3 vault, full Release symbol stripping, and automated checks for
# credential leakage, symbol hygiene, string beacons, and AppIntents metadata.
# ==============================================================================

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
BUILD_DIR="$REPO_ROOT/build"
ALLOW_EMPTY="${ALLOW_EMPTY_MFI_VAULT:-0}"

TMP_WORK="$(mktemp -d "${TMPDIR:-/tmp}/reloc-release-build.XXXXXX")"
cleanup() {
  rm -rf "$TMP_WORK" "$BUILD_DIR/Payload" "$BUILD_DIR/DerivedData"
}
trap cleanup EXIT INT TERM

echo "=== [1/5] Pre-flight checks ==="
for tool in xcodegen xcodebuild /usr/libexec/PlistBuddy /usr/bin/python3 ditto nm strings zip unzip; do
  if ! command -v "$tool" >/dev/null 2>&1 && [[ ! -x "$tool" ]]; then
    echo "error: required tool not found: $tool" >&2
    exit 1
  fi
done

if [[ "$ALLOW_EMPTY" != "1" ]]; then
  echo "Running MFi-v3 credential verification..."
  "$REPO_ROOT/scripts/verify_mfi.sh"
else
  echo "ALLOW_EMPTY_MFI_VAULT=1 set; skipping verify_mfi.sh."
fi

echo ""
echo "=== [2/5] Generating Xcode project via XcodeGen ==="
(cd "$REPO_ROOT" && xcodegen generate)

echo ""
echo "=== [3/5] Building Release (iphoneos, unsigned) ==="
DERIVED_DATA="$TMP_WORK/DerivedData"
BUILD_TIMESTAMP="${RELOC_BUILD_TIMESTAMP:-$(date -u +"%Y-%m-%dT%H:%M:%SZ")}"
GIT_COMMIT="$("$REPO_ROOT/scripts/embed_build_metadata.sh" --print-commit)"

ALLOW_EMPTY_MFI_VAULT="$ALLOW_EMPTY" xcodebuild build \
  -project "$REPO_ROOT/Reloc.xcodeproj" \
  -scheme Reloc \
  -configuration Release \
  -sdk iphoneos \
  -derivedDataPath "$DERIVED_DATA" \
  RELOC_BUILD_TIMESTAMP="$BUILD_TIMESTAMP" \
  RELOC_GIT_COMMIT="$GIT_COMMIT" \
  CODE_SIGNING_ALLOWED=NO

APP_PATH="$DERIVED_DATA/Build/Products/Release-iphoneos/Reloc.app"
APP_PLIST="$APP_PATH/Info.plist"
APP_BIN="$APP_PATH/Reloc"

if [[ ! -d "$APP_PATH" || ! -f "$APP_PLIST" || ! -f "$APP_BIN" ]]; then
  echo "error: expected built app bundle missing at $APP_PATH" >&2
  exit 1
fi

VERSION="$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" "$APP_PLIST")"
BUILD_NUM="$(/usr/libexec/PlistBuddy -c "Print :CFBundleVersion" "$APP_PLIST")"
if [[ -z "$VERSION" ]]; then
  echo "error: CFBundleShortVersionString is empty in $APP_PLIST" >&2
  exit 1
fi

COMMIT_PLIST="$(/usr/libexec/PlistBuddy -c "Print :RelocGitCommit" "$APP_PLIST" 2>/dev/null || true)"
if [[ -n "$COMMIT_PLIST" ]]; then
  echo "Built Reloc v${VERSION} (${COMMIT_PLIST}) · Build ${BUILD_NUM}"
else
  echo "Built Reloc v${VERSION} (Build ${BUILD_NUM})"
fi

echo ""
echo "=== [4/5] Running Release anti-leakage & symbol hygiene audit ==="
AUDIT_FAIL=0

# 1. Verify zero raw credential files or MFi directory inside .app
LEAKED_FILES="$(find "$APP_PATH" \( -iname '*.p7b' -o -iname '*.pk8' -o -iname '*.pem' -o -iname '*.key' -o -iname '*.der' -o -name 'MFi' \) 2>/dev/null || true)"
if [[ -n "$LEAKED_FILES" ]]; then
  echo "[FAIL] Raw credential files or MFi directory found in Reloc.app:" >&2
  echo "$LEAKED_FILES" >&2
  AUDIT_FAIL=1
else
  echo "[PASS] Zero raw credential files (.p7b/.pk8/.pem/.key/.der) or MFi directory in Reloc.app"
fi

# 2. Verify full symbol stripping (zero OSO debug paths, zero kRLV* or RLCreateEmbeddedMFiSigner symbols)
NM_OUT="$(nm -a "$APP_BIN" 2>/dev/null || true)"
OSO_COUNT="$(printf '%s\n' "$NM_OUT" | grep -c ' OSO ' || true)"
VAULT_SYM_COUNT="$(printf '%s\n' "$NM_OUT" | grep -cE 'kRLV(Seg|Perm|Tag|Blob)|RLCreateEmbeddedMFiSigner' || true)"

if [[ "$OSO_COUNT" -ne 0 ]]; then
  echo "[FAIL] Found $OSO_COUNT OSO debug object entries in $APP_BIN (Release stripping failed)" >&2
  AUDIT_FAIL=1
else
  echo "[PASS] Zero OSO debug object paths in Mach-O symbol table"
fi

if [[ "$VAULT_SYM_COUNT" -ne 0 ]]; then
  echo "[FAIL] Found $VAULT_SYM_COUNT unstripped MFi vault symbols in $APP_BIN" >&2
  AUDIT_FAIL=1
else
  echo "[PASS] Zero kRLV* / RLCreateEmbeddedMFiSigner symbols in Mach-O symbol table"
fi

# 3. Verify zero PEM headers or embedded-vault string beacons in binary
STRINGS_OUT="$(strings "$APP_BIN" 2>/dev/null || true)"
BEACON_HITS="$(printf '%s\n' "$STRINGS_OUT" | grep -E -- '-----BEGIN|Embedded identity|RLMFiVaultData|certificate\.p7b|identity\.pk8' || true)"
if [[ -n "$BEACON_HITS" ]]; then
  echo "[FAIL] Found forbidden string beacons in $APP_BIN:" >&2
  echo "$BEACON_HITS" >&2
  AUDIT_FAIL=1
else
  echo "[PASS] Zero PEM headers, vault beacons, or credential filenames in binary strings"
fi

# 4. Verify AppIntents metadata is intact after Release stripping
if [[ -d "$APP_PATH/Metadata.appintents" ]] && [[ -n "$(find "$APP_PATH/Metadata.appintents" -type f -print -quit 2>/dev/null)" ]]; then
  echo "[PASS] Metadata.appintents present and non-empty"
else
  echo "[FAIL] Metadata.appintents missing or empty in Reloc.app" >&2
  AUDIT_FAIL=1
fi

# 5. Verify zero raw plaintext byte slices of certificate.p7b / identity.pk8 / private scalar in Mach-O
if [[ "$ALLOW_EMPTY" != "1" ]]; then
  if /usr/bin/python3 -B - "$APP_BIN" "$REPO_ROOT/Reloc/Resources/MFi/certificate.p7b" "$REPO_ROOT/Reloc/Resources/MFi/identity.pk8" "$REPO_ROOT/scripts" <<'PY'
import sys
bin_path, cert_path, key_path, scripts_dir = sys.argv[1:5]
sys.path.insert(0, scripts_dir)
import embed_mfi_vault as emv

bin_data = open(bin_path, "rb").read()
cert_data = open(cert_path, "rb").read()
key_data = open(key_path, "rb").read()
scalar = emv.extract_pkcs8_p256_scalar(key_data)

for i in range(0, len(scalar) - 8 + 1):
    if scalar[i : i + 8] in bin_data:
        sys.stderr.write(f"[FAIL] Found raw 8-byte private scalar slice at offset {i} in {bin_path}\n")
        sys.exit(1)

for label, raw in (("certificate.p7b", cert_data), ("identity.pk8", key_data)):
    for i in range(0, len(raw) - 12 + 1):
        sl = raw[i : i + 12]
        if len(set(sl)) <= 2:
            continue
        if sl in bin_data:
            sys.stderr.write(f"[FAIL] Found raw 12-byte {label} slice at offset {i} in {bin_path}\n")
            sys.exit(1)
PY
  then
    echo "[PASS] Zero raw credential or private scalar byte slices in Reloc Mach-O"
  else
    AUDIT_FAIL=1
  fi
fi

if [[ "$AUDIT_FAIL" -ne 0 ]]; then
  echo "error: Release security audit failed." >&2
  exit 1
fi

echo ""
echo "=== [5/5] Packaging versioned unsigned IPA ==="
mkdir -p "$BUILD_DIR"
rm -f "$BUILD_DIR/Reloc.ipa"
IPA_PATH="$BUILD_DIR/Reloc-v${VERSION}.ipa"
rm -f "$IPA_PATH"

STAGE_DIR="$TMP_WORK/ipa_stage"
mkdir -p "$STAGE_DIR/Payload"
ditto "$APP_PATH" "$STAGE_DIR/Payload/Reloc.app"
(cd "$STAGE_DIR" && zip -qr "$IPA_PATH" Payload)

# Final check on packaged IPA contents
if unzip -l "$IPA_PATH" | grep -qiE '\.(p7b|pk8|pem|key|der)$|/MFi(/|$)'; then
  echo "[FAIL] Forbidden credential artifact detected in $IPA_PATH" >&2
  rm -f "$IPA_PATH"
  exit 1
fi

IPA_SIZE="$(wc -c < "$IPA_PATH" | tr -d '[:space:]')"
echo "[PASS] Packaged $IPA_PATH (${IPA_SIZE} bytes)"
