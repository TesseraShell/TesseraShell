#!/bin/sh
set -eu

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
INSTALLER="$REPO_ROOT/install.sh"
CTL_SRC="$REPO_ROOT/scripts/tessera-ctl.sh"

SNAPSHOT_HDR="d20a1be77c3d3c41b2a5accaee1ce549product no-code_comments no-dwarf_stack_traces_mode no-lazy_dispatchers dedup_instructions no-tsan no-asserts arm linux no-compressed-pointers null-safety"

PASS=0
FAIL=0
TMP_BASE="$(mktemp -d)"
trap 'rm -rf "$TMP_BASE"' EXIT

pass() { PASS=$((PASS + 1)); printf '  PASS  %s\n' "$1"; }
fail_case() { FAIL=$((FAIL + 1)); printf '  FAIL  %s\n' "$1" >&2; }

write_elf() {
    out="$1"
    cls="$2"
    mach_lo="$3"
    flags_b37="$4"
    payload="${5:-}"
    python3 - "$out" "$cls" "$mach_lo" "$flags_b37" "$payload" <<'PY'
import sys
out, cls, mach_lo, b37, payload = sys.argv[1], int(sys.argv[2]), int(sys.argv[3]), int(sys.argv[4]), sys.argv[5]
hdr = bytearray(64)
hdr[0:4] = b'\x7fELF'
hdr[4] = cls
hdr[5] = 1
hdr[18] = mach_lo
hdr[19] = 0
hdr[37] = b37
hdr[39] = 5
with open(out, 'wb') as f:
    f.write(hdr)
    if payload:
        f.write(payload.encode('ascii'))
PY
}

make_env() {
    env_dir="$TMP_BASE/$1"
    sys="$env_dir/sysroot"
    bin="$env_dir/bin"
    rm -rf "$env_dir"
    mkdir -p \
        "$bin" \
        "$sys/etc" \
        "$sys/tmp" \
        "$sys/proc" \
        "$sys/media/developer" \
        "$sys/usr/bin" \
        "$sys/usr/lib/flutter/3.22.2/release" \
        "$sys/usr/palm/applications/com.webos.app.home/lib" \
        "$sys/usr/palm/applications/com.webos.app.home/data/flutter_assets" \
        "$sys/usr/palm/applications/com.palm.app.settings" \
        "$sys/usr/lib/qt5/qml/QuickSettings" \
        "$sys/var/run/luna-service2" \
        "$sys/var/systemd/system/env"

    printf 'PRETTY_NAME="webOS TV 10.3.1"\nVERSION_ID="10.3.1"\nID=starfish\n' > "$sys/etc/os-release"
    printf 'Starfish release 10.3.1 (ponytail-papikonda)\n' > "$sys/etc/starfish-release"
    : > "$sys/proc/mounts"
    : > "$sys/var/run/luna-service2/com.palm.hub"
    : > "$sys/usr/lib/qt5/qml/QuickSettings/QuickSettings.qml"
    : > "$sys/usr/palm/applications/com.palm.app.settings/icon.png"

    for so in libwebos_plugin_interface.so libwebos_logger.so libplover_platform_webos_plugin.so; do
        : > "$sys/usr/palm/applications/com.webos.app.home/lib/$so"
    done

    write_elf "$sys/usr/bin/luna-send" 1 40 2 ""
    write_elf "$sys/usr/palm/applications/com.webos.app.home/lib/libapp.so" 1 40 2 "$SNAPSHOT_HDR"

    cat > "$bin/id" <<'SH'
#!/bin/sh
printf '%s\n' "${MOCK_UID:-0}"
SH
    cat > "$bin/uname" <<'SH'
#!/bin/sh
printf '%s\n' "${MOCK_UNAME:-Linux}"
SH
    cat > "$bin/df" <<'SH'
#!/bin/sh
printf 'Filesystem 1024-blocks Used Available Capacity Mounted on\n'
printf '/dev/mmcblk0p59 1048576 102400 %s 10%% /media/developer\n' "${MOCK_AVAIL_KB:-524288}"
SH
    cat > "$bin/luna-send" <<'SH'
#!/bin/sh
if [ "${MOCK_LUNA_FAIL:-0}" = "1" ]; then
    exit 1
fi
case "$*" in
*getConfigs*keepAliveApps*)
    printf '{"configs":{"com.webos.applicationManager.keepAliveApps":["com.webos.app.home"]},"returnValue":true}\n'
    ;;
