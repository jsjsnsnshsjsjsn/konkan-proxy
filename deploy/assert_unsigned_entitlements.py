#!/usr/bin/env python3
"""
Assert an unsigned .app requests nothing a free-Apple-ID re-sign cannot grant
=============================================================================

An `.ipa` is only installable on a sideloaded device if the provisioning profile
can grant everything the bundle's signature asks for. A free personal team can
grant almost nothing: no App Groups, no push, no iCloud, no Sign in with Apple,
no associated domains.

When the app requests one of those, the re-signer (ESign, AltStore, Sideloadly)
copies the request into the new signature anyway. iOS then compares the
signature against the profile, finds the request absent, and refuses the
install. The user sees:

    Unable to Install "ApexAgent"
    Please try again later.

…with no hint of the cause, and the app never launches, so nothing inside the
app can report it either.

    python3 deploy/assert_unsigned_entitlements.py Payload/ApexAgent.app

Exits non-zero with a GitHub Actions error annotation per offending key.
"""

from __future__ import annotations

import plistlib
import sys
from pathlib import Path

# Entitlement keys a free personal team cannot provision.
FORBIDDEN = {
    "com.apple.security.application-groups": "App Groups",
    "aps-environment": "push notifications / Live Activity push",
    "com.apple.developer.icloud-container-identifiers": "iCloud",
    "com.apple.developer.icloud-services": "iCloud",
    "com.apple.developer.ubiquity-kvstore-identifier": "iCloud key-value store",
    "com.apple.developer.associated-domains": "associated domains",
    "com.apple.developer.applesignin": "Sign in with Apple",
    "com.apple.developer.healthkit": "HealthKit",
    "com.apple.developer.homekit": "HomeKit",
    "com.apple.developer.networking.networkextension": "Network Extension",
}

# Anything matching these names is a signature artefact, not app content.
def is_signature_file(path: Path) -> bool:
    name = path.name.lower()
    return "xcent" in name or "entitlement" in name


def main(argv: list[str]) -> int:
    if len(argv) != 2:
        return int(bool(sys.stderr.write("usage: assert_unsigned_entitlements.py <App.app>\n")) or 2)

    app = Path(argv[1])
    if not app.is_dir():
        sys.stderr.write(f"error: {app} is not a directory\n")
        return 2

    violations: list[str] = []
    inspected = 0

    for plist in sorted(app.rglob("*")):
        if not plist.is_file() or not is_signature_file(plist):
            continue
        try:
            payload = plistlib.loads(plist.read_bytes())
        except Exception:  # noqa: BLE001
            continue
        if not isinstance(payload, dict):
            continue
        inspected += 1
        for key in sorted(FORBIDDEN.keys() & payload.keys()):
            violations.append(
                f"{plist.relative_to(app)} requests {key} ({FORBIDDEN[key]}) — "
                f"a free-Apple-ID re-sign cannot grant it"
            )

    if violations:
        for line in violations:
            print(f"::error::{line}")
        sys.stderr.write(
            "This .ipa would fail to install on a re-signed device with "
            '"Unable to Install". Strip the entitlement or ship a signed build.\n'
        )
        return 1

    print(f"entitlements: {inspected} signature file(s) inspected — nothing restricted requested")
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
