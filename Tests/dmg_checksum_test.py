"""Exercise portable DMG checksums without signing or publishing anything."""

import hashlib
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

WRITER = Path(__file__).resolve().parents[1] / "scripts/write-dmg-checksum.sh"


def check_copy(original):
    manifest = original.with_name(original.name + ".sha256")
    digest = hashlib.sha256(original.read_bytes()).hexdigest()
    if manifest.read_text() != f"{digest}  {original.name}\n":
        raise AssertionError("Checksum must contain exactly the digest and DMG filename")
    with tempfile.TemporaryDirectory(prefix="DMG moved copy ") as folder:
        copy = Path(shutil.copyfile(original, Path(folder) / original.name))
        shutil.copyfile(manifest, copy.parent / manifest.name)

        def verify(label, expected):
            result = subprocess.run(
                ["shasum", "-a", "256", "-c", "--", manifest.name],
                cwd=folder, capture_output=True,
            )
            if (result.returncode == 0) != expected or not original.is_file():
                raise AssertionError(f"Unexpected checksum result for {label}")
            print(f"R26 {label} exit={result.returncode}")

        verify("intact", True)
        with copy.open("r+b") as stream:
            first = stream.read(1)[0]
            stream.seek(0)
            stream.write(bytes([first ^ 1]))
        verify("modified", False)
        copy.rename(copy.with_suffix(".moved"))
        verify("missing", False)


if __name__ == "__main__":
    if len(sys.argv) == 2:
        check_copy(Path(sys.argv[1]).resolve(strict=True))
    else:
        with tempfile.TemporaryDirectory(prefix="DMG source ") as source:
            for name in ("development sample.dmg", "release sample.dmg"):
                dmg = Path(source) / name
                dmg.write_bytes(b"fixture")
                subprocess.run([WRITER, dmg], check=True)
                check_copy(dmg)
