"""Installer regression tests. No Finder, user apps or system registrations are touched."""
from contextlib import ExitStack, redirect_stderr, redirect_stdout
from io import StringIO
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Scripts"))
import install as installer


class InstallerTests(unittest.TestCase):
    def setUp(self):
        # Expected error messages from simulated failed upgrades stay out of the build log.
        capture = ExitStack()
        self.addCleanup(capture.close)
        capture.enter_context(redirect_stderr(StringIO()))
        capture.enter_context(redirect_stdout(StringIO()))
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        root = Path(folder.name)
        self.app = root / "Applications/RightClickPro.app"
        self.source = root / "Desktop/RightClickPro.app"
        self.staged = root / "stage/RightClickPro.app"
        self.held = root / "held"
        for path, version in [(self.source, "new"), (self.staged, "new"), (self.app, "old")]:
            path.mkdir(parents=True)
            (path / "version").write_text(version)
        self.replace("APP", self.app)
        self.replace("SOURCE", self.source)
        self.replace("ROOT", root)
        self.run_command = self.replace("output", return_value="")
        self.quit = self.replace("quit_normally")
        self.replace("pids", return_value=["11"])
        self.replace("stop_extension")
        self.replace("unregister_project_copies")

    def replace(self, name, *args, **kwargs):
        mock = patch.object(installer, name, *args, **kwargs)
        self.addCleanup(mock.stop)
        return mock.start()

    def test_upgrade_exchanges_bundles_before_launch(self):
        def check():
            self.assertFalse(self.source.exists())
            self.assertEqual((self.app / "version").read_text(), "new")
            self.assertEqual((self.staged / "version").read_text(), "old")

        self.replace("activate", side_effect=check)
        installer.replace(self.staged, self.held, True)
        self.assertTrue(self.held.exists())

    def test_failed_verification_restores_old_app_and_source(self):
        launch = self.replace("activate", side_effect=[RuntimeError("wrong path"), None])
        with self.assertRaisesRegex(RuntimeError, "wrong path"):
            installer.replace(self.staged, self.held, True)
        self.assertEqual(launch.call_count, 2)
        self.assertEqual((self.app / "version").read_text(), "old")
        self.assertEqual((self.source / "version").read_text(), "new")

    def test_install_failure_without_previous_app(self):
        self.app.rename(self.app.parent / "other")
        self.replace("activate", side_effect=RuntimeError("registration failure"))
        with self.assertRaisesRegex(RuntimeError, "registration failure"):
            installer.replace(self.staged, self.held, False)
        self.assertFalse(self.app.exists())
        self.assertTrue(self.source.exists())

    def test_quit_refused_preserves_both_bundles(self):
        self.quit.side_effect = RuntimeError("recording")
        with self.assertRaisesRegex(RuntimeError, "recording"):
            installer.replace(self.staged, self.held, True)
        self.assertTrue(self.source.exists())
        self.assertEqual((self.app / "version").read_text(), "old")

    def test_only_restart_finder_for_stale_host(self):
        self.replace("verify_runtime")
        job = self.replace("finder_program", return_value=str(self.app / installer.EXT_BIN))
        installer.activate()
        self.quit.assert_not_called()
        job.return_value = str(self.source / installer.EXT_BIN)
        installer.activate()
        self.quit.assert_called_once_with("com.apple.finder", "Finder")

    def test_good_registration_does_not_hide_stale_host(self):
        self.run_command.return_value = f"+    {installer.EXT_ID}(1.4.2)\tUUID\tdate\t{self.app / installer.EXT}\n"
        self.replace("finder_program", return_value=str(self.source / installer.EXT_BIN))
        self.assertIn("旧路径", installer.check_runtime())

    def test_finder_dialogs_must_all_load_installed_binary(self):
        exe = self.app / installer.EXT_BIN
        exe.parent.mkdir(parents=True)
        exe.touch()
        self.replace("pids", return_value=["11", "12"])
        process = self.replace("program", return_value=str(exe))
        current = f"i{exe.stat().st_ino}\nn{exe}\n"
        self.run_command.return_value = current
        self.assertTrue(installer.running_binary(exe))
        process.side_effect = [str(exe), str(self.source / installer.EXT_BIN)]
        self.assertFalse(installer.running_binary(exe))
        process.side_effect = None
        self.run_command.side_effect = [current, f"i0\nn{exe}\n"]
        self.assertFalse(installer.running_binary(exe))

    def test_detect_old_process_at_identical_path(self):
        exe = self.app / "version"
        self.replace("program", return_value=str(exe))
        self.run_command.return_value = f"i0\nn{exe}\n"
        self.assertFalse(installer.running_binary(exe))
        self.run_command.return_value = f"i{exe.stat().st_ino}\nn{exe}\n"
        self.assertTrue(installer.running_binary(exe))
        self.replace("pids", return_value=["11", "12"])
        self.assertFalse(installer.running_binary(exe))


if __name__ == "__main__":
    unittest.main()
