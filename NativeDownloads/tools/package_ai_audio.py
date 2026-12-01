"""Connect the HQ 4 audio module without version-specific Pixie patches."""

import argparse
import shutil
import struct
import subprocess
from copy import copy
from pathlib import Path
from tempfile import TemporaryDirectory
from zipfile import ZIP_DEFLATED, BadZipFile, ZipFile

from patch_imports import patch
from signing_metadata import sign_preserving_entitlements
from strip_stale_signature import strip_stale_signature


EXECUTABLE = "Payload/Spotify.app/Spotify"
PROBE = "Payload/Spotify.app/Frameworks/SpotifyAudioProbe.dylib"
SOURCE = Path("NativeDownloads/src")


def run(*command):
    subprocess.run(command, check=True)


def build_probe(work, probe):
    # Standalone builds use playback callbacks only, without Pixie diagnostics.
    diagnostics = work / "diagnostics.c"
    diagnostics.write_text(
        '#include "Diagnostics.h"\nbool SAPDiagnosticsEnabled(void) { return false; }\n',
        encoding="utf-8",
    )
    run(
        "xcrun", "--sdk", "iphoneos", "clang", "-dynamiclib",
        "-target", "arm64-apple-ios15.0", "-std=gnu11", "-O2", "-fvisibility=hidden",
        "-Werror=implicit-function-declaration", "-I", str(SOURCE / "Public"),
        str(SOURCE / "Diagnostics/AudioProbe.c"), str(diagnostics),
        "-framework", "AudioToolbox",
        "-Wl,-install_name,@rpath/SpotifyAudioProbe.dylib", "-o", str(probe),
    )
    run("codesign", "--force", "--sign", "-", "--timestamp=none", str(probe))
    run("codesign", "--verify", "--strict", str(probe))
    run("xcrun", "dyld_info", "-validate_only", str(probe))


def package(ipa):
    with TemporaryDirectory(prefix="eevee-ai-", dir=ipa.parent) as directory:
        work = Path(directory)
        executable = work / "Spotify"
        probe = work / "SpotifyAudioProbe.dylib"
        output = work / ipa.name
        with ZipFile(ipa) as original:
            if PROBE in original.namelist():
                raise ValueError("The IPA already contains an audio probe. Use a clean Spotify IPA.")
            native = original.read(EXECUTABLE)
            patched, manifest = patch(native)
            # Assembled IPAs may retain dead signature bytes that AltStore's ldid rejects.
            patched, _ = strip_stale_signature(patched)
            executable.write_bytes(patched)
            executable.chmod(0o755)
            sign_preserving_entitlements(executable, native, work / "entitlements.plist")
            run("xcrun", "dyld_info", "-validate_only", str(executable))
            imports = subprocess.check_output(
                ["xcrun", "dyld_info", "-imports", str(executable)], text=True
            ).splitlines()
            for symbol in {change["symbol"] for change in manifest["changes"]}:
                matches = [line for line in imports if symbol in line]
                if not matches or not all(probe.stem in line for line in matches):
                    raise ValueError(f"AudioToolbox import was not redirected: {symbol} ({matches!r})")

            build_probe(work, probe)
            with ZipFile(output, "x", compression=ZIP_DEFLATED) as result:
                result.comment = original.comment
                for member in original.infolist():
                    entry = copy(member)
                    if member.filename == EXECUTABLE:
                        with executable.open("rb") as source, result.open(entry, "w") as target:
                            shutil.copyfileobj(source, target)
                    else:
                        with original.open(member) as source, result.open(entry, "w") as target:
                            shutil.copyfileobj(source, target)
                result.write(probe, PROBE)
        with ZipFile(output) as packaged:
            corrupt = packaged.testzip()
            if corrupt:
                raise ValueError(f"Packaged IPA contains an invalid entry: {corrupt}")
        output.replace(ipa)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("ipa", type=Path)
    args = parser.parse_args()
    try:
        package(args.ipa)
    except (BadZipFile, KeyError, OSError, ValueError, struct.error, subprocess.CalledProcessError) as error:
        parser.exit(1, f"Standalone AI audio could not be packaged: {error}\n")