*getConfigs*systemUIManager*)
    printf '{"configs":{"com.webos.surfacemanager.systemUIManager":{"apps":[{"id":"com.webos.app.quicksettings","main":"file:///usr/lib/qt5/qml/QuickSettings/QuickSettings.qml"}]}},"returnValue":true}\n'
    ;;
*)
    printf '{"returnValue":true}\n'
    ;;
esac
SH
    cat > "$bin/mount" <<'SH'
#!/bin/sh
if [ "${MOCK_MOUNT_FAIL_ON:-}" != "" ]; then
    case "$*" in
    *"$MOCK_MOUNT_FAIL_ON"*) exit 1 ;;
    esac
fi
if [ "$1" = "--bind" ]; then
    printf '%s %s none rw,bind 0 0\n' "$2" "$3" >> "$TESSERA_SYSROOT/proc/mounts"
fi
SH
    cat > "$bin/umount" <<'SH'
#!/bin/sh
tgt="$1"
[ "$tgt" = "-l" ] && tgt="$2"
if [ -f "$TESSERA_SYSROOT/proc/mounts" ]; then
    grep -v " $tgt " "$TESSERA_SYSROOT/proc/mounts" > "$TESSERA_SYSROOT/proc/mounts.tmp" || true
    mv "$TESSERA_SYSROOT/proc/mounts.tmp" "$TESSERA_SYSROOT/proc/mounts"
fi
SH
    cat > "$bin/systemctl" <<'SH'
#!/bin/sh
exit 0
SH
    cat > "$bin/pkill" <<'SH'
#!/bin/sh
exit 0
SH
    cat > "$bin/pgrep" <<'SH'
#!/bin/sh
exit 1
SH
    cat > "$bin/sleep" <<'SH'
#!/bin/sh
exit 0
SH
    chmod +x "$bin/"*
    printf '%s' "$env_dir"
}

make_bundle() {
    bdir="$TMP_BASE/$1"
    bad_snap="${2:-0}"
    rm -rf "$bdir"
    mkdir -p "$bdir/stage/home/lib" "$bdir/stage/home/data/flutter_assets" \
        "$bdir/stage/settings/app/lib" "$bdir/stage/settings/app/data/flutter_assets" \
        "$bdir/stage/debloat/app/lib" "$bdir/stage/debloat/app/data/flutter_assets" \
        "$bdir/stage/debloat/app/scripts" "$bdir/stage/debloat/service"

    hdr="$SNAPSHOT_HDR"
    [ "$bad_snap" = "1" ] && hdr="00000000000000000000000000000000wrong_features"

    write_elf "$bdir/stage/home/lib/libapp.so" 1 40 2 "$hdr"
    write_elf "$bdir/stage/settings/app/lib/libapp.so" 1 40 2 "$hdr"
    write_elf "$bdir/stage/debloat/app/lib/libapp.so" 1 40 2 "$hdr"
    printf '{"flutter_framework_version":"3.22.2","runtime_mode":"release"}\n' > "$bdir/stage/home/data/flutter_assets/version.json"
    printf '{"flutter_framework_version":"3.22.2","runtime_mode":"release"}\n' > "$bdir/stage/settings/app/data/flutter_assets/version.json"
    printf '{"flutter_framework_version":"3.22.2","runtime_mode":"release"}\n' > "$bdir/stage/debloat/app/data/flutter_assets/version.json"
    printf 'import QtQuick 2.12\n' > "$bdir/stage/settings/QuickSettingsRedirect.qml"
    printf '{"id":"dev.grad.tesseradebloat","type":"flutter"}\n' > "$bdir/stage/debloat/app/appinfo.json"
    printf '{"items":[]}\n' > "$bdir/stage/debloat/app/scripts/catalog.json"
    printf '#!/bin/sh\nexit 0\n' > "$bdir/stage/debloat/app/scripts/debloat-ctl.sh"
    printf '#!/bin/sh\nexit 0\n' > "$bdir/stage/debloat/app/scripts/early_boot.sh"
    printf '{"name":"dev.grad.tesseradebloat.service"}\n' > "$bdir/stage/debloat/service/package.json"
    printf '{"id":"dev.grad.tesseradebloat.service"}\n' > "$bdir/stage/debloat/service/services.json"
    printf 'module.exports = {};\n' > "$bdir/stage/debloat/service/service.js"
    printf '#!/bin/sh\nexit 0\n' > "$bdir/stage/debloat/service/run-service"
    chmod 755 "$bdir/stage/debloat/app/scripts/debloat-ctl.sh" \
        "$bdir/stage/debloat/app/scripts/early_boot.sh" \
        "$bdir/stage/debloat/service/run-service"
    cp "$CTL_SRC" "$bdir/stage/tessera-ctl.sh"
    chmod 755 "$bdir/stage/tessera-ctl.sh"

    tar -C "$bdir/stage" -czf "$bdir/tessera-webos25-v1.0.0.tar.gz" .
    if command -v sha256sum >/dev/null 2>&1; then
        (cd "$bdir" && sha256sum tessera-webos25-v1.0.0.tar.gz > SHA256SUMS)
    else
        (cd "$bdir" && shasum -a 256 tessera-webos25-v1.0.0.tar.gz > SHA256SUMS)
    fi
    printf '%s' "$bdir"
}

