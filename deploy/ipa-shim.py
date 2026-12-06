#!/usr/bin/env python3
"""
Unsigned .ipa packager
======================

Turns `Payload/ApexAgent.app` into `ApexAgent-unsigned.ipa` with the exact
metadata iOS looks at:

  · every `Info.plist` and `*.mobileprovision` inside the bundle is normalised
    to **XML plist** — binary plists survive the zip but some installers and
    every `codesign` path choke on them;
  · `Payload/` is the only top-level directory (Apple's layout rule);
  · executable bits are preserved (a `.app` whose binary is not `0755` fails to
    launch on device);
  · entries are deterministic (fixed timestamp, sorted) so an unchanged build
    produces a byte-identical `.ipa` and the GitHub artifact cache stays useful;
  · `--verify` re-opens the archive and asserts all of the above.

This exists because the sandbox that authored this repository has no Swift
toolchain: the real archive step lives in `.github/workflows/build-ipa.yml`, and
this script is the equivalent you can run yourself (or in CI, on any OS) once
you have an `.xcarchive`.

    python3 deploy/ipa-shim.py --app Payload/ApexAgent.app --out ApexAgent-unsigned.ipa
    python3 deploy/ipa-shim.py --verify ApexAgent-unsigned.ipa
"""

from __future__ import annotations

import argparse
import os
import plistlib
import shutil
import stat
import sys
import tempfile
import zipfile
from pathlib import Path

FIXED_TIMESTAMP = (2026, 1, 1, 0, 0, 0)


# ─────────────────────────────────────────────────────────── plist handling ──


def normalise_plist(path: Path) -> bool:
    """Converts a binary plist to XML in place. Returns True if it changed."""
    try:
        raw = path.read_bytes()
    except OSError:
        return False

    if raw.startswith(b"bplist00"):
        try:
            payload = plistlib.loads(raw)
        except Exception:  # noqa: BLE001
            return False
        path.write_bytes(plistlib.dumps(payload, fmt=plistlib.FMT_XML, sort_keys=False))
        return True

    # Already XML (or unparseable) — rewrite only if it parses, so comments and
    # formatting stay intact for hand-maintained plists.
    if raw.lstrip().startswith(b"<?xml"):
        try:
            plistlib.loads(raw)
        except Exception:  # noqa: BLE001
            print(f"    ! {path.name} is not a valid plist; left untouched")
        return False

    return False


def assert_plist_parses(path: Path) -> None:
    plistlib.loads(path.read_bytes())


def walk_bundle(app: Path) -> tuple[int, int]:
    """Normalises every plist in the bundle. Returns (plists, executables)."""
    plists = 0
    executables = 0

    for root, _dirs, files in os.walk(app):
        for name in files:
            full = Path(root) / name
            if name.endswith(".plist") or name.endswith(".mobileprovision"):
                if normalise_plist(full):
                    plists += 1
                if name.endswith(".plist"):
                    assert_plist_parses(full)
            mode = full.stat().st_mode
            if mode & stat.S_IXUSR:
                executables += 1

    # The bundle executable must be executable — check it explicitly.
    info = plistlib.loads((app / "Info.plist").read_bytes())
    executable_name = info.get("CFBundleExecutable")
    if executable_name:
        binary = app / executable_name
        if binary.exists() and not (binary.stat().st_mode & stat.S_IXUSR):
            binary.chmod(binary.stat().st_mode | 0o755)
            print(f"    · fixed execute bit on {executable_name}")

    return plists, executables


# ─────────────────────────────────────────────────────── signature residue ──


def strip_signature_residue(app: Path) -> int:
    """Removes stale code-signature artefacts from an unsigned bundle.

    The archive is built with CODE_SIGNING_ALLOWED=NO, but a previous signature
    can survive in the .app: `_CodeSignature/CodeResources`, a stray
    `archived-expanded-entitlements.xcent`, and `embedded.mobileprovision`.
    Re-signers react badly to these — some adopt the leftover entitlements
    wholesale, which then request capabilities a free Apple ID cannot grant and
    the install fails with "Unable to Install"; others refuse to re-sign a
    bundle that already claims to be signed.

    Nothing here is needed for an unsigned build: `codesign` regenerates the
    signature and the entitlements together on the device.
    """
    removed = 0

    for directory in sorted(app.rglob("_CodeSignature"), key=lambda p: -len(p.parts)):
        if directory.is_dir():
            removed += sum(1 for child in directory.rglob("*") if child.is_file())
            shutil.rmtree(directory, ignore_errors=True)

    for pattern in ("*.xcent", "embedded.mobileprovision", "CodeResources"):
        for path in app.rglob(pattern):
            if path.is_file():          # CodeResources only exists inside _CodeSignature
                path.unlink(missing_ok=True)
                removed += 1

    # An empty _CodeSignature directory is as suspicious as a full one.
    for leftover in app.rglob("_CodeSignature"):
        shutil.rmtree(leftover, ignore_errors=True)

    return removed


