import importlib.util
import os
from pathlib import Path
import subprocess
import tempfile
import unittest
from unittest.mock import patch


MODULE = Path(__file__).resolve().parents[2] / "scripts/__taskwarrior_tui_install.py"
spec = importlib.util.spec_from_file_location("tui_installer", MODULE)
installer = importlib.util.module_from_spec(spec)
spec.loader.exec_module(installer)


def git(repo, *args):
    return subprocess.check_output(
        ["git", "-C", repo, "-c", "core.hooksPath=/dev/null", "-c", "commit.gpgsign=false",
         "-c", "user.name=Test", "-c", "user.email=test@example.com", *args],
        text=True,
    ).strip()


def commit(repo, name, contents):
    (repo / name).write_text(contents)
    git(repo, "add", name)
    git(repo, "commit", "-qm", contents.strip())
    return git(repo, "rev-parse", "HEAD")


class TestInstaller(unittest.TestCase):
    def setUp(self):
        root = Path(self.enterContext(tempfile.TemporaryDirectory(prefix="tui installer ")))
        self.remote = root / "fork"
        self.remote.mkdir()
        git(self.remote, "init", "--quiet", "-b", "main")
        self.base = commit(self.remote, "feature.txt", "base\n")
        self.local = root / "local"
        git(root, "clone", "--quiet", self.remote, self.local)
        bin_dir = root / "bin"
        bin_dir.mkdir()
        cargo = bin_dir / "cargo"
        cargo.write_text(
            "#!/bin/bash\nset -euo pipefail\n"
            "[[ $1 == build && $2 == --locked && $3 == --release && $4 == --target-dir ]]\n"
            "printf 'build\\n' >> \"$BUILD_LOG\"\n"
            "[[ ${FAIL_BUILD:-} != 1 ]] || exit 1\n"
            "mkdir -p \"$5/release\"\ncat -- ./*.txt > \"$5/release/taskwarrior-tui\"\n"
        )
        cargo.chmod(0o755)
        dotfiles = root / "dotfiles"
        smoke = dotfiles / "tests/python/taskwarrior_tui_selection_smoke.py"
        smoke.parent.mkdir(parents=True)
        smoke.write_text(
            "import os, sys\nfrom pathlib import Path\n"
            "assert sys.argv[2] == '--start-hook' and Path(sys.argv[1]).is_file()\n"
            "assert os.environ.get('FAIL_SMOKE') != '1'\n"
        )
        self.target = root / "home/.cargo/bin/taskwarrior-tui"
        self.log = root / "build.log"
        self.app = installer.Installer(root / "state", root / "cache", self.target, dotfiles)
        env = {
            "PATH": f"{bin_dir}:{os.environ['PATH']}",
            "BUILD_LOG": str(self.log),
            "CARGO_TARGET_DIR": str(root / "target"),
        }
        self.enterContext(patch.dict(os.environ, env))
        self.enterContext(patch.object(installer, "ORIGIN", self.remote))

    def test_build_only_leaves_existing_binary_alone(self):
        self.target.parent.mkdir(parents=True)
        self.target.write_text("unmanaged")
        self.app.ensure(install=False)
        self.assertEqual(self.target.read_text(), "unmanaged")
        self.assertIsNone(self.app.installed())
        self.assertEqual(self.log.read_text().splitlines(), ["build"])

    def test_installs_current_and_skips_a_repeat(self):
        self.app.ensure(install=True)
        self.app.ensure(install=True)
        self.assertEqual(self.app.installed(), self.base)
        self.assertEqual(self.target.read_text(), "base\n")
        self.assertEqual(self.log.read_text().splitlines(), ["build"])

    def test_adopts_known_source_and_keeps_local_feature_when_fork_advances(self):
        self.target.parent.mkdir(parents=True)
        self.target.write_text("old executable")
        with self.assertRaisesRegex(RuntimeError, "no source record"):
            self.app.ensure(install=True)
        self.assertEqual(self.target.read_text(), "old executable")
        local = commit(self.local, "local.txt", "local feature\n")
        self.app.ensure(install=True, source=self.local)
        self.assertEqual(self.app.installed(), local)
        upstream = commit(self.remote, "upstream.txt", "upstream update\n")
        self.app.ensure(install=True)
        chosen = self.app.installed()
        self.app.git("merge-base", "--is-ancestor", local, chosen)
        self.app.git("merge-base", "--is-ancestor", upstream, chosen)
        self.assertEqual(self.target.read_text(), "base\nlocal feature\nupstream update\n")
        self.assertIn("old executable", [path.read_text() for path in (self.app.state / "backups").iterdir()])

    def test_does_not_restore_an_older_fork_tip(self):
        advanced = commit(self.remote, "new.txt", "new feature\n")
        self.app.ensure(install=True)
        git(self.remote, "update-ref", "refs/heads/main", self.base, advanced)
        self.app.ensure(install=True)
        self.assertEqual(self.app.installed(), advanced)
        self.assertEqual(self.target.read_text(), "base\nnew feature\n")
        self.assertEqual(self.log.read_text().splitlines(), ["build"])

    def test_failed_build_or_smoke_keeps_verified_binary(self):
        self.app.ensure(install=True)
        commit(self.remote, "bad.txt", "new candidate\n")
        for failure in ("FAIL_BUILD", "FAIL_SMOKE"):
            with self.subTest(failure=failure), patch.dict(os.environ, {failure: "1"}):
                with self.assertRaises(subprocess.CalledProcessError):
                    self.app.ensure(install=True)
                self.assertEqual(self.target.read_text(), "base\n")
                self.assertEqual(self.app.installed(), self.base)

    def test_conflict_keeps_verified_binary(self):
        local = commit(self.local, "feature.txt", "local feature\n")
        self.app.ensure(install=True, source=self.local)
        commit(self.remote, "feature.txt", "conflicting feature\n")
        with self.assertRaisesRegex(RuntimeError, "Cannot combine"):
            self.app.ensure(install=True)
        self.assertEqual(self.target.read_text(), "local feature\n")
        self.assertEqual(self.app.installed(), local)

    def test_repairs_overwrite_and_missing_binary_without_network(self):
        self.app.ensure(install=True)
        legacy = self.target.parent / "legacy"
        legacy.write_text("upstream crate")
        legacy.replace(self.target)
        with patch.object(installer, "ORIGIN", self.remote / "unreachable"):
            with self.assertRaises(subprocess.CalledProcessError):
                self.app.ensure(install=True)
            self.assertEqual(self.target.read_text(), "base\n")
            self.target.unlink()
            with self.assertRaises(subprocess.CalledProcessError):
                self.app.ensure(install=True)
            self.assertEqual(self.target.read_text(), "base\n")
            self.assertEqual(self.log.read_text().splitlines(), ["build"])


if __name__ == "__main__":
    unittest.main()
