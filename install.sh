#!/bin/sh
set -eu

REPO="${TESSERA_REPO:-TesseraShell/TesseraShell}"
SYSROOT="${TESSERA_SYSROOT:-}"

INSTALL_DIR="$SYSROOT/media/developer/tessera"
STAGING_DIR=""

DEBLOAT_APP_ID="dev.grad.tesseradebloat"
DEBLOAT_SERVICE_ID="dev.grad.tesseradebloat.service"
DEBLOAT_APP_DIR="$SYSROOT/media/developer/apps/usr/palm/applications/$DEBLOAT_APP_ID"
DEBLOAT_SVC_DIR="$SYSROOT/media/developer/apps/usr/palm/services/$DEBLOAT_SERVICE_ID"
DEBLOAT_PKG_DIR="$SYSROOT/media/developer/apps/usr/palm/packages/$DEBLOAT_APP_ID"
LS2_DEV_DIR="$SYSROOT/var/luna-service2-dev"

HOME_APP="$SYSROOT/usr/palm/applications/com.webos.app.home"
HOME_TGT_LIB="$HOME_APP/lib/libapp.so"
HOME_TGT_ASSETS="$HOME_APP/data/flutter_assets"
SETTINGS_TGT_APP="$SYSROOT/usr/palm/applications/com.palm.app.settings"
STOCK_QS_QML="$SYSROOT/usr/lib/qt5/qml/QuickSettings/QuickSettings.qml"
LUNA_SEND_BIN="$SYSROOT/usr/bin/luna-send"
LUNA_HUB_SOCK="$SYSROOT/var/run/luna-service2/com.palm.hub"

EXPECTED_FLUTTER_VERSION="3.22.2"
EXPECTED_SNAPSHOT_HASH="d20a1be77c3d3c41b2a5accaee1ce549"
EXPECTED_SNAPSHOT_FEATURES="product no-code_comments no-dwarf_stack_traces_mode \
no-lazy_dispatchers dedup_instructions no-tsan no-asserts arm linux \
no-compressed-pointers null-safety"
MIN_FREE_KB=65536

ACTION="install"
PERSIST=0
VERSION="latest"
LOCAL_BUNDLE=""
LOCAL_CHECKSUM=""

info() { printf '[tessera] %s\n' "$*"; }
warn() { printf '[tessera] warning: %s\n' "$*" >&2; }
refuse() {
    code="$1"
    shift
    printf '[tessera] REFUSED (%s): %s\n' "$code" "$*" >&2
    printf '[tessera] No system changes were made.\n' >&2
    exit 1
}

cleanup() {
    if [ -n "$STAGING_DIR" ] && [ -d "$STAGING_DIR" ]; then
        rm -rf "$STAGING_DIR"
    fi
}
trap cleanup EXIT INT TERM

usage() {
    cat <<'EOF'
Usage: install.sh [options]

Options:
  --check             Verify compatibility and exit without modifying the TV
  --persist           Enable early-boot persistence via /var/lib/tessera/boot.d
  --version <tag>     Install a specific release tag (default: latest)
  --bundle <path>     Install from a local tessera-webos25-*.tar.gz archive
  --checksum <path>   SHA256SUMS file matching --bundle
  --revert            Revert bind mounts and configd changes back to stock
  --uninstall         Revert and delete /media/developer/tessera
  --status            Show active mounts and persistence status
  --help              Print this help text
EOF
}

parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
        --check|--dry-run) ACTION="check" ;;
        --revert) ACTION="revert" ;;
        --uninstall) ACTION="uninstall" ;;
        --status) ACTION="status" ;;
        --persist) PERSIST=1 ;;
        --version)
            [ "$#" -ge 2 ] || refuse E_ARGS "--version requires a value"
            VERSION="$2"
            shift
            ;;
        --bundle)
            [ "$#" -ge 2 ] || refuse E_ARGS "--bundle requires a file path"
            LOCAL_BUNDLE="$2"
            shift
            ;;
        --checksum)
            [ "$#" -ge 2 ] || refuse E_ARGS "--checksum requires a file path"
            LOCAL_CHECKSUM="$2"
            shift
            ;;
        --help|-h)
            usage
            exit 0
            ;;
        *)
            refuse E_ARGS "unknown option: $1"
            ;;
        esac
        shift
    done
}

