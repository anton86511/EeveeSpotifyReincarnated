"""Inspect the Spotify IPA and select the matching Pixie profile when available."""

import argparse
import json
import plistlib
import re
import struct
from pathlib import Path
from zipfile import BadZipFile, ZipFile

APP = "Payload/Spotify.app"
TARGETS = Path("NativeDownloads/targets")


def executable_uuid(executable):
    header = executable.read(32)
    magic, cpu, _, _, count, size = struct.unpack_from("<6I", header)
    if magic != 0xFEEDFACF or cpu != 0x0100000C or size > 1024 * 1024:
        raise ValueError("Expected a thin arm64 Spotify executable.")
    commands = executable.read(size)
    if len(commands) != size or count > size // 8:
        raise ValueError("Invalid Spotify executable load commands.")

    cursor = 0
    uuid = None
    for _ in range(count):
        command, length = struct.unpack_from("<II", commands, cursor)
        if length < 8 or cursor + length > size:
            raise ValueError("Invalid Spotify executable load command.")
        if command == 0x1B and length == 24:  # LC_UUID
            uuid = commands[cursor + 8:cursor + 24].hex()
        elif command in (0x21, 0x2C) and length >= 20:  # LC_ENCRYPTION_INFO(_64)
            if struct.unpack_from("<I", commands, cursor + 16)[0]:
                raise ValueError("Spotify executable is encrypted. Use a decrypted Spotify IPA.")
        cursor += length
    if uuid is None or cursor != size:
        raise ValueError("Could not read the Spotify executable UUID.")
    return uuid


def inspect_ipa(path, require_ai):
    with ZipFile(path) as archive:
        members = archive.namelist()
        app_paths = (name.split("/", 2) for name in members)
        roots = {parts[1] for parts in app_paths
                 if len(parts) > 1 and parts[0] == "Payload" and parts[1].endswith(".app")}
        if roots != {"Spotify.app"}:
            raise ValueError("The IPA must contain a single Payload/Spotify.app.")
        for file in ("Info.plist", "Spotify"):
            if members.count(f"{APP}/{file}") != 1:
                raise ValueError(f"The IPA must contain exactly one Spotify.app/{file}.")
        info_file = archive.getinfo(f"{APP}/Info.plist")
        if info_file.file_size > 1024 * 1024:
            raise ValueError("Spotify Info.plist is too large.")
        info = plistlib.loads(archive.read(info_file))
        if (not isinstance(info, dict) or info.get("CFBundleIdentifier") != "com.spotify.client"
                or info.get("CFBundleExecutable") != "Spotify"):
            raise ValueError("The IPA does not contain the original Spotify app identifier and executable.")
        version = info.get("CFBundleShortVersionString")
        if not isinstance(version, str) or not re.fullmatch(r"[0-9]+(?:\.[0-9]+){1,3}", version):
            raise ValueError("Invalid Spotify version in Info.plist.")
        pixie = False
        profile_path = TARGETS / f"spotify-{version}.json"
        profile_exists = version in ("9.2.0", "9.2.2") and profile_path.is_file()
        if require_ai or profile_exists:
            with archive.open(f"{APP}/Spotify") as executable:
                uuid = executable_uuid(executable)
            if profile_exists:
                pixie = uuid == json.loads(profile_path.read_text())["uuid"]
        return version, pixie


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("ipa", type=Path)
    parser.add_argument("--require-ai", action="store_true")
    parser.add_argument("--github-env", type=Path)
    args = parser.parse_args()
    try:
        version, pixie = inspect_ipa(args.ipa, args.require_ai)
        if args.github_env:
            with args.github_env.open("a", encoding="utf-8") as output:
                output.write(f"SPOT_VERSION={version}\nUSE_PIXIE={str(pixie).lower()}\n")
        print(version)
    except (BadZipFile, OSError, ValueError, KeyError, struct.error, OverflowError) as error:
        parser.exit(1, f"Source IPA validation failed: {error}\n")


if __name__ == "__main__":
    main()
