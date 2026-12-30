"""Reviewing and confirming a removal that worker-rm would otherwise refuse.

`check` lists every blocker and prints a fingerprint of exactly that state; the
recipe asks on the host and passes the fingerprint back. Real temporary Git
repositories throughout; docker, tmux and limactl are stubs.
"""
import os
import pathlib
import pty
import re
import select
import shutil
import subprocess
import time

import pytest

from test_worker_rm import (
    GIT_ENV, WORKER_RM, _git, branches, log_lines, make_stubs, make_workspace, safe_path,
)

ROOT = pathlib.Path(__file__).resolve().parents[1]


@pytest.fixture
def worker(tmp_path):
    return Worker(tmp_path)


class Worker:
    def __init__(self, tmp_path):
        self.tmp = tmp_path
        self.log = tmp_path / "calls"
        self.bindir = make_stubs(tmp_path, self.log)
        self.home = None

    def make(self, repos):
        self.home = make_workspace(self.tmp, repos)
        self.dir = self.home / "work/.worktrees/w1"
        return self

    def run(self, mode=None, force="false"):
        args = ["bash", str(WORKER_RM), "w1", force] + ([mode] if mode else [])
        return subprocess.run(args, capture_output=True, text=True,
                              env={**GIT_ENV, "HOME": str(self.home), "PATH": safe_path(self.bindir)})

    def check(self):
        """List the blockers; return (fingerprint, list shown to the person)."""
        r = self.run("check")
        assert r.returncode == 3, r.stdout + r.stderr
        assert re.fullmatch(r"[0-9a-f]{40,64}\n", r.stdout), r.stdout
        self.untouched()
        return r.stdout.strip(), r.stderr

    def untouched(self):
        assert self.dir.exists()
        assert log_lines(self.log) == [], "teardown started"

    def extra(self, repo, name, branch):
        path = self.dir / name
        _git("worktree", "add", "-q", "-b", branch, str(path), cwd=self.home / "work" / repo)
        return path

    def commit(self, wt, subject="local work"):
        (wt / "new.txt").write_text(subject)
        _git("add", "new.txt", cwd=wt)
        _git("commit", "-qm", subject, cwd=wt)
        return _git("rev-parse", "HEAD", cwd=wt)

    def has_commit(self, repo, tip):
        return bool(_git("branch", "--contains", tip, cwd=self.home / "work" / repo))


def test_every_blocker_is_listed_and_confirming_removes_them(worker):
    worker.make({"repo-a": "worker/w1", "repo-b": "topic", "repo-c": "worker/w1"})
    (worker.dir / "repo-a/f.txt").write_text("dirty\n")
    (worker.dir / "repo-a/notes").write_text("draft\n")
    tip = worker.commit(worker.dir / "repo-b", "topic work")
    worker.extra("repo-c", "repo-c-plan", "plan")

    fingerprint, shown = worker.check()
    assert "repo-a" in shown and "f.txt" in shown and "notes" in shown and "WILL BE LOST" in shown
    assert "topic work" in shown and "kept on branch topic" in shown
    assert "repo-c-plan" in shown and "extra worktree" in shown

    r = worker.run(fingerprint)
    assert r.returncode == 0, r.stdout + r.stderr
    assert not worker.dir.exists()
    assert worker.has_commit("repo-b", tip) and "plan" in branches(worker.home, "repo-c")
    for repo in ("repo-a", "repo-b", "repo-c"):
        assert "worker/w1" not in branches(worker.home, repo)


def test_without_confirmation_the_full_list_is_shown_and_refused(worker):
    worker.make({"repo-a": "worker/w1", "repo-b": "worker/w1"})
    (worker.dir / "repo-a/f.txt").write_text("dirty\n")
    worker.extra("repo-b", "repo-b-plan", "plan")
    r = worker.run()
    assert r.returncode == 1
    assert "f.txt" in r.stderr and "repo-b-plan" in r.stderr
    worker.untouched()


