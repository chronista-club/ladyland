#!/usr/bin/env python3
"""Merge distribution identifiers from a decoded provisioning profile before signing."""
from datetime import datetime, timezone
from pathlib import Path
import plistlib
import sys


def main():
    profile_path, entitlements_path = map(Path, sys.argv[1:])
    profile = plistlib.loads(profile_path.read_bytes())
    expiry = profile.get("ExpirationDate")
    if not isinstance(expiry, datetime) or expiry.replace(tzinfo=timezone.utc) <= datetime.now(timezone.utc):
        raise ValueError("Provisioning Profile が期限切れ、または有効期限がありません")
    allowed = profile.get("Entitlements", {})
    identifier = allowed.get("com.apple.application-identifier", "")
    team = allowed.get("com.apple.developer.team-identifier", "")
    if not team or identifier != f"{team}.tech.anycreative.ladyland":
        raise ValueError("Ladyland の明示的な App ID / Team ID の Profile を指定してください")
    if allowed.get("get-task-allow") or allowed.get("com.apple.security.get-task-allow") or profile.get("ProvisionedDevices"):
        raise ValueError("開発用 Profile は使えません。Mac App Store 配布用を指定してください")
    entitlements = plistlib.loads(entitlements_path.read_bytes())
    for key in ("com.apple.application-identifier", "com.apple.developer.team-identifier"):
        entitlements[key] = allowed[key]
    group_key = "com.apple.security.application-groups"
    if group_key in allowed:
        entitlements[group_key] = allowed[group_key]
    entitlements_path.write_bytes(plistlib.dumps(entitlements))


if __name__ == "__main__":
    try:
        main()
    except (ValueError, KeyError) as error:
        sys.exit(str(error))
