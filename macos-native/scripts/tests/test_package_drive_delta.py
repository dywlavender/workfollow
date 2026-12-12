import importlib.util
from pathlib import Path
import tempfile
import unittest


spec = importlib.util.spec_from_file_location(
    "package_drive_delta", Path(__file__).resolve().parents[1] / "package-drive-delta.py"
)
publisher = importlib.util.module_from_spec(spec)
spec.loader.exec_module(publisher)


class DriveDeltaTests(unittest.TestCase):
    def test_only_changed_files_are_copied_and_removed_directory_is_listed_once(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            baseline = root / "baseline"
            target = root / "target"
            for app in (baseline, target):
                resources = app / "Contents/Resources"
                resources.mkdir(parents=True)
                (resources / "unchanged.txt").write_text("保持原样")
            (baseline / "Contents/Resources/updated.txt").write_text("旧")
            (target / "Contents/Resources/updated.txt").write_text("新")
            (baseline / "Contents/Resources/old").mkdir()
            (baseline / "Contents/Resources/old/unused.txt").touch()
            (target / "Contents/Resources/link").symlink_to("updated.txt")

            removed, replaced = publisher.changes_between(baseline, target)
            self.assertEqual(removed, ["Contents/Resources/old"])
            self.assertEqual(replaced, ["Contents/Resources/link", "Contents/Resources/updated.txt"])

            payload = root / "payload"
            publisher.copy_changes(target, payload, replaced)
            self.assertEqual((payload / "Contents/Resources/updated.txt").read_text(), "新")
            self.assertEqual((payload / "Contents/Resources/link").readlink(), Path("updated.txt"))
            self.assertFalse((payload / "Contents/Resources/unchanged.txt").exists())

    def test_delta_is_relative_to_fixed_baseline_when_a_file_reverts(self):
        with tempfile.TemporaryDirectory() as directory:
            root = Path(directory)
            builds = [root / name for name in ("baseline", "intermediate", "target")]
            for app, text in zip(builds, ("初始内容", "中间改动", "初始内容")):
                (app / "Contents").mkdir(parents=True)
                (app / "Contents/keep.txt").write_text(text)
            self.assertEqual(publisher.changes_between(builds[0], builds[2]), ([], []))
            self.assertEqual(publisher.changes_between(builds[1], builds[2]),
                             ([], ["Contents/keep.txt"]))