verify_arm32_elf() {
    file="$1"
    require_softfp="${2:-}"
    [ -f "$file" ] || return 1
    set -- $(dd if="$file" bs=1 count=40 2>/dev/null | od -An -tu1)
    [ "$#" -ge 40 ] || return 1
    [ "$1" = "127" ] && [ "$2" = "69" ] && [ "$3" = "76" ] && [ "$4" = "70" ] || return 1
    [ "$5" = "1" ] && [ "$6" = "1" ] || return 1
    shift 18
    [ "$1" = "40" ] && [ "$2" = "0" ] || return 1
    if [ "$require_softfp" = "softfp" ]; then
        shift 18
        b37="$2"
        [ $(( (b37 / 2) % 2 )) -eq 1 ] || return 1
    fi
    return 0
}

verify_snapshot_header() {
    file="$1"
    LC_ALL=C grep -qF "$EXPECTED_SNAPSHOT_HASH$EXPECTED_SNAPSHOT_FEATURES" "$file"
}

compute_sha256() {
    file="$1"
    if command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$file" | awk '{print $1}'
    elif command -v shasum >/dev/null 2>&1; then
        shasum -a 256 "$file" | awk '{print $1}'
    elif command -v openssl >/dev/null 2>&1; then
        openssl dgst -sha256 "$file" | sed 's/^.*= //'
    else
        return 1
    fi
}

download_file() {
    url="$1"
    dest="$2"
    if command -v curl >/dev/null 2>&1; then
        curl -fsSL -o "$dest" "$url"
    elif command -v wget >/dev/null 2>&1; then
        wget -qO "$dest" "$url"
    else
        return 1
    fi
}

check_webos25_release() {
    starfish="$SYSROOT/etc/starfish-release"
    osrel="$SYSROOT/etc/os-release"
    release_text=""

    if [ -f "$starfish" ]; then
        release_text=$(cat "$starfish" 2>/dev/null || true)
    fi
    if [ -f "$osrel" ]; then
        release_text="$release_text
$(cat "$osrel" 2>/dev/null || true)"
    fi

    [ -n "$release_text" ] ||
        refuse E_UNSUPPORTED_WEBOS "neither /etc/starfish-release nor /etc/os-release exists"

    if ! printf '%s\n' "$release_text" | grep -qiE '(starfish|webos)'; then
        refuse E_UNSUPPORTED_WEBOS "this host does not appear to be LG webOS"
    fi

    if ! printf '%s\n' "$release_text" | grep -qE '(webOS TV 10\.|VERSION_ID="?10\.|release 10\.)'; then
        detected=$(printf '%s\n' "$release_text" | grep -E '^(PRETTY_NAME=|VERSION_ID=|webOS|Starfish)' | tr '\n' ' ')
        refuse E_UNSUPPORTED_WEBOS "only LG webOS 25 (webOS TV 10.x) is supported; detected: ${detected:-unknown}"
    fi
}

check_required_tools() {
    for tool in luna-send mount umount systemctl pkill pgrep tar gzip dd od sed grep awk readlink df; do
        command -v "$tool" >/dev/null 2>&1 ||
            refuse E_MISSING_TOOL "required command '$tool' is not installed"
    done

    if [ -z "$LOCAL_BUNDLE" ]; then
        if ! command -v curl >/dev/null 2>&1 && ! command -v wget >/dev/null 2>&1; then
            refuse E_MISSING_TOOL "neither curl nor wget is available to download release files"
        fi
    fi

    if ! command -v sha256sum >/dev/null 2>&1 && ! command -v openssl >/dev/null 2>&1; then
        refuse E_MISSING_TOOL "neither sha256sum nor openssl is available to verify release checksums"
    fi
}