expect_refuse() {
    name="$1"
    expected_code="$2"
    shift 2
    out="$TMP_BASE/out.txt"
    if "$@" >"$out" 2>&1; then
        fail_case "$name (unexpected exit 0; output: $(cat "$out"))"
    elif grep -q "REFUSED ($expected_code)" "$out"; then
        pass "$name -> $expected_code"
    else
        fail_case "$name (expected $expected_code, got: $(cat "$out"))"
    fi
}

echo "Running Tessera installer safety tests..."

sh -n "$INSTALLER" && sh -n "$CTL_SRC" && pass "POSIX sh syntax check" || fail_case "POSIX sh syntax check"
bash -n "$INSTALLER" && bash -n "$CTL_SRC" && pass "bash syntax check" || fail_case "bash syntax check"

expect_refuse "Refuses real non-root dev host" "E_NOT_ROOT" sh "$INSTALLER" --check

e=$(make_env darwin)
expect_refuse "Refuses Darwin kernel" "E_UNSUPPORTED_OS" \
    env PATH="$e/bin:$PATH" TESSERA_SYSROOT="$e/sysroot" MOCK_UNAME=Darwin sh "$INSTALLER" --check

e=$(make_env ubuntu)
rm -f "$e/sysroot/etc/starfish-release"
printf 'PRETTY_NAME="Ubuntu 24.04 LTS"\nID=ubuntu\nVERSION_ID="24.04"\n' > "$e/sysroot/etc/os-release"
expect_refuse "Refuses Ubuntu Linux" "E_UNSUPPORTED_WEBOS" \
    env PATH="$e/bin:$PATH" TESSERA_SYSROOT="$e/sysroot" sh "$INSTALLER" --check

e=$(make_env webos24)
printf 'PRETTY_NAME="webOS TV 9.2.0"\nVERSION_ID="9.2.0"\nID=starfish\n' > "$e/sysroot/etc/os-release"
printf 'Starfish release 9.2.0\n' > "$e/sysroot/etc/starfish-release"
expect_refuse "Refuses webOS 24 (9.x)" "E_UNSUPPORTED_WEBOS" \
    env PATH="$e/bin:$PATH" TESSERA_SYSROOT="$e/sysroot" sh "$INSTALLER" --check

e=$(make_env webos26)
printf 'PRETTY_NAME="webOS TV 11.2.0"\nVERSION_ID="11.2.0"\nID=starfish\n' > "$e/sysroot/etc/os-release"
printf 'Starfish release 11.2.0\n' > "$e/sysroot/etc/starfish-release"
expect_refuse "Refuses webOS 26 (11.x)" "E_UNSUPPORTED_WEBOS" \
    env PATH="$e/bin:$PATH" TESSERA_SYSROOT="$e/sysroot" sh "$INSTALLER" --check