def test_force_true_is_not_a_confirmation(worker):
    worker.make({"repo-a": "worker/w1"})
    (worker.dir / "repo-a/f.txt").write_text("dirty\n")
    assert worker.run(force="true").returncode == 1
    worker.untouched()


def test_check_on_a_clean_worker_changes_nothing(worker):
    worker.make({"repo-a": "worker/w1"})
    r = worker.run("check")
    assert (r.returncode, r.stdout) == (0, "")
    worker.untouched()


def edit_tracked(wt): (wt / "f.txt").write_text("dirtz\n")
def edit_untracked(wt): (wt / "notes").write_text("drafu\n")
def edit_link(wt): (wt / "link").unlink(); (wt / "link").symlink_to("elsewhere")
def stage(wt): _git("add", "f.txt", cwd=wt)
def add_file(wt): (wt / "another").write_text("x")
def commit_all(wt): _git("add", "-A", cwd=wt); _git("commit", "-qm", "saved", cwd=wt)


@pytest.mark.parametrize("change", [edit_tracked, edit_untracked, edit_link, stage, add_file, commit_all])
def test_a_change_after_the_list_was_shown_voids_the_confirmation(worker, change):
    """Same file names and sizes, different content: status alone cannot see it."""
    worker.make({"repo-a": "worker/w1"})
    wt = worker.dir / "repo-a"
    (wt / "f.txt").write_text("dirty\n")
    (wt / "notes").write_text("draft\n")
    (wt / "link").symlink_to("nowhere")
    fingerprint, _ = worker.check()
    change(wt)
    r = worker.run(fingerprint)
    assert r.returncode == 1 and "changed" in r.stderr
    worker.untouched()


def test_a_second_worktree_becoming_dirty_voids_the_confirmation(worker):
    worker.make({"repo-a": "worker/w1", "repo-b": "worker/w1"})
    (worker.dir / "repo-a/f.txt").write_text("dirty\n")
    fingerprint, _ = worker.check()
    (worker.dir / "repo-b/f.txt").write_text("dirty\n")
    assert worker.run(fingerprint).returncode == 1
    worker.untouched()


def test_a_change_made_by_the_hook_keeps_that_worktree(worker):
    worker.make({"repo-a": "worker/w1", "repo-b": "worker/w1"})
    (worker.dir / "repo-a/f.txt").write_text("dirty\n")
    fingerprint, _ = worker.check()
    hook = worker.home / "work/stack/hooks/worker-rm"
    hook.parent.mkdir(parents=True)
    hook.write_text('#!/bin/bash\necho later > "$HOME/work/.worktrees/w1/repo-a/f.txt"\n')
    hook.chmod(0o755)
    r = worker.run(fingerprint)
    assert r.returncode == 1
    assert (worker.dir / "repo-a/f.txt").read_text() == "later\n"
    assert not (worker.dir / "repo-b").exists()


@pytest.mark.parametrize("mode", ["yes", "true", "0" * 40, "0" * 39, "check "])
def test_only_a_matching_fingerprint_confirms(worker, mode):
    worker.make({"repo-a": "worker/w1"})
    (worker.dir / "repo-a/f.txt").write_text("dirty\n")
    assert worker.run(mode).returncode == 1
    worker.untouched()


def test_unpushed_worker_branch_is_kept(worker):
    worker.make({"repo-a": "worker/w1", "repo-b": "worker/w1"})
    tip = worker.commit(worker.dir / "repo-a")
    fingerprint, shown = worker.check()
    assert "worker/w1" in shown and "kept" in shown and "LOST" not in shown
    r = worker.run(fingerprint)
    assert r.returncode == 0, r.stdout + r.stderr
    assert _git("rev-parse", "worker/w1", cwd=worker.home / "work/repo-a") == tip
    assert "worker/w1" not in branches(worker.home, "repo-b")


