# TesseraShell

Complete custom shell bundle and fail-closed on-TV installer for [TesseraHome](https://github.com/TesseraShell/TesseraHome), [TesseraSettings](https://github.com/TesseraShell/TesseraSettings), and [TesseraDebloat](https://github.com/TesseraShell/TesseraDebloat) on rooted LG webOS 25 TVs.

If you only want to install a single application instead of the full shell, see the standalone repositories for [TesseraHome](https://github.com/TesseraShell/TesseraHome), [TesseraSettings](https://github.com/TesseraShell/TesseraSettings), or [TesseraDebloat](https://github.com/TesseraShell/TesseraDebloat).

## Install on webOS 25

Connect to the TV over SSH as `root`, then run the installer:

```sh
ssh root@<tv-ip>
curl -fsSL https://raw.githubusercontent.com/TesseraShell/TesseraShell/main/install.sh | bash
```

If your TV image does not include `bash`, pipe to `sh` instead:

```sh
ssh root@<tv-ip>
curl -fsSL https://raw.githubusercontent.com/TesseraShell/TesseraShell/main/install.sh | sh
```

By default, TesseraShell installs into `/media/developer/tessera`, mounts over stock Home and Settings for the current session only (rebooting restores stock Home and Settings unless `--persist` is used), and installs TesseraDebloat (`dev.grad.tesseradebloat`) and its root Luna service (`dev.grad.tesseradebloat.service`) into `/media/developer/apps`. Debloat rules remain in Stock mode until you apply a profile inside the app.

### Options

Run inside the root SSH session on the TV:

```sh
# Check TV compatibility without modifying any files
curl -fsSL https://raw.githubusercontent.com/TesseraShell/TesseraShell/main/install.sh | bash -s -- --check

# Enable early-boot persistence (includes USB killswitch and dead-man's switch)
curl -fsSL https://raw.githubusercontent.com/TesseraShell/TesseraShell/main/install.sh | bash -s -- --persist

# Revert to stock Home and Settings
sh /media/developer/tessera/tessera-ctl.sh revert

# Uninstall completely
curl -fsSL https://raw.githubusercontent.com/TesseraShell/TesseraShell/main/install.sh | bash -s -- --uninstall
```

## Safety checks

Before downloading or writing anything, `install.sh` verifies every invariant below and exits immediately with an error code if any check fails:

1. Effective user ID is `0` (`root`).
2. Kernel is `Linux` (`uname -s`).
3. OS release files (`/etc/starfish-release` or `/etc/os-release`) match LG webOS 25 (`webOS TV 10.x`). webOS 24 (`9.x`), webOS 26 (`11.x`), and desktop Linux distributions are rejected.
4. Userspace ABI is 32-bit little-endian ARM ELF (verified on `/usr/bin/luna-send`).
5. Required system utilities (`luna-send`, `mount`, `umount`, `systemctl`, `pkill`, `pgrep`, `tar`, `gzip`, `sha256sum` or `openssl`, `curl` or `wget`) are present.
6. If running inside a private mount namespace, `nsenter` is present.
7. `/media/developer` and `/var` exist, are writable, and `/media/developer` has at least 64 MB free.
8. `/usr/lib/flutter/3.22.2/release` exists.
9. Stock targets (`com.webos.app.home`, `com.palm.app.settings`, `QuickSettings.qml`, and the three webOS Flutter plugin `.so` files) exist.
10. Stock `com.webos.app.home/lib/libapp.so` is a 32-bit ARM soft-float ELF whose Dart VM snapshot hash and feature flags match the prebuilt binaries.
11. The Luna bus socket exists and `com.webos.applicationManager` responds.
12. Downloaded archive SHA-256 matches `SHA256SUMS`, and extracted `libapp.so` binaries pass ELF and snapshot header verification before any stock app is stopped or mounted.

TesseraShell never writes to read-only verity partitions (`/`, `/etc`, `/usr`, `/lib`), never touches `/var/luna/preferences/devmode_enabled`, and never sets `chattr +i`.

### Recovery when `--persist` is enabled

- USB killswitch. Place an empty file named `no-tessera` in the root of any USB flash drive and reboot the TV.
- Dead-man's switch. If the TV reboots before TesseraHome stays healthy for 20 seconds, persistence disables itself on the next boot.
- Manual revert over SSH. Run:

```sh
ssh root@<tv-ip>
sh /media/developer/tessera/tessera-ctl.sh disable-persist && sh /media/developer/tessera/tessera-ctl.sh revert
```

## Building a release archive locally

Requires sibling checkouts of `TesseraHome`, `TesseraSettings`, and `TesseraDebloat` (with Flutter 3.22.2 set up via `TesseraHome/scripts/setup.sh`):

```sh
./scripts/build-release.sh v1.0.0
```

Outputs `dist/tessera-webos25-v1.0.0.tar.gz`, `dist/SHA256SUMS`, and `dist/manifest.json`.

## Running installer tests

```sh
sh ./tests/test_install.sh
```

## License

MIT. Copyright (c) 2026 Alex Grad ([grad.dev](https://grad.dev)). See [LICENSE](LICENSE).
