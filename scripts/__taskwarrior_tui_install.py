#!/usr/bin/env python3
"""Install verified fork builds, retaining commits from the installed build."""

import argparse
import filecmp
import fcntl
import hashlib
import os
from pathlib import Path
import shutil
import subprocess
import sys
import tarfile
import tempfile


ORIGIN = "https://github.com/Piotr1215/taskwarrior-tui.git"
INSTALLED = "refs/tui/installed"
NAME = "taskwarrior-tui"


class Installer:
    def __init__(self, state, cache, target, dotfiles):
        self.state = state
        self.cache = cache
        self.target = target
        self.dotfiles = dotfiles
        self.repo = state / "source.git"

    def git(self, *args, **kwargs):
        return subprocess.run(
            ["git", "--git-dir", self.repo, *args], text=True, capture_output=True, check=True, **kwargs
        ).stdout.strip()

    def fetch(self, remote, ref):
        self.git("fetch", "--quiet", "--no-tags", remote, ref)
        return self.git("rev-parse", "FETCH_HEAD^{commit}")

    def combine(self, base, candidate):
        if not base:
            return candidate
        # A prior local build may have work that the fork has not merged yet.
        # A clean merge carries both histories forward without touching either checkout.
        for ancestor, descendant in ((base, candidate), (candidate, base)):
            result = subprocess.run(
                ["git", "--git-dir", self.repo, "merge-base", "--is-ancestor", ancestor, descendant]
            )
            if result.returncode == 0:
                return descendant
            if result.returncode != 1:
                result.check_returncode()
        try:
            tree = self.git("merge-tree", "--write-tree", base, candidate)
        except subprocess.CalledProcessError as error:
            raise RuntimeError(f"Cannot combine installed source {base} with {candidate}:\n{error.stdout.strip()}") from error
        return self.git(
            "-c", "user.name=Taskwarrior TUI installer",
            "-c", "user.email=taskwarrior-tui@localhost",
            "commit-tree", tree, "-p", base, "-p", candidate,
            "-m", "Combine installed Taskwarrior TUI source with the update",
        )

    def installed(self):
        try:
            return self.git("rev-parse", "--verify", INSTALLED)
        except subprocess.CalledProcessError as error:
            if error.returncode == 128:
                return None
            raise

    def build(self, revision, smoke):
        self.cache.mkdir(parents=True, exist_ok=True)
        target = Path(os.environ.get("CARGO_TARGET_DIR", self.cache / "target")).absolute()
        with tempfile.TemporaryDirectory(prefix="source.", dir=self.cache) as tmp:
            source = Path(tmp)
            archive = source / "source.tar"
            self.git("archive", "--format=tar", f"--output={archive}", revision)
            with tarfile.open(archive) as files:
                files.extractall(source, filter="data")
            subprocess.run(
                ["cargo", "build", "--locked", "--release", "--target-dir", target],
                cwd=source, check=True,
            )
        binary = target / "release" / NAME
        if smoke:
            subprocess.run(
                [sys.executable, self.dotfiles / "tests/python/taskwarrior_tui_selection_smoke.py",
                 binary, "--start-hook", self.dotfiles / "tests/fixtures/taskwarrior-tui/on-modify-handoff.py"],
                check=True,
            )
        return binary

    def artifact(self, revision):
        return self.state / "builds" / revision / NAME

    @staticmethod
    def digest(path):
        with path.open("rb") as binary:
            return hashlib.file_digest(binary, "sha256").hexdigest()

    def verified_artifact(self, revision):
        artifact = self.artifact(revision)
        if self.digest(artifact) != (artifact.parent / "sha256").read_text().strip():
            raise RuntimeError(f"Saved build failed checksum verification: {artifact}")
        return artifact

    def replace(self, binary):
        if self.target.is_file() and filecmp.cmp(self.target, binary, shallow=False):
            return
        self.target.parent.mkdir(parents=True, exist_ok=True)
        if self.target.exists():
            backups = self.state / "backups"
            backups.mkdir(exist_ok=True)
            backup = backups / f"{NAME}.{self.digest(self.target)}"
            if not backup.exists():
                with tempfile.TemporaryDirectory(prefix="backup.", dir=backups) as tmp:
                    saved = Path(tmp) / NAME
                    shutil.copy2(self.target, saved)
                    os.replace(saved, backup)
            print(f"Previous binary saved at {backup}", flush=True)
        with tempfile.TemporaryDirectory(prefix=f".{NAME}-", dir=self.target.parent) as tmp:
            staged = Path(tmp) / NAME
            shutil.copy2(binary, staged)
            os.replace(staged, self.target)

    def publish(self, revision, binary):
        artifact = self.artifact(revision)
        artifact.parent.parent.mkdir(parents=True, exist_ok=True)
        if not artifact.is_file():
            with tempfile.TemporaryDirectory(prefix="build.", dir=artifact.parent.parent) as tmp:
                staged = Path(tmp) / revision
                staged.mkdir()
                shutil.copy2(binary, staged / NAME)
                (staged / "sha256").write_text(self.digest(staged / NAME) + "\n")
                staged.rename(artifact.parent)
        artifact = self.verified_artifact(revision)
        # Record only a smoke-tested artifact. If the process stops here, the
        # next run restores that verified binary before attempting an update.
        self.git("update-ref", INSTALLED, revision)
        self.replace(artifact)
        print(f"Installed {revision} at {self.target}", flush=True)

    def ensure(self, install, source=None):
        self.state.mkdir(parents=True, exist_ok=True)
        with (self.state / "install.lock").open("a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            if not self.repo.is_dir():
                subprocess.run(["git", "init", "--quiet", "--bare", self.repo], check=True)
            previous = self.installed()
            if install and self.target.is_symlink():
                raise RuntimeError(f"Refusing to replace symlink: {self.target}")
            if install and not previous and self.target.exists() and not source:
                raise RuntimeError("The installed binary has no source record. Use --install --source with its app checkout.")
            if install and previous:
                self.replace(self.verified_artifact(previous))
            upstream = self.fetch(ORIGIN, "refs/heads/main")
            revision = self.combine(previous, upstream)
            if source:
                revision = self.combine(revision, self.fetch(source.resolve(), "HEAD"))
            if install and revision == previous:
                print(f"Already current: {revision}", flush=True)
                return
            print(f"Building {revision}", flush=True)
            binary = self.build(revision, smoke=install)
            if install:
                self.publish(revision, binary)
            else:
                print(f"Built {revision}: {binary}", flush=True)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--install", action="store_true", help="Smoke test and install the selected build")
    parser.add_argument("--source", type=Path, help="Include the committed HEAD of a local app checkout")
    parser.add_argument("--dotfiles", type=Path, default=Path.home() / "dev/dotfiles", help=argparse.SUPPRESS)
    args = parser.parse_args()
    home = Path.home()
    installer = Installer(
        Path(os.environ.get("XDG_STATE_HOME", home / ".local/state")) / NAME,
        Path(os.environ.get("XDG_CACHE_HOME", home / ".cache")) / f"{NAME}-build",
        Path(os.environ.get("CARGO_HOME", home / ".cargo")) / "bin" / NAME,
        args.dotfiles,
    )
    try:
        installer.ensure(args.install, args.source)
    except (OSError, RuntimeError, subprocess.CalledProcessError) as error:
        print(error.stderr.strip() if getattr(error, "stderr", None) else error, file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