def test_commits_on_no_branch_are_listed_as_lost(worker):
    worker.make({"repo-a": None})
    tip = worker.commit(worker.dir / "repo-a", "floating work")
    fingerprint, shown = worker.check()
    assert "floating work" in shown and "WILL BE LOST" in shown
    assert worker.run(fingerprint).returncode == 0
    assert not worker.has_commit("repo-a", tip)


def test_detached_commits_held_by_a_branch_are_not_called_lost(worker):
    worker.make({"repo-a": None})
    worker.commit(worker.dir / "repo-a")
    _git("branch", "saved", cwd=worker.dir / "repo-a")
    _, shown = worker.check()
    assert "LOST" not in shown and "kept" in shown


def test_branch_deleted_on_the_remote_can_be_confirmed(worker):
    """A squash-merged branch: its commits are on no remote, its upstream is gone."""
    worker.make({"repo-a": "topic"})
    wt = worker.dir / "repo-a"
    tip = worker.commit(wt)
    _git("push", "-q", "-u", "origin", "topic", cwd=wt)
    _git("push", "-q", "origin", ":topic", cwd=wt)
    fingerprint, shown = worker.check()
    assert "deleted on the remote" in shown
    assert worker.run(fingerprint).returncode == 0
    assert worker.has_commit("repo-a", tip)


def test_worktree_nested_in_another_is_removed_first(worker):
    worker.make({"repo-a": "worker/w1"})
    exclude = worker.home / "work/repo-a/.git/info/exclude"
    exclude.parent.mkdir(exist_ok=True)
    exclude.write_text(".worktrees/\n")
    worker.extra("repo-a", "repo-a/.worktrees/sub", "sub")
    fingerprint, shown = worker.check()
    assert "repo-a/.worktrees/sub" in shown
    r = worker.run(fingerprint)
    assert r.returncode == 0, r.stdout + r.stderr
    assert not worker.dir.exists() and "sub" in branches(worker.home, "repo-a")
    assert "sub" not in _git("worktree", "list", cwd=worker.home / "work/repo-a")


def stray_file(w): (w.dir / "notes").write_text("x")
def hidden_flag(w): _git("update-index", "--assume-unchanged", "f.txt", cwd=w.dir / "repo-b")
def broken_git(w): (w.dir / "repo-b/.git").write_text("gitdir: /nowhere\n")
def missing_folder(w): shutil.rmtree(w.extra("repo-b", "repo-b-plan", "plan"))
def embedded_repo(w):
    nested = w.dir / "repo-b/nested"
    nested.mkdir()
    _git("init", "-q", cwd=nested)
    w.commit(nested)


@pytest.mark.parametrize("problem", [stray_file, hidden_flag, broken_git, missing_folder, embedded_repo])
def test_what_cannot_be_checked_cannot_be_confirmed(worker, problem):
    worker.make({"repo-a": "worker/w1", "repo-b": "worker/w1"})
    (worker.dir / "repo-a/f.txt").write_text("dirty\n")
    problem(worker)
    r = worker.run("check")
    assert (r.returncode, r.stdout) == (1, "")
    assert "f.txt" in r.stderr, "the other blockers are still listed"
    worker.untouched()


def test_terminal_control_characters_never_reach_the_list(worker):
    """An agent chooses these names; they must not be able to redraw the list."""
    worker.make({"repo-a": "topic"})
    worker.commit(worker.dir / "repo-a", "a\x1b[2Jb\rc")
    (worker.dir / "repo-a/x\x1b[1Ay").write_text("x")
    _, shown = worker.check()
    assert not re.search(r"[\x00-\x09\x0b-\x1f\x7f]", shown)


# ── the host recipe ──────────────────────────────────────────────────────────

