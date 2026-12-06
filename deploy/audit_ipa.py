#!/usr/bin/env python3
"""
Pre-flight audit of the finished .ipa — written for a device we cannot touch
===========================================================================

This repository is authored in a sandbox with no Swift toolchain, and GitHub
will not hand its artefacts back to us either. So when the same "Unable to
Install" keeps appearing, guessing at causes is worthless: every check has to
run in CI, against the real archive, and print its findings where they can be
read.

This script is that check. It inspects the packaged .ipa the way a re-signer and
then iOS would, and reports everything that could make the install fail, in the
order it would fail:

  1 · archive shape     — Payload/ only, exactly one .app, no second bundle
  2 · version stamps    — the build number actually reached the bundle
  3 · entitlements      — nothing a free Apple ID cannot provision
  4 · signature residue — no stale _CodeSignature / .xcent / mobileprovision
  5 · binaries          — present, executable, arm64, not a stub
  6 · plist sanity      — required keys, resolved $(...) references, no leftovers
  7 · assets            — the compiled icon catalogue is actually in the bundle
  8 · device fit        — MinimumOSVersion against the target device

    python3 deploy/audit_ipa.py ApexAgent-unsigned.ipa --expect-build 42

Exits 0 when the archive would install, 1 when it would not, and prints a
one-line verdict either way.
"""

from __future__ import annotations

import argparse
import plistlib
import re
import sys
import zipfile
from pathlib import Path

# Capabilities a free personal team cannot provision. Keep in step with
# deploy/assert_unsigned_entitlements.py.
FREE_ID_CANNOT_GRANT = {
    "com.apple.security.application-groups": "App Groups",
    "aps-environment": "push / Live Activity push",
    "com.apple.developer.icloud-container-identifiers": "iCloud",
    "com.apple.developer.icloud-services": "iCloud",
    "com.apple.developer.ubiquity-kvstore-identifier": "iCloud KV store",
    "com.apple.developer.associated-domains": "associated domains",
    "com.apple.developer.applesignin": "Sign in with Apple",
    "com.apple.developer.healthkit": "HealthKit",
    "com.apple.developer.homekit": "HomeKit",
    "com.apple.developer.networking.networkextension": "Network Extension",
}

REQUIRED_INFO_KEYS = (
    "CFBundleIdentifier",
    "CFBundleExecutable",
    "CFBundlePackageType",
    "CFBundleVersion",
    "CFBundleShortVersionString",
    "MinimumOSVersion",
)


class Report:
    """Collects findings so one run shows every problem, not just the first."""

    def __init__(self) -> None:
        self.blockers: list[str] = []
        self.warnings: list[str] = []

    def block(self, message: str) -> None:
        self.blockers.append(message)

    def warn(self, message: str) -> None:
        self.warnings.append(message)

    def emit(self) -> int:
        for message in self.blockers:
            print(f"  ✗ {message}")
        for message in self.warnings:
            print(f"  ! {message}")
        print()
        if self.blockers:
            print(f"VERDICT: would FAIL to install — {len(self.blockers)} blocker(s)")
            return 1
        print("VERDICT: would install")
        return 0


def read_info(archive: zipfile.ZipFile, name: str, report: Report) -> dict:
    try:
        return plistlib.loads(archive.read(name))
    except KeyError:
        report.block(f"{name} is missing from the archive")
    except Exception as error:  # noqa: BLE001
        report.block(f"{name} does not parse: {error}")
    return {}