e=$(make_env x86_64)
write_elf "$e/sysroot/usr/bin/luna-send" 2 62 0 ""
expect_refuse "Refuses non-ARM32 userspace" "E_UNSUPPORTED_ARCH" \
    env PATH="$e/bin:$PATH" TESSERA_SYSROOT="$e/sysroot" sh "$INSTALLER" --check

e=$(make_env lowdisk)
expect_refuse "Refuses low disk space" "E_LOW_DISK_SPACE" \
    env PATH="$e/bin:$PATH" TESSERA_SYSROOT="$e/sysroot" MOCK_AVAIL_KB=10240 sh "$INSTALLER" --check

e=$(make_env noflutter)
rm -rf "$e/sysroot/usr/lib/flutter/3.22.2"
expect_refuse "Refuses missing Flutter 3.22.2 runtime" "E_FLUTTER_VERSION" \
    env PATH="$e/bin:$PATH" TESSERA_SYSROOT="$e/sysroot" sh "$INSTALLER" --check

e=$(make_env noplugin)
rm -f "$e/sysroot/usr/palm/applications/com.webos.app.home/lib/libplover_platform_webos_plugin.so"
expect_refuse "Refuses missing Flutter webOS plugin .so" "E_MISSING_STOCK_TARGET" \
    env PATH="$e/bin:$PATH" TESSERA_SYSROOT="$e/sysroot" sh "$INSTALLER" --check

e=$(make_env badabi)
write_elf "$e/sysroot/usr/palm/applications/com.webos.app.home/lib/libapp.so" 1 40 2 "deadbeef_different_dart_vm"
expect_refuse "Refuses mismatched TV Dart VM snapshot ABI" "E_SNAPSHOT_ABI_MISMATCH" \
    env PATH="$e/bin:$PATH" TESSERA_SYSROOT="$e/sysroot" sh "$INSTALLER" --check

e=$(make_env deadluna)
expect_refuse "Refuses unresponsive Luna bus" "E_LUNA_UNAVAILABLE" \
    env PATH="$e/bin:$PATH" TESSERA_SYSROOT="$e/sysroot" MOCK_LUNA_FAIL=1 sh "$INSTALLER" --check

e=$(make_env badsha)
b=$(make_bundle bundle_ok 0)
printf '0000000000000000000000000000000000000000000000000000000000000000  tessera-webos25-v1.0.0.tar.gz\n' > "$b/BADSUMS"
expect_refuse "Refuses corrupted archive checksum" "E_CHECKSUM_MISMATCH" \
    env PATH="$e/bin:$PATH" TESSERA_SYSROOT="$e/sysroot" \
    sh "$INSTALLER" --bundle "$b/tessera-webos25-v1.0.0.tar.gz" --checksum "$b/BADSUMS"

e=$(make_env badbundle)
b_bad=$(make_bundle bundle_bad 1)
expect_refuse "Refuses bundle with wrong snapshot hash" "E_BUNDLE_INVALID" \
    env PATH="$e/bin:$PATH" TESSERA_SYSROOT="$e/sysroot" \
    sh "$INSTALLER" --bundle "$b_bad/tessera-webos25-v1.0.0.tar.gz"

e=$(make_env happy)
b=$(make_bundle bundle_happy 0)

