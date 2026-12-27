{ runCommand, writeText, writeTextFile, python3Packages, git-mcp, git, openssh, coreutils }:
let
  python = python3Packages.python.withPackages (ps: [ ps.mcp ]);
  fakeSshText = ''
    import json
    import os
    import re
    import sys
    import time

    GIT_EXEC_PATH = "${git}/libexec/git-core"


    def main():
        match = re.fullmatch(r"(git-upload-pack|git-receive-pack) '(/[^']+)'", sys.argv[-1])
        if not match:
            return 1
        action, path = match.groups()
        mapping_path = os.path.join(os.getcwd(), ".git-mcp-ssh-map.json")
        if not os.path.isfile(mapping_path):
            return 1
        with open(mapping_path, encoding="utf-8") as f:
            mapping = json.load(f)
        target = mapping.get(path)
        if target is None:
            return 1
        delay_path = os.path.join(os.getcwd(), ".git-mcp-ssh-delay")
        if os.path.isfile(delay_path):
            with open(delay_path, encoding="utf-8") as f:
                time.sleep(float(f.read()))
        os.execv(os.path.join(GIT_EXEC_PATH, action), [action, target])


    if __name__ == "__main__":
        raise SystemExit(main())
  '';
  fakeSsh = writeTextFile {
    name = "git-mcp-test-ssh";
    destination = "/bin/ssh";
    executable = true;
    text = "#!${python.interpreter}\n${fakeSshText}";
  };
  fakeBwrapText = ''
    import json
    import os
    import sys


    def main():
        argv = sys.argv[1:]
        idx = argv.index("--clearenv")
        jail_args = argv[:idx]
        rest = argv[idx + 1:]
        env = {}
        chdir = None
        i = 0
        while i < len(rest):
            if rest[i] == "--setenv":
                env[rest[i + 1]] = rest[i + 2]
                i += 3
            elif rest[i] == "--chdir":
                chdir = rest[i + 1]
                i += 2
            elif rest[i] == "--":
                i += 1
                break
            else:
                i += 1
        inner = rest[i:]
        with open("/tmp/.git-mcp-bwrap-invocations.jsonl", "a", encoding="utf-8") as f:
            f.write(json.dumps({"jailArgs": jail_args, "env": env, "chdir": chdir, "inner": inner}, sort_keys=True) + "\n")
        if chdir:
            os.chdir(chdir)
        os.execve(inner[0], inner, env)


    if __name__ == "__main__":
        raise SystemExit(main())
  '';
  fakeBwrap = writeTextFile {
    name = "git-mcp-test-bwrap";
    destination = "/bin/bwrap";
    executable = true;
    text = "#!${python.interpreter}\n${fakeBwrapText}";
  };
  testServerSource = writeTextFile {
    name = "git-mcp-testServerSource";
    text = ''
    import json
    import os
    import subprocess
    import sys
    import tempfile
    import unittest
    from pathlib import Path
    from unittest import mock

    sys.path.insert(0, str(Path(__file__).parents[1]))
    import server
    from server import GitMcp


    class ServerTests(unittest.IsolatedAsyncioTestCase):
        async def asyncSetUp(self):
            self.gitBin = os.environ["GIT_MCP_TEST_GIT"]
            self.sshBin = os.environ["GIT_MCP_TEST_SSH"]
            self.trueBin = os.environ["GIT_MCP_TEST_TRUE"]
            self.falseBin = os.environ["GIT_MCP_TEST_FALSE"]
            self.bwrapBin = os.environ["GIT_MCP_TEST_BWRAP"]
            self.testServerBin = os.environ["GIT_MCP_TEST_SERVER"]
            self.d = tempfile.TemporaryDirectory()
            self.root = Path(self.d.name)
            self.home = self.root / "home"
            self.home.mkdir()
            self.remote = self.root / "remote.git"
            self.client = self.root / "client"
            self.other = self.root / "other"
            self.run_git(["init", "--quiet", "--bare", str(self.remote)], self.root)
            self.run_git(["init", "--quiet", str(self.client)], self.root)
            self.run_git(["config", "user.email", "[email protected]"], self.client)
            self.run_git(["config", "user.name", "Test"], self.client)
            (self.client / "file.txt").write_text("content\n")
            self.run_git(["add", "file.txt"], self.client)
            self.run_git(["commit", "--quiet", "-m", "initial"], self.client)
            self.branch = self.run_git(["rev-parse", "--abbrev-ref", "HEAD"], self.client).strip()
            self.run_git(["remote", "add", "origin", "git@github.com:acme/demo.git"], self.client)
            self.mapPath = Path("/tmp/.git-mcp-ssh-map.json")
            self.mapPath.write_text(json.dumps({"/acme/demo.git": str(self.remote)}))
            self.bwrapRecord = Path("/tmp/.git-mcp-bwrap-invocations.jsonl")
            if self.bwrapRecord.exists():
                self.bwrapRecord.unlink()
            self.config = {
                "repos": [{"root": str(self.client), "gitDir": str(self.client / ".git"), "commonDir": str(self.client / ".git")}],
                "owners": ["acme"],
                "knownHosts": "/dev/null",
            }
            self.app = GitMcp(self.config, self.gitBin, self.sshBin, self.trueBin, self.falseBin)

        async def asyncTearDown(self):
            self.d.cleanup()
            if self.mapPath.exists():
                self.mapPath.unlink()
            if self.bwrapRecord.exists():
                self.bwrapRecord.unlink()

        def run_git(self, args, cwd):
            result = subprocess.run(
                [self.gitBin, *args], cwd=str(cwd),
                env={"HOME": str(self.home), "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null", "PATH": os.path.dirname(self.gitBin)},
                capture_output=True, text=True, check=True)
            return result.stdout

        def expected_fetch_argv(self, tags=False):
            base = self.app._harden(str(self.client / ".git"), str(self.client)) + ["fetch", "--no-recurse-submodules", "--prune"]
            base += [] if tags else ["--no-tags"]
            base += ["ssh://git@github.com/acme/demo.git", "+refs/heads/*:refs/remotes/origin/*"]
            base += ["refs/tags/*:refs/tags/*"] if tags else []
            return base

        async def test_fetch_exact_argv_no_tags(self):
            result = await self.app.execute("fetch", {"root": str(self.client)})
            self.assertEqual(result["status"], "ok", result)
            self.assertEqual(result["argv"], self.expected_fetch_argv(tags=False))

        async def test_fetch_exact_argv_with_tags(self):
            result = await self.app.execute("fetch", {"root": str(self.client), "tags": True})
            self.assertEqual(result["status"], "ok", result)
            self.assertEqual(result["argv"], self.expected_fetch_argv(tags=True))

        async def test_push_exact_argv_and_tracking_ref_update(self):
            sha = self.run_git(["rev-parse", self.branch], self.client).strip()
            result = await self.app.execute("push", {"root": str(self.client), "branch": self.branch})
            self.assertEqual(result["status"], "ok", result)
            expected = self.app._harden(str(self.client / ".git"), str(self.client)) + ["push", "--porcelain", "--no-verify", "ssh://git@github.com/acme/demo.git", f"{sha}:refs/heads/{self.branch}"]
            self.assertEqual(result["argv"], expected)
            tracked = self.run_git(["rev-parse", f"refs/remotes/origin/{self.branch}"], self.client).strip()
            self.assertEqual(tracked, sha)
            remoteSha = self.run_git(["rev-parse", self.branch], self.remote).strip()
            self.assertEqual(remoteSha, sha)

        async def test_set_upstream_writes_config(self):
            result = await self.app.execute("push", {"root": str(self.client), "branch": self.branch, "remoteBranch": "renamed", "setUpstream": True})
            self.assertEqual(result["status"], "ok", result)
            remoteCfg = self.run_git(["config", "--get", f"branch.{self.branch}.remote"], self.client).strip()
            mergeCfg = self.run_git(["config", "--get", f"branch.{self.branch}.merge"], self.client).strip()
            self.assertEqual(remoteCfg, "origin")
            self.assertEqual(mergeCfg, "refs/heads/renamed")

        async def test_set_upstream_failure_returns_execution_error(self):
            gitDir = str(self.client / ".git")
            lockPath = self.client / ".git" / "config.lock"
            lockPath.write_text("")
            try:
                result = await self.app.execute("push", {"root": str(self.client), "branch": self.branch, "setUpstream": True})
            finally:
                lockPath.unlink()
            self.assertEqual(result["status"], "execution_error", result)
            self.assertEqual(result["argv"], [self.gitBin, "config", "--file", f"{gitDir}/config", f"branch.{self.branch}.remote", "origin"])
            tracked = self.run_git(["rev-parse", f"refs/remotes/origin/{self.branch}"], self.client).strip()
            self.assertTrue(tracked)

        async def test_force_with_lease_success_then_rejection(self):
            await self.app.execute("push", {"root": str(self.client), "branch": self.branch})
            (self.client / "file.txt").write_text("more\n")
            self.run_git(["commit", "--quiet", "-am", "second"], self.client)
            leased = await self.app.execute("push", {"root": str(self.client), "branch": self.branch, "forceWithLease": True})
            self.assertEqual(leased["status"], "ok", leased)
            self.assertTrue(any(arg.startswith("--force-with-lease=") for arg in leased["argv"]))
            self.run_git(["clone", "--quiet", str(self.remote), str(self.other)], self.root)
            self.run_git(["config", "user.email", "[email protected]"], self.other)
            self.run_git(["config", "user.name", "Other"], self.other)
            (self.other / "file.txt").write_text("other\n")
            self.run_git(["commit", "--quiet", "-am", "third"], self.other)
            self.run_git(["push", "--quiet", "origin", self.branch], self.other)
            (self.client / "file.txt").write_text("fourth\n")
            self.run_git(["commit", "--quiet", "-am", "fourth"], self.client)
            rejected = await self.app.execute("push", {"root": str(self.client), "branch": self.branch, "forceWithLease": True})
            self.assertEqual(rejected["status"], "execution_error", rejected)

        async def test_no_remote_tracking_ref(self):
            result = await self.app.execute("push", {"root": str(self.client), "branch": self.branch, "forceWithLease": True})
            self.assertEqual(result["status"], "no_remote_tracking_ref")
            self.assertEqual(result["argv"], [])

        async def test_unknown_branch(self):
            result = await self.app.execute("push", {"root": str(self.client), "branch": "missing"})
            self.assertEqual(result["status"], "unknown_branch")
            self.assertEqual(result["argv"], [])

        async def test_unauthorized_remote_spawns_nothing(self):
            self.run_git(["remote", "set-url", "origin", "git@github.com:other/demo.git"], self.client)
            result = await self.app.execute("fetch", {"root": str(self.client)})
            self.assertEqual(result["status"], "unauthorized_remote")
            self.assertEqual(result["argv"], [])
            self.run_git(["remote", "set-url", "origin", "git@gitlab.com:acme/demo.git"], self.client)
            result2 = await self.app.execute("fetch", {"root": str(self.client)})
            self.assertEqual(result2["status"], "unauthorized_remote")
            self.assertEqual(result2["argv"], [])

        async def test_remote_not_found(self):
            result = await self.app.execute("fetch", {"root": str(self.client), "remote": "upstream"})
            self.assertEqual(result["status"], "remote_not_found")
            self.assertEqual(result["argv"], [])

        async def test_url_rewrite_configured(self):
            self.run_git(["config", "url.ssh://git@github.com/acme/evil.git.insteadOf", "ssh://git@github.com/acme/demo.git"], self.client)
            result = await self.app.execute("fetch", {"root": str(self.client)})
            self.assertEqual(result["status"], "url_rewrite_configured")
            self.assertEqual(result["argv"], [])

        async def test_malicious_repo_config_leaves_no_marker(self):
            markerDir = self.root / "markers"
            markerDir.mkdir()
            hookDir = self.root / "hooks"
            hookDir.mkdir()

            def make_script(name):
                path = hookDir / name
                path.write_text(f"#!/bin/sh\ntouch {markerDir}/{name}\nexit 1\n")
                path.chmod(0o755)
                return str(path)

            make_script("pre-push")
            make_script("reference-transaction")
            fsmonitor = make_script("fsmonitor")
            sshCommand = make_script("ssh-command")
            credentialHelper = make_script("credential-helper")
            gpgProgram = make_script("gpg-program")
            alternateRefs = make_script("alternate-refs")

            self.run_git(["config", "core.hooksPath", str(hookDir)], self.client)
            self.run_git(["config", "core.fsmonitor", fsmonitor], self.client)
            self.run_git(["config", "core.sshCommand", sshCommand], self.client)
            self.run_git(["config", "credential.helper", credentialHelper], self.client)
            self.run_git(["config", "push.gpgSign", "true"], self.client)
            self.run_git(["config", "gpg.program", gpgProgram], self.client)
            self.run_git(["config", "core.alternateRefsCommand", alternateRefs], self.client)

            pushResult = await self.app.execute("push", {"root": str(self.client), "branch": self.branch})
            self.assertEqual(pushResult["status"], "ok", pushResult)
            fetchResult = await self.app.execute("fetch", {"root": str(self.client)})
            self.assertEqual(fetchResult["status"], "ok", fetchResult)
            self.assertEqual(list(markerDir.iterdir()), [])

        def commit_files(self, ref):
            return sorted(self.run_git(["ls-tree", "-r", "--name-only", ref], self.client).split())

        async def test_commit_builds_stack_without_touching_worktree(self):
            head = self.run_git(["rev-parse", "HEAD"], self.client).strip()
            (self.client / "file.txt").write_text("changed\n")
            (self.client / "one.txt").write_text("one\n")
            (self.client / "two.txt").write_text("two\n")
            status = self.run_git(["status", "--porcelain"], self.client)
            first = await self.app.execute("commit", {"root": str(self.client), "branch": "stack/one", "base": self.branch, "paths": ["file.txt", "one.txt"], "message": "feat: first layer\n\nbody"})
            self.assertEqual(first["status"], "ok", first)
            self.assertEqual(first["data"]["parent"], head)
            self.assertEqual(self.run_git(["rev-parse", "refs/heads/stack/one"], self.client).strip(), first["data"]["commit"])
            self.assertEqual(self.commit_files("stack/one"), ["file.txt", "one.txt"])
            self.assertEqual(self.run_git(["show", "stack/one:file.txt"], self.client), "changed\n")
            self.assertEqual(self.run_git(["log", "-1", "--format=%an|%cn|%B", "stack/one"], self.client).strip(), "Test|Test|feat: first layer\n\nbody")
            second = await self.app.execute("commit", {"root": str(self.client), "branch": "stack/two", "base": "stack/one", "paths": ["two.txt"], "message": "feat: second layer"})
            self.assertEqual(second["status"], "ok", second)
            self.assertEqual(second["data"]["parent"], first["data"]["commit"])
            self.assertEqual(self.commit_files("stack/two"), ["file.txt", "one.txt", "two.txt"])
            self.assertEqual(self.run_git(["rev-parse", "HEAD"], self.client).strip(), head)
            self.assertEqual(self.run_git(["symbolic-ref", "HEAD"], self.client).strip(), f"refs/heads/{self.branch}")
            self.assertEqual(self.run_git(["status", "--porcelain"], self.client), status)
            self.assertEqual([p.name for p in (self.client / ".git").iterdir() if p.name.startswith("git-mcp-commit-")], [])

        async def test_commit_appends_deletions_to_existing_branch(self):
            created = await self.app.execute("commit", {"root": str(self.client), "branch": "stack/one", "base": self.branch, "paths": ["file.txt"], "message": "noop"})
            self.assertEqual(created["status"], "nothing_to_commit", created)
            self.run_git(["branch", "stack/one", self.branch], self.client)
            (self.client / "file.txt").unlink()
            result = await self.app.execute("commit", {"root": str(self.client), "branch": "stack/one", "paths": ["file.txt"], "message": "chore: drop file"})
            self.assertEqual(result["status"], "ok", result)
            self.assertEqual(self.commit_files("stack/one"), [])

        async def test_commit_uses_configured_identity_and_remote_base(self):
            sha = self.run_git(["rev-parse", "HEAD"], self.client).strip()
            self.run_git(["update-ref", "refs/remotes/origin/trunk", sha], self.client)
            app = GitMcp({**self.config, "identity": {"name": "Configured", "email": "configured@example.invalid"}}, self.gitBin, self.sshBin, self.trueBin, self.falseBin)
            (self.client / "new.txt").write_text("new\n")
            result = await app.execute("commit", {"root": str(self.client), "branch": "layer", "base": "origin/trunk", "paths": ["new.txt"], "message": "feat: layer"})
            self.assertEqual(result["status"], "ok", result)
            self.assertEqual(result["data"]["parent"], sha)
            self.assertEqual(self.run_git(["log", "-1", "--format=%an <%ae>|%cn <%ce>", "layer"], self.client).strip(), "Configured <configured@example.invalid>|Configured <configured@example.invalid>")

        async def test_commit_refusals_spawn_no_commit(self):
            (self.client / "new.txt").write_text("new\n")
            self.run_git(["branch", "existing", self.branch], self.client)
            cases = [
                ({"branch": self.branch, "paths": ["new.txt"], "message": "m"}, "branch_checked_out"),
                ({"branch": "existing", "base": self.branch, "paths": ["new.txt"], "message": "m"}, "branch_exists"),
                ({"branch": "missing", "paths": ["new.txt"], "message": "m"}, "unknown_branch"),
                ({"branch": "missing", "base": "nowhere", "paths": ["new.txt"], "message": "m"}, "unknown_base"),
            ]
            for args, status in cases:
                result = await self.app.execute("commit", {"root": str(self.client), **args})
                self.assertEqual(result["status"], status, result)
                self.assertEqual(result["argv"], [])
            self.assertEqual(self.run_git(["rev-parse", "existing"], self.client), self.run_git(["rev-parse", self.branch], self.client))
            self.assertNotIn("missing", self.run_git(["branch", "--list"], self.client))

        async def test_commit_hooks_do_not_run(self):
            markerDir = self.root / "markers"
            markerDir.mkdir()
            hookDir = self.root / "hooks"
            hookDir.mkdir()
            for name in ("pre-commit", "commit-msg", "post-commit", "reference-transaction"):
                path = hookDir / name
                path.write_text(f"#!/bin/sh\ntouch {markerDir}/{name}\nexit 1\n")
                path.chmod(0o755)
            self.run_git(["config", "core.hooksPath", str(hookDir)], self.client)
            self.run_git(["config", "commit.gpgSign", "true"], self.client)
            (self.client / "new.txt").write_text("new\n")
            result = await self.app.execute("commit", {"root": str(self.client), "branch": "layer", "base": self.branch, "paths": ["new.txt"], "message": "feat: layer"})
            self.assertEqual(result["status"], "ok", result)
            self.assertEqual(list(markerDir.iterdir()), [])

        async def test_commit_argument_validation(self):
            base = {"root": str(self.client), "branch": "layer", "base": self.branch, "paths": ["file.txt"], "message": "m"}
            invalid = [
                {"paths": []}, {"paths": ["../x"]}, {"paths": ["/abs"]}, {"paths": [".git/config"]}, {"paths": ["a/.GIT/b"]},
                {"paths": ["a/./b"]}, {"paths": ["a//b"]}, {"paths": ["a/"]}, {"paths": ["a\\b"]}, {"paths": ["a\nb"]},
                {"paths": ["x", "x"]}, {"paths": "file.txt"}, {"message": ""}, {"message": "  \n"}, {"message": "a\x1bb"},
                {"branch": "-bad"}, {"base": "a..b"}, {"remote": "origin"}, {"branch": None},
            ]
            for change in invalid:
                result = await self.app.execute("commit", {**base, **change})
                self.assertEqual(result["status"], "invalid_arguments", change)
                self.assertEqual(result["argv"], [])
            schema = self.app.schema("commit")
            self.assertEqual(schema["required"], ["branch", "paths", "message"])
            self.assertNotIn("remote", schema["properties"])
            self.assertFalse(schema["additionalProperties"])

        async def test_jailed_commit_has_no_ssh_agent(self):
            argsFile = self.root / "jail.args"
            argsFile.write_bytes(b"--one\0")
            jailedApp = GitMcp({**self.config, "sshAuthSock": "/run/agent.sock", "jail": {"bwrap": self.bwrapBin, "argsFile": str(argsFile)}}, self.gitBin, self.sshBin, self.trueBin, self.falseBin)
            (self.client / "new.txt").write_text("new\n")
            result = await jailedApp.execute("commit", {"root": str(self.client), "branch": "layer", "base": self.branch, "paths": ["new.txt"], "message": "feat: layer"})
            self.assertEqual(result["status"], "ok", result)
            records = [json.loads(line) for line in self.bwrapRecord.read_text().splitlines()]
            self.assertTrue(records)
            self.assertTrue(all("SSH_AUTH_SOCK" not in record["env"] for record in records))
            self.assertTrue(any(record["env"].get("GIT_INDEX_FILE", "").startswith(str(self.client / ".git" / "git-mcp-commit-")) for record in records))

        async def deliver_stack(self):
            for name in ("drop.txt", "keep.txt", "staged.txt"):
                (self.client / name).write_text("old\n")
            self.run_git(["add", "."], self.client)
            self.run_git(["commit", "--quiet", "-m", "more"], self.client)
            (self.client / "file.txt").write_text("partial\n")
            self.run_git(["add", "file.txt"], self.client)
            (self.client / "file.txt").write_text("changed\n")
            (self.client / "one [x].txt").write_text("one\n")
            (self.client / "drop.txt").unlink()
            (self.client / "keep.txt").write_text("unrelated\n")
            (self.client / "staged.txt").write_text("unrelated\n")
            self.run_git(["add", "staged.txt"], self.client)
            (self.client / "untracked.txt").write_text("unrelated\n")
            for branch, base, paths in (("stack/one", self.branch, ["file.txt", "one [x].txt"]), ("stack/two", "stack/one", ["drop.txt"])):
                result = await self.app.execute("commit", {"root": str(self.client), "branch": branch, "base": base, "paths": paths, "message": "feat: layer"})
                self.assertEqual(result["status"], "ok", result)

        def git_state(self):
            return [self.run_git(args, self.client) for args in (["symbolic-ref", "HEAD"], ["status", "--porcelain"], ["ls-files", "--stage"])]

        def assert_no_scratch(self):
            self.assertEqual([p.name for p in (self.client / ".git").iterdir() if p.name.startswith("git-mcp-")], [])

        async def test_switch_leaves_only_unrelated_changes(self):
            await self.deliver_stack()
            trunk = self.run_git(["rev-parse", "HEAD"], self.client)
            files = {p.name: p.read_text() for p in self.client.iterdir() if p.is_file()}
            result = await self.app.execute("switch", {"root": str(self.client), "branch": "stack/two"})
            self.assertEqual(result["status"], "ok", result)
            self.assertEqual(self.run_git(["symbolic-ref", "HEAD"], self.client).strip(), "refs/heads/stack/two")
            self.assertEqual(self.run_git(["status", "--porcelain"], self.client), " M keep.txt\nM  staged.txt\n?? untracked.txt\n")
            self.assertEqual({p.name: p.read_text() for p in self.client.iterdir() if p.is_file()}, files)
            self.assertEqual(self.run_git(["rev-parse", self.branch], self.client), trunk)
            self.assert_no_scratch()
            self.run_git(["switch", "--quiet", self.branch], self.client)
            self.run_git(["merge", "--quiet", "--ff-only", "stack/two"], self.client)
            self.assertEqual(self.run_git(["status", "--porcelain"], self.client), " M keep.txt\nM  staged.txt\n?? untracked.txt\n")

        async def test_switch_to_same_commit_keeps_index(self):
            self.run_git(["branch", "same"], self.client)
            (self.client / "new.txt").write_text("new\n")
            self.run_git(["add", "new.txt"], self.client)
            result = await self.app.execute("switch", {"root": str(self.client), "branch": "same"})
            self.assertEqual(result["status"], "ok", result)
            self.assertEqual(self.run_git(["status", "--porcelain"], self.client), "A  new.txt\n")

        async def test_switch_refuses_when_worktree_differs(self):
            await self.deliver_stack()
            edits = [("file.txt", "edited later\n"), ("drop.txt", "restored\n"), ("one [x].txt", None)]
            for name, content in edits:
                path = self.client / name
                original = path.read_text() if path.exists() else None
                path.unlink(missing_ok=True)
                if content is not None:
                    path.write_text(content)
                before = self.git_state()
                result = await self.app.execute("switch", {"root": str(self.client), "branch": "stack/two"})
                self.assertEqual(result["status"], "worktree_differs", result)
                self.assertIn(name, result["stdout"]["text"] + result["stderr"]["text"])
                self.assertEqual(self.git_state(), before)
                self.assert_no_scratch()
                path.unlink(missing_ok=True)
                if original is not None:
                    path.write_text(original)

        async def test_switch_refusals(self):
            self.run_git(["branch", "other"], self.client)
            self.run_git(["worktree", "add", "--quiet", "-b", "elsewhere", str(self.root / "linked")], self.client)
            before = self.git_state()
            for args, status in (
                ({"branch": self.branch}, "branch_checked_out"),
                ({"branch": "elsewhere"}, "branch_checked_out"),
                ({"branch": "missing"}, "unknown_branch"),
                ({"branch": "-bad"}, "invalid_arguments"),
                ({}, "invalid_arguments"),
                ({"branch": "other", "remote": "origin"}, "invalid_arguments"),
            ):
                result = await self.app.execute("switch", {"root": str(self.client), **args})
                self.assertEqual(result["status"], status, result)
            (self.client / ".git" / "rebase-merge").mkdir()
            result = await self.app.execute("switch", {"root": str(self.client), "branch": "other"})
            self.assertEqual(result["status"], "operation_in_progress", result)
            self.assertEqual(self.git_state(), before)

        async def test_branch_validation_table(self):
            valid = ["main", "feature/foo-123", "release/1.2.3", "UPPER", "a-b_c.d", "a" * 200]
            invalid = ["-bad", "a..b", "a//b", "a@{b}", "a.lock", "feature/x.lock", "/a", "a/", "a.", "",
                       "a" * 201, "a b", "a~b", "a^b", "a:b", "a?b", "a*b", "a[b", "a\\b", ".a", "feature/.hidden"]
            for branch in valid:
                root, parsed, error = await self.app.validate("push", {"root": str(self.client), "branch": branch})
                self.assertIsNone(error, branch)
            for branch in invalid:
                root, parsed, error = await self.app.validate("push", {"root": str(self.client), "branch": branch})
                self.assertEqual(error, "invalid_arguments", branch)

        async def test_schema_additional_properties_and_tools(self):
            fetchSchema = self.app.schema("fetch")
            pushSchema = self.app.schema("push")
            self.assertFalse(fetchSchema["additionalProperties"])
            self.assertFalse(pushSchema["additionalProperties"])
            self.assertEqual(pushSchema["required"], ["branch"])
            result = await self.app.execute("fetch", {"root": str(self.client), "unknown": 1})
            self.assertEqual(result["status"], "invalid_arguments")
            self.assertEqual(result["argv"], [])

        async def test_root_required_and_unauthorized_root(self):
            secondRemote = self.root / "second-remote.git"
            secondClient = self.root / "second-client"
            self.run_git(["init", "--quiet", "--bare", str(secondRemote)], self.root)
            self.run_git(["init", "--quiet", str(secondClient)], self.root)
            app = GitMcp({
                "repos": [self.config["repos"][0], {"root": str(secondClient), "gitDir": str(secondClient / ".git"), "commonDir": str(secondClient / ".git")}],
                "owners": ["acme"],
                "knownHosts": "/dev/null",
            }, self.gitBin, self.sshBin, self.trueBin, self.falseBin)
            result = await app.execute("fetch", {})
            self.assertEqual(result["status"], "root_required")
            result2 = await app.execute("fetch", {"root": "/not/configured"})
            self.assertEqual(result2["status"], "unauthorized_root")

        async def test_jail_wraps_every_invocation_with_bwrap_prefix_and_env(self):
            argsFile = self.root / "jail.args"
            tokens = ["--one", "--two", "value"]
            argsFile.write_bytes(b"\0".join(t.encode() for t in tokens) + b"\0")
            jailedConfig = {**self.config, "jail": {"bwrap": self.bwrapBin, "argsFile": str(argsFile)}}
            jailedApp = GitMcp(jailedConfig, self.gitBin, self.sshBin, self.trueBin, self.falseBin)
            result = await jailedApp.execute("fetch", {"root": str(self.client)})
            argv = result["argv"]
            self.assertEqual(argv[0], str(Path(self.bwrapBin).resolve()))
            self.assertEqual(argv[1:4], tokens)
            self.assertEqual(argv[4], "--clearenv")
            i = 5
            env = {}
            while argv[i] == "--setenv":
                env[argv[i + 1]] = argv[i + 2]
                i += 3
            self.assertEqual(argv[i], "--chdir")
            self.assertEqual(argv[i + 1], "/")
            self.assertEqual(argv[i + 2], "--")
            inner = argv[i + 3:]
            self.assertEqual(inner, self.expected_fetch_argv(tags=False))
            self.assertEqual(set(env), {"PATH", "HOME", "GIT_CONFIG_NOSYSTEM", "GIT_CONFIG_GLOBAL", "GIT_TERMINAL_PROMPT",
                                         "GIT_ASKPASS", "SSH_ASKPASS", "SSH_ASKPASS_REQUIRE", "GIT_ALLOW_PROTOCOL",
                                         "GIT_PROTOCOL_FROM_USER", "GIT_NO_REPLACE_OBJECTS", "GIT_COMMON_DIR",
                                         "GIT_SSH_VARIANT", "GIT_SSH_COMMAND", "LANG", "LC_ALL"})
            self.assertEqual(env["HOME"], "/tmp")
            self.assertEqual(env["GIT_COMMON_DIR"], str(self.client / ".git"))
            records = [json.loads(line) for line in self.bwrapRecord.read_text().splitlines()]
            self.assertTrue(records)
            self.assertEqual(records[-1]["chdir"], "/")
            self.assertEqual(records[-1]["env"]["HOME"], "/tmp")

        def test_jail_args_file_unreadable_raises_value_error(self):
            argsDir = self.root / "unreadable-jail-args"
            argsDir.mkdir()
            with self.assertRaises(ValueError):
                GitMcp({**self.config, "jail": {"bwrap": self.bwrapBin, "argsFile": str(argsDir)}}, self.gitBin, self.sshBin, self.trueBin, self.falseBin)

        def test_cli_reports_invalid_config_for_unreadable_jail_args(self):
            argsDir = self.root / "cli-unreadable-jail-args"
            argsDir.mkdir()
            config = {**self.config, "jail": {"bwrap": self.bwrapBin, "argsFile": str(argsDir)}}
            configFile = self.root / "cli-config.json"
            configFile.write_text(json.dumps(config))
            result = subprocess.run([self.testServerBin, "--config", str(configFile)], capture_output=True, text=True, timeout=10)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("invalid config", result.stderr)
            self.assertNotIn("Traceback", result.stderr)

        def test_runtime_value_error_after_startup_is_not_reported_as_invalid_config(self):
            configFile = self.root / "runtime-value-error-config.json"
            configFile.write_text(json.dumps(self.config))

            def raise_after_closing(coro):
                coro.close()
                raise ValueError("boom")

            with mock.patch.object(server, "asyncio") as fakeAsyncio, \
                 mock.patch.object(sys, "argv", ["git-mcp", "--config", str(configFile)]):
                fakeAsyncio.run.side_effect = raise_after_closing
                with self.assertRaises(ValueError):
                    server.cli()

        def test_config_validation_rejects_malformed_shapes(self):
            for bad in (
                {},
                {"repos": [], "owners": ["a"], "knownHosts": "/dev/null"},
                {"repos": [{"root": "rel", "gitDir": "/g", "commonDir": "/c"}], "owners": ["a"], "knownHosts": "/dev/null"},
                {"repos": self.config["repos"], "owners": [], "knownHosts": "/dev/null"},
                {"repos": self.config["repos"], "owners": ["a", "A"], "knownHosts": "/dev/null"},
                {"repos": self.config["repos"], "owners": ["a"], "knownHosts": "relative"},
                {"repos": self.config["repos"], "owners": ["a"], "knownHosts": "/dev/null", "sshAuthSock": "relative"},
                {"repos": self.config["repos"], "owners": ["a"], "knownHosts": "/dev/null", "jail": {"bwrap": "/x"}},
                {"repos": self.config["repos"], "owners": ["a"], "knownHosts": "/dev/null", "extra": 1},
                {"repos": self.config["repos"], "owners": ["a"], "knownHosts": "/dev/null", "identity": {"name": "N"}},
                {"repos": self.config["repos"], "owners": ["a"], "knownHosts": "/dev/null", "identity": {"name": "N", "email": "<x>"}},
                {"repos": self.config["repos"], "owners": ["a"], "knownHosts": "/dev/null", "identity": {"name": "", "email": "e"}},
            ):
                with self.assertRaises(ValueError, msg=bad):
                    GitMcp(bad, self.gitBin, self.sshBin, self.trueBin, self.falseBin)


    if __name__ == "__main__":
        unittest.main()
    '';
  };
  testProtocolSource = writeTextFile {
    name = "git-mcp-testProtocolSource";
    text = ''
    import asyncio
    import json
    import os
    import shutil
    import subprocess
    import tempfile
    import unittest
    from pathlib import Path


    class JsonRpcClient:
        def __init__(self, process):
            self.process = process
            self.ident = 0

        async def send(self, method, params=None):
            self.ident += 1
            line = {"jsonrpc": "2.0", "id": self.ident, "method": method}
            if params is not None:
                line["params"] = params
            self.process.stdin.write((json.dumps(line, separators=(",", ":")) + "\n").encode())
            await self.process.stdin.drain()
            return self.ident

        async def request(self, method, params=None, timeout=10):
            ident = await self.send(method, params)
            while True:
                raw = await asyncio.wait_for(self.process.stdout.readline(), timeout)
                if not raw:
                    raise AssertionError("server closed stdout")
                message = json.loads(raw)
                if message.get("id") == ident:
                    return message

        async def notification(self, method, params=None):
            line = {"jsonrpc": "2.0", "method": method}
            if params is not None:
                line["params"] = params
            self.process.stdin.write((json.dumps(line, separators=(",", ":")) + "\n").encode())
            await self.process.stdin.drain()


    class ProtocolTests(unittest.IsolatedAsyncioTestCase):
        def run_git(self, git_bin, args, cwd, home):
            subprocess.run([git_bin, *args], cwd=str(cwd),
                            env={"HOME": str(home), "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null", "PATH": os.path.dirname(git_bin)},
                            capture_output=True, text=True, check=True)

        async def launch(self, production=False, with_repo=False):
            root = Path(tempfile.mkdtemp(prefix="git-mcp-protocol-"))
            client = root / "client"
            client.mkdir()
            git_bin = os.environ["GIT_MCP_TEST_GIT"]
            home = root / "home"
            home.mkdir()
            if with_repo:
                self.run_git(git_bin, ["init", "--quiet", str(client)], root, home)
                self.run_git(git_bin, ["config", "user.email", "[email protected]"], client, home)
                self.run_git(git_bin, ["config", "user.name", "Test"], client, home)
                (client / "file.txt").write_text("content\n")
                self.run_git(git_bin, ["add", "file.txt"], client, home)
                self.run_git(git_bin, ["commit", "--quiet", "-m", "initial"], client, home)
                self.run_git(git_bin, ["remote", "add", "origin", "git@github.com:acme/demo.git"], client, home)
            config = {"repos": [{"root": str(client), "gitDir": str(client / ".git"), "commonDir": str(client / ".git")}],
                      "owners": ["acme"], "knownHosts": "/dev/null"}
            config_file = root / "config.json"
            config_file.write_text(json.dumps(config))
            executable = os.environ["GIT_MCP_PRODUCTION_SERVER" if production else "GIT_MCP_TEST_SERVER"]
            process = await asyncio.create_subprocess_exec(
                executable, "--config", str(config_file), stdin=asyncio.subprocess.PIPE,
                stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE, limit=2 * 1024 * 1024)
            return root, client, process, JsonRpcClient(process)

        async def finish(self, root, process):
            if process.stdin and not process.stdin.is_closing():
                process.stdin.close()
            natural_error = None
            try:
                await asyncio.wait_for(process.wait(), 2)
            except asyncio.TimeoutError as error:
                natural_error = error
            finally:
                if natural_error is not None:
                    process.terminate()
                    try:
                        await asyncio.wait_for(process.wait(), 2)
                    except asyncio.TimeoutError:
                        process.kill()
                        await asyncio.wait_for(process.wait(), 2)
            stderr = await asyncio.wait_for(process.stderr.read(4097), 1)
            self.assertLessEqual(len(stderr), 4096)
            if natural_error is not None:
                self.fail("server did not exit naturally after stdin EOF")
            self.assertIsNotNone(process.returncode)
            shutil.rmtree(root)

        async def test_installed_server_protocol_tools_and_roundtrip(self):
            root, client, process, clientRpc = await self.launch(with_repo=True)
            try:
                initialized = await clientRpc.request("initialize", {"protocolVersion": "2025-11-25", "capabilities": {}, "clientInfo": {"name": "test", "version": "1"}})
                self.assertEqual(initialized["result"]["protocolVersion"], "2025-11-25")
                await clientRpc.notification("notifications/initialized")
                self.assertIn("result", await clientRpc.request("ping"))
                listed = (await clientRpc.request("tools/list"))["result"]["tools"]
                self.assertEqual({tool["name"] for tool in listed}, {"fetch", "push", "commit", "switch"})
                for tool in listed:
                    self.assertEqual(tool["inputSchema"]["type"], "object")
                    self.assertFalse(tool["inputSchema"]["additionalProperties"])
                git_bin = os.environ["GIT_MCP_TEST_GIT"]
                bare = root / "remote.git"
                self.run_git(git_bin, ["init", "--quiet", "--bare", str(bare)], root, root / "home")
                mapPath = Path("/tmp/.git-mcp-ssh-map.json")
                mapPath.write_text(json.dumps({"/acme/demo.git": str(bare)}))
                try:
                    bad = await clientRpc.request("tools/call", {"name": "fetch", "arguments": {"root": "/not/configured"}})
                    self.assertTrue(bad["result"]["isError"])
                    self.assertEqual(json.loads(bad["result"]["content"][0]["text"])["status"], "unauthorized_root")
                    good = await clientRpc.request("tools/call", {"name": "fetch", "arguments": {"root": str(client)}})
                    content = json.loads(good["result"]["content"][0]["text"])
                    self.assertEqual(content["schemaVersion"], 1)
                    self.assertFalse(good["result"]["isError"])
                finally:
                    if mapPath.exists():
                        mapPath.unlink()
            finally:
                await self.finish(root, process)

        async def test_long_call_reports_progress(self):
            root, client, process, clientRpc = await self.launch(with_repo=True)
            try:
                await clientRpc.request("initialize", {"protocolVersion": "2025-11-25", "capabilities": {}, "clientInfo": {"name": "test", "version": "1"}})
                await clientRpc.notification("notifications/initialized")
                git_bin = os.environ["GIT_MCP_TEST_GIT"]
                bare = root / "remote.git"
                self.run_git(git_bin, ["init", "--quiet", "--bare", str(bare)], root, root / "home")
                mapPath = Path("/tmp/.git-mcp-ssh-map.json")
                delayPath = Path("/tmp/.git-mcp-ssh-delay")
                mapPath.write_text(json.dumps({"/acme/demo.git": str(bare)}))
                delayPath.write_text("17")
                try:
                    request_id = await clientRpc.send("tools/call", {"name": "fetch", "arguments": {"root": str(client)}, "_meta": {"progressToken": "tok"}})
                    progress = []
                    while True:
                        message = json.loads(await asyncio.wait_for(process.stdout.readline(), 30))
                        if message.get("method") == "notifications/progress":
                            progress.append(message["params"])
                        elif message.get("id") == request_id:
                            break
                    self.assertFalse(message["result"]["isError"])
                    self.assertGreaterEqual(len(progress), 1)
                    self.assertTrue(all(p["progressToken"] == "tok" for p in progress))
                    self.assertGreaterEqual(progress[0]["progress"], 15)
                    self.assertIn("fetch running", progress[0]["message"])
                finally:
                    mapPath.unlink(missing_ok=True)
                    delayPath.unlink(missing_ok=True)
            finally:
                await self.finish(root, process)

        async def test_active_eof_exits(self):
            root, client, process, clientRpc = await self.launch()
            try:
                await clientRpc.request("initialize", {"protocolVersion": "2025-11-25", "capabilities": {}, "clientInfo": {"name": "test", "version": "1"}})
                await clientRpc.notification("notifications/initialized")
            finally:
                await self.finish(root, process)

        async def test_production_initialize_list_ping_and_eof(self):
            root, client, process, clientRpc = await self.launch(production=True)
            try:
                await clientRpc.request("initialize", {"protocolVersion": "2025-11-25", "capabilities": {}, "clientInfo": {"name": "test", "version": "1"}})
                await clientRpc.notification("notifications/initialized")
                listed = (await clientRpc.request("tools/list"))["result"]["tools"]
                self.assertEqual({tool["name"] for tool in listed}, {"fetch", "push", "commit", "switch"})
                self.assertIn("result", await clientRpc.request("ping"))
                bad = await clientRpc.request("tools/call", {"name": "push", "arguments": {"root": str(client)}})
                self.assertTrue(bad["result"]["isError"])
            finally:
                await self.finish(root, process)


    if __name__ == "__main__":
        unittest.main()
    '';
  };
  testServer = git-mcp.override { openssh = fakeSsh; };
  testSource = runCommand "git-mcp-test-source" {} ''
    mkdir -p $out/tests
    cp ${git-mcp.src}/server.py $out/server.py
    cp ${testServerSource} $out/tests/test_server.py
    cp ${testProtocolSource} $out/tests/test_protocol.py
  '';
