#!/usr/bin/env python3
"""Publish an app's changes against a retained Google Drive full release."""

import argparse
import filecmp
import importlib.util
import json
from pathlib import Path
import shutil
import stat
import subprocess
import sys
import tempfile


spec = importlib.util.spec_from_file_location("local_app", Path(__file__).with_name("local-app.py"))
local_app = importlib.util.module_from_spec(spec)
spec.loader.exec_module(local_app)


def changes_between(baseline, target):
    removed = []
    replaced = []

    def walk(relative):
        before = {path.name: path for path in (baseline / relative).iterdir()}
        after = {path.name: path for path in (target / relative).iterdir()}
        for name in sorted((before.keys() | after.keys()) - {".DS_Store"}):
            item = (relative / name).as_posix()
            old, new = before.get(name), after.get(name)
            if new is None:
                removed.append(item)
                continue
            mode = new.lstat().st_mode
            if old is None or old.lstat().st_mode != mode:
                replaced.append(item)
            elif stat.S_ISDIR(mode):
                walk(relative / name)
            elif stat.S_ISLNK(mode):
                if old.readlink() != new.readlink():
                    replaced.append(item)
            elif not filecmp.cmp(old, new, shallow=False):
                replaced.append(item)

    walk(Path("Contents"))
    return removed, replaced


def copy_changes(app, payload, paths):
    for name in paths:
        source = app / name
        destination = payload / name
        destination.parent.mkdir(parents=True, exist_ok=True)
        if not source.is_symlink() and source.is_dir():
            shutil.copytree(source, destination, symlinks=True)
        else:
            shutil.copy2(source, destination, follow_symlinks=False)


def read_manifest(path):
    data = json.loads(path.read_text(encoding="utf-8"))
    if data.get("app") != local_app.BUNDLE_ID or data.get("format") != 1:
        raise local_app.AppError("发布清单的应用标识或格式不符。")
    return data


def verify_install(work, baseline_app, target_app, archive, baseline_build, target_build):
    request = work / "verify-update.json"
    request.write_text(json.dumps({
        "mode": "delta",
        "build": target_build,
        "target": str(baseline_app),
        "zip": str(archive),
        "backupDir": str(work / "verify-backup"),
        "statusPath": str(work / "verify-status.json"),
        "baseline": {"build": baseline_build, "cache": str(work / "verify-base" / "WorkFollow.app")},
    }), encoding="utf-8")
    helper = target_app / "Contents/MacOS/workfollowctl"
    subprocess.run([str(helper), "apply-update", "--request", str(request), "--no-launch"], check=True)
    local_app.validate(baseline_app)
    if changes_between(baseline_app, target_app) != ([], []):
        raise local_app.AppError("差量还原后的应用内容与目标构建不一致。")


def package(app, baseline_dir, compatibility_manifest, output, notes):
    info = local_app.validate(app)
    build = int(info["CFBundleVersion"])
    version = info["CFBundleShortVersionString"]
    baseline = read_manifest(baseline_dir / "manifest.json")
    compatibility = read_manifest(compatibility_manifest)
    if not baseline["build"] <= compatibility["build"] < build:
        raise local_app.AppError("差量目标构建号须高于基线和兼容版。")
    baseline_package = baseline["packages"]["full"]
    archive = baseline_dir / baseline_package["file"]
    if archive.parent != baseline_dir or local_app.describe_package(archive) != baseline_package:
        raise local_app.AppError("基线清单与全量包不一致。")

    output.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix=".workfollow-delta-", dir=output) as directory:
        work = Path(directory)
        unpacked = work / "base"
        subprocess.run(["/usr/bin/ditto", "-x", "-k", str(archive), str(unpacked)], check=True)
        baseline_app = unpacked / "WorkFollow.app"
        base_info = local_app.validate(baseline_app)
        channel = info.get("WorkFollowUpdateDriveFolderURL")
        if int(base_info["CFBundleVersion"]) != baseline["build"]:
            raise local_app.AppError("基线应用构建号与清单不一致。")
        if not channel or channel != base_info.get("WorkFollowUpdateDriveFolderURL") or not info.get("WorkFollowUpdateDriveAPIKey"):
            raise local_app.AppError("目标应用的 Google Drive 更新配置与基线不符。")

        removed, replaced = changes_between(baseline_app, app)
        staging = work / "patch"
        payload = staging / "payload"
        payload.mkdir(parents=True)
        copy_changes(app, payload, replaced)
        (staging / "delta.json").write_text(json.dumps({
            "baselineBuild": baseline["build"], "build": build, "removed": removed, "replaced": replaced,
        }, ensure_ascii=False), encoding="utf-8")
        patch = work / f"WorkFollow-{version}-{build}-from-{baseline['build']}-delta.zip"
        local_app.zip_hot(staging, patch)
        verify_install(work, baseline_app, app, patch, baseline["build"], build)

        compatibility["cloudDelta"] = {
            "version": version, "build": build, "notes": notes,
            "baseline": {"build": baseline["build"], "package": baseline_package},
            "package": local_app.describe_package(patch),
        }
        manifest = work / "manifest.json"
        manifest.write_text(json.dumps(compatibility, ensure_ascii=False, indent=2), encoding="utf-8")
        published = output / patch.name
        patch.replace(published)
        manifest.replace(output / manifest.name)
    return published


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", required=True, type=Path, help="目标版本已签名的 WorkFollow.app")
    parser.add_argument("--baseline-dir", required=True, type=Path, help="保存全量基线和原始清单的目录")
    parser.add_argument("--compatibility-manifest", required=True, type=Path, help="当前云端清单或固定的兼容版清单")
    parser.add_argument("--output-dir", required=True, type=Path, help="差量 ZIP 和新清单的输出目录")
    parser.add_argument("--notes", default="常规更新。")
    args = parser.parse_args()
    try:
        archive = package(args.app.resolve(), args.baseline_dir.resolve(), args.compatibility_manifest.resolve(),
                          args.output_dir.resolve(), args.notes)
        print(f"差量包 {archive}（{archive.stat().st_size / 1_000_000:.1f} MB）")
        print(f"清单 {archive.parent / 'manifest.json'}")
        print("已用真实更新执行器验证还原后的应用内容和签名。")
        return 0
    except (local_app.AppError, OSError, ValueError, KeyError, subprocess.SubprocessError) as error:
        print(str(error), file=sys.stderr)
        return 1


if __name__ == "__main__":
    sys.exit(main())
