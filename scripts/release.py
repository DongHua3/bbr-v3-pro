#!/usr/bin/env python3
"""Read-only release checks and per-architecture baseline selection for Actions."""
import argparse
import hashlib
import json
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile

ARCHES = {"x86_64": ("amd64", "x86-64.config"), "arm64": ("arm64", "arm64.config")}
VERSION = r"\d+\.\d+\.\d+"


def digest(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def split_tag(tag):
    match = re.fullmatch(rf"(x86_64|arm64)-({VERSION})", tag)
    if not match:
        raise ValueError(f"invalid tag {tag}")
    return match.groups()


def package_names(tag, names):
    arch, version = split_tag(tag)
    result = []
    for kind in ("image", "headers"):
        prefix = f"linux-{kind}-"
        files = [n for n in names if n.startswith(prefix) and n.endswith(".deb")
                 and not re.search(r"-(?:dbg|dbgsym)_", n)]
        if len(files) != 1 or not re.fullmatch(
                rf"{prefix}{re.escape(version)}-bbrv3_{re.escape(version)}-[0-9]+_{ARCHES[arch][0]}\.deb", files[0]):
            raise ValueError(f"{tag}: missing, ambiguous or incompatible {kind}")
        result.append(files[0])
    if result[0].split("_", 1)[1] != result[1].split("_", 1)[1]:
        raise ValueError(f"{tag}: mixed package versions")
    return result


def verify(directory, tag, *, candidate=False):
    arch, version = split_tag(tag)
    packages = package_names(tag, [p.name for p in directory.iterdir()])
    sums = {}
    for line in (directory / "SHA256SUMS").read_text().splitlines():
        match = re.fullmatch(r"([0-9a-f]{64}) [ *]([A-Za-z0-9][A-Za-z0-9_.+-]*)", line)
        if not match or match[2] in sums:
            raise ValueError("invalid or duplicate checksum")
        sums[match[2]] = match[1]
    required = set(packages)
    # Older releases did not include a config digest.
    if f"{tag}.config" in sums:
        required.add(f"{tag}.config")
    if candidate:
        required.update([f"{tag}.config", "build-info.txt"])
        if set(sums) != required or {p.name for p in directory.iterdir()} != required | {"SHA256SUMS"}:
            raise ValueError(f"{tag}: unexpected asset set")
    for name in required:
        path = directory / name
        if path.is_symlink() or not path.is_file() or not path.stat().st_size or sums.get(name) != digest(path):
            raise ValueError(f"{tag}: missing or corrupt {name}")
    for name in packages:
        fields = [subprocess.check_output(["dpkg-deb", "-f", directory / name, field], text=True).strip()
                  for field in ("Package", "Version", "Architecture")]
        if "_".join(fields) + ".deb" != name:
            raise ValueError(f"{tag}: metadata mismatch for {name}")
    if candidate:
        if config_version(directory / f"{tag}.config", arch) != version:
            raise ValueError(f"{tag}: config mismatch")
        info = dict(line.split("=", 1) for line in (directory / "build-info.txt").read_text().splitlines())
        if info["ARCH"] != arch or info["KERNEL_VERSION"] != version or info["COMPILED"] != "1":
            raise ValueError(f"{tag}: no matching build record")
        return info


def eligible(info, commit):
    return (info.get("KERNEL_COMMIT") == commit and re.fullmatch("[0-9a-f]{40}", commit) is not None
            and info.get("PATCH_SERIES_MATCH") == "1" and info.get("PATCH_EXACT") == "1"
            and info.get("PATCH_APPLIED_WITH_FUZZ") == "0")


def remote(tag, expected=None):
    split_tag(tag)
    api = subprocess.run(["gh", "api", "repos/{owner}/{repo}/releases/tags/" + tag],
                         text=True, capture_output=True)
    if api.returncode:
        if "(HTTP 404)" in api.stderr and expected is None:
            return 3
        raise ValueError(f"could not inspect {tag}")
    data = json.loads(api.stdout)
    if data["tag_name"] != tag or data["draft"] or data["prerelease"]:
        raise ValueError(f"not a published release: {tag}")
    names = [a["name"] for a in data["assets"]]
    if len(set(names)) != len(names) or not all(re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9_.+-]*", n) for n in names):
        raise ValueError(f"{tag}: invalid asset names")
    wanted = package_names(tag, names) + ["SHA256SUMS", tag + ".config"]
    if expected or "build-info.txt" in names:
        wanted.append("build-info.txt")
    if any(names.count(name) != 1 for name in wanted):
        raise ValueError(f"{tag}: incomplete release")
    with tempfile.TemporaryDirectory() as tmp:
        args = ["gh", "release", "download", tag, "--dir", tmp]
        for name in wanted:
            args += ["--pattern", name]
        subprocess.run(args, check=True)
        strict = "build-info.txt" in wanted or "build-info.txt" in (Path(tmp) / "SHA256SUMS").read_text()
        verify(Path(tmp), tag, candidate=strict)
        if config_version(Path(tmp) / f"{tag}.config", tag.split("-")[0]) != tag.split("-")[1]:
            raise ValueError(f"{tag}: wrong configuration version")
        if expected and any(digest(Path(tmp) / n) != digest(expected / n) for n in wanted):
            raise ValueError(f"{tag}: uploaded assets differ from the build")
    return 0


def config_version(path, arch):
    match = re.search(rf"^# Linux/{arch} ({VERSION}) Kernel Configuration$", path.read_text(), re.M)
    return match[1] if match else None


def update(directory, markers, version, target):
    for arch, (_, filename) in ARCHES.items():
        tag = f"{arch}-{version}"
        config = directory / f"candidate-{tag}" / f"{tag}.config"
        marker = markers / f"{arch}-standard"
        baseline = target / filename
        if not all(p.is_file() and not p.is_symlink() for p in (config, marker, baseline)):
            continue
        if marker.read_text().strip() != digest(config) or config_version(config, arch) != version:
            continue
        previous = config_version(baseline, arch)
        if not previous or tuple(map(int, version.split("."))) < tuple(map(int, previous.split("."))):
            continue
        shutil.copyfile(config, baseline)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("operation", choices=["remote", "gate", "baseline"])
    parser.add_argument("version")
    parser.add_argument("--commit")
    parser.add_argument("--expected", type=Path)
    args = parser.parse_args()
    if args.operation == "remote":
        return remote(args.version, args.expected)
    if not re.fullmatch(VERSION, args.version):
        raise ValueError("invalid version")
    if args.operation == "baseline":
        update(Path("artifacts"), Path("publish-markers"), args.version, Path.cwd())
    else:
        records = []
        for arch in ARCHES:
            tag = f"{arch}-{args.version}"
            info = verify(Path("artifacts") / f"candidate-{tag}", tag, candidate=True)
            records.append(info)
        for field in ("PATCH_SHA256", "PROJECT_COMMIT"):
            values = {info[field] for info in records}
            if len(values) != 1 or not re.fullmatch("[0-9a-f]{64}" if field == "PATCH_SHA256"
                                                    else "[0-9a-f]{40}", values.pop()):
                raise ValueError(f"inconsistent or missing {field}")
        allowed = all(eligible(info, args.commit or "") for info in records)
        print("eligible=" + str(allowed).lower())
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (ValueError, OSError, KeyError, subprocess.CalledProcessError) as error:
        sys.exit(f"Release verification failed: {error}")
