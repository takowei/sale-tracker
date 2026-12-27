"""deploy_bongo.sh against fake ssh/docker/curl; rsync is real, pointed at a fake home."""

import os
import shutil
import subprocess
import sys
from pathlib import Path

import pytest

REPO = Path(__file__).resolve().parent.parent
OLD_COMPOSE = 'services:\n  web:\n    ports:\n      - "8090:8080"\n'
PROGRAM_FILES = (
    "run_scrapers.py",
    "tracking.py",
    "serve.py",
    "scrapers/net_scraper.py",
    "index.html",
    "watchlist.json",
    "requirements.txt",
    "Dockerfile",
    ".dockerignore",
    "start.sh",
)
# Committed on purpose: the allowlist must hold even if one of these is tracked.
PRIVATE_FILES = (
    "data/all_sale.json",
    "secrets/telegram.secrets",
    "telegram_config.json",
    "id.key",
)

FAKE_SSH = """#!/usr/bin/env bash
while [[ $1 == -o ]]; do shift 2; done
shift
echo "ssh $*" >>"$FAKE_LOG"
cd "$HOME" && exec bash -c "$*"
"""

FAKE_RSYNC = """#!/usr/bin/env bash
echo "rsync $*" >>"$FAKE_LOG"
args=()
for a in "$@"; do args+=("${a/#bongo:/$HOME/}"); done
exec "$REAL_RSYNC" "${args[@]}"
"""

FAKE_CURL = """#!/usr/bin/env bash
url=${!#}
case "$url" in
*/CLAUDE.md) [[ $SCENARIO == leaks_source ]] && printf 200 || printf 404 ;;
*) printf 200 ;;
esac
"""

FAKE_DOCKER = """
import json, os, subprocess, sys, time
from pathlib import Path

args = sys.argv[1:]
volume = Path(os.environ["FAKE_VOLUME"])
scenario = os.environ["SCENARIO"]
with open(os.environ["FAKE_LOG"], "a") as log:
    log.write("docker " + " ".join(args) + "\\n")

if args[0] == "inspect":
    if "Image" in args[2]:
        print("sha256:old-" + args[3])
    else:
        print("true 0" if "RestartCount" in args[2] else "true")
elif args[0] == "port":
    print("127.0.0.1:8090")
elif args[0] == "run":
    script = args[-1].replace("/data", str(volume))
    sys.exit(subprocess.run(["sh", "-c", script]).returncode)
elif args[0] == "exec" and args[2] == "cat":
    print((volume / "heartbeat.json").read_text())
elif args[0] == "compose":
    command = args[5]
    if command == "build" and scenario == "build_fails":
        sys.exit(1)
    if command == "up" and "--no-build" not in args:
        (volume / "price-history.json").write_text("written by new version")
        if scenario != "no_heartbeat":
            status = "error" if scenario == "heartbeat_error" else "ok"
            ts = time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime())
            beat = {"ts": ts, "status": status}
            (volume / "heartbeat.json").write_text(json.dumps(beat))
"""


def write(path: Path, body: str, mode: int = 0o644) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(body)
    path.chmod(mode)


