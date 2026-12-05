#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
VERSION="${1:-dev}"
HOME_DIR="${TESSERA_HOME_DIR:-$ROOT/../TesseraHome}"
SETTINGS_DIR="${TESSERA_SETTINGS_DIR:-$ROOT/../TesseraSettings}"
DEBLOAT_DIR="${TESSERA_DEBLOAT_DIR:-$ROOT/../TesseraDebloat}"

DIST="$ROOT/dist"
STAGE="$ROOT/build/release-stage"
ARCHIVE_NAME="tessera-webos25-${VERSION}.tar.gz"
ARCHIVE_PATH="$DIST/$ARCHIVE_NAME"

EXPECTED_FLUTTER_VERSION="3.22.2"
EXPECTED_SNAPSHOT_HASH="d20a1be77c3d3c41b2a5accaee1ce549"
EXPECTED_SNAPSHOT_FEATURES="product no-code_comments no-dwarf_stack_traces_mode \
no-lazy_dispatchers dedup_instructions no-tsan no-asserts arm linux \
no-compressed-pointers null-safety"

info() { printf '==> %s\n' "$*"; }
fail() { printf 'error: %s\n' "$*" >&2; exit 1; }

[ -d "$HOME_DIR" ] || fail "TesseraHome directory not found at $HOME_DIR"
[ -d "$SETTINGS_DIR" ] || fail "TesseraSettings directory not found at $SETTINGS_DIR"
[ -d "$DEBLOAT_DIR" ] || fail "TesseraDebloat directory not found at $DEBLOAT_DIR"

info "Building TesseraHome ($HOME_DIR)"
(cd "$HOME_DIR" && ./scripts/build.sh)

info "Building TesseraSettings ($SETTINGS_DIR)"
(cd "$SETTINGS_DIR" && TESSERA_TOOLCHAIN_ROOT="${TESSERA_TOOLCHAIN_ROOT:-$HOME_DIR}" ./scripts/build.sh)

info "Building TesseraDebloat ($DEBLOAT_DIR)"
(cd "$DEBLOAT_DIR" && TESSERA_TOOLCHAIN_ROOT="${TESSERA_TOOLCHAIN_ROOT:-$HOME_DIR}" ./scripts/build.sh)

verify_snapshot() {
    local lib="$1"
    [ -f "$lib" ] || fail "missing snapshot: $lib"
    python3 - "$lib" <<'PY'
import struct, sys
head = open(sys.argv[1], 'rb').read(52)
if head[:4] != b'\x7fELF':
    sys.exit('not an ELF file')
if head[4] != 1 or head[5] != 1:
    sys.exit('expected 32-bit little-endian ELF')
if struct.unpack('<H', head[18:20])[0] != 0x28:
    sys.exit('expected ARM e_machine (0x28)')
flags = struct.unpack('<I', head[36:40])[0]
if not (flags & 0x200):
    sys.exit('expected soft-float ABI (EF_ARM_ABI_FLOAT_SOFT)')
PY
    LC_ALL=C grep -qF "$EXPECTED_SNAPSHOT_HASH$EXPECTED_SNAPSHOT_FEATURES" "$lib" ||
        fail "snapshot header mismatch in $lib"
}

info "Verifying all three armv7 soft-float AOT snapshots"
verify_snapshot "$HOME_DIR/dist/lib/libapp.so"
verify_snapshot "$SETTINGS_DIR/dist/app/lib/libapp.so"
verify_snapshot "$DEBLOAT_DIR/dist/app/lib/libapp.so"

info "Staging release payload"
rm -rf "$STAGE"
mkdir -p "$STAGE/home" "$STAGE/settings" "$STAGE/debloat" "$DIST"

cp -R "$HOME_DIR/dist/lib" "$STAGE/home/lib"
cp -R "$HOME_DIR/dist/data" "$STAGE/home/data"

cp -R "$SETTINGS_DIR/dist/app" "$STAGE/settings/app"
cp "$SETTINGS_DIR/dist/QuickSettingsRedirect.qml" "$STAGE/settings/QuickSettingsRedirect.qml"

cp -R "$DEBLOAT_DIR/dist/app" "$STAGE/debloat/app"
cp -R "$DEBLOAT_DIR/dist/service" "$STAGE/debloat/service"
chmod 755 \
    "$STAGE/debloat/app/scripts/debloat-ctl.sh" \
    "$STAGE/debloat/app/scripts/early_boot.sh" \
    "$STAGE/debloat/service/run-service"

cp "$ROOT/scripts/tessera-ctl.sh" "$STAGE/tessera-ctl.sh"
chmod 755 "$STAGE/tessera-ctl.sh"

cat > "$STAGE/manifest.json" <<JSON
{
  "version": "$VERSION",
  "target": "webos25",
  "webos_major": "10",
  "arch": "armv7-softfp",
  "flutter_framework_version": "$EXPECTED_FLUTTER_VERSION",
  "snapshot_hash": "$EXPECTED_SNAPSHOT_HASH"
}
JSON

info "Creating $ARCHIVE_NAME"
rm -f "$ARCHIVE_PATH"
tar -C "$STAGE" -czf "$ARCHIVE_PATH" .

info "Generating SHA256SUMS"
if command -v sha256sum >/dev/null 2>&1; then
    (cd "$DIST" && sha256sum "$ARCHIVE_NAME" > SHA256SUMS)
else
    (cd "$DIST" && shasum -a 256 "$ARCHIVE_NAME" > SHA256SUMS)
fi
cp "$STAGE/manifest.json" "$DIST/manifest.json"

info "Release artifacts ready in $DIST:"
ls -lh "$ARCHIVE_PATH" "$DIST/SHA256SUMS" "$DIST/manifest.json"