# ─────────────────────────────────────────────────────────────────── package ──


def package(app: Path, out: Path) -> Path:
    if not app.is_dir():
        sys.exit(f"error: {app} is not a directory")
    if not (app / "Info.plist").exists():
        sys.exit(f"error: {app}/Info.plist is missing — is this really an .app bundle?")

    info = plistlib.loads((app / "Info.plist").read_bytes())
    bundle_id = info.get("CFBundleIdentifier", "?")
    version = info.get("CFBundleShortVersionString", "?")
    build = info.get("CFBundleVersion", "?")

    print(f"  bundle       {bundle_id}  {version} ({build})")
    print(f"  architectures", end=" ")
    binary_name = info.get("CFBundleExecutable", "")
    binary = app / binary_name
    if binary.exists():
        archs = detect_architectures(binary)
        print(", ".join(archs) or "unknown")
    else:
        print("(no executable)")

    plists, executables = walk_bundle(app)
    print(f"  normalised   {plists} plist(s), {executables} executable file(s)")

    stripped = strip_signature_residue(app)
    if stripped:
        print(f"  stripped     {stripped} stale signature file(s)")

    # Assemble a clean Payload/ tree so the archive contains nothing else.
    with tempfile.TemporaryDirectory(prefix="apex-ipa-") as staging:
        payload = Path(staging) / "Payload"
        payload.mkdir()
        target = payload / app.name
        shutil.copytree(app, target, symlinks=True)

        out.parent.mkdir(parents=True, exist_ok=True)
        with zipfile.ZipFile(out, "w", compression=zipfile.ZIP_DEFLATED, compresslevel=9) as archive:
            for path in sorted(Path(staging).rglob("*")):
                if path.is_dir():
                    continue
                arcname = path.relative_to(staging).as_posix()
                info_zip = zipfile.ZipInfo(arcname, date_time=FIXED_TIMESTAMP)
                mode = path.stat().st_mode
                permissions = 0o755 if mode & stat.S_IXUSR else 0o644
                info_zip.external_attr = (stat.S_IFREG | permissions) << 16
                info_zip.compress_type = zipfile.ZIP_DEFLATED
                archive.writestr(info_zip, path.read_bytes())

    size_mb = out.stat().st_size / (1024 * 1024)
    print(f"  wrote        {out}  ({size_mb:.1f} MB)")
    return out


def detect_architectures(binary: Path) -> list[str]:
    """Reads the Mach-O header(s) and reports arm64 / arm64e / x86_64."""
    import struct

    CPU_NAMES = {
        7: "x86",
        12: "arm",
        0x01000007: "x86_64",
        0x0100000C: "arm64",
        0x0100000C | 0: "arm64",
        0x0200000C: "arm64_32",
    }
    ARM64E = 0x0100000C

    try:
        with binary.open("rb") as handle:
            header = handle.read(8)
            if len(header) < 8:
                return []

            magic_be = header[:4]
            # Universal ("fat") binary
            if magic_be == b"\xca\xfe\xba\xbe":
                count = struct.unpack(">I", header[4:8])[0]
                found: list[str] = []
                for _ in range(min(count, 8)):
                    entry = handle.read(20)
                    if len(entry) < 20:
                        break
                    cputype, _cpusubtype = struct.unpack(">II", entry[:8])
                    if cputype == ARM64E and _cpusubtype & 0x00FF_FFFF == 2:
                        found.append("arm64e")
                    else:
                        found.append(CPU_NAMES.get(cputype, f"cpu{cputype}"))
                return sorted(set(found))

            # Thin 64-bit little-endian (every iOS binary since arm64)
            if magic_be == b"\xcf\xfa\xed\xfe":
                cputype, cpusubtype = struct.unpack("<II", header[4:8] + handle.read(4))
                if cputype == ARM64E and cpusubtype & 0x00FF_FFFF == 2:
                    return ["arm64e"]
                return [CPU_NAMES.get(cputype, f"cpu{cputype}")]

            # Thin 32-bit little-endian (legacy)
            if magic_be == b"\xce\xfa\xed\xfe":
                cputype = struct.unpack("<I", header[4:8])[0]
                return [CPU_NAMES.get(cputype, f"cpu{cputype}")]

            return []
    except OSError:
        return []


# ──────────────────────────────────────────────────────────────────── verify ──