if env PATH="$e/bin:$PATH" TESSERA_SYSROOT="$e/sysroot" \
    bash -s -- --bundle "$b/tessera-webos25-v1.0.0.tar.gz" < "$INSTALLER" >"$TMP_BASE/happy.out" 2>&1; then
    dapp="$e/sysroot/media/developer/apps/usr/palm/applications/dev.grad.tesseradebloat"
    dsvc="$e/sysroot/media/developer/apps/usr/palm/services/dev.grad.tesseradebloat.service"
    ls2="$e/sysroot/var/luna-service2-dev"
    if grep -q "custom  $e/sysroot/usr/palm/applications/com.webos.app.home/lib/libapp.so" "$TMP_BASE/happy.out" &&
       grep -q "custom  $e/sysroot/usr/palm/applications/com.palm.app.settings" "$TMP_BASE/happy.out" &&
       [ -f "$dapp/lib/libapp.so" ] &&
       [ -x "$dsvc/run-service" ] &&
       [ -f "$ls2/manifests.d/dev.grad.tesseradebloat.json" ] &&
       grep -q '"appId": "dev.grad.tesseradebloat"' "$ls2/roles.d/dev.grad.tesseradebloat.app.json"; then
        pass "Valid webOS 25 install via piped bash (Home + Settings + Debloat)"
    else
        fail_case "Valid webOS 25 install did not mount/stage expected targets: $(cat "$TMP_BASE/happy.out")"
    fi
else
    fail_case "Valid webOS 25 install failed: $(cat "$TMP_BASE/happy.out")"
fi

if env PATH="$e/bin:$PATH" TESSERA_SYSROOT="$e/sysroot" \
    sh "$INSTALLER" --bundle "$b/tessera-webos25-v1.0.0.tar.gz" --persist >"$TMP_BASE/rerun.out" 2>&1; then
    if [ -x "$e/sysroot/var/lib/tessera/boot.d/50-tessera-shell" ] &&
       [ -x "$e/sysroot/var/lib/tessera/bin/grep" ] &&
       [ -f "$e/sysroot/var/systemd/system/env/criu_remove_img.env" ]; then
        pass "Idempotent reinstall + --persist early-boot hook"
    else
        fail_case "--persist did not install early-boot dispatcher and 50-tessera-shell hook"
    fi
else
    fail_case "Idempotent reinstall failed: $(cat "$TMP_BASE/rerun.out")"
fi

if env PATH="$e/bin:$PATH" TESSERA_SYSROOT="$e/sysroot" \
    sh "$INSTALLER" --revert >"$TMP_BASE/revert.out" 2>&1 &&
   [ ! -s "$e/sysroot/proc/mounts" ]; then
    pass "Revert unmounts all targets cleanly"
else
    fail_case "Revert left mounts behind: $(cat "$e/sysroot/proc/mounts")"
fi

if env PATH="$e/bin:$PATH" TESSERA_SYSROOT="$e/sysroot" \
    sh "$INSTALLER" --uninstall >"$TMP_BASE/uninstall.out" 2>&1 &&
   [ ! -d "$e/sysroot/media/developer/tessera" ] &&
   [ ! -d "$e/sysroot/media/developer/apps/usr/palm/applications/dev.grad.tesseradebloat" ] &&
   [ ! -d "$e/sysroot/media/developer/apps/usr/palm/services/dev.grad.tesseradebloat.service" ] &&
   [ ! -f "$e/sysroot/var/luna-service2-dev/manifests.d/dev.grad.tesseradebloat.json" ] &&
   [ ! -e "$e/sysroot/var/lib/tessera/boot.d/50-tessera-shell" ] &&
   [ ! -e "$e/sysroot/var/systemd/system/env/criu_remove_img.env" ]; then
    pass "Uninstall removes Shell, Debloat, manifests, and persistence hook"
else
    fail_case "Uninstall left artifacts behind"
fi

e=$(make_env rollback)
if env PATH="$e/bin:$PATH" TESSERA_SYSROOT="$e/sysroot" MOCK_MOUNT_FAIL_ON="com.palm.app.settings" \
    sh "$INSTALLER" --bundle "$b/tessera-webos25-v1.0.0.tar.gz" >"$TMP_BASE/rb.out" 2>&1; then
    fail_case "Mid-install mount failure should have exited non-zero"
elif [ ! -s "$e/sysroot/proc/mounts" ] &&
     [ ! -d "$e/sysroot/media/developer/tessera" ] &&
     [ ! -d "$e/sysroot/media/developer/apps/usr/palm/applications/dev.grad.tesseradebloat" ]; then
    pass "Transactional rollback cleanly unmounts Home and removes Debloat on mid-install failure"
else
    fail_case "Rollback left dirty state: mounts=$(cat "$e/sysroot/proc/mounts")"
fi

echo ""
echo "Summary: $PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