preflight_checks() {
    info "Running webOS 25 safety preflight checks"

    uid=$(id -u)
    [ "$uid" = "0" ] || refuse E_NOT_ROOT "installer must run as root (current uid=$uid)"

    os=$(uname -s)
    [ "$os" = "Linux" ] || refuse E_UNSUPPORTED_OS "expected Linux, got '$os'"

    check_webos25_release

    check_required_tools

    [ -f "$LUNA_SEND_BIN" ] || refuse E_UNSUPPORTED_ARCH "missing $LUNA_SEND_BIN"
    verify_arm32_elf "$LUNA_SEND_BIN" ||
        refuse E_UNSUPPORTED_ARCH "$LUNA_SEND_BIN is not a 32-bit ARM little-endian ELF binary"

    if [ -z "$SYSROOT" ] && [ -e /proc/self/ns/mnt ] && [ -e /proc/1/ns/mnt ]; then
        if [ "$(readlink /proc/self/ns/mnt)" != "$(readlink /proc/1/ns/mnt)" ]; then
            command -v nsenter >/dev/null 2>&1 ||
                refuse E_MOUNT_NS "private mount namespace detected and nsenter is unavailable"
        fi
    fi

    dev_dir="$SYSROOT/media/developer"
    [ -d "$dev_dir" ] || refuse E_STORAGE_NOT_WRITABLE "missing writable storage directory $dev_dir"
    [ -w "$dev_dir" ] || refuse E_STORAGE_NOT_WRITABLE "$dev_dir is not writable"
    [ -d "$SYSROOT/var" ] && [ -w "$SYSROOT/var" ] ||
        refuse E_STORAGE_NOT_WRITABLE "$SYSROOT/var is not writable"

    avail_kb=$(df -k "$dev_dir" 2>/dev/null | awk 'END {print $(NF-2)}')
    case "$avail_kb" in
    ''|*[!0-9]*) refuse E_LOW_DISK_SPACE "unable to determine free space on $dev_dir" ;;
    esac
    [ "$avail_kb" -ge "$MIN_FREE_KB" ] ||
        refuse E_LOW_DISK_SPACE "need at least ${MIN_FREE_KB}KB free on $dev_dir (available: ${avail_kb}KB)"

    flutter_rt="$SYSROOT/usr/lib/flutter/$EXPECTED_FLUTTER_VERSION/release"
    [ -d "$flutter_rt" ] ||
        refuse E_FLUTTER_VERSION "missing Flutter $EXPECTED_FLUTTER_VERSION runtime at $flutter_rt"

    [ -f "$HOME_TGT_LIB" ] || refuse E_MISSING_STOCK_TARGET "missing stock $HOME_TGT_LIB"
    [ -d "$HOME_TGT_ASSETS" ] || refuse E_MISSING_STOCK_TARGET "missing stock $HOME_TGT_ASSETS"
    [ -d "$SETTINGS_TGT_APP" ] || refuse E_MISSING_STOCK_TARGET "missing stock $SETTINGS_TGT_APP"
    [ -f "$STOCK_QS_QML" ] || refuse E_MISSING_STOCK_TARGET "missing stock $STOCK_QS_QML"
    for so in libwebos_plugin_interface.so libwebos_logger.so libplover_platform_webos_plugin.so; do
        [ -f "$HOME_APP/lib/$so" ] ||
            refuse E_MISSING_STOCK_TARGET "missing required Flutter webOS plugin $HOME_APP/lib/$so"
    done

    verify_arm32_elf "$HOME_TGT_LIB" softfp ||
        refuse E_SNAPSHOT_ABI_MISMATCH "TV $HOME_TGT_LIB is not a 32-bit ARM soft-float ELF"
    verify_snapshot_header "$HOME_TGT_LIB" ||
        refuse E_SNAPSHOT_ABI_MISMATCH "TV Dart VM snapshot header does not match supported webOS 25 Flutter $EXPECTED_FLUTTER_VERSION ABI"

    [ -e "$LUNA_HUB_SOCK" ] ||
        refuse E_LUNA_UNAVAILABLE "Luna hub socket missing at $LUNA_HUB_SOCK"
    if ! luna-send -n 1 luna://com.webos.applicationManager/getAppInfo \
        '{"id":"com.webos.app.home"}' </dev/null 2>/dev/null | grep -q '"returnValue":true'; then
        refuse E_LUNA_UNAVAILABLE "applicationManager did not respond cleanly on Luna bus"
    fi

    if [ "$PERSIST" = "1" ]; then
        [ -w "$SYSROOT/var" ] ||
            refuse E_STORAGE_NOT_WRITABLE "--persist requires writable /var"
    fi

    info "All preflight safety checks passed"
}