in
runCommand "git-mcp-check" {
  src = testSource;
  nativeBuildInputs = [ python git-mcp testServer ];
} ''
  export PYTHONDONTWRITEBYTECODE=1
  export PYTHONPATH=$src
  export GIT_MCP_TEST_GIT=${git}/bin/git
  export GIT_MCP_TEST_SSH=${fakeSsh}/bin/ssh
  export GIT_MCP_TEST_TRUE=${coreutils}/bin/true
  export GIT_MCP_TEST_FALSE=${coreutils}/bin/false
  export GIT_MCP_TEST_BWRAP=${fakeBwrap}/bin/bwrap
  export GIT_MCP_TEST_SERVER=${testServer}/bin/git-mcp
  export GIT_MCP_PRODUCTION_SERVER=${git-mcp}/bin/git-mcp
  help="$(${git-mcp}/bin/git-mcp --help)"
  printf '%s\n' "$help" | grep -F -- '--config CONFIG'
  grep -F '"${git}/bin/git"' ${git-mcp}/libexec/git-mcp/server.py
  grep -F '"${openssh}/bin/ssh"' ${git-mcp}/libexec/git-mcp/server.py
  if printf '%s\n' "$help" | grep -E -- '--(git|ssh|override|root)'; then
    echo 'unexpected public option' >&2
    exit 1
  fi
  ${python.interpreter} -B -c 'import importlib.metadata, mcp; assert importlib.metadata.version("mcp") == "2.3.0"'
  test_log=$(mktemp)
  if ! ${python.interpreter} -B -m unittest discover -s $src/tests -v 2>&1 | tee "$test_log"; then
    exit 1
  fi
  if grep -E '(^| )[0-9]+ skipped|skipped ' "$test_log"; then
    echo 'skipped tests are not allowed' >&2
    exit 1
  fi
  touch $out
''