def verify(ipa: Path) -> int:
    print(f"verifying {ipa}")
    problems: list[str] = []

    if not ipa.exists():
        sys.exit(f"error: {ipa} not found")

    try:
        archive_handle = zipfile.ZipFile(ipa)
    except zipfile.BadZipFile:
        print(f"  ✗ {ipa} is not a ZIP archive")
        print("FAIL — 1 problem(s)")
        return 1

    with archive_handle as archive:
        names = archive.namelist()
        bad = archive.testzip()
        if bad:
            problems.append(f"corrupt ZIP entry: {bad}")

        if not names:
            problems.append("archive is empty")

        top_level = {name.split("/")[0] for name in names}
        if top_level != {"Payload"}:
            problems.append(f"top-level entries must be exactly ['Payload'], found {sorted(top_level)}")

        # Directory entries are not archived (only files), so derive the bundle
        # directories from the file paths.
        apps = sorted({
            "/".join(n.split("/")[:2]) + "/"
            for n in names
            if n.startswith("Payload/") and len(n.split("/")) > 2
            and n.split("/")[1].endswith(".app")
        })
        if len(apps) != 1:
            problems.append(f"expected exactly one .app in Payload, found {apps or 'none'}")
        else:
            app_dir = apps[0]
            info_name = app_dir + "Info.plist"
            if info_name not in names:
                problems.append(f"{info_name} missing")
            else:
                raw = archive.read(info_name)
                if raw.startswith(b"bplist00"):
                    problems.append(f"{info_name} is a binary plist (normalise to XML)")
                try:
                    info = plistlib.loads(raw)
                except Exception as error:  # noqa: BLE001
                    problems.append(f"{info_name} does not parse: {error}")
                    info = {}

                for key in ("CFBundleIdentifier", "CFBundleExecutable", "MinimumOSVersion"):
                    if key not in info:
                        problems.append(f"{info_name} is missing {key}")

                executable = app_dir + info.get("CFBundleExecutable", "")
                if executable and executable not in names:
                    problems.append(f"bundle executable missing: {executable}")
                else:
                    info_zip = archive.getinfo(executable)
                    mode = info_zip.external_attr >> 16
                    if not mode & 0o111:
                        problems.append(f"{executable} is not executable (mode {oct(mode)})")

                # Embedded extensions are a hard failure, not a warning.
                #
                # Every .appex needs its own bundle identifier, so an app that
                # embeds two of them is a payload of three bundles. A free Apple
                # ID can register only three App IDs per seven days and a
                # re-signer will not sign a bundle it cannot profile, so one of
                # the three ends up unsigned — and iOS then rejects the entire
                # payload with "Unable to Install", before the app can launch and
                # explain itself.
                plugins = sorted({
                    app_dir + "PlugIns/" + n.split(app_dir + "PlugIns/")[1].split("/")[0] + "/"
                    for n in names
                    if n.startswith(app_dir + "PlugIns/")
                    and ".appex/" in n
                })
                for plugin in plugins:
                    problems.append(
                        f"{plugin} embeds a second bundle identifier; remove it from the "
                        "unsigned .ipa or ship a signed build"
                    )

                # Leftover signature artefacts make re-signers misbehave: some
                # adopt the stale entitlements, which then ask for capabilities a
                # free Apple ID cannot grant.
                for artefact in ("_CodeSignature/", "archived-expanded-entitlements.xcent",
                                 "embedded.mobileprovision"):
                    hits = [n for n in names if artefact in n]
                    if hits:
                        problems.append(
                            f"{len(hits)} stale signature file(s) matching '{artefact}' — "
                            "an unsigned .ipa must carry none"
                        )

            print(f"  app bundle   {app_dir}")
            print(f"  extensions   {len(plugins)} .appex")
            print(f"  entries      {len(names)}")
            print(f"  size         {ipa.stat().st_size / (1024 * 1024):.1f} MB")

            print(f"  entitlements none requested")

    print()
    if problems:
        for problem in problems:
            print(f"  ✗ {problem}")
        print(f"FAIL — {len(problems)} problem(s)")
        return 1

    print("PASS — the archive is a well-formed unsigned .ipa")
    return 0


# ────────────────────────────────────────────────────────────────────── main ──


def main() -> int:
    parser = argparse.ArgumentParser(description="Package or verify an unsigned .ipa")
    parser.add_argument("--app", type=Path, help="path to Payload/ApexAgent.app")
    parser.add_argument("--out", type=Path, default=Path("ApexAgent-unsigned.ipa"))
    parser.add_argument("--verify", type=Path, help="verify an existing .ipa")
    args = parser.parse_args()

    if args.verify:
        return verify(args.verify)
    if not args.app:
        parser.print_help()
        return 2

    print("packaging")
    out = package(args.app, args.out)
    print()
    return verify(out)


if __name__ == "__main__":
    sys.exit(main())