resolve_release_urls() {
    if [ "$VERSION" = "latest" ]; then
        api_url="https://api.github.com/repos/$REPO/releases/latest"
        meta_file="$STAGING_DIR/release.json"
        download_file "$api_url" "$meta_file" ||
            refuse E_DOWNLOAD_FAILED "failed to query latest release from $api_url"
        tag=$(sed -n 's/.*"tag_name"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$meta_file" | head -n 1)
        [ -n "$tag" ] || refuse E_DOWNLOAD_FAILED "could not determine latest release tag from $api_url"
        VERSION="$tag"
    fi
    BUNDLE_NAME="tessera-webos25-${VERSION}.tar.gz"
    BASE_URL="https://github.com/$REPO/releases/download/$VERSION"
    BUNDLE_URL="$BASE_URL/$BUNDLE_NAME"
    CHECKSUM_URL="$BASE_URL/SHA256SUMS"
}

fetch_and_verify_bundle() {
    STAGING_DIR="$SYSROOT/tmp/tessera-install.$$"
    mkdir -p "$STAGING_DIR"

    if [ -n "$LOCAL_BUNDLE" ]; then
        [ -f "$LOCAL_BUNDLE" ] || refuse E_BUNDLE_INVALID "bundle not found: $LOCAL_BUNDLE"
        BUNDLE_FILE="$LOCAL_BUNDLE"
        BUNDLE_NAME=$(basename "$LOCAL_BUNDLE")
        if [ -n "$LOCAL_CHECKSUM" ]; then
            [ -f "$LOCAL_CHECKSUM" ] || refuse E_CHECKSUM_MISMATCH "checksum file not found: $LOCAL_CHECKSUM"
            CHECKSUM_FILE="$LOCAL_CHECKSUM"
        elif [ -f "$(dirname "$LOCAL_BUNDLE")/SHA256SUMS" ]; then
            CHECKSUM_FILE="$(dirname "$LOCAL_BUNDLE")/SHA256SUMS"
        else
            CHECKSUM_FILE=""
        fi
    else
        resolve_release_urls
        BUNDLE_FILE="$STAGING_DIR/$BUNDLE_NAME"
        CHECKSUM_FILE="$STAGING_DIR/SHA256SUMS"
        info "Downloading $BUNDLE_NAME ($VERSION)"
        download_file "$BUNDLE_URL" "$BUNDLE_FILE" ||
            refuse E_DOWNLOAD_FAILED "failed to download $BUNDLE_URL"
        download_file "$CHECKSUM_URL" "$CHECKSUM_FILE" ||
            refuse E_DOWNLOAD_FAILED "failed to download $CHECKSUM_URL"
    fi

    if [ -n "$CHECKSUM_FILE" ]; then
        expected_sum=$(awk -v f="$BUNDLE_NAME" '$2 == f || $2 == ("*" f) {print $1; exit}' "$CHECKSUM_FILE")
        [ -n "$expected_sum" ] ||
            refuse E_CHECKSUM_MISMATCH "no SHA256 entry for $BUNDLE_NAME in $CHECKSUM_FILE"
        actual_sum=$(compute_sha256 "$BUNDLE_FILE") ||
            refuse E_MISSING_TOOL "failed to compute SHA256 for $BUNDLE_FILE"
        [ "$actual_sum" = "$expected_sum" ] ||
            refuse E_CHECKSUM_MISMATCH "SHA256 mismatch for $BUNDLE_NAME (expected $expected_sum, got $actual_sum)"
        info "SHA256 verified ($actual_sum)"
    elif [ -z "$LOCAL_BUNDLE" ]; then
        refuse E_CHECKSUM_MISMATCH "checksum verification is mandatory for remote downloads"
    else
        warn "No SHA256SUMS provided for local bundle; skipping archive checksum"
    fi

    EXTRACT_DIR="$STAGING_DIR/extracted"
    mkdir -p "$EXTRACT_DIR"
    tar -xzf "$BUNDLE_FILE" -C "$EXTRACT_DIR" ||
        refuse E_BUNDLE_INVALID "failed to extract $BUNDLE_FILE"

    [ -f "$EXTRACT_DIR/tessera-ctl.sh" ] ||
        refuse E_BUNDLE_INVALID "bundle is missing tessera-ctl.sh"

    [ -f "$EXTRACT_DIR/home/lib/libapp.so" ] ||
        refuse E_BUNDLE_INVALID "bundle is missing home/lib/libapp.so"
    [ -f "$EXTRACT_DIR/home/data/flutter_assets/version.json" ] ||
        refuse E_BUNDLE_INVALID "bundle is missing home/data/flutter_assets/version.json"
    verify_arm32_elf "$EXTRACT_DIR/home/lib/libapp.so" softfp ||
        refuse E_BUNDLE_INVALID "bundle home/lib/libapp.so is not a 32-bit ARM soft-float ELF"
    verify_snapshot_header "$EXTRACT_DIR/home/lib/libapp.so" ||
        refuse E_BUNDLE_INVALID "bundle home/lib/libapp.so snapshot header mismatch"

    [ -f "$EXTRACT_DIR/settings/app/lib/libapp.so" ] ||
        refuse E_BUNDLE_INVALID "bundle is missing settings/app/lib/libapp.so"
    [ -f "$EXTRACT_DIR/settings/app/data/flutter_assets/version.json" ] ||
        refuse E_BUNDLE_INVALID "bundle is missing settings/app/data/flutter_assets/version.json"
    [ -f "$EXTRACT_DIR/settings/QuickSettingsRedirect.qml" ] ||
        refuse E_BUNDLE_INVALID "bundle is missing settings/QuickSettingsRedirect.qml"
    verify_arm32_elf "$EXTRACT_DIR/settings/app/lib/libapp.so" softfp ||
        refuse E_BUNDLE_INVALID "bundle settings/app/lib/libapp.so is not a 32-bit ARM soft-float ELF"
    verify_snapshot_header "$EXTRACT_DIR/settings/app/lib/libapp.so" ||
        refuse E_BUNDLE_INVALID "bundle settings/app/lib/libapp.so snapshot header mismatch"

    for req in \
        debloat/app/appinfo.json \
        debloat/app/lib/libapp.so \
        debloat/app/data/flutter_assets/version.json \
        debloat/app/scripts/catalog.json \
        debloat/app/scripts/debloat-ctl.sh \
        debloat/app/scripts/early_boot.sh \
        debloat/service/package.json \
        debloat/service/services.json \
        debloat/service/service.js \
        debloat/service/run-service; do
        [ -f "$EXTRACT_DIR/$req" ] ||
            refuse E_BUNDLE_INVALID "bundle is missing $req"
    done
    verify_arm32_elf "$EXTRACT_DIR/debloat/app/lib/libapp.so" softfp ||
        refuse E_BUNDLE_INVALID "bundle debloat/app/lib/libapp.so is not a 32-bit ARM soft-float ELF"
    verify_snapshot_header "$EXTRACT_DIR/debloat/app/lib/libapp.so" ||
        refuse E_BUNDLE_INVALID "bundle debloat/app/lib/libapp.so snapshot header mismatch"
    sh -n "$EXTRACT_DIR/debloat/app/scripts/debloat-ctl.sh" ||
        refuse E_BUNDLE_INVALID "bundle debloat/app/scripts/debloat-ctl.sh failed syntax check"
    sh -n "$EXTRACT_DIR/debloat/app/scripts/early_boot.sh" ||
        refuse E_BUNDLE_INVALID "bundle debloat/app/scripts/early_boot.sh failed syntax check"
    sh -n "$EXTRACT_DIR/debloat/service/run-service" ||
        refuse E_BUNDLE_INVALID "bundle debloat/service/run-service failed syntax check"

    info "Bundle binary and snapshot verification passed"
}

register_debloat_manifests() {
    mkdir -p \
        "$LS2_DEV_DIR/services.d" \
        "$LS2_DEV_DIR/roles.d" \
        "$LS2_DEV_DIR/client-permissions.d" \
        "$LS2_DEV_DIR/api-permissions.d" \
        "$LS2_DEV_DIR/manifests.d"

    cat > "$LS2_DEV_DIR/services.d/$DEBLOAT_SERVICE_ID.service" <<EOF
[D-BUS Service]
Name=$DEBLOAT_SERVICE_ID
Exec=/media/developer/apps/usr/palm/services/$DEBLOAT_SERVICE_ID/run-service
Type=dynamic
EOF

    cat > "$LS2_DEV_DIR/roles.d/$DEBLOAT_SERVICE_ID.role.json" <<EOF
{
  "appId": "$DEBLOAT_SERVICE_ID",
  "type": "regular",
  "trustLevel": "",
  "allowedNames": ["$DEBLOAT_SERVICE_ID"],
  "permissions": [
    {
      "service": "$DEBLOAT_SERVICE_ID",
      "outbound": ["*"]
    }
  ]
}
EOF

    cat > "$LS2_DEV_DIR/client-permissions.d/$DEBLOAT_SERVICE_ID.perm.json" <<EOF
{
  "$DEBLOAT_SERVICE_ID*": ["all"]
}
EOF

    cat > "$LS2_DEV_DIR/api-permissions.d/$DEBLOAT_SERVICE_ID.api.json" <<EOF
{
  "$DEBLOAT_SERVICE_ID.group": [
    "$DEBLOAT_SERVICE_ID/*"
  ]
}
EOF

    cat > "$LS2_DEV_DIR/roles.d/$DEBLOAT_APP_ID.app.json" <<EOF
{
  "appId": "$DEBLOAT_APP_ID",
  "type": "regular",
  "trustLevel": "",
  "allowedNames": ["$DEBLOAT_APP_ID-*"],
  "permissions": [
    {
      "service": "$DEBLOAT_APP_ID-*",
      "outbound": ["*"]
    }
  ]
}
EOF

    cat > "$LS2_DEV_DIR/client-permissions.d/$DEBLOAT_APP_ID.app.json" <<EOF
{
  "$DEBLOAT_APP_ID-*": ["all", "public", "$DEBLOAT_SERVICE_ID.group"]
}
EOF

    cat > "$LS2_DEV_DIR/manifests.d/$DEBLOAT_APP_ID.json" <<EOF
{
  "id": "$DEBLOAT_APP_ID",
  "version": "1.0.0",
  "roleFiles": [
    "/var/luna-service2-dev/roles.d/$DEBLOAT_APP_ID.app.json",
    "/var/luna-service2-dev/roles.d/$DEBLOAT_SERVICE_ID.role.json"
  ],
  "serviceFiles": [
    "/var/luna-service2-dev/services.d/$DEBLOAT_SERVICE_ID.service"
  ],
  "clientPermissionFiles": [
    "/var/luna-service2-dev/client-permissions.d/$DEBLOAT_APP_ID.app.json",
    "/var/luna-service2-dev/client-permissions.d/$DEBLOAT_SERVICE_ID.perm.json"
  ],
  "apiPermissionFiles": [
    "/var/luna-service2-dev/api-permissions.d/$DEBLOAT_SERVICE_ID.api.json"
  ]
}
EOF
}

unregister_debloat_manifests() {
    rm -f \
        "$LS2_DEV_DIR/services.d/$DEBLOAT_SERVICE_ID.service" \
        "$LS2_DEV_DIR/roles.d/$DEBLOAT_SERVICE_ID.role.json" \
        "$LS2_DEV_DIR/roles.d/$DEBLOAT_APP_ID.app.json" \
        "$LS2_DEV_DIR/client-permissions.d/$DEBLOAT_SERVICE_ID.perm.json" \
        "$LS2_DEV_DIR/client-permissions.d/$DEBLOAT_APP_ID.app.json" \
        "$LS2_DEV_DIR/api-permissions.d/$DEBLOAT_SERVICE_ID.api.json" \
        "$LS2_DEV_DIR/manifests.d/$DEBLOAT_APP_ID.json"
}

scan_ls2_services() {
    # ls-control reloads manifests without restarting ls-hubd (StartLimitAction=reboot)
    if command -v ls-control >/dev/null 2>&1; then
        ls-control scan-services >/dev/null 2>&1 || true
    fi
}

install_debloat_app() {
    mkdir -p \
        "$SYSROOT/media/developer/apps/usr/palm/applications" \
        "$SYSROOT/media/developer/apps/usr/palm/services" \
        "$SYSROOT/media/developer/apps/usr/palm/packages"

    new_dapp="$DEBLOAT_APP_DIR.new.$$"
    prev_dapp="$DEBLOAT_APP_DIR.prev.$$"
    new_dsvc="$DEBLOAT_SVC_DIR.new.$$"
    prev_dsvc="$DEBLOAT_SVC_DIR.prev.$$"

    rm -rf "$new_dapp" "$prev_dapp" "$new_dsvc" "$prev_dsvc"
    mkdir -p "$new_dapp" "$new_dsvc"

    cp -R "$EXTRACT_DIR/debloat/app/." "$new_dapp/"
    chmod 755 "$new_dapp/scripts/debloat-ctl.sh" "$new_dapp/scripts/early_boot.sh"
    for so in libwebos_plugin_interface.so libwebos_logger.so libplover_platform_webos_plugin.so; do
        cp "$HOME_APP/lib/$so" "$new_dapp/lib/$so"
    done
    if [ ! -f "$new_dapp/icon.png" ] && [ -f "$SETTINGS_TGT_APP/icon.png" ]; then
        cp "$SETTINGS_TGT_APP/icon.png" "$new_dapp/icon.png"
    fi

    cp -R "$EXTRACT_DIR/debloat/service/." "$new_dsvc/"
    chmod 755 "$new_dsvc/run-service"

    [ -d "$DEBLOAT_APP_DIR" ] && mv "$DEBLOAT_APP_DIR" "$prev_dapp"
    [ -d "$DEBLOAT_SVC_DIR" ] && mv "$DEBLOAT_SVC_DIR" "$prev_dsvc"
    mv "$new_dapp" "$DEBLOAT_APP_DIR"
    mv "$new_dsvc" "$DEBLOAT_SVC_DIR"

    mkdir -p "$DEBLOAT_PKG_DIR"
    cat > "$DEBLOAT_PKG_DIR/packageinfo.json" <<EOF
{
  "id": "$DEBLOAT_APP_ID",
  "version": "1.0.0",
  "app": "$DEBLOAT_APP_ID",
  "services": ["$DEBLOAT_SERVICE_ID"]
}
EOF

    register_debloat_manifests
    scan_ls2_services
}

rollback_debloat_app() {
    prev_dapp="$DEBLOAT_APP_DIR.prev.$$"
    prev_dsvc="$DEBLOAT_SVC_DIR.prev.$$"
    rm -rf "$DEBLOAT_APP_DIR" "$DEBLOAT_SVC_DIR"
    if [ -d "$prev_dapp" ] && [ -d "$prev_dsvc" ]; then
        mv "$prev_dapp" "$DEBLOAT_APP_DIR"
        mv "$prev_dsvc" "$DEBLOAT_SVC_DIR"
    else
        rm -rf "$prev_dapp" "$prev_dsvc" "$DEBLOAT_PKG_DIR"
        unregister_debloat_manifests
        scan_ls2_services
    fi
}

cleanup_debloat_backups() {
    rm -rf "$DEBLOAT_APP_DIR.prev.$$" "$DEBLOAT_SVC_DIR.prev.$$"
}

remove_debloat_app() {
    if [ -x "$DEBLOAT_APP_DIR/scripts/debloat-ctl.sh" ]; then
        sh "$DEBLOAT_APP_DIR/scripts/debloat-ctl.sh" revert || true
    fi
    pkill -f "$DEBLOAT_APP_ID" 2>/dev/null || true
    pkill -f "$DEBLOAT_SERVICE_ID" 2>/dev/null || true
    unregister_debloat_manifests
    rm -rf "$DEBLOAT_APP_DIR" "$DEBLOAT_SVC_DIR" "$DEBLOAT_PKG_DIR"
    scan_ls2_services
}

run_ctl() {
    ctl="$INSTALL_DIR/tessera-ctl.sh"
    [ -x "$ctl" ] || refuse E_NOT_INSTALLED "TesseraShell is not installed at $INSTALL_DIR"
    sh "$ctl" "$@"
}

install_payload() {
    new_dir="$SYSROOT/media/developer/tessera.new.$$"
    prev_dir="$SYSROOT/media/developer/tessera.prev.$$"

    if [ -x "$INSTALL_DIR/tessera-ctl.sh" ]; then
        info "Reverting existing TesseraShell mounts before upgrade"
        sh "$INSTALL_DIR/tessera-ctl.sh" revert
    fi

    rm -rf "$new_dir" "$prev_dir"
    mkdir -p "$new_dir"
    cp -R "$EXTRACT_DIR/." "$new_dir/"
    chmod 755 "$new_dir/tessera-ctl.sh"

    if [ -d "$INSTALL_DIR" ]; then
        mv "$INSTALL_DIR" "$prev_dir"
    fi
    mv "$new_dir" "$INSTALL_DIR"

    install_debloat_app

    if ! sh "$INSTALL_DIR/tessera-ctl.sh" apply; then
        warn "Activation failed; restoring previous state"
        sh "$INSTALL_DIR/tessera-ctl.sh" revert || true
        rm -rf "$INSTALL_DIR"
        if [ -d "$prev_dir" ]; then
            mv "$prev_dir" "$INSTALL_DIR"
        fi
        rollback_debloat_app
        exit 1
    fi

    rm -rf "$prev_dir"
    cleanup_debloat_backups

    if [ "$PERSIST" = "1" ]; then
        sh "$INSTALL_DIR/tessera-ctl.sh" enable-persist
    fi

    sh "$INSTALL_DIR/tessera-ctl.sh" status
    info "TesseraDebloat installed ($DEBLOAT_APP_ID)"
    info "Done. Revert anytime with: sh /media/developer/tessera/tessera-ctl.sh revert"
}

main() {
    parse_args "$@"

    case "$ACTION" in
    status)
        if [ -x "$INSTALL_DIR/tessera-ctl.sh" ]; then
            run_ctl status
        else
            info "TesseraShell is not installed ($INSTALL_DIR missing)"
        fi
        exit 0
        ;;
    revert)
        if [ -x "$DEBLOAT_APP_DIR/scripts/debloat-ctl.sh" ]; then
            sh "$DEBLOAT_APP_DIR/scripts/debloat-ctl.sh" revert || true
        fi
        run_ctl revert
        exit 0
        ;;
    uninstall)
        remove_debloat_app
        if [ -x "$INSTALL_DIR/tessera-ctl.sh" ]; then
            run_ctl disable-persist
            run_ctl revert
        fi
        rm -rf "$INSTALL_DIR"
        info "TesseraShell uninstalled"
        exit 0
        ;;
    check)
        preflight_checks
        if [ -n "$LOCAL_BUNDLE" ]; then
            fetch_and_verify_bundle
        fi
        info "Check complete. This TV is compatible with TesseraShell for webOS 25."
        exit 0
        ;;
    install)
        preflight_checks
        fetch_and_verify_bundle
        install_payload
        ;;
    esac
}

main "$@"
