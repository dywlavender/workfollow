#!/usr/bin/env python3
"""Build the offline TipTap editor and Markdown viewer for WorkFollow."""
import argparse
import json
import os
from pathlib import Path
import shutil
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1] / "WorkFollow/Resources"
TIPTAP = ROOT / "tiptap-web"
VIEWER = ROOT / "markdown-viewer"


def ensure_packages(web, node):
    manifest = json.loads((web / "package.json").read_text(encoding="utf-8"))
    dependencies = manifest["dependencies"] | manifest["devDependencies"]
    if any(not (web / "node_modules" / name / "package.json").is_file() for name in dependencies):
        npm = shutil.which("npm") or str(Path(node).parent / "npm")
        environment = dict(os.environ, PATH=str(Path(node).parent) + os.pathsep + os.environ.get("PATH", ""))
        subprocess.run([npm, "ci", "--no-audit", "--no-fund", "--ignore-scripts", "--cache", str(web / ".npm-cache")],
                       cwd=web, env=environment, check=True)


def build(app):
    node = shutil.which("node") or next(
        (str(path) for path in (Path("/opt/homebrew/bin/node"), Path("/usr/local/bin/node")) if path.is_file()),
        None,
    )
    if not node:
        raise RuntimeError("构建离线编辑器需要本机 Node。")
    ensure_packages(VIEWER, node)
    ensure_packages(TIPTAP, node)
    resources = app / "Contents/Resources"
    for web, subdirectory in [(TIPTAP, "TipTapNotesRuntime"), (VIEWER, "MarkdownViewerRuntime")]:
        with tempfile.TemporaryDirectory(prefix="workfollow-editor-runtime-") as output:
            subprocess.run([node, str(web / "build.mjs"), output], cwd=web, check=True)
            shutil.copytree(output, resources / subdirectory, dirs_exist_ok=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", type=Path, required=True)
    build(parser.parse_args().app)