class Sandbox:
    def __init__(self, tmp_path: Path):
        self.repo = tmp_path / "repo"
        self.home = tmp_path / "home"
        self.root = self.home / "docker/SaleTracker"
        self.app = self.root / "app"
        self.compose = self.root / "docker-compose.yml"
        self.volume = tmp_path / "volume"
        self.log = tmp_path / "calls.log"
        self.bin = tmp_path / "bin"
        self._make_repo()
        write(self.app / "run_scrapers.py", "old version")
        write(self.compose, OLD_COMPOSE)
        write(self.volume / "price-history.json", "old history")
        self._make_fakes()

    def _make_repo(self) -> None:
        for name in PROGRAM_FILES:
            write(self.repo / name, "new version")
        for name in PRIVATE_FILES:
            write(self.repo / name, "must never be synced")
        for name in ("deploy_bongo.sh", "scripts/deploy_remote.sh"):
            write(self.repo / name, (REPO / name).read_text())
        git = ["git", "-C", str(self.repo), "-c", "user.name=t", "-c", "user.email=t@t"]
        for command in (["init", "-q"], ["add", "-Af"], ["commit", "-qm", "new"]):
            subprocess.run(git + command, check=True)

    def _make_fakes(self) -> None:
        write(self.bin / "ssh", FAKE_SSH, 0o755)
        write(self.bin / "rsync", FAKE_RSYNC, 0o755)
        write(self.bin / "curl", FAKE_CURL, 0o755)
        write(self.bin / "docker", f"#!{sys.executable}\n{FAKE_DOCKER}", 0o755)

    def deploy(self, *args: str, scenario: str = "ok") -> subprocess.CompletedProcess:
        env = {
            "PATH": f"{self.bin}:{os.environ['PATH']}",
            "HOME": str(self.home),
            "REAL_RSYNC": shutil.which("rsync"),
            "FAKE_LOG": str(self.log),
            "FAKE_VOLUME": str(self.volume),
            "SCENARIO": scenario,
            "VERIFY_TIMEOUT": "1",
            "VERIFY_INTERVAL": "1",
        }
        return subprocess.run(
            ["bash", str(self.repo / "deploy_bongo.sh"), *args],
            env=env,
            capture_output=True,
            text=True,
            timeout=60,
        )

    def calls(self) -> str:
        return self.log.read_text()

    def host_files(self) -> dict:
        return {
            str(p.relative_to(self.home)): p.read_bytes()
            for p in self.home.rglob("*")
            if p.is_file()
        }


@pytest.fixture
def box(tmp_path):
    return Sandbox(tmp_path)


def test_success_updates_code_and_binds_loopback(box):
    result = box.deploy()

    assert result.returncode == 0, result.stderr
    assert (box.app / "run_scrapers.py").read_text() == "new version"
    assert '"127.0.0.1:8090:8080"' in box.compose.read_text()


@pytest.mark.parametrize(
    "scenario", ["heartbeat_error", "no_heartbeat", "leaks_source", "build_fails"]
)
def test_failure_restores_old_version_and_exits_nonzero(box, scenario):
    result = box.deploy(scenario=scenario)

    assert result.returncode == 1, result.stderr
    assert "已還原舊版" in result.stderr
    assert (box.app / "run_scrapers.py").read_text() == "old version"
    assert box.compose.read_text() == OLD_COMPOSE
    assert (box.volume / "price-history.json").read_text() == "old history"
    assert "docker tag saletracker-web:rollback saletracker-web:latest" in box.calls()


def test_build_failure_never_stops_the_running_service(box):
    box.deploy(scenario="build_fails")

    assert " stop" not in box.calls()


def test_dry_run_changes_nothing(box):
    before = box.host_files()

    result = box.deploy("--dry-run")

    assert result.returncode == 0, result.stderr
    assert box.host_files() == before
    for line in box.calls().splitlines():
        if line.startswith("rsync"):
            assert "--dry-run" in line
        elif line.startswith("ssh"):
            assert line == "ssh bash -s -- check"
        else:
            assert line.split()[1] in {"inspect", "volume"}


def test_data_and_secrets_are_never_synced(box):
    result = box.deploy()

    assert result.returncode == 0, result.stderr
    for folder in (box.app, box.root / ".staging"):
        assert (folder / "run_scrapers.py").exists()
        for name in PRIVATE_FILES:
            assert not (folder / name).exists(), name


def test_unknown_argument_does_not_deploy(box):
    result = box.deploy("--dryrun")

    assert result.returncode == 64
    assert not box.log.exists()


def test_repo_compose_binds_loopback():
    assert '"127.0.0.1:8090:8080"' in (REPO / "docker-compose.yml").read_text()
