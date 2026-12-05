#!/bin/sh
set -eu

SYSROOT="${TESSERA_SYSROOT:-}"
INSTALL_DIR="$SYSROOT/media/developer/tessera"
HOME_SRC="$INSTALL_DIR/home"
SETTINGS_SRC="$INSTALL_DIR/settings"

HOME_APP="$SYSROOT/usr/palm/applications/com.webos.app.home"
HOME_TGT_LIB="$HOME_APP/lib/libapp.so"
HOME_TGT_ASSETS="$HOME_APP/data/flutter_assets"

SETTINGS_TGT_APP="$SYSROOT/usr/palm/applications/com.palm.app.settings"
STOCK_QS_URL="file:///usr/lib/qt5/qml/QuickSettings/QuickSettings.qml"
CUSTOM_QS_URL="file:///media/developer/tessera/settings/QuickSettingsRedirect.qml"

# Early-boot persistence:
# stock criu_remove_img.service reads /var/systemd/system/env/criu_remove_img.env
# right after mount-rw.target (~11.4s) and invokes our shared boot.d dispatcher.
ENV_DIR="$SYSROOT/var/systemd/system/env"
CRIU_ENV="$ENV_DIR/criu_remove_img.env"
BOOT_ROOT="$SYSROOT/var/lib/tessera"
BOOT_BIN="$BOOT_ROOT/bin"
BOOT_D="$BOOT_ROOT/boot.d"
BOOT_HOOK="$BOOT_D/50-tessera-shell"
CRIU_ENV_ORIG="$BOOT_ROOT/criu_remove_img.env.orig"
ARMED_FILE="$INSTALL_DIR/.boot_armed"
DISABLED_FILE="$INSTALL_DIR/.persist_disabled"

EXPECTED_FLUTTER_VERSION="3.22.2"
EXPECTED_SNAPSHOT_HASH="d20a1be77c3d3c41b2a5accaee1ce549"
EXPECTED_SNAPSHOT_FEATURES="product no-code_comments no-dwarf_stack_traces_mode \
no-lazy_dispatchers dedup_instructions no-tsan no-asserts arm linux \
no-compressed-pointers null-safety"

info() { printf '[tessera] %s\n' "$*"; }
fail() { printf '[tessera] error: %s\n' "$*" >&2; exit 1; }

ensure_init_mnt_ns() {
    [ -z "$SYSROOT" ] || return 0
    if [ -z "${TESSERA_IN_INIT_NS:-}" ] &&
       [ -e /proc/self/ns/mnt ] && [ -e /proc/1/ns/mnt ] &&
       [ "$(readlink /proc/self/ns/mnt)" != "$(readlink /proc/1/ns/mnt)" ]; then
        command -v nsenter >/dev/null 2>&1 ||
            fail "private mount namespace detected and nsenter is missing"
        TESSERA_IN_INIT_NS=1 export TESSERA_IN_INIT_NS
        exec nsenter --mount=/proc/1/ns/mnt sh "$0" "$@"
    fi
}

mounts_file() {
    if [ -n "$SYSROOT" ] && [ -f "$SYSROOT/proc/mounts" ]; then
        printf '%s' "$SYSROOT/proc/mounts"
    else
        printf '%s' "/proc/mounts"
    fi
}

is_mounted() {
    grep -q " $1 " "$(mounts_file)" 2>/dev/null
}

