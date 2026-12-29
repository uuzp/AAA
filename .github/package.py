"""Package a native build and exercise the extracted binary without using a real library."""
import json
import os
import platform
import re
import subprocess
import tarfile
import tempfile
import zipfile
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
SYSTEM = {"Darwin": "macos", "Linux": "linux", "Windows": "windows"}[platform.system()]
CPU = {"arm64": "aarch64", "amd64": "x86_64"}.get(platform.machine().lower(), platform.machine().lower())
EXE = "aaa.exe" if SYSTEM == "windows" else "aaa"


def run(binary, *args):
    result = subprocess.run([binary, *args], cwd=binary.parent, capture_output=True, timeout=30)
    if result.returncode:
        raise RuntimeError(result.stderr.decode("utf-8", "replace"))
    return result.stdout.decode("utf-8").strip()


def smoke_test(folder, version):
    binary = folder / EXE
    if run(binary, "--version") != version:
        raise RuntimeError("Packaged executable does not match the build")
    (folder / "config.toml").write_bytes((folder / "config.example.toml").read_bytes())
    source = folder / "input" / "Demo" / "E01.mkv"
    source.parent.mkdir(parents=True)
    source.write_bytes(b"test episode")
    cache = folder / "cache" / "cache.json"
    cache.parent.mkdir()
    fixture = {
        "version": 2,
        "work_items": {"Demo": {
            "source_rel": "Demo", "target_rel": "Demo", "search_term": "Demo",
            "bangumi_season_id": 42, "bangumi_season_name": "Show", "use_cn": True,
        }},
        "seasons": {"42": {
            "bangumi_season_id": 42, "bangumi_season_name": "Show", "use_cn": True,
            "total_bangumi_episodes": 1,
            "episodes": {"E1": {"bangumi_sort": 1, "bangumi_name": "Pilot"}},
        }},
    }
    original = json.dumps(fixture).encode()
    cache.write_bytes(original)
    run(binary, "--offline", "--export-overrides", "rules.json")
    output = folder / "anime" / "Show" / "E1 - Pilot.mkv"
    if (folder / "anime").exists() or not (folder / "rules.json").is_file():
        raise RuntimeError("Expected only an exported preview")
    run(binary, "--offline", "--overrides", "rules.json")
    if not output.samefile(source) or output.read_bytes() != b"test episode":
        raise RuntimeError("Expected a hard link to the original")
    output.unlink()
    output.write_bytes(b"existing file")
    run(binary, "--offline")
    if output.read_bytes() != b"existing file" or source.read_bytes() != b"test episode" or cache.read_bytes() != original:
        raise RuntimeError("Rerun changed an existing file, source or offline cache")


def package():
    binary = ROOT / "zig-out" / "bin" / EXE
    version = run(binary, "--version")
    if not re.fullmatch(r"AAA \d+\.\d+\.\d+", version):
        raise RuntimeError(f"Invalid version {version!r}")
    tag = "v" + version.split()[1]
    if os.environ.get("GITHUB_REF_TYPE") == "tag" and os.environ["GITHUB_REF_NAME"] != tag:
        raise RuntimeError(f"Tag does not match {version}")
    files = [binary, ROOT / "config.example.toml", ROOT / "overrides.example.json",
             ROOT / "README.md", ROOT / "README.en.md"]
    out = ROOT / "dist"
    out.mkdir(exist_ok=True)
    stem = f"aaa-{tag}-{SYSTEM}-{CPU}"
    with tempfile.TemporaryDirectory(prefix="AAA smoke ") as tmp:
        if SYSTEM == "windows":
            files.append(ROOT / "启动控制台.cmd")
            archive = out / (stem + ".zip")
            with zipfile.ZipFile(archive, "w", compression=zipfile.ZIP_DEFLATED) as z:
                for file in files:
                    z.write(file, file.name)
            with zipfile.ZipFile(archive) as z:
                z.extractall(tmp)
        else:
            archive = out / (stem + ".tar.gz")
            with tarfile.open(archive, "w:gz") as tar:
                for file in files:
                    tar.add(file, arcname=file.name, recursive=False)
            with tarfile.open(archive) as tar:
                tar.extractall(tmp, filter="data")
        smoke_test(Path(tmp), version)
    print(f"{archive.name}: version, preview, rules, hard link, rerun and cache checks passed")


if __name__ == "__main__":
    package()
