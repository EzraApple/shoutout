#!/usr/bin/env python3
"""Verify, stage, and fetch the frozen Mini cleanup assets."""

import argparse
import hashlib
import pathlib
import shutil
import sys
import tempfile
import urllib.request
import zipfile


PACKAGE_NAME = "ettin17m-multi-fp16.mlpackage"
HEAD_NAME = "head_and_crf.json"
TOKENIZER_NAME = "tokenizer/tokenizer.json"
TOKENIZER_CONFIG_NAME = "tokenizer/tokenizer_config.json"

PACKAGE_SHA256 = "abb792ec250f375725f2b9a5fa5c805b566837ce37edcea6f86d37d60aeee47a"
HEAD_SHA256 = "9795ac969f649e77c4883bbfc09a3ca49e5c71cdb877c89e18c9b73a7b2231b1"
TOKENIZER_SHA256 = "6c8aaa9a542084f2457eab775d4eeb51f92a70c0fd9de28d5edb0ddec3c08d30"
TOKENIZER_CONFIG_SHA256 = "2966a59b9e9cf122279aec1249e22e5bc7ad8430c754e95031b13fd128d4e560"

ARCHIVE_URL = "https://downloads.shoutout.sh/models/ettin-17m-crf-2026-11-21-4a0ee0e511d4.zip"
ARCHIVE_SHA256 = "4a0ee0e511d478cfd47bdba5a442cc9054c9ca9c83ce0e37f575e25a979281fb"

EXPECTED_FILES = (
    (HEAD_NAME, HEAD_SHA256),
    (TOKENIZER_NAME, TOKENIZER_SHA256),
    (TOKENIZER_CONFIG_NAME, TOKENIZER_CONFIG_SHA256),
)


def file_sha256(path: pathlib.Path) -> str:
    digest = hashlib.sha256()
    with path.open("rb") as source:
        for chunk in iter(lambda: source.read(1_048_576), b""):
            digest.update(chunk)
    return digest.hexdigest()


def package_sha256(root: pathlib.Path) -> str:
    digest = hashlib.sha256()
    for path in sorted(root.rglob("*")):
        if path.is_symlink():
            raise ValueError(f"Mini package contains a symlink: {path}")
        if path.is_dir():
            continue
        if not path.is_file():
            raise ValueError(f"Mini package contains an unsupported entry: {path}")
        digest.update(path.relative_to(root).as_posix().encode())
        with path.open("rb") as source:
            for chunk in iter(lambda: source.read(1_048_576), b""):
                digest.update(chunk)
    return digest.hexdigest()


def verify(root: pathlib.Path) -> None:
    if not root.is_absolute() or not root.is_dir() or root.is_symlink():
        raise ValueError("Mini asset directory must be an absolute, non-symlink directory")
    package = root / PACKAGE_NAME
    if package.is_symlink() or not package.is_dir():
        raise ValueError("Frozen Mini model package is missing or is a symlink")
    tokenizer_dir = root / "tokenizer"
    if tokenizer_dir.is_symlink() or not tokenizer_dir.is_dir():
        raise ValueError("Frozen Mini tokenizer directory is missing or is a symlink")
    for relative_name, expected_sha in EXPECTED_FILES:
        path = root / relative_name
        if path.is_symlink() or not path.is_file():
            raise ValueError(f"Frozen Mini asset is missing or is a symlink: {relative_name}")
        if file_sha256(path) != expected_sha:
            raise ValueError(f"Mini asset hash differs from the frozen model: {relative_name}")
    if package_sha256(package) != PACKAGE_SHA256:
        raise ValueError("Mini package hash differs from the frozen model")


def stage(source: pathlib.Path, destination: pathlib.Path) -> None:
    verify(source)
    if not destination.is_absolute() or destination.exists() or destination.is_symlink():
        raise ValueError("Mini asset destination must be a new absolute directory")
    if not destination.parent.is_dir() or destination.parent.is_symlink():
        raise ValueError("Mini asset destination parent is missing or is a symlink")
    with tempfile.TemporaryDirectory(prefix=".mini-assets-", dir=destination.parent) as temporary:
        staged = pathlib.Path(temporary)
        shutil.copytree(source / PACKAGE_NAME, staged / PACKAGE_NAME)
        (staged / "tokenizer").mkdir()
        for relative_name, _ in EXPECTED_FILES:
            shutil.copy2(source / relative_name, staged / relative_name)
        verify(staged)
        staged.rename(destination)


def fetch(destination: pathlib.Path) -> None:
    if not destination.is_absolute() or destination.is_symlink():
        raise ValueError("Mini asset destination must be an absolute, non-symlink directory")
    if destination.exists():
        verify(destination)
        return
    destination.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix=".mini-download-", dir=destination.parent) as temporary:
        root = pathlib.Path(temporary)
        archive = root / "model.zip"
        request = urllib.request.Request(ARCHIVE_URL, headers={"User-Agent": "ShoutOut-release-tools/1.0"})
        with urllib.request.urlopen(request, timeout=120) as response, archive.open("wb") as output:
            shutil.copyfileobj(response, output)
        if file_sha256(archive) != ARCHIVE_SHA256:
            raise ValueError("Mini download hash differs from the frozen archive")
        extracted = root / "extracted"
        extracted.mkdir()
        with zipfile.ZipFile(archive) as source:
            for entry in source.infolist():
                path = pathlib.PurePosixPath(entry.filename)
                if path.is_absolute() or ".." in path.parts:
                    raise ValueError("Mini archive contains an invalid path")
                if path.parts[0] not in (PACKAGE_NAME, HEAD_NAME, "tokenizer", "MiniCleanupNotices"):
                    raise ValueError("Mini archive contains an unexpected asset")
            source.extractall(extracted)
        stage(extracted, destination)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("command", choices=("verify", "stage", "fetch"))
    parser.add_argument("source", type=pathlib.Path)
    parser.add_argument("destination", type=pathlib.Path, nargs="?")
    args = parser.parse_args()
    if args.command == "fetch":
        if args.destination is not None:
            parser.error("fetch accepts only a destination directory")
        fetch(args.source)
    elif args.command == "stage":
        if args.destination is None:
            parser.error("stage requires a destination directory")
        stage(args.source, args.destination)
    else:
        if args.destination is not None:
            parser.error("verify does not accept a destination")
        verify(args.source)


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError) as error:
        print(f"Mini asset check failed: {error}", file=sys.stderr)
        sys.exit(1)