unmount_target() {
    tgt="$1"
    n=0
    while is_mounted "$tgt"; do
        n=$((n + 1))
        [ "$n" -gt 8 ] && fail "$tgt still mounted after $n attempts"
        umount "$tgt" 2>/dev/null && continue
        umount -l "$tgt" 2>/dev/null || fail "cannot unmount $tgt"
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

verify_snapshot() {
    lib="$1"
    verify_arm32_elf "$lib" softfp || fail "$lib is not a 32-bit ARM soft-float ELF"
    LC_ALL=C grep -qF "$EXPECTED_SNAPSHOT_HASH$EXPECTED_SNAPSHOT_FEATURES" "$lib" ||
        fail "$lib snapshot header does not match webOS 25 Flutter $EXPECTED_FLUTTER_VERSION ABI"
}

verify_version_json() {
    vjson="$1"
    [ -f "$vjson" ] || fail "missing $vjson"
    fw=$(sed -n 's/.*"flutter_framework_version"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$vjson")
    mode=$(sed -n 's/.*"runtime_mode"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' "$vjson")
    [ "$fw" = "$EXPECTED_FLUTTER_VERSION" ] || fail "unexpected flutter_framework_version '$fw' in $vjson"
    [ -d "$SYSROOT/usr/lib/flutter/$fw/${mode:-release}" ] ||
        fail "missing runtime directory $SYSROOT/usr/lib/flutter/$fw/${mode:-release}"
}

home_running() {
    pgrep -f "flutter-client -i com.webos.app.home" >/dev/null 2>&1
}

stop_home() {
    luna-send -n 1 luna://com.webos.service.multiviewcontroller/destroyAppView \
        '{"hostAppId":"com.webos.app.home"}' </dev/null >/dev/null 2>&1 || true
    pkill -f "com.webos.app.home" 2>/dev/null || true
    pkill -f "luna-send -i luna://" 2>/dev/null || true
    i=0
    while home_running && [ "$i" -lt 20 ]; do
        sleep 0.2
        i=$((i + 1))
    done
}

start_home() {
    i=0
    while [ "$i" -lt 15 ]; do
        home_running && return 0
        sleep 0.2
        i=$((i + 1))
    done
    luna-send -n 1 -f luna://com.webos.applicationManager/launch \
        '{"id":"com.webos.app.home"}' </dev/null >/dev/null 2>&1 || true
}

set_keep_alive() {
    mode="$1"
    cur=$(luna-send -n 1 luna://com.webos.service.config/getConfigs \
        '{"configNames":["com.webos.applicationManager.keepAliveApps"]}' </dev/null 2>/dev/null || true)
    [ -n "$cur" ] || return 0
    clean=$(printf '%s' "$cur" | sed \
        -e 's/,"com.palm.app.settings"//g' \
        -e 's/"com.palm.app.settings",//g' \
        -e 's/"com.palm.app.settings"//g')
    if [ "$mode" = "add" ]; then
        updated=$(printf '%s' "$clean" | sed \
            -e 's/\[\]/["com.palm.app.settings"]/' \
            -e 's/\([^[]\)\]/\1,"com.palm.app.settings"]/')
    else
        updated="$clean"
    fi
    payload=$(printf '%s' "$updated" | sed \
        -e 's/.*"com.webos.applicationManager.keepAliveApps":/{"configs":{"com.webos.applicationManager.keepAliveApps":/' \
        -e 's/},"returnValue":true}/}}/')
    luna-send -n 1 luna://com.webos.service.config/setConfigs "$payload" </dev/null >/dev/null 2>&1 || true
}

set_quicksettings_url() {
    new_url="$1"
    luna-send -n 1 luna://com.webos.service.systemUIManager/closeByAppId \
        '{"appId":"com.webos.app.quicksettings","reason":"powerSuspend"}' </dev/null >/dev/null 2>&1 || true
    cur=$(luna-send -n 1 luna://com.webos.service.config/getConfigs \
        '{"configNames":["com.webos.surfacemanager.systemUIManager"]}' </dev/null 2>/dev/null || true)
    if [ -n "$cur" ]; then
        payload=$(printf '%s' "$cur" | sed \
            -e "s|$STOCK_QS_URL|$new_url|g" \
            -e "s|$CUSTOM_QS_URL|$new_url|g" \
            -e "s|file:///media/developer/tessera_settings/QuickSettingsRedirect.qml|$new_url|g" \
            -e 's/.*"com.webos.surfacemanager.systemUIManager":/{"configs":{"com.webos.surfacemanager.systemUIManager":/' \
            -e 's/},"returnValue":true}/}}/')
        luna-send -n 1 luna://com.webos.service.config/setConfigs "$payload" </dev/null >/dev/null 2>&1 || true
    fi
}

reload_sam() {
    luna-send -n 1 luna://com.webos.applicationManager/closeByAppId \
        '{"id":"com.palm.app.settings"}' </dev/null >/dev/null 2>&1 || true
    pkill -f "com.palm.app.settings" 2>/dev/null || true

    systemctl restart sam

    i=0
    while [ "$i" -lt 40 ]; do
        if luna-send -n 1 luna://com.webos.applicationManager/getAppInfo \
            '{"id":"com.palm.app.settings"}' </dev/null 2>/dev/null | grep -q '"returnValue":true'; then
            break
        fi
        sleep 0.25
        i=$((i + 1))
    done

    luna-send -n 1 luna://com.webos.applicationManager/launch \
        '{"id":"com.webos.app.home"}' </dev/null >/dev/null 2>&1 || true
}

apply_home() {
    [ -f "$HOME_SRC/lib/libapp.so" ] || { printf '[tessera] error: missing %s\n' "$HOME_SRC/lib/libapp.so" >&2; return 1; }
    [ -d "$HOME_SRC/data/flutter_assets" ] || { printf '[tessera] error: missing %s\n' "$HOME_SRC/data/flutter_assets" >&2; return 1; }
    verify_snapshot "$HOME_SRC/lib/libapp.so" || return 1
    verify_version_json "$HOME_SRC/data/flutter_assets/version.json" || return 1

    stop_home
    unmount_target "$HOME_TGT_ASSETS" || return 1
    unmount_target "$HOME_TGT_LIB" || return 1

    mount --bind "$HOME_SRC/lib/libapp.so" "$HOME_TGT_LIB" || return 1
    mount --bind "$HOME_SRC/data/flutter_assets" "$HOME_TGT_ASSETS" || return 1

    home_running && stop_home
    start_home
    info "TesseraHome applied"
}

apply_settings() {
    [ -d "$SETTINGS_SRC/app" ] || { printf '[tessera] error: missing %s\n' "$SETTINGS_SRC/app" >&2; return 1; }
    [ -f "$SETTINGS_SRC/app/lib/libapp.so" ] || { printf '[tessera] error: missing %s\n' "$SETTINGS_SRC/app/lib/libapp.so" >&2; return 1; }
    [ -f "$SETTINGS_SRC/QuickSettingsRedirect.qml" ] || { printf '[tessera] error: missing %s\n' "$SETTINGS_SRC/QuickSettingsRedirect.qml" >&2; return 1; }
    verify_snapshot "$SETTINGS_SRC/app/lib/libapp.so" || return 1
    verify_version_json "$SETTINGS_SRC/app/data/flutter_assets/version.json" || return 1

    for so in libwebos_plugin_interface.so libwebos_logger.so libplover_platform_webos_plugin.so; do
        if [ -f "$HOME_APP/lib/$so" ] && [ ! -f "$SETTINGS_SRC/app/lib/$so" ]; then
            cp "$HOME_APP/lib/$so" "$SETTINGS_SRC/app/lib/$so" || return 1
        fi
    done
    if [ -f "$SETTINGS_TGT_APP/icon.png" ] && [ ! -f "$SETTINGS_SRC/app/icon.png" ]; then
        cp "$SETTINGS_TGT_APP/icon.png" "$SETTINGS_SRC/app/icon.png" || return 1
    fi

    unmount_target "$SETTINGS_TGT_APP" || return 1
    mount --bind "$SETTINGS_SRC/app" "$SETTINGS_TGT_APP" || return 1
    set_keep_alive add
    reload_sam || return 1
    set_quicksettings_url "$CUSTOM_QS_URL"

    luna-send -n 1 luna://com.webos.applicationManager/launch \
        '{"id":"com.palm.app.settings","params":{"preload":true}}' </dev/null >/dev/null 2>&1 || true
    sleep 1
    luna-send -n 1 luna://com.webos.applicationManager/closeByAppId \
        '{"id":"com.palm.app.settings"}' </dev/null >/dev/null 2>&1 || true
    info "TesseraSettings applied"
}

revert_all() {
    set_quicksettings_url "$STOCK_QS_URL"
    set_keep_alive remove
    unmount_target "$SETTINGS_TGT_APP"
    stop_home
    unmount_target "$HOME_TGT_ASSETS"
    unmount_target "$HOME_TGT_LIB"
    reload_sam
    home_running && stop_home
    start_home
    info "Reverted to stock webOS Home and Settings"
}

show_status() {
    for tgt in "$HOME_TGT_LIB" "$HOME_TGT_ASSETS" "$SETTINGS_TGT_APP"; do
        if is_mounted "$tgt"; then
            printf 'custom  %s\n' "$tgt"
        else
            printf 'stock   %s\n' "$tgt"
        fi
    done
    if [ -f "$SYSROOT/media/developer/apps/usr/palm/applications/dev.grad.tesseradebloat/lib/libapp.so" ]; then
        printf 'app     dev.grad.tesseradebloat (installed)\n'
    else
        printf 'app     dev.grad.tesseradebloat (not installed)\n'
    fi
    if [ -x "$BOOT_HOOK" ] && [ -f "$CRIU_ENV" ]; then
        printf 'persist enabled (%s)\n' "$BOOT_HOOK"
    else
        printf 'persist disabled\n'
    fi
}

enable_persist() {
    mkdir -p "$ENV_DIR" "$BOOT_BIN" "$BOOT_D"
    rm -f "$ARMED_FILE" "$DISABLED_FILE"

    if [ -f "$CRIU_ENV" ] && ! grep -q '/var/lib/tessera/bin' "$CRIU_ENV" && [ ! -f "$CRIU_ENV_ORIG" ]; then
        cp "$CRIU_ENV" "$CRIU_ENV_ORIG"
    fi

    cat > "$BOOT_BIN/grep" <<'EOF'
#!/bin/sh
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
LOCK="/tmp/.tessera_boot_ran"
if [ ! -e "$LOCK" ]; then
    : > "$LOCK"
    for hook in /var/lib/tessera/boot.d/*; do
        [ -x "$hook" ] || continue
        "$hook" </dev/null >/dev/null 2>&1 &
    done
fi
exec /bin/grep "$@"
EOF
    chmod 755 "$BOOT_BIN/grep"

    printf 'PATH=/var/lib/tessera/bin:/usr/sbin:/usr/bin:/sbin:/bin\n' > "$CRIU_ENV"

    cat > "$BOOT_HOOK" <<'EOF'
#!/bin/sh
set -eu

export PATH=/usr/sbin:/usr/bin:/sbin:/bin
INSTALL_DIR="/media/developer/tessera"
CTL="$INSTALL_DIR/tessera-ctl.sh"
ARMED="$INSTALL_DIR/.boot_armed"
DISABLED="$INSTALL_DIR/.persist_disabled"
LOG="/tmp/tessera-boot.log"

[ -x "$CTL" ] || exit 0
[ ! -f "$DISABLED" ] || exit 0

for f in /tmp/usb/*/no-tessera /tmp/usb/*/NO-TESSERA /tmp/usb/*/*/no-tessera /tmp/usb/*/*/NO-TESSERA; do
    if [ -e "$f" ]; then
        touch "$DISABLED"
        exit 0
    fi
done

if [ -f "$ARMED" ]; then
    touch "$DISABLED"
    rm -f "$ARMED"
    exit 0
fi

touch "$ARMED"
sync

i=0
while [ "$i" -lt 40 ]; do
    if luna-send -n 1 luna://com.webos.applicationManager/getAppInfo \
        '{"id":"com.webos.app.home"}' </dev/null 2>/dev/null | grep -q '"returnValue":true'; then
        break
    fi
    sleep 0.5
    i=$((i + 1))
done

sh "$CTL" apply >"$LOG" 2>&1 || {
    sh "$CTL" revert >>"$LOG" 2>&1 || true
    touch "$DISABLED"
    rm -f "$ARMED"
    exit 1
}

(
    sleep 20
    if pgrep -f "flutter-client -i com.webos.app.home" >/dev/null 2>&1; then
        rm -f "$ARMED"
        sync
    fi
) </dev/null >/dev/null 2>&1 &
EOF
    chmod 755 "$BOOT_HOOK"
    info "Early-boot persistence enabled at $BOOT_HOOK"
}

disable_persist() {
    rm -f "$BOOT_HOOK" "$ARMED_FILE" "$DISABLED_FILE"
    if [ -d "$BOOT_D" ]; then
        remaining=0
        for f in "$BOOT_D"/*; do
            [ -e "$f" ] && remaining=1 && break
        done
        if [ "$remaining" = "0" ]; then
            if [ -f "$CRIU_ENV_ORIG" ]; then
                mv "$CRIU_ENV_ORIG" "$CRIU_ENV"
            else
                rm -f "$CRIU_ENV"
            fi
            rm -f "$BOOT_BIN/grep"
            rmdir "$BOOT_BIN" "$BOOT_D" "$BOOT_ROOT" 2>/dev/null || true
        fi
    fi
    info "Early-boot persistence disabled"
}

main() {
    cmd="${1:-}"
    [ -n "$cmd" ] || fail "usage: tessera-ctl.sh <apply|revert|status|enable-persist|disable-persist>"
    shift

    ensure_init_mnt_ns "$cmd" "$@"

    case "$cmd" in
    apply)
        if ! apply_home || ! apply_settings; then
            info "Apply failed, rolling back to stock"
            revert_all || true
            exit 1
        fi
        ;;
    revert)
        revert_all
        ;;
    status)
        show_status
        ;;
    enable-persist)
        enable_persist
        ;;
    disable-persist)
        disable_persist
        ;;
    *)
        fail "unknown command: $cmd"
        ;;
    esac
}

main "$@"