@pytest.fixture
def recipe(worker):
    just = shutil.which("just")
    assert just, "just is required"
    ws = worker.tmp / "ws"
    ws.mkdir()
    (ws / "workspace.yml").write_text("name: demo\n")
    host = worker.tmp / "host-bin"
    host.mkdir()
    # limactl shell demo -- <command>: run it here, as the guest would.
    guest = safe_path(worker.bindir)
    (host / "limactl").write_text(
        '#!/bin/bash\n[ "$1 $2 $3" = "shell demo --" ] || exit 99\nshift 3\n'
        f'export HOME="{worker.tmp}/home" PATH="{guest}"\nexec "$@"\n')
    (host / "limactl").chmod(0o755)
    cmd = [just, "--justfile", str(ROOT / "justfile"), "--working-directory", str(ws), "worker-rm", "w1"]
    env = {**os.environ, **GIT_ENV, "PATH": f"{host}:{os.environ['PATH']}"}

    def interactive(answer, before_answer=lambda: None):
        master, slave = pty.openpty()
        proc = subprocess.Popen(cmd, stdin=slave, stdout=slave, stderr=slave, env=env, start_new_session=True)
        os.close(slave)
        output, answered, deadline = b"", False, time.monotonic() + 30
        try:
            while time.monotonic() < deadline:
                if select.select([master], [], [], 0.1)[0]:
                    try:
                        chunk = os.read(master, 4096)
                    except OSError:  # Linux: the other side closed
                        break
                    if not chunk:
                        break
                    output += chunk
                elif proc.poll() is not None:
                    break
                if not answered and b'Type "yes"' in output:
                    before_answer()
                    os.write(master, answer)
                    answered = True
            return proc.wait(timeout=5), output.decode(), answered
        finally:
            if proc.poll() is None:
                proc.kill()
            os.close(master)

    def piped():
        return subprocess.run(cmd, input="yes\n", capture_output=True, text=True, env=env, timeout=30)
    return interactive, piped


def test_typing_yes_removes_the_worker(worker, recipe):
    worker.make({"repo-a": "worker/w1"})
    (worker.dir / "repo-a/f.txt").write_text("dirty\n")
    code, output, asked = recipe[0](b"yes\n")
    assert asked and code == 0, output
    assert "f.txt" in output and not worker.dir.exists()


@pytest.mark.parametrize("answer", [b"\n", b"y\n", b"YES\n", b"no\n", b"\x04"])
def test_any_other_answer_cancels(worker, recipe, answer):
    worker.make({"repo-a": "worker/w1"})
    (worker.dir / "repo-a/f.txt").write_text("dirty\n")
    code, output, asked = recipe[0](answer)
    assert asked and code == 1 and "ancelled" in output
    worker.untouched()


def test_edit_while_the_prompt_is_open_is_not_deleted(worker, recipe):
    worker.make({"repo-a": "worker/w1"})
    f = worker.dir / "repo-a/f.txt"
    f.write_text("dirty\n")
    code, output, asked = recipe[0](b"yes\n", lambda: f.write_text("later\n"))
    assert asked and code == 1 and "changed" in output
    assert f.read_text() == "later\n"
    worker.untouched()


def test_clean_worker_is_removed_without_a_question(worker, recipe):
    worker.make({"repo-a": "worker/w1"})
    code, output, asked = recipe[0](b"")
    assert not asked and code == 0, output
    assert not worker.dir.exists()


def test_uncheckable_worker_is_refused_without_a_question(worker, recipe):
    worker.make({"repo-a": "worker/w1"})
    stray_file(worker)
    code, _, asked = recipe[0](b"yes\n")
    assert not asked and code == 1
    worker.untouched()


def test_piped_yes_is_not_a_confirmation(worker, recipe):
    """The dashboard and scripts have no terminal to review the list in."""
    worker.make({"repo-a": "worker/w1"})
    (worker.dir / "repo-a/f.txt").write_text("dirty\n")
    r = recipe[1]()
    assert r.returncode == 1 and "f.txt" in r.stderr and 'Type "yes"' not in r.stdout + r.stderr
    worker.untouched()
