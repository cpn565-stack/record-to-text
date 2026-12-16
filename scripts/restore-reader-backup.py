#!/usr/bin/env python3
"""Verify a Schema-Backup (or legacy Before-Reader-v1 / Before-Astra-v2) backup and optionally restore while stopped."""
import argparse
import ctypes
import hashlib
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tempfile

TOP = {"job-journal.json", "job-journal.previous.json", "settings.json",
       "glossaries.json", "job-ledger.json", "recent-jobs.json"}
SUBTREES = {"Publication-Receipts", "Temp-Recovery"}
SUPPORTED_GENERATIONS = {"Schema-Backup", "Before-Astra-v2", "Before-Reader-v1"}


def check_fields(value, generation="Schema-Backup"):
    services = {"googleAIStudio", "vertexAI", "localQwen"}
    if generation in {"Schema-Backup", "Before-Astra-v2"}:
        services.add("openAI")
    if isinstance(value, dict):
        for k, v in value.items():
            if k in {"googleAIStudioAPIKey", "openAIKey", "openAIAPIKey", "access_token"}:
                raise ValueError("Credential in backup")
            if k == "backendType" and v not in services:
                raise ValueError("Incompatible service in backup")
            if generation == "Before-Astra-v2" and k in {"astraProfile", "astraRequestDigest", "astraPrior", "astraCandidates", "astraIntervals", "termSources"}:
                raise ValueError("Backup already contains newer transcription state")
            if generation == "Before-Astra-v2" and k == "openAI" and isinstance(v, dict):
                if v.get("mode") not in {"gpt-transcribe", "gpt-6.3-astra"} or "references" in v:
                    raise ValueError("Incompatible OpenAI mode in backup")
            check_fields(v, generation)
    elif isinstance(value, list):
        for item in value:
            check_fields(item, generation)


def load_regular(path):
    if path.is_symlink() or not path.is_file():
        raise ValueError("Missing or unsafe file")
    return path.read_bytes()


def verify(backup, target=None, *, expected_generation=None):
    if backup.is_symlink() or not backup.is_dir():
        raise ValueError("Missing or unsafe backup directory")
    info = json.loads(load_regular(backup / "backup-index.json"))
    generation = info.get("generation", "Before-Reader-v1")
    if generation not in SUPPORTED_GENERATIONS:
        raise ValueError("Unsupported backup generation")
    if expected_generation is not None and generation != expected_generation:
        raise ValueError("Backup belongs to a different upgrade")
    files = info["files"]
    if (info["version"] != 1 or info["incomplete"] is not False
            or not isinstance(files, dict) or not TOP.intersection(files)):
        raise ValueError("Incomplete or unsupported backup")
    for key, digest in files.items():
        part = Path(key)
        if (part.is_absolute() or ".." in part.parts or not part.parts
                or (key not in TOP and (part.parts[0] not in SUBTREES or part.suffix not in {".json", ".txt"}))):
            raise ValueError("Unexpected file in backup index")
        src = backup / part
        if src.resolve(strict=True) != src:
            raise ValueError("Symbolic link in backup")
        data = load_regular(src)
        if hashlib.sha256(data).hexdigest() != digest:
            raise ValueError("Checksum mismatch")
        if part.suffix == ".json":
            check_fields(json.loads(data), generation)
        if target is not None:
            dest = target / part
            dest.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
            with dest.open("xb") as handle:
                handle.write(data)
                handle.flush()
                os.fsync(handle.fileno())
    return len(files)


def resolve_backup_directory(root: Path, args: argparse.Namespace) -> tuple[Path, str]:
    if args.backup:
        name = args.backup
        if name not in SUPPORTED_GENERATIONS:
            raise ValueError("Unsupported backup directory name")
        return root / name, name
    if args.before_astra:
        return root / "Before-Astra-v2", "Before-Astra-v2"
    schema_backup = root / "Schema-Backup"
    if schema_backup.exists():
        return schema_backup, "Schema-Backup"
    legacy_reader = root / "Before-Reader-v1"
    if legacy_reader.exists():
        return legacy_reader, "Before-Reader-v1"
    return schema_backup, "Schema-Backup"


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--root", type=Path, required=True, help="Explicit absolute Application Support root")
    parser.add_argument("--backup", type=str, default=None, help="Explicit backup folder name (Schema-Backup, Before-Astra-v2, Before-Reader-v1)")
    parser.add_argument("--before-astra", action="store_true", help="Use the legacy Before-Astra-v2 backup directory")
    parser.add_argument("--restore", action="store_true", help="Swap after verifying, only with the app closed")
    args = parser.parse_args()
    if not args.root.is_absolute() or args.root.is_symlink():
        raise ValueError("Use an absolute directory without symlinks")
    root = args.root.resolve(strict=True)
    if root == Path("/") or root == Path.home() or not root.is_dir() or root.stat().st_uid != os.getuid():
        raise ValueError("Invalid support directory")
    os.umask(0o077)
    backup, expected_generation = resolve_backup_directory(root, args)
    print("Verified files:", verify(backup, expected_generation=expected_generation))
    if not args.restore:
        print("Dry run. No files changed.")
        return
    if sys.platform != "darwin" or subprocess.run(
            ["/usr/bin/pgrep", "-x", "record-to-text"], stdout=subprocess.DEVNULL).returncode != 1:
        raise ValueError("Quit the app on macOS before restoring")
    stage = Path(tempfile.mkdtemp(prefix=root.name + ".after-reader-", dir=root.parent))
    try:
        verify(backup, stage, expected_generation=expected_generation)
        # Preserve the complete newer directory tree under the unique sibling name.
        swap = ctypes.CDLL(None, use_errno=True).renamex_np
        swap.argtypes = (ctypes.c_char_p, ctypes.c_char_p, ctypes.c_uint)
        if swap(os.fsencode(stage), os.fsencode(root), 0x2):  # RENAME_SWAP
            raise OSError(ctypes.get_errno(), "Atomic swap failed")
    except Exception:
        shutil.rmtree(stage)
        raise
    print("Newer state and all non-metadata files preserved at", stage)


if __name__ == "__main__":
    try:
        main()
    except (ValueError, KeyError, OSError, TypeError) as error:
        sys.exit("Restore stopped. " + str(error))
