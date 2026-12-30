"""Verify the final installer on macOS, including the actual signed app inside."""
import argparse
from pathlib import Path
import plistlib
import re
import subprocess
import tempfile

NOTES = Path(__file__).resolve().parents[1] / "app/docs/releases"


def notes_for(tag, root=NOTES):
    if not re.fullmatch(r"v[0-9]+(?:\.[0-9]+){1,2}", tag):
        raise ValueError(f"Invalid release tag {tag!r}")
    path = root / (tag + ".md")
    notes = path.read_text(encoding="utf-8")
    if not notes.strip() or re.search(r"Add (release highlights|fixes|known user-facing notes) here", notes, re.I):
        raise ValueError(f"Missing release content in {path}")
    return path


def verify_metadata(info, ent, tag):
    expected = {"CFBundleIdentifier": "singhkays.Kalam", "CFBundleExecutable": "Kalam",
                "CFBundleShortVersionString": tag[1:]}
    for key, value in expected.items():
        if info.get(key) != value:
            raise ValueError(f"Expected {key}={value}, got {info.get(key)!r}")
    for key in ("CFBundleVersion", "NSMicrophoneUsageDescription"):
        if not info.get(key, "").strip():
            raise ValueError(f"Missing {key}")
    for suffix in ("app-sandbox", "device.audio-input", "files.user-selected.read-only",
                   "files.bookmarks.app-scope"):
        if ent.get("com.apple.security." + suffix) is not True:
            raise ValueError(f"Missing {suffix} entitlement")
    for suffix in ("network.client", "network.server"):
        if "com.apple.security." + suffix in ent:
            raise ValueError(f"Unexpected {suffix} entitlement")
    if ent.get("com.apple.security.cs.disable-library-validation", False) is not False:
        raise ValueError("Disabled library validation")


def verify_dmg(image, tag):
    subprocess.run(["hdiutil", "verify", image], check=True)
    with tempfile.TemporaryDirectory(prefix="kalam-verify-") as parent:
        # Use an explicit mount point rather than a volume name that may collide.
        mount = Path(parent) / "installer"
        mount.mkdir()
        subprocess.run(["hdiutil", "attach", "-readonly", "-nobrowse", "-noautoopen",
                        "-mountpoint", mount, image], check=True)
        try:
            app = mount / "Kalam.app"
            if app.is_symlink() or (mount / "Applications").readlink() != Path("/Applications"):
                raise ValueError("Invalid installer layout")
            subprocess.run(["codesign", "--verify", "--deep", "--strict", app], check=True)
            details = subprocess.check_output(["codesign", "-dvv", app], stderr=subprocess.STDOUT)
            if not re.search(rb"flags=.*runtime", details):
                raise ValueError("Missing hardened runtime")
            raw = subprocess.check_output(["codesign", "-d", "--entitlements", "-", "--xml", app])
            info = plistlib.loads((app / "Contents/Info.plist").read_bytes())
            subprocess.run(["lipo", "-verify_arch", "arm64", app / "Contents/MacOS/Kalam"], check=True)
            tag = tag or "v" + info["CFBundleShortVersionString"]
            verify_metadata(info, plistlib.loads(raw), tag)
            print(f"Verified Kalam {tag} build {info['CFBundleVersion']}")
        finally:
            subprocess.run(["hdiutil", "detach", mount], check=True)
    return notes_for(tag)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("image", type=Path)
    parser.add_argument("--tag")
    args = parser.parse_args()
    notes = verify_dmg(args.image.resolve(), args.tag)
    if args.tag:
        (args.image.parent / "release-notes.md").write_bytes(notes.read_bytes())