def audit(ipa: Path, expect_build: str | None, expect_version: str | None) -> int:
    report = Report()
    print(f"auditing {ipa}  ({ipa.stat().st_size / 1024:.0f} KB)")
    print()

    with zipfile.ZipFile(ipa) as archive:
        names = archive.namelist()

        # ── 1 · archive shape ──────────────────────────────────────────
        tops = {n.split("/")[0] for n in names}
        if tops != {"Payload"}:
            report.block(f"top level must be exactly Payload/, found {sorted(tops)}")

        apps = {n.split("/")[1] for n in names
                if n.startswith("Payload/") and n.split("/")[1].endswith(".app")}
        if len(apps) != 1:
            report.block(f"expected one .app in Payload/, found {sorted(apps) or 'none'}")
            return report.emit()

        app = f"Payload/{sorted(apps)[0]}"
        print(f"  app          {app}")

        # Every embedded .appex needs its own registered App ID. A free Apple ID
        # cannot profile them all, the leftover ships unsigned, and iOS rejects
        # the whole payload — which is exactly the "Unable to Install" loop.
        plugins = sorted({n.split("PlugIns/")[1].split("/")[0]
                          for n in names if f"{app}/PlugIns/" in n})
        if plugins:
            report.block(f"embeds {len(plugins)} extension(s) {plugins} — each needs its "
                         f"own App ID; a free-ID re-sign cannot cover them all")
        else:
            print("  extensions   none — single bundle ✓")

        # ── 2 · version stamps ─────────────────────────────────────────
        info = read_info(archive, f"{app}/Info.plist", report)
        build = str(info.get("CFBundleVersion", ""))
        version = str(info.get("CFBundleShortVersionString", ""))
        print(f"  version      {version} ({build})")

        for label, actual, expected in (
            ("CFBundleVersion", build, expect_build),
            ("CFBundleShortVersionString", version, expect_version),
        ):
            if expected and actual != expected:
                report.block(f"{label} is {actual!r}, expected {expected!r} — the stamp "
                             f"did not reach the bundle, so every download shares one identity")
        if re.fullmatch(r"\$\([A-Z_]+\)", build) or re.fullmatch(r"\$\([A-Z_]+\)", version):
            report.block(f"unresolved build setting in the archive: {build!r} / {version!r}")

        # ── 3 · entitlements ───────────────────────────────────────────
        ent_files = [n for n in names
                     if "xcent" in n.lower() or "entitlement" in n.lower()]
        for name in ent_files:
            try:
                payload = plistlib.loads(archive.read(name))
            except Exception:  # noqa: BLE001
                continue
            for key in sorted(FREE_ID_CANNOT_GRANT.keys() & set(payload)):
                report.block(f"{name} requests {key} ({FREE_ID_CANNOT_GRANT[key]}) — "
                             f"a free-ID re-sign cannot grant it")
        print(f"  entitlements {len(ent_files)} file(s), "
              f"{'none restricted ✓' if not report.blockers else 'see above'}")

        # ── 4 · signature residue ──────────────────────────────────────
        residue = [n for n in names
                   if "_CodeSignature/" in n
                   or n.endswith("embedded.mobileprovision")
                   or n.endswith("CodeResources")]
        if residue:
            report.block(f"{len(residue)} stale signature file(s) survive — some re-signers "
                         f"adopt the old entitlements and then request what a free ID cannot grant")
        else:
            print("  signature    clean ✓")

        # ── 5 · binaries ───────────────────────────────────────────────
        executable = str(info.get("CFBundleExecutable", ""))
        binary_path = f"{app}/{executable}"
        if not executable or binary_path not in names:
            report.block(f"bundle executable {binary_path!r} is not in the archive")
        else:
            entry = archive.getinfo(binary_path)
            mode = entry.external_attr >> 16
            if not mode & 0o111:
                report.block(f"{executable} is not executable (mode {oct(mode)}) — "
                             f"the app would fail to launch")
            data = archive.read(binary_path)
            if len(data) < 100_000:
                report.block(f"{executable} is only {len(data)} bytes — that is a stub, "
                             f"not a real arm64 build")
            elif data[:4] not in (b"\xcf\xfa\xed\xfe", b"\xca\xfe\xba\xbe"):
                report.warn(f"{executable} does not start with a Mach-O magic")

        # ── 6 · plist sanity ───────────────────────────────────────────
        for key in REQUIRED_INFO_KEYS:
            if key not in info:
                report.block(f"Info.plist is missing {key}")
        if info.get("CFBundlePackageType") != "APPL":
            report.block(f"CFBundlePackageType is {info.get('CFBundlePackageType')!r}, must be 'APPL'")

        identifiers = set()
        for name in names:
            if name.endswith("Info.plist") and name.count("/") <= 3:
                try:
                    got = plistlib.loads(archive.read(name)).get("CFBundleIdentifier")
                    if got:
                        identifiers.add(str(got))
                except Exception:  # noqa: BLE001
                    pass
        if len(identifiers) > 1:
            report.block(f"payload carries {len(identifiers)} bundle identifiers "
                         f"{sorted(identifiers)} — a re-signer will not cover them all")
        else:
            print(f"  identifier   {identifiers.pop() if identifiers else '(unknown)'} ✓")

        # ── 7 · assets ─────────────────────────────────────────────────
        # A missing Assets.car means no app icon and no launch colour: the app
        # still installs, but the home screen shows the grey placeholder, which
        # reads as "broken" and hides whether the install even worked.
        if not any(n.endswith("Assets.car") for n in names):
            report.block("Assets.car is missing — the app icon and launch screen would "
                         "fall back to placeholders")
        else:
            car = next(n for n in names if n.endswith("Assets.car"))
            size = archive.getinfo(car).file_size
            print(f"  assets       {car.split('/')[-1]} ({size / 1024:.0f} KB) ✓")
            if size < 20_000:
                report.warn(f"Assets.car is only {size} bytes — the icon set may not "
                            f"have compiled into it")

        # ── 8 · device fit ─────────────────────────────────────────────
        minimum = str(info.get("MinimumOSVersion", ""))
        try:
            major = int(minimum.split(".")[0])
        except ValueError:
            major = 0
        if major and major > 26:
            report.block(f"MinimumOSVersion {minimum} is above iOS 26 — the device would "
                         f"refuse to install it")
        elif major:
            print(f"  minimum OS   iOS {minimum} ✓ (runs on iOS 26)")

        if info.get("UIRequiredDeviceCapabilities"):
            report.warn(f"UIRequiredDeviceCapabilities={info['UIRequiredDeviceCapabilities']} "
                        f"— can gate the install on unsupported hardware")

        print(f"  entries      {len(names)}")

    print()
    return report.emit()


def main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(description="Audit a packaged .ipa for install blockers")
    parser.add_argument("ipa", type=Path)
    parser.add_argument("--expect-build", default=None)
    parser.add_argument("--expect-version", default=None)
    args = parser.parse_args(argv[1:])
    if not args.ipa.exists():
        sys.stderr.write(f"error: {args.ipa} does not exist\n")
        return 2
    return audit(args.ipa, args.expect_build, args.expect_version)


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
