{ runCommand, writeText, writeTextFile, python3Packages, nix-mcp, nix, cacert, coreutils, systemd, bash }:
let
  python = python3Packages.python.withPackages (ps: [ ps.mcp ]);
  fakeNixText = ''
    import json
    import os
    import signal
    import subprocess
    import sys
    import time
    from pathlib import Path


    def load_config(root):
        path = Path(root) / ".nix-mcp-test.json"
        if not path.is_file():
            return {}
        return json.loads(path.read_text(encoding="utf-8"))


    def record(root, argv, stdin_eof):
        path = Path(root) / ".nix-mcp-invocations.jsonl"
        item = {"argv": argv, "cwd": os.getcwd(), "environment": dict(sorted(os.environ.items())),
                "stdin_eof": stdin_eof, "pid": os.getpid(), "pgid": os.getpgid(0)}
        with path.open("a", encoding="utf-8") as stream:
            stream.write(json.dumps(item, sort_keys=True) + "\n")


    def main():
        root = os.getcwd()
        config = load_config(root)
        mode = config.get("mode", "json")
        argv = sys.argv[1:]
        record(root, argv, True)
        if mode == "wait":
            signal.signal(signal.SIGTERM, signal.SIG_IGN)
            time.sleep(float(config.get("seconds", 120)))
        elif mode == "term-resistant":
            signal.signal(signal.SIGTERM, signal.SIG_IGN)
            child = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(120)"])
            (Path(root) / ".nix-mcp-descendant").write_text(str(child.pid))
            time.sleep(120)
        elif mode == "parent-exits":
            child = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(120)"])
            (Path(root) / ".nix-mcp-descendant").write_text(str(child.pid))
            return 0
        elif mode == "invalid-utf8":
            sys.stdout.buffer.write(b"\xff\xfe")
            return 0
        elif mode == "invalid-json-utf8":
            sys.stdout.buffer.write(b'{"value":"\xff"}')
            return 0
        elif mode == "text":
            print("not json")
            return 0
        elif mode == "nonzero":
            print("failure", file=sys.stderr)
            return int(config.get("code", 17))
        elif mode in {"stdout-flood", "stderr-flood", "both-flood"}:
            if mode in {"stdout-flood", "both-flood"}:
                sys.stdout.write("x" * 100000)
            if mode in {"stderr-flood", "both-flood"}:
                sys.stderr.write("y" * 100000)
            return int(config.get("code", 0))
        elif mode == "partial":
            sys.stdout.write('{"partial":')
            return 0
        elif "print-dev-env" in argv:
            sys.stdout.write(config.get("devEnv", ""))
        elif "eval" in argv and "--raw" in argv:
            sys.stdout.write(config.get("program", ""))
        else:
            sys.stdout.write(config.get("preamble", ""))
            json.dump(config.get("result", {"ok": True}), sys.stdout, separators=(",", ":"))
            sys.stdout.write("\n")
        return 0


    if __name__ == "__main__":
        raise SystemExit(main())
  '';
  fakeNixSource = writeText "fake_nix.py" fakeNixText;
  fakeBwrapText = ''
    import os
    import sys


    def main():
        argv = sys.argv[1:]
        binds = {}
        env = dict(os.environ)
        chdir = None
        exec_argv = None
        index = 0
        while index < len(argv):
            token = argv[index]
            if token == "--ro-bind":
                binds[argv[index + 2]] = argv[index + 1]
                index += 3
            elif token == "--clearenv":
                # bwrap applies args in order: --clearenv wipes whatever --setenv came
                # before it; only --setenv entries after it survive. Mirror that here so
                # tests can catch a --setenv placed on the wrong side of --clearenv.
                env = {}
                index += 1
            elif token == "--setenv":
                env[argv[index + 1]] = argv[index + 2]
                index += 3
            elif token == "--chdir":
                chdir = argv[index + 1]
                index += 2
            elif token == "--":
                exec_argv = list(argv[index + 1:])
                break
            else:
                index += 1
        env_sh_src = binds.get("/run/nix-mcp/env.sh")
        if env_sh_src and chdir:
            with open(env_sh_src, "rb") as source, open(os.path.join(chdir, ".nix-mcp-env-sh-content"), "wb") as copy:
                copy.write(source.read())
        if chdir:
            os.chdir(chdir)
        resolved = []
        for part in exec_argv:
            for dst, src in binds.items():
                part = part.replace(dst, src)
            resolved.append(part)
        os.execvpe(resolved[0], resolved, env)


    if __name__ == "__main__":
        main()
  '';
  fakeBwrapSource = writeText "fake_bwrap.py" fakeBwrapText;
  fakeNix = writeTextFile {
    name = "nix-mcp-test-nix";
    destination = "/bin/nix";
    executable = true;
    text = "#!${python.interpreter}\n${fakeNixText}";
  };
  testServerSource = writeTextFile {
    name = "nix-mcp-testServerSource";
    text = ''
    import asyncio
    import json
    import os
    import platform
    import shutil
    import signal
    import stat
    import sys
    import tempfile
    import unittest
    from pathlib import Path
    from unittest import mock

    sys.path.insert(0, str(Path(__file__).parents[1]))
    from server import LIMIT, NixMcp


    class ServerTests(unittest.IsolatedAsyncioTestCase):
        async def asyncSetUp(self):
            self.d = tempfile.TemporaryDirectory()
            self.p = Path(self.d.name)
            (self.p / "flake.nix").write_text("{}")
            (self.p / "tools" / "cli").mkdir(parents=True)
            (self.p / "web").mkdir()
            (self.p / "web" / "package.json").write_text("{}")
            (self.p / "rust").mkdir()
            (self.p / "rust" / "Cargo.toml").write_text("")
            (self.p / "java").mkdir()
            (self.p / "java" / "pom.xml").write_text("")
            (self.p / "db").mkdir()
            (self.p / "py").mkdir()
            (self.p / "py" / "pyproject.toml").write_text("")
            (self.p / "kt").mkdir()
            (self.p / "kt" / "settings.gradle.kts").write_text("")
            (self.p / "kt" / "gradlew").write_text("")
            (self.p / "mk").mkdir()
            (self.p / "mk" / "Makefile").write_text("")
            (self.p / "el" / "sub").mkdir(parents=True)
            (self.p / "el" / "foo-test.el").write_text("")
            (self.p / "el" / "foo-test.txt").write_text("")
            (self.p / "el" / "sub" / "bar-test.el").write_text("")
            outside = Path(tempfile.mkdtemp())
            self.addCleanup(shutil.rmtree, outside)
            (outside / "secret.el").write_text("")
            (self.p / "el" / "escape.el").symlink_to(outside / "secret.el")
            source = Path(__file__).with_name("fake_nix.py")
            self.fake = self.p / "fake-nix"
            self.fake.write_text(f"#!{sys.executable}\n" + source.read_text())
            self.fake.chmod(self.fake.stat().st_mode | stat.S_IXUSR)
            self.c = tempfile.TemporaryDirectory()
            self.cache = Path(self.c.name) / "nix-mcp"
            self.app = NixMcp({"roots": [str(self.p)]}, str(self.fake), str(self.cache))

        async def asyncTearDown(self):
            self.d.cleanup()
            self.c.cleanup()

        def config(self, value):
            (self.p / ".nix-mcp-test.json").write_text(json.dumps(value))

        def records(self):
            return [json.loads(line) for line in (self.p / ".nix-mcp-invocations.jsonl").read_text().splitlines()]

        def devshell_records(self, root):
            path = Path(root) / ".nix-mcp-devshell-invocations.jsonl"
            return [json.loads(line) for line in path.read_text().splitlines()]

        async def test_all_commands_exact_invocations_and_environment(self):
            root = str(self.p)
            cases = {
                "flake_metadata": {},
                "flake_show": {},
                "flake_check": {},
                "eval": {"attribute": "packages.x86_64-linux.nix-mcp"},
                "build": {"devShell": "ci", "attributes": ["packages.x86_64-linux.nix-mcp", "checks.x86_64-linux.nix-mcp"]},
                "develop": {"devShell": "ci"},
                "run": {"app": "test", "emacsArguments": ["--batch", "--eval", "(progn (require (quote package)) (package-initialize) (require (quote merrinx-config)))", "--load", "/tmp/org-planning-validation.el", "--funcall", "ert-run-tests-batch-and-exit"]},
                "sbt": {"devShell": "ci", "tasks": ["scalafixAll", "core/test", "scalafmtAll"]},
                "cabal": {"devShell": "haskell", "projectDir": "tools/cli", "command": "test", "targets": ["all"]},
                "npm": {"devShell": "ci", "projectDir": "web", "command": "vitest", "files": ["src/a.test.ts"]},
                "cargo": {"devShell": "rust", "projectDir": "rust", "command": "test", "filter": "parser::tests"},
                "maven": {"devShell": "java", "projectDir": "java", "command": "test", "tests": ["FooTest", "BarTest#baz"]},
                "sql": {"devShell": "ci", "projectDir": "db", "command": "pg-prove", "paths": ["tests"]},
                "python": {"devShell": "ci", "projectDir": "py", "command": "pytest", "marker": "not integration", "paths": ["tests/unit"]},
                "make": {"devShell": "ci", "projectDir": "mk", "targets": ["lint", "test"]},
                "gradle": {"devShell": "ci", "projectDir": "kt", "command": "test", "tests": ["no.example.FooTest", "*BarTest"]},
                "emacs": {"devShell": "ci", "projectDir": "el", "steps": [{"load": "foo-test.el"}], "ert": True},
            }
            expected = {
                "flake_metadata": ["--option", "pure-eval", "true", "--option", "accept-flake-config", "false", "--option", "use-registries", "false", "--option", "allow-import-from-derivation", "true", "--option", "sandbox", "true", "flake", "metadata", "--json", "--no-update-lock-file", "--no-write-lock-file", root],
                "flake_show": ["--option", "pure-eval", "true", "--option", "accept-flake-config", "false", "--option", "use-registries", "false", "--option", "allow-import-from-derivation", "true", "--option", "sandbox", "true", "flake", "show", "--json", "--no-update-lock-file", "--no-write-lock-file", root],
                "flake_check": ["--option", "pure-eval", "true", "--option", "accept-flake-config", "false", "--option", "use-registries", "false", "--option", "allow-import-from-derivation", "true", "--option", "sandbox", "true", "flake", "check", "--keep-going", "--no-update-lock-file", "--no-write-lock-file", root],
                "eval": ["--option", "pure-eval", "true", "--option", "accept-flake-config", "false", "--option", "use-registries", "false", "--option", "allow-import-from-derivation", "true", "--option", "sandbox", "true", "eval", "--json", "--no-update-lock-file", "--no-write-lock-file", root + "#packages.x86_64-linux.nix-mcp"],
                "build": ["--option", "pure-eval", "true", "--option", "accept-flake-config", "false", "--option", "use-registries", "false", "--option", "allow-import-from-derivation", "true", "--option", "sandbox", "true", "develop", "--no-update-lock-file", "--no-write-lock-file", root + "#ci", "--command", self.app.nix, "--option", "pure-eval", "true", "--option", "accept-flake-config", "false", "--option", "use-registries", "false", "--option", "allow-import-from-derivation", "true", "--option", "sandbox", "true", "build", "--json", "--no-link", "--no-update-lock-file", "--no-write-lock-file", root + "#packages.x86_64-linux.nix-mcp", root + "#checks.x86_64-linux.nix-mcp"],
                "develop": ["--option", "pure-eval", "true", "--option", "accept-flake-config", "false", "--option", "use-registries", "false", "--option", "allow-import-from-derivation", "true", "--option", "sandbox", "true", "develop", "--no-update-lock-file", "--no-write-lock-file", root + "#ci", "--command", "true"],
                "run": ["--option", "pure-eval", "true", "--option", "accept-flake-config", "false", "--option", "use-registries", "false", "--option", "allow-import-from-derivation", "true", "--option", "sandbox", "true", "run", "--no-update-lock-file", "--no-write-lock-file", root + "#test", "--", "--batch", "--eval", "(progn (require (quote package)) (package-initialize) (require (quote merrinx-config)))", "--load", "/tmp/org-planning-validation.el", "--funcall", "ert-run-tests-batch-and-exit"],
                "sbt": ["--option", "pure-eval", "true", "--option", "accept-flake-config", "false", "--option", "use-registries", "false", "--option", "allow-import-from-derivation", "true", "--option", "sandbox", "true", "develop", "--no-update-lock-file", "--no-write-lock-file", root + "#ci", "--command", "sbtn", "scalafixAll", "core/test", "scalafmtAll"],
                "cabal": ["--option", "pure-eval", "true", "--option", "accept-flake-config", "false", "--option", "use-registries", "false", "--option", "allow-import-from-derivation", "true", "--option", "sandbox", "true", "develop", "--no-update-lock-file", "--no-write-lock-file", root + "#haskell", "--command", "cabal", "--project-dir=tools/cli", "test", "all", "--test-show-details=streaming"],
                "npm": ["--option", "pure-eval", "true", "--option", "accept-flake-config", "false", "--option", "use-registries", "false", "--option", "allow-import-from-derivation", "true", "--option", "sandbox", "true", "develop", "--no-update-lock-file", "--no-write-lock-file", root + "#ci", "--command", "env", "--chdir=web", "npm", "exec", "--no", "--", "vitest", "run", "src/a.test.ts"],
                "cargo": ["--option", "pure-eval", "true", "--option", "accept-flake-config", "false", "--option", "use-registries", "false", "--option", "allow-import-from-derivation", "true", "--option", "sandbox", "true", "develop", "--no-update-lock-file", "--no-write-lock-file", root + "#rust", "--command", "env", "--chdir=rust", "cargo", "test", "--locked", "parser::tests"],
                "maven": ["--option", "pure-eval", "true", "--option", "accept-flake-config", "false", "--option", "use-registries", "false", "--option", "allow-import-from-derivation", "true", "--option", "sandbox", "true", "develop", "--no-update-lock-file", "--no-write-lock-file", root + "#java", "--command", "env", "--chdir=java", "mvn", "-B", "--no-transfer-progress", "test", "-Dtest=FooTest,BarTest#baz", "-Dsurefire.failIfNoSpecifiedTests=false"],
                "sql": ["--option", "pure-eval", "true", "--option", "accept-flake-config", "false", "--option", "use-registries", "false", "--option", "allow-import-from-derivation", "true", "--option", "sandbox", "true", "develop", "--no-update-lock-file", "--no-write-lock-file", root + "#ci", "--command", "env", "--chdir=db", "pg_prove", "--nocolor", "--recurse", "--ext", ".sql", "tests"],
                "python": ["--option", "pure-eval", "true", "--option", "accept-flake-config", "false", "--option", "use-registries", "false", "--option", "allow-import-from-derivation", "true", "--option", "sandbox", "true", "develop", "--no-update-lock-file", "--no-write-lock-file", root + "#ci", "--command", "env", "--chdir=py", "uv", "run", "--locked", "pytest", "-m", "not integration", "tests/unit"],
                "make": ["--option", "pure-eval", "true", "--option", "accept-flake-config", "false", "--option", "use-registries", "false", "--option", "allow-import-from-derivation", "true", "--option", "sandbox", "true", "develop", "--no-update-lock-file", "--no-write-lock-file", root + "#ci", "--command", "env", "--chdir=mk", "make", "lint", "test"],
                "gradle": ["--option", "pure-eval", "true", "--option", "accept-flake-config", "false", "--option", "use-registries", "false", "--option", "allow-import-from-derivation", "true", "--option", "sandbox", "true", "develop", "--no-update-lock-file", "--no-write-lock-file", root + "#ci", "--command", "env", "--chdir=kt", "./gradlew", "--no-daemon", "--console=plain", "test", "--tests", "no.example.FooTest", "--tests", "*BarTest"],
                "emacs": ["--option", "pure-eval", "true", "--option", "accept-flake-config", "false", "--option", "use-registries", "false", "--option", "allow-import-from-derivation", "true", "--option", "sandbox", "true", "develop", "--no-update-lock-file", "--no-write-lock-file", root + "#ci", "--command", "env", "--chdir=el", "emacs", "--batch", "-L", ".", "--load", "foo-test.el", "--funcall", "ert-run-tests-batch-and-exit"],
            }
            for tool, extra in cases.items():
                result = await self.app.execute(tool, {"root": root, **extra})
                self.assertEqual(result["status"], "ok", tool)
                record = self.records()[-1]
                self.assertEqual(record["argv"], expected[tool])
                self.assertEqual(record["cwd"], root)
                self.assertTrue(record["stdin_eof"])
                self.assertEqual(set(record["environment"]), {"GIT_TERMINAL_PROMPT", "HOME", "LANG", "LC_ALL", "NIX_SSL_CERT_FILE", "NIX_USER_CONF_FILES", "PATH", "PYTHONNOUSERSITE", "TMPDIR", "XDG_CACHE_HOME", "XDG_CONFIG_HOME", "XDG_DATA_HOME"})
                self.assertEqual(record["environment"]["NIX_SSL_CERT_FILE"], "__CACERT__")
                self.assertFalse(Path(record["environment"]["TMPDIR"]).exists())
                for key in ("XDG_CONFIG_HOME", "XDG_DATA_HOME", "NIX_USER_CONF_FILES"):
                    self.assertEqual(record["environment"][key], record["environment"]["TMPDIR"])
                self.assertEqual(record["environment"]["HOME"], str(self.cache / "home"))
                self.assertEqual(record["environment"]["XDG_CACHE_HOME"], str(self.cache / "home" / ".cache"))
                self.assertTrue((self.cache / "home").is_dir())
                self.assertEqual(stat.S_IMODE((self.cache / "home").stat().st_mode), 0o700)

        def test_cache_directory_must_be_absolute(self):
            for cache in ("relative/cache", "/tmp/bad\x01cache"):
                with self.assertRaises(ValueError):
                    NixMcp({"roots": [str(self.p)]}, str(self.fake), cache)

        async def test_run_accepts_supported_emacs_validations_only(self):
            root = str(self.p)
            base = {"root": root, "app": "test"}
            init = "(progn (require (quote package)) (package-initialize) (require (quote merrinx-config)))"
            for arguments in (
                ["--batch", "--eval", init, "--load", "/tmp/org-roam-first-use.el"],
                ["--batch", "--eval", init, "--load", "/tmp/org-planning-validation.el", "--funcall", "ert-run-tests-batch-and-exit"],
            ):
                result = await self.app.execute("run", {**base, "emacsArguments": arguments})
                self.assertEqual(result["status"], "ok")
            accepted = len(self.records())
            for arguments in (
                ["--batch", "--eval", "(delete-file \"/tmp/data\")", "--load", "/tmp/test.el"],
                ["--batch", "--load", "/tmp/test.el"],
                ["--batch", "--load", "/home/user/test.el"],
                ["--batch", "--load", "/tmp/subdir/test.el"],
                ["--batch", "--eval", init, "--load", "/tmp/other.el"],
                ["--batch", "--load", "/tmp/test.el", "--funcall", "shell-command"],
                ["--batch", "--load", "/tmp/test.el", "--eval", init],
            ):
                result = await self.app.execute("run", {**base, "emacsArguments": arguments})
                self.assertEqual(result["status"], "invalid_arguments")
            self.assertEqual((await self.app.execute("run", {**base, "app": "other", "emacsArguments": ["--batch", "--load", "/tmp/test.el"]}))["status"], "invalid_arguments")
            self.assertEqual(len(self.records()), accepted)

        async def test_cabal_build_and_rejections(self):
            root = str(self.p)
            result = await self.app.execute("cabal", {"root": root, "command": "build", "targets": ["all", "nmkp-cli:exe:nmkp"]})
            self.assertEqual(result["status"], "ok")
            self.assertEqual(self.records()[-1]["argv"][-7:], ["--no-write-lock-file", root, "--command", "cabal", "build", "all", "nmkp-cli:exe:nmkp"])
            (self.p / "tools" / "escape").symlink_to(tempfile.gettempdir())
            accepted = len(self.records())
            for extra in (
                {"command": "repl", "targets": ["all"]},
                {"command": "build", "targets": []},
                {"command": "build", "targets": ["--enable-tests"]},
                {"command": "build", "targets": ["all;rm"]},
                {"command": "build", "targets": ["all", "all"]},
                {"command": "build", "targets": ["all"], "projectDir": "../outside"},
                {"command": "build", "targets": ["all"], "projectDir": "tools/../.."},
                {"command": "build", "targets": ["all"], "projectDir": "/tmp"},
                {"command": "build", "targets": ["all"], "projectDir": "tools/missing"},
                {"command": "build", "targets": ["all"], "projectDir": "tools/escape"},
                {"command": "build", "targets": ["all"], "projectDir": "flake.nix"},
                {"command": "build", "targets": ["all"], "flags": ["-O0"]},
            ):
                result = await self.app.execute("cabal", {"root": root, **extra})
                self.assertEqual(result["status"], "invalid_arguments", extra)
            self.assertEqual(len(self.records()), accepted)

        async def test_npm_fixed_commands_and_rejections(self):
            root = str(self.p)
            (self.p / "package.json").write_text("{}")
            for command, tail in (
                ("ci", ["npm", "ci"]),
                ("vitest", ["npm", "exec", "--no", "--", "vitest", "run"]),
                ("vue-tsc", ["npm", "exec", "--no", "--", "vue-tsc", "--noEmit"]),
                ("eslint", ["npm", "exec", "--no", "--", "eslint", ".", "--no-cache"]),
                ("prettier", ["npm", "exec", "--no", "--", "prettier", "--check", "."]),
                ("vite-build", ["npm", "exec", "--no", "--", "vite", "build"]),
            ):
                result = await self.app.execute("npm", {"root": root, "command": command})
                self.assertEqual(result["status"], "ok", command)
                self.assertEqual(self.records()[-1]["argv"][-len(tail) - 2:], [root, "--command", *tail])
            self.assertEqual(self.app.schema("npm")["required"], ["command"])
            (self.p / "escape").symlink_to(tempfile.gettempdir())
            accepted = len(self.records())
            for extra in (
                {},
                {"command": "install"},
                {"command": "run"},
                {"command": ["ci"]},
                {"command": "eslint", "files": ["src"]},
                {"command": "vitest", "files": []},
                {"command": "vitest", "files": ["-u"]},
                {"command": "vitest", "files": ["--update"]},
                {"command": "vitest", "files": ["../outside"]},
                {"command": "vitest", "files": ["src/../.."]},
                {"command": "vitest", "files": ["/tmp/a.test.ts"]},
                {"command": "vitest", "files": ["a;b"]},
                {"command": "vitest", "files": ["a", "a"]},
                {"command": "vitest", "files": [1]},
                {"command": "vitest", "files": "src"},
                {"command": "ci", "projectDir": "tools/cli"},
                {"command": "ci", "projectDir": "../outside"},
                {"command": "ci", "projectDir": "/tmp"},
                {"command": "ci", "projectDir": "web/missing"},
                {"command": "ci", "projectDir": "escape"},
                {"command": "ci", "projectDir": "web/package.json"},
                {"command": "ci", "args": ["--force"]},
            ):
                result = await self.app.execute("npm", {"root": root, **extra})
                self.assertEqual(result["status"], "invalid_arguments", extra)
            (self.p / "package.json").unlink()
            self.assertEqual((await self.app.execute("npm", {"root": root, "command": "ci"}))["status"], "invalid_arguments")
            self.assertEqual(len(self.records()), accepted)

        async def test_cargo_maven_sql_commands_and_rejections(self):
            root = str(self.p)
            (self.p / "Cargo.toml").write_text("")
            (self.p / "pom.xml").write_text("")
            for tool, extra, tail in (
                ("cargo", {"command": "build"}, ["cargo", "build", "--locked"]),
                ("cargo", {"command": "test"}, ["cargo", "test", "--locked"]),
                ("cargo", {"command": "clippy"}, ["cargo", "clippy", "--locked", "--all-targets"]),
                ("cargo", {"command": "fmt-check"}, ["cargo", "fmt", "--check"]),
                ("maven", {"command": "compile"}, ["mvn", "-B", "--no-transfer-progress", "compile"]),
                ("maven", {"command": "verify", "tests": ["com.example.*IT"]}, ["mvn", "-B", "--no-transfer-progress", "verify", "-Dtest=com.example.*IT", "-Dsurefire.failIfNoSpecifiedTests=false"]),
                ("sql", {"command": "sqlfluff-lint"}, ["sqlfluff", "lint", "--nocolor", "."]),
                ("sql", {"command": "sqlfluff-lint", "dialect": "postgres", "paths": ["db/migrations", "db/views.sql"]}, ["sqlfluff", "lint", "--nocolor", "--dialect", "postgres", "db/migrations", "db/views.sql"]),
            ):
                result = await self.app.execute(tool, {"root": root, **extra})
                self.assertEqual(result["status"], "ok", (tool, extra))
                self.assertEqual(self.records()[-1]["argv"][-len(tail) - 2:], [root, "--command", *tail])
            for tool in ("cargo", "maven", "sql"):
                self.assertEqual(self.app.schema(tool)["required"], ["command"])
            accepted = len(self.records())
            for tool, extra in (
                ("cargo", {}),
                ("cargo", {"command": "run"}),
                ("cargo", {"command": "install"}),
                ("cargo", {"command": "build", "filter": "a"}),
                ("cargo", {"command": "test", "filter": "--nocapture"}),
                ("cargo", {"command": "test", "filter": "a b"}),
                ("cargo", {"command": "test", "filter": ["a"]}),
                ("cargo", {"command": "test", "args": ["--release"]}),
                ("cargo", {"command": "test", "projectDir": "web"}),
                ("cargo", {"command": "test", "projectDir": "../outside"}),
                ("maven", {"command": "deploy"}),
                ("maven", {"command": "clean"}),
                ("maven", {"command": "compile", "tests": ["FooTest"]}),
                ("maven", {"command": "test", "tests": ["-Dmaven.test.skip=true"]}),
                ("maven", {"command": "test", "tests": ["A,B"]}),
                ("maven", {"command": "test", "tests": []}),
                ("maven", {"command": "test", "tests": ["A", "A"]}),
                ("maven", {"command": "test", "projectDir": "web"}),
                ("maven", {"command": "test", "goals": ["deploy"]}),
                ("sql", {"command": "sqlfluff-fix"}),
                ("sql", {"command": "pg-prove"}),
                ("sql", {"command": "pg-prove", "paths": ["../outside"]}),
                ("sql", {"command": "pg-prove", "paths": ["/tmp/t.sql"]}),
                ("sql", {"command": "pg-prove", "paths": ["-d"]}),
                ("sql", {"command": "pg-prove", "paths": ["t"], "dialect": "postgres"}),
                ("sql", {"command": "sqlfluff-lint", "dialect": "--rules"}),
                ("sql", {"command": "sqlfluff-lint", "paths": "db"}),
                ("sql", {"command": "sqlfluff-lint", "projectDir": "db/missing"}),
            ):
                result = await self.app.execute(tool, {"root": root, **extra})
                self.assertEqual(result["status"], "invalid_arguments", (tool, extra))
            (self.p / "Cargo.toml").unlink()
            (self.p / "pom.xml").unlink()
            self.assertEqual((await self.app.execute("cargo", {"root": root, "command": "build"}))["status"], "invalid_arguments")
            self.assertEqual((await self.app.execute("maven", {"root": root, "command": "test"}))["status"], "invalid_arguments")
            self.assertEqual(len(self.records()), accepted)

        async def test_python_make_gradle_npm_script_commands_and_rejections(self):
            root = str(self.p)
            scripts = ["typecheck", "format:check", "imports:check", "dependencies:check", "test:run", "test:e2e:ci", "lint:fix", "test:watch", "test:e2e:ui", "dependencies:report", "dev", "postinstall"]
            (self.p / "web" / "package.json").write_text(json.dumps({"scripts": {name: "true" for name in scripts}}))
            for tool, extra, tail in (
                ("python", {"projectDir": "py", "command": "ruff-check"}, ["env", "--chdir=py", "uv", "run", "--locked", "ruff", "check"]),
                ("python", {"projectDir": "py", "command": "ruff-format-check"}, ["env", "--chdir=py", "uv", "run", "--locked", "ruff", "format", "--check"]),
                ("python", {"projectDir": "py", "command": "mypy", "paths": ["libs", "services"]}, ["env", "--chdir=py", "uv", "run", "--locked", "mypy", "libs", "services"]),
                ("make", {"projectDir": "mk", "targets": ["check"]}, ["env", "--chdir=mk", "make", "check"]),
                ("gradle", {"projectDir": "kt", "command": "build"}, ["env", "--chdir=kt", "./gradlew", "--no-daemon", "--console=plain", "build"]),
                ("npm", {"projectDir": "web", "command": "tsc"}, ["env", "--chdir=web", "npm", "exec", "--no", "--", "tsc", "--noEmit"]),
                ("npm", {"projectDir": "web", "command": "script", "script": "typecheck"}, ["env", "--chdir=web", "npm", "run", "typecheck"]),
                ("npm", {"projectDir": "web", "command": "script", "script": "format:check"}, ["env", "--chdir=web", "npm", "run", "format:check"]),
                ("npm", {"projectDir": "web", "command": "script", "script": "imports:check"}, ["env", "--chdir=web", "npm", "run", "imports:check"]),
                ("npm", {"projectDir": "web", "command": "script", "script": "dependencies:check"}, ["env", "--chdir=web", "npm", "run", "dependencies:check"]),
                ("npm", {"projectDir": "web", "command": "script", "script": "test:run"}, ["env", "--chdir=web", "npm", "run", "test:run"]),
                ("npm", {"projectDir": "web", "command": "script", "script": "test:e2e:ci"}, ["env", "--chdir=web", "npm", "run", "test:e2e:ci"]),
                ("make", {"projectDir": "mk", "targets": ["e2e"]}, ["env", "--chdir=mk", "make", "e2e"]),
                ("emacs", {"projectDir": "el", "steps": [{"load": "foo-test.el"}, {"eval": "(message \"%s\" (+ 1 2))"}]}, ["env", "--chdir=el", "emacs", "--batch", "-L", ".", "--load", "foo-test.el", "--eval", "(message \"%s\" (+ 1 2))"]),
                ("emacs", {"steps": [{"eval": "(require 'merrinx-config)"}, {"load": "el/sub/bar-test.el"}], "ert": True}, ["emacs", "--batch", "-L", ".", "--eval", "(require 'merrinx-config)", "--load", "el/sub/bar-test.el", "--funcall", "ert-run-tests-batch-and-exit"]),
            ):
                result = await self.app.execute(tool, {"root": root, **extra})
                self.assertEqual(result["status"], "ok", (tool, extra))
                self.assertEqual(self.records()[-1]["argv"][-len(tail) - 2:], [root, "--command", *tail])
            (self.p / "kt" / "gradlew").unlink()
            result = await self.app.execute("gradle", {"root": root, "projectDir": "kt", "command": "check"})
            self.assertEqual(result["status"], "ok")
            self.assertEqual(self.records()[-1]["argv"][-7:], ["--command", "env", "--chdir=kt", "gradle", "--no-daemon", "--console=plain", "check"])
            self.assertEqual(self.schema_required(), {"python": ["command"], "make": ["targets"], "gradle": ["command"], "emacs": ["steps"]})
            accepted = len(self.records())
            for tool, extra in (
                ("python", {"projectDir": "py"}),
                ("python", {"projectDir": "py", "command": "pip"}),
                ("python", {"projectDir": "py", "command": "ruff-fix"}),
                ("python", {"projectDir": "py", "command": "mypy", "marker": "slow"}),
                ("python", {"projectDir": "py", "command": "pytest", "marker": "-k foo"}),
                ("python", {"projectDir": "py", "command": "pytest", "marker": "a;b"}),
                ("python", {"projectDir": "py", "command": "pytest", "paths": ["--pdb"]}),
                ("python", {"projectDir": "py", "command": "pytest", "paths": ["../x"]}),
                ("python", {"projectDir": "py", "command": "pytest", "args": ["-x"]}),
                ("python", {"projectDir": "web", "command": "pytest"}),
                ("make", {"projectDir": "mk"}),
                ("make", {"projectDir": "mk", "targets": []}),
                ("make", {"projectDir": "mk", "targets": ["install"]}),
                ("make", {"projectDir": "mk", "targets": ["check", "check"]}),
                ("make", {"projectDir": "mk", "targets": ["TEST=Foo"]}),
                ("make", {"projectDir": "mk", "targets": "check"}),
                ("make", {"projectDir": "web", "targets": ["check"]}),
                ("make", {"projectDir": "mk", "command": "check"}),
                ("gradle", {"projectDir": "kt", "command": "publish"}),
                ("gradle", {"projectDir": "kt", "command": "build", "tests": ["FooTest"]}),
                ("gradle", {"projectDir": "kt", "command": "test", "tests": ["--debug-jvm"]}),
                ("gradle", {"projectDir": "web", "command": "build"}),
                ("npm", {"projectDir": "web", "command": "script"}),
                ("npm", {"projectDir": "web", "command": "script", "script": "deploy"}),
                ("npm", {"projectDir": "web", "command": "script", "script": "postinstall"}),
                ("npm", {"projectDir": "web", "command": "tsc", "script": "test"}),
                ("npm", {"projectDir": "web", "command": "script", "script": ["test"]}),
                ("npm", {"projectDir": "web", "command": "script", "script": "lint:fix"}),
                ("npm", {"projectDir": "web", "command": "script", "script": "test:watch"}),
                ("npm", {"projectDir": "web", "command": "script", "script": "test:e2e:ui"}),
                ("npm", {"projectDir": "web", "command": "script", "script": "dependencies:report"}),
                ("npm", {"projectDir": "web", "command": "script", "script": "dev"}),
                ("npm", {"projectDir": "web", "command": "script", "script": "check"}),
                ("npm", {"projectDir": "web", "command": "script", "script": "test; rm -rf /"}),
                ("npm", {"projectDir": "web", "command": "script", "script": "-test"}),
                ("emacs", {"steps": []}),
                ("emacs", {"steps": [{"load": "el/missing.el"}]}),
                ("emacs", {"steps": [{"load": "../outside.el"}]}),
                ("emacs", {"steps": [{"load": "/tmp/x.el"}]}),
                ("emacs", {"steps": [{"load": "el/foo-test.txt"}]}),
                ("emacs", {"steps": [{"load": "el/escape.el"}]}),
                ("emacs", {"steps": [{"eval": ""}]}),
                ("emacs", {"steps": [{"eval": "(a)\x00"}]}),
                ("emacs", {"steps": [{"eval": "(a)", "load": "el/foo-test.el"}]}),
                ("emacs", {"steps": [{"funcall": "kill-emacs"}]}),
                ("emacs", {"steps": ["(a)"]}),
                ("emacs", {"steps": [{"eval": "(a)"}], "ert": "yes"}),
                ("emacs", {"steps": [{"eval": "(a)"}], "args": ["-Q"]}),
                ("emacs", {"projectDir": "el", "steps": [{"load": "../mk/Makefile.el"}]}),
            ):
                result = await self.app.execute(tool, {"root": root, **extra})
                self.assertEqual(result["status"], "invalid_arguments", (tool, extra))
            self.assertEqual(len(self.records()), accepted)

        def schema_required(self):
            return {tool: self.app.schema(tool)["required"] for tool in ("python", "make", "gradle", "emacs")}

        async def test_build_runs_in_dev_shell_and_tolerates_hook_output(self):
            root = str(self.p)
            self.config({"preamble": "shell hook says hi\n", "result": [{"outputs": {"out": "/nix/store/x"}}]})
            result = await self.app.execute("build", {"root": root, "attributes": ["sbtDepsCache"]})
            self.assertEqual(result["status"], "ok")
            self.assertTrue(result["jsonParsed"])
            self.assertEqual(result["data"], [{"outputs": {"out": "/nix/store/x"}}])
            argv = self.records()[-1]["argv"]
            self.assertEqual(argv[argv.index("develop") + 3:argv.index("develop") + 6], [root, "--command", self.app.nix])
            self.assertEqual(argv[-1], root + "#sbtDepsCache")
            self.assertNotIn("--impure", argv)
            self.assertNotIn("impure", self.app.schema("build")["properties"])
            spawned = len(self.records())
            for extra in ({"impure": True}, {"devShell": "bad#shell"}):
                result = await self.app.execute("build", {"root": root, "attributes": ["sbtDepsCache"], **extra})
                self.assertEqual(result["status"], "invalid_arguments", extra)
            self.assertEqual(len(self.records()), spawned)

        async def test_root_parents_authorize_flake_directories_below(self):
            parent = self.p / "worktrees"
            child = parent / "feature"
            child.mkdir(parents=True)
            (child / "flake.nix").write_text("{}")
            (parent / "plain").mkdir()
            (parent / "link").symlink_to(child)
            app = NixMcp({"roots": [str(self.p)], "rootParents": [str(parent)]}, str(self.fake), str(self.cache))
            self.assertNotIn("enum", app.schema("cabal")["properties"]["root"])
            self.assertIn("enum", self.app.schema("cabal")["properties"]["root"])
            result = await app.execute("flake_metadata", {"root": str(child)})
            self.assertEqual(result["status"], "ok")
            record = [json.loads(line) for line in (child / ".nix-mcp-invocations.jsonl").read_text().splitlines()][-1]
            self.assertEqual(record["cwd"], str(child))
            for raw in (str(parent), str(parent / "plain"), str(parent / "missing"), str(parent / "link"), str(child) + "/", str(parent / "plain" / ".." / "feature"), "/tmp", "relative/feature"):
                self.assertEqual((await app.execute("flake_metadata", {"root": raw}))["status"], "unauthorized_root", raw)
            self.assertEqual((await self.app.execute("flake_metadata", {"root": str(child)}))["status"], "unauthorized_root")
            with self.assertRaises(ValueError):
                NixMcp({"roots": [str(self.p)], "rootParents": [str(parent / "link")]}, str(self.fake), str(self.cache))

        async def test_null_root_and_malformed_shapes_never_spawn(self):
            invalid = [({"root": None}, "invalid_arguments"), ({"root": [], "attribute": "a"}, "unauthorized_root"), ({"root": str(self.p), "attribute": []}, "invalid_arguments"), ({"root": str(self.p), "attributes": ["a", "a"]}, "invalid_arguments"), ({"root": str(self.p), "tasks": ["clean"]}, "invalid_arguments"), ({"root": str(self.p), "tasks": ["test;bad"]}, "invalid_arguments"), ({"root": str(self.p), "devShell": "bad#shell"}, "invalid_arguments"), ({"root": str(self.p), "timeoutSeconds": 0}, "invalid_arguments"), ({"root": str(self.p), "unknown": 1}, "invalid_arguments")]
            for args, expected in invalid:
                result = await self.app.execute("eval" if "attribute" in args else "build" if "attributes" in args else "sbt" if "tasks" in args else "develop" if "devShell" in args else "flake_metadata", args)
                self.assertEqual(result["status"], expected)
            self.assertFalse((self.p / ".nix-mcp-invocations.jsonl").exists())

        async def test_output_status_matrix(self):
            for mode, expected in (("json", "ok"), ("text", "invalid_output"), ("invalid-utf8", "invalid_output"), ("invalid-json-utf8", "invalid_output"), ("stdout-flood", "truncated"), ("stderr-flood", "truncated"), ("both-flood", "truncated"), ("nonzero", "execution_error"), ("partial", "invalid_output")):
                self.config({"mode": mode, "code": 9 if mode == "nonzero" else 0})
                result = await self.app.execute("flake_metadata", {"root": str(self.p), "timeoutSeconds": 1})
                self.assertEqual(result["status"], expected, mode)
                self.assertLessEqual(result["stdout"]["capturedBytes"], LIMIT)
                self.assertLessEqual(result["stderr"]["capturedBytes"], LIMIT)
                self.assertEqual(result["status"] == "ok", result["error"] is None)
            self.config({"mode": "invalid-json-utf8"})
            result = await self.app.execute("flake_metadata", {"root": str(self.p)})
            self.assertFalse(result["jsonParsed"])
            self.assertIsNone(result["data"])
            self.assertTrue(result["error"])
            self.assertTrue(result["status"] != "ok")
            self.assertFalse(result["stdout"]["encodingValid"])
            self.assertTrue(result["stdout"]["text"])
            self.config({"mode": "wait"})
            result = await self.app.execute("flake_metadata", {"root": str(self.p), "timeoutSeconds": 1})
            self.assertEqual(result["status"], "timeout")

        async def test_same_root_queues_and_other_roots_run_concurrently(self):
            other = self.p / "other"
            other.mkdir()
            (other / "flake.nix").write_text("{}")
            app = NixMcp({"roots": [str(self.p), str(other)]}, str(self.fake), str(self.cache))
            self.config({"mode": "wait"})
            first = asyncio.create_task(app.execute("flake_metadata", {"root": str(self.p), "timeoutSeconds": 10}))
            await asyncio.sleep(.2)
            queued = asyncio.create_task(app.execute("flake_show", {"root": str(self.p)}))
            abandoned = asyncio.create_task(app.execute("flake_check", {"root": str(self.p)}))
            await asyncio.sleep(.2)
            self.assertFalse(queued.done())
            self.assertFalse(abandoned.done())
            self.assertEqual((await asyncio.wait_for(app.execute("flake_metadata", {"root": str(other)}), 5))["status"], "ok")
            abandoned.cancel()
            with self.assertRaises(asyncio.CancelledError):
                await abandoned
            self.config({"mode": "json"})
            first.cancel()
            with self.assertRaises(asyncio.CancelledError):
                await first
            self.assertEqual((await asyncio.wait_for(queued, 5))["status"], "ok")
            self.assertEqual([record["argv"][16] for record in self.records()], ["metadata", "show"])
            self.assertEqual((await app.execute("flake_metadata", {"root": str(self.p)}))["status"], "ok")

        async def test_parent_exits_first_and_term_resistant_descendants_are_cleaned(self):
            for mode in ("term-resistant", "parent-exits"):
                self.config({"mode": mode})
                result = await self.app.execute("flake_metadata", {"root": str(self.p), "timeoutSeconds": 1})
                self.assertEqual(result["status"], "timeout" if mode == "term-resistant" else "invalid_output")
                marker = self.p / ".nix-mcp-descendant"
                if marker.exists():
                    pid = int(marker.read_text())
                    with self.assertRaises(ProcessLookupError):
                        os.kill(pid, 0)
                    marker.unlink()
                self.assertFalse(marker.exists())
            self.config({"mode": "json"})
            self.assertEqual((await self.app.execute("flake_metadata", {"root": str(self.p)}))["status"], "ok")

        def flake_dir(self, name):
            path = self.p / name
            path.mkdir()
            (path / "flake.nix").write_text("{}")
            return path

        @staticmethod
        def spawned(root):
            return (root / ".nix-mcp-invocations.jsonl").exists()

        async def test_heavy_jobs_share_slots_across_servers(self):
            queued_root, abandoned_root, light_root = (self.flake_dir(name) for name in ("queued", "abandoned", "light"))
            one = NixMcp({"roots": [str(self.p)], "maxConcurrentJobs": 1}, str(self.fake), str(self.cache))
            two = NixMcp({"roots": [str(queued_root), str(abandoned_root), str(light_root)], "maxConcurrentJobs": 1}, str(self.fake), str(self.cache))
            self.config({"mode": "wait"})
            first = asyncio.create_task(one.execute("develop", {"root": str(self.p), "timeoutSeconds": 30}))
            await asyncio.sleep(.3)
            queued = asyncio.create_task(two.execute("sbt", {"root": str(queued_root), "tasks": ["compile"]}))
            abandoned = asyncio.create_task(two.execute("build", {"root": str(abandoned_root), "attributes": ["a"]}))
            await asyncio.sleep(1.2)
            self.assertFalse(queued.done())
            self.assertFalse(abandoned.done())
            self.assertFalse(self.spawned(queued_root))
            self.assertFalse(self.spawned(abandoned_root))
            self.assertEqual((await asyncio.wait_for(two.execute("flake_metadata", {"root": str(light_root)}), 5))["status"], "ok")
            abandoned.cancel()
            with self.assertRaises(asyncio.CancelledError):
                await abandoned
            first.cancel()
            with self.assertRaises(asyncio.CancelledError):
                await first
            self.assertEqual((await asyncio.wait_for(queued, 10))["status"], "ok")
            self.assertIn("sbtn", [json.loads(line) for line in (queued_root / ".nix-mcp-invocations.jsonl").read_text().splitlines()][-1]["argv"])
            self.assertFalse(self.spawned(abandoned_root))
            self.assertEqual((await asyncio.wait_for(two.execute("build", {"root": str(abandoned_root), "attributes": ["a"]}), 5))["status"], "ok")

        async def test_slot_count_allows_that_many_heavy_jobs(self):
            second_root, third_root = self.flake_dir("second"), self.flake_dir("third")
            app = NixMcp({"roots": [str(self.p), str(second_root), str(third_root)], "maxConcurrentJobs": 2}, str(self.fake), str(self.cache))
            self.config({"mode": "wait"})
            (second_root / ".nix-mcp-test.json").write_text(json.dumps({"mode": "wait"}))
            running = [asyncio.create_task(app.execute("develop", {"root": str(root), "timeoutSeconds": 30})) for root in (self.p, second_root)]
            await asyncio.sleep(.5)
            third = asyncio.create_task(app.execute("develop", {"root": str(third_root)}))
            await asyncio.sleep(1.2)
            self.assertTrue(self.spawned(self.p))
            self.assertTrue(self.spawned(second_root))
            self.assertFalse(self.spawned(third_root))
            running[1].cancel()
            with self.assertRaises(asyncio.CancelledError):
                await running[1]
            self.assertEqual((await asyncio.wait_for(third, 10))["status"], "ok")
            running[0].cancel()
            with self.assertRaises(asyncio.CancelledError):
                await running[0]

        async def test_slice_wraps_commands_in_user_scope(self):
            log = self.p / "systemd-run.json"
            fake_run = self.p / "fake-systemd-run"
            fake_run.write_text(f"#!{sys.executable}\nimport json, os, sys\nfrom pathlib import Path\nPath({str(log)!r}).write_text(json.dumps({{'argv': sys.argv[1:], 'runtime': os.environ.get('XDG_RUNTIME_DIR')}}))\nrest = sys.argv[sys.argv.index('--') + 1:]\nos.execv(rest[0], rest)\n")
            fake_run.chmod(0o755)
            env_bin = shutil.which("env")
            app = NixMcp({"roots": [str(self.p)], "slice": "nix-mcp.slice"}, str(self.fake), str(self.cache), str(fake_run), env_bin)
            with mock.patch.dict(os.environ, {"XDG_RUNTIME_DIR": "/run/user/test"}):
                result = await app.execute("flake_metadata", {"root": str(self.p)})
            self.assertEqual(result["status"], "ok")
            record = self.records()[-1]
            scope = ["--user", "--scope", "--quiet", "--collect", "--slice=nix-mcp.slice", "--", env_bin, "-u", "XDG_RUNTIME_DIR", str(self.fake)]
            self.assertEqual(result["argv"], [str(fake_run), *scope, *record["argv"]])
            self.assertEqual(json.loads(log.read_text()), {"argv": [*scope, *record["argv"]], "runtime": "/run/user/test"})
            self.assertEqual(set(record["environment"]), {"GIT_TERMINAL_PROMPT", "HOME", "LANG", "LC_ALL", "NIX_SSL_CERT_FILE", "NIX_USER_CONF_FILES", "PATH", "PYTHONNOUSERSITE", "TMPDIR", "XDG_CACHE_HOME", "XDG_CONFIG_HOME", "XDG_DATA_HOME"})

        def test_job_and_slice_config_validation(self):
            for extra in ({"maxConcurrentJobs": 0}, {"maxConcurrentJobs": True}, {"maxConcurrentJobs": "1"}, {"maxConcurrentJobs": 65}, {"slice": "nix-mcp"}, {"slice": ".hidden.slice"}, {"slice": "a..b.slice"}, {"slice": "-a.slice"}, {"slice": "a b.slice"}, {"slice": 1}):
                with self.assertRaises(ValueError, msg=extra):
                    NixMcp({"roots": [str(self.p)], **extra}, str(self.fake), str(self.cache), "/x/systemd-run", "/x/env")
            with self.assertRaises(ValueError):
                NixMcp({"roots": [str(self.p)], "slice": "nix-mcp.slice"}, str(self.fake), str(self.cache))
            app = NixMcp({"roots": [str(self.p)], "maxConcurrentJobs": 64, "slice": "nix-mcp.slice"}, str(self.fake), str(self.cache), "/x/systemd-run", "/x/env")
            self.assertEqual(app.jobs, 64)

        def test_validation_and_schema(self):
            schema = self.app.schema("build")
            self.assertFalse(schema["additionalProperties"])
            self.assertEqual(self.app.validate("eval", {"attribute": "a", "timeoutSeconds": True})[2], "invalid_arguments")
            self.assertEqual(self.app.validate("eval", {"root": str(self.p), "attribute": "a", "timeoutSeconds": 1800})[2], None)
            self.assertEqual(self.app.validate("eval", {"root": str(self.p), "attribute": "a", "timeoutSeconds": 1801})[2], "invalid_arguments")
            self.assertEqual(self.app.validate("build", {"attributes": ["a", "a"]})[2], "invalid_arguments")
            self.assertEqual(self.app.validate("eval", {"attribute": "a;bad"})[2], "invalid_arguments")
            self.assertEqual(self.app.validate("sbt", {"root": str(self.p), "tasks": ["compile", "testQuick", "scalafixAll --check", "core/scalafmtCheckAll"]})[2], None)
            self.assertEqual(self.app.validate("sbt", {"root": str(self.p), "tasks": ["clean"]})[2], "invalid_arguments")
            self.assertEqual(self.app.validate("sbt", {"root": str(self.p), "tasks": ["containerTests/Test/compile", "Test/compile", "unitTests/test"]})[2], None)
            self.assertEqual(self.app.validate("sbt", {"root": str(self.p), "tasks": ["containerTests/test/compile"]})[2], "invalid_arguments")
            self.assertEqual(self.app.validate("sbt", {"root": str(self.p), "tasks": ["server / compile"]})[2], "invalid_arguments")
            self.assertEqual(self.app.validate("sbt", {"root": str(self.p), "tasks": ["containerTests/testOnly no.hnikt.soreg.service.PasientSokServiceSuite", "containerTests/Test/testOnly *PasientSokServiceSuite Foo$", "testQuick *Suite"]})[2], None)
            for task in ["testOnly", "testOnly -- -o", "testOnly *Suite -- -o", "testOnly a;clean", "testOnly .hidden", "testOnly  a", "testOnly a "]:
                self.assertEqual(self.app.validate("sbt", {"root": str(self.p), "tasks": [task]})[2], "invalid_arguments", task)

        def make_jail(self, docker=None):
            source = Path(__file__).with_name("fake_bwrap.py")
            bwrap = self.p / "fake-bwrap"
            bwrap.write_text(f"#!{sys.executable}\n" + source.read_text())
            bwrap.chmod(bwrap.stat().st_mode | stat.S_IXUSR)
            args_file = self.p / "jail.args"
            jail_args = ["--die-with-parent", "--unshare-all"]
            args_file.write_bytes(b"".join(a.encode() + b"\x00" for a in jail_args))
            home = str(self.p / "jail-home")
            bash = os.environ["NIX_MCP_TEST_BASH"]
            jail = {"bwrap": str(bwrap), "bash": bash, "argsFile": str(args_file), "home": home}
            if docker is not None:
                jail["docker"] = {"socketDir": docker}
            return jail, jail_args, bash, home

        def fake_bin(self):
            directory = self.p / "fakebin"
            directory.mkdir(exist_ok=True)
            recorder = directory / "_record.py"
            recorder.write_text(
                "import json, os, sys\n"
                "from pathlib import Path\n"
                "name = Path(sys.argv[0]).name\n"
                "with Path(os.getcwd(), '.nix-mcp-devshell-invocations.jsonl').open('a', encoding='utf-8') as f:\n"
                "    f.write(json.dumps({'tool': name, 'argv': sys.argv[1:], 'cwd': os.getcwd(), 'environment': dict(os.environ)}) + chr(10))\n"
            )
            for name in ("sbtn", "cabal", "npm", "cargo", "mvn", "sqlfluff", "pg_prove", "uv", "make", "gradle", "emacs", "true"):
                script = directory / name
                script.write_text(f"#!{sys.executable}\nimport runpy\nrunpy.run_path({str(recorder)!r})\n")
                script.chmod(script.stat().st_mode | stat.S_IXUSR)
            return directory

        def jail_prefix(self, app):
            return [app.nix, "--option", "pure-eval", "true", "--option", "accept-flake-config", "false", "--option", "use-registries", "false", "--option", "allow-import-from-derivation", "true", "--option", "sandbox", "true"]

        async def test_jail_mode_develop_sbt_cabal_npm_exact_argv(self):
            root = str(self.p)
            (self.p / "package.json").write_text("{}")
            (self.p / "Cargo.toml").write_text("")
            (self.p / "pom.xml").write_text("")
            (self.p / "pyproject.toml").write_text("")
            (self.p / "Makefile").write_text("")
            (self.p / "build.gradle").write_text("")
            jail, jail_args, bash, home = self.make_jail()
            fakebin = self.fake_bin()
            dev_env = f'export PATH="{fakebin}:$PATH"\n'
            app = NixMcp({"roots": [root], "jail": jail}, str(self.fake), str(self.cache))
            cases = (
                ("develop", {}, ["true"]),
                ("sbt", {"tasks": ["scalafixAll", "core/test"]}, ["sbtn", "scalafixAll", "core/test"]),
                ("cabal", {"command": "test", "targets": ["all"]}, ["cabal", "test", "all", "--test-show-details=streaming"]),
                ("npm", {"command": "ci"}, ["npm", "ci"]),
                ("cargo", {"command": "clippy"}, ["cargo", "clippy", "--locked", "--all-targets"]),
                ("maven", {"command": "verify"}, ["mvn", "-B", "--no-transfer-progress", "verify"]),
                ("sql", {"command": "pg-prove", "paths": ["tests"]}, ["pg_prove", "--nocolor", "--recurse", "--ext", ".sql", "tests"]),
                ("python", {"command": "pytest"}, ["uv", "run", "--locked", "pytest"]),
                ("make", {"targets": ["check"]}, ["make", "check"]),
                ("gradle", {"command": "test"}, ["gradle", "--no-daemon", "--console=plain", "test"]),
                ("emacs", {"steps": [{"eval": "(message \"ok\")"}]}, ["emacs", "--batch", "-L", ".", "--eval", "(message \"ok\")"]),
            )
            for tool, extra, cmd in cases:
                self.config({"devEnv": dev_env})
                result = await app.execute(tool, {"root": root, **extra})
                self.assertEqual(result["status"], "ok", (tool, result))
                argv = result["argv"]
                self.assertEqual(argv[0], jail["bwrap"])
                self.assertEqual(argv[1:1 + len(jail_args)], jail_args)
                i = 1 + len(jail_args)
                self.assertEqual(argv[i], "--ro-bind")
                self.assertEqual(argv[i + 2], "/run/nix-mcp/env.sh")
                self.assertEqual((self.p / ".nix-mcp-env-sh-content").read_text(), dev_env)
                self.assertEqual(argv[i + 3:], [
                    "--clearenv", "--setenv", "HOME", home, "--setenv", "TMPDIR", "/tmp",
                    "--setenv", "LANG", "C.UTF-8", "--setenv", "LC_ALL", "C.UTF-8",
                    "--setenv", "GIT_TERMINAL_PROMPT", "0", "--setenv", "SSL_CERT_FILE", "__CACERT__",
                    "--setenv", "NIX_SSL_CERT_FILE", "__CACERT__", "--setenv", "PATH", os.path.dirname(bash),
                    "--chdir", root, "--", bash, "--noprofile", "--norc", "-c",
                    'source /run/nix-mcp/env.sh; exec "$@"', "nix-mcp", *cmd,
                ])

        async def test_jail_mode_run_exact_argv(self):
            root = str(self.p)
            jail, jail_args, bash, home = self.make_jail()
            app = NixMcp({"roots": [root], "jail": jail}, str(self.fake), str(self.cache))
            emacs_arguments = ["--batch", "--eval", "(progn (require (quote package)) (package-initialize) (require (quote merrinx-config)))", "--load", "/tmp/org-planning-validation.el"]
            self.config({"program": sys.executable})
            result = await app.execute("run", {"root": root, "app": "test", "emacsArguments": emacs_arguments})
            argv = result["argv"]
            self.assertEqual(argv[0], jail["bwrap"])
            self.assertEqual(argv[1:1 + len(jail_args)], jail_args)
            i = 1 + len(jail_args)
            self.assertEqual(argv[i:], [
                "--clearenv", "--setenv", "HOME", home, "--setenv", "TMPDIR", "/tmp",
                "--setenv", "LANG", "C.UTF-8", "--setenv", "PATH", os.path.dirname(bash),
                "--chdir", root, "--", sys.executable, *emacs_arguments,
            ])

        async def test_jail_mode_build_runs_outside_without_develop_wrapper(self):
            root = str(self.p)
            jail, _, _, _ = self.make_jail()
            app = NixMcp({"roots": [root], "jail": jail}, str(self.fake), str(self.cache))
            self.config({"result": {"ok": True}})
            result = await app.execute("build", {"root": root, "attributes": ["packages.x86_64-linux.nix-mcp"], "devShell": "ci"})
            self.assertEqual(result["status"], "ok")
            self.assertNotIn("develop", result["argv"])
            self.assertEqual(result["argv"], self.jail_prefix(app) + ["build", "--json", "--no-link", "--no-update-lock-file", "--no-write-lock-file", root + "#packages.x86_64-linux.nix-mcp"])

        async def test_jail_mode_step_a_failure_returns_a_argv(self):
            root = str(self.p)
            jail, _, _, _ = self.make_jail()
            app = NixMcp({"roots": [root], "jail": jail}, str(self.fake), str(self.cache))
            self.config({"mode": "nonzero", "code": 5})
            result = await app.execute("develop", {"root": root})
            self.assertEqual(result["status"], "execution_error")
            self.assertEqual(result["exitCode"], 5)
            self.assertEqual(result["argv"], self.jail_prefix(app) + ["print-dev-env", "--no-update-lock-file", "--no-write-lock-file", root])
            self.assertEqual(result["stdout"], {"text": "", "capturedBytes": 0, "discardedBytes": 0, "truncated": False, "encodingValid": True})

        async def test_jail_mode_step_a_failure_suppresses_stdout_and_caps_stderr(self):
            root = str(self.p)
            jail, _, _, _ = self.make_jail()
            app = NixMcp({"roots": [root], "jail": jail}, str(self.fake), str(self.cache))
            self.config({"mode": "both-flood", "code": 5})
            result = await app.execute("sbt", {"root": root, "tasks": ["compile"]})
            # The underlying `nix print-dev-env` emitted 100000 bytes on each stream; a
            # step A failure must never forward that much stdout to the LLM, and stderr
            # is capped at LIMIT (not the 32 MiB devenv cap used for a successful capture).
            self.assertEqual(result["exitCode"], 5)
            self.assertEqual(result["stdout"], {"text": "", "capturedBytes": 0, "discardedBytes": 100000, "truncated": True, "encodingValid": True})
            self.assertEqual(result["stderr"]["capturedBytes"], LIMIT)
            self.assertTrue(result["stderr"]["truncated"])
            self.assertEqual(result["stderr"]["text"], "y" * LIMIT)
            self.assertEqual(result["status"], "invalid_output")

        async def test_jail_mode_devenv_over_32mib_is_invalid_output(self):
            root = str(self.p)
            jail, _, _, _ = self.make_jail()
            app = NixMcp({"roots": [root], "jail": jail}, str(self.fake), str(self.cache))
            self.config({"devEnv": "x" * (32 * 1024 * 1024 + 16)})
            result = await app.execute("develop", {"root": root})
            self.assertEqual(result["status"], "invalid_output")
            self.assertTrue(result["stdout"]["truncated"])
            self.assertLessEqual(result["stdout"]["capturedBytes"], 32 * 1024 * 1024)

        async def test_jail_mode_run_non_store_program_is_invalid_output(self):
            root = str(self.p)
            jail, _, _, _ = self.make_jail()
            app = NixMcp({"roots": [root], "jail": jail}, str(self.fake), str(self.cache))
            self.config({"program": "/tmp/not-a-store-path"})
            emacs_arguments = ["--batch", "--eval", "(progn (require (quote package)) (package-initialize) (require (quote merrinx-config)))", "--load", "/tmp/org-planning-validation.el"]
            result = await app.execute("run", {"root": root, "app": "test", "emacsArguments": emacs_arguments})
            self.assertEqual(result["status"], "invalid_output")
            system = platform.machine() + "-linux"
            installable = root + "#apps." + system + ".test.program"
            self.assertEqual(result["argv"], self.jail_prefix(app) + ["eval", "--raw", "--no-update-lock-file", "--no-write-lock-file", installable])

        def test_jail_config_validation(self):
            root = str(self.p)
            good_jail, _, _, _ = self.make_jail()
            bad_utf8_file = self.p / "bad.args"
            bad_utf8_file.write_bytes(b"\xff\xfe\x00")
            for broken in (
                {k: v for k, v in good_jail.items() if k != "bwrap"},
                {**good_jail, "bwrap": "relative/bwrap"},
                {**good_jail, "home": "relative/home"},
                {**good_jail, "argsFile": str(self.p / "missing.args")},
                {**good_jail, "argsFile": str(bad_utf8_file)},
                {**good_jail, "extra": "nope"},
                {**good_jail, "bash": "bad\x01path"},
            ):
                with self.assertRaises(ValueError, msg=broken):
                    NixMcp({"roots": [root], "jail": broken}, str(self.fake), str(self.cache))
            for docker in ({"socketDir": "relative/socket"}, {"socketDir": "/tmp/socket", "extra": 1}, {}, "/tmp/socket"):
                with self.assertRaises(ValueError, msg=docker):
                    NixMcp({"roots": [root], "jail": {**good_jail, "docker": docker}}, str(self.fake), str(self.cache))
            app = NixMcp({"roots": [root], "jail": {**good_jail, "docker": {"socketDir": "/tmp/docker"}}}, str(self.fake), str(self.cache))
            self.assertEqual(app.jail["docker"], {"socketDir": "/tmp/docker"})
            plain = NixMcp({"roots": [root], "jail": good_jail}, str(self.fake), str(self.cache))
            self.assertIsNone(plain.jail["docker"])

        async def test_jail_docker_delta(self):
            root = str(self.p)
            (self.p / "package.json").write_text("{}")
            socket_dir = str(self.p / "docker-socket")
            jail, jail_args, bash, home = self.make_jail(docker=socket_dir)
            plain_jail = {k: v for k, v in jail.items() if k != "docker"}
            fakebin = self.fake_bin()
            dev_env = f'export PATH="{fakebin}:$PATH"\n'
            docker_ro_bind = ["--ro-bind", socket_dir, "/run/eca-jail/docker"]
            docker_setenv = [
                "--setenv", "DOCKER_HOST", "unix:///run/eca-jail/docker/docker.sock",
                "--setenv", "TESTCONTAINERS_RYUK_DISABLED", "true",
                "--setenv", "TESTCONTAINERS_HOST_OVERRIDE", "127.0.0.1",
            ]

            def tail(cmd, with_docker):
                return [
                    "--clearenv", "--setenv", "HOME", home, "--setenv", "TMPDIR", "/tmp",
                    "--setenv", "LANG", "C.UTF-8", "--setenv", "LC_ALL", "C.UTF-8",
                    "--setenv", "GIT_TERMINAL_PROMPT", "0", "--setenv", "SSL_CERT_FILE", "__CACERT__",
                    "--setenv", "NIX_SSL_CERT_FILE", "__CACERT__",
                    *(docker_setenv if with_docker else []),
                    "--setenv", "PATH", os.path.dirname(bash),
                    "--chdir", root, "--", bash, "--noprofile", "--norc", "-c",
                    'source /run/nix-mcp/env.sh; exec "$@"', "nix-mcp", *cmd,
                ]

            for tool, extra, cmd in (
                ("sbt", {"tasks": ["compile"]}, ["sbtn", "compile"]),
                ("cabal", {"command": "build", "targets": ["all"]}, ["cabal", "build", "all"]),
                ("npm", {"command": "ci"}, ["npm", "ci"]),
            ):
                app = NixMcp({"roots": [root], "jail": jail}, str(self.fake), str(self.cache))
                self.config({"devEnv": dev_env})
                with_docker = await app.execute(tool, {"root": root, **extra})
                self.assertEqual(with_docker["status"], "ok", (tool, with_docker))
                argv = with_docker["argv"]
                self.assertEqual(argv[0], jail["bwrap"])
                self.assertEqual(argv[1:1 + len(jail_args)], jail_args)
                i = 1 + len(jail_args)
                # The docker socket bind must precede --clearenv so it is actually mounted;
                # the DOCKER_HOST/TESTCONTAINERS_* --setenv pairs must come after --clearenv
                # (alongside the other --setenv entries) or bwrap wipes them.
                self.assertEqual(argv[i:i + len(docker_ro_bind)], docker_ro_bind)
                j = i + len(docker_ro_bind)
                self.assertEqual(argv[j], "--ro-bind")
                self.assertEqual(argv[j + 2], "/run/nix-mcp/env.sh")
                self.assertEqual((self.p / ".nix-mcp-env-sh-content").read_text(), dev_env)
                self.assertEqual(argv[j + 3:], tail(cmd, True))
                self.assertLess(argv.index("--clearenv"), argv.index("DOCKER_HOST"))

                devshell = self.devshell_records(root)[-1]
                self.assertEqual(devshell["environment"]["DOCKER_HOST"], "unix:///run/eca-jail/docker/docker.sock")
                self.assertEqual(devshell["environment"]["TESTCONTAINERS_RYUK_DISABLED"], "true")
                self.assertEqual(devshell["environment"]["TESTCONTAINERS_HOST_OVERRIDE"], "127.0.0.1")
                (self.p / ".nix-mcp-devshell-invocations.jsonl").unlink()

                plain_app = NixMcp({"roots": [root], "jail": plain_jail}, str(self.fake), str(self.cache))
                self.config({"devEnv": dev_env})
                without_docker = await plain_app.execute(tool, {"root": root, **extra})
                self.assertEqual(without_docker["status"], "ok", (tool, without_docker))
                wargv = without_docker["argv"]
                self.assertEqual(wargv[0], plain_jail["bwrap"])
                self.assertEqual(wargv[1:1 + len(jail_args)], jail_args)
                wi = 1 + len(jail_args)
                self.assertEqual(wargv[wi], "--ro-bind")
                self.assertEqual(wargv[wi + 2], "/run/nix-mcp/env.sh")
                self.assertEqual(wargv[wi + 3:], tail(cmd, False))

                devshell = self.devshell_records(root)[-1]
                self.assertNotIn("DOCKER_HOST", devshell["environment"])
                self.assertNotIn("TESTCONTAINERS_RYUK_DISABLED", devshell["environment"])
                self.assertNotIn("TESTCONTAINERS_HOST_OVERRIDE", devshell["environment"])
                (self.p / ".nix-mcp-devshell-invocations.jsonl").unlink()

            app = NixMcp({"roots": [root], "jail": jail}, str(self.fake), str(self.cache))
            self.config({"devEnv": dev_env})
            develop_result = await app.execute("develop", {"root": root})
            self.assertNotIn("/run/eca-jail/docker", develop_result["argv"])
            self.assertNotIn("DOCKER_HOST", develop_result["argv"])
            self.config({"program": sys.executable})
            run_result = await app.execute("run", {"root": root, "app": "test", "emacsArguments": ["--batch", "--eval", "(progn (require (quote package)) (package-initialize) (require (quote merrinx-config)))", "--load", "/tmp/org-planning-validation.el"]})
            self.assertNotIn("/run/eca-jail/docker", run_result["argv"])
            self.assertNotIn("DOCKER_HOST", run_result["argv"])


    if __name__ == "__main__":
        unittest.main()
'';
  };
  testProtocolSource = writeTextFile {
    name = "nix-mcp-testProtocolSource";
    text = ''
    import asyncio
    import json
    import os
    import shutil
    import tempfile
    import unittest
    from pathlib import Path


    class JsonRpcClient:
        def __init__(self, process):
            self.process = process
            self.ident = 0
            self.seen = set()

        async def send(self, method, params=None):
            self.ident += 1
            line = {"jsonrpc": "2.0", "id": self.ident, "method": method}
            if params is not None:
                line["params"] = params
            self.process.stdin.write((json.dumps(line, separators=(",", ":")) + "\n").encode())
            await self.process.stdin.drain()
            return self.ident

        async def request(self, method, params=None, timeout=5):
            ident = await self.send(method, params)
            while True:
                raw = await asyncio.wait_for(self.process.stdout.readline(), timeout)
                self.assert_line(raw)
                message = json.loads(raw)
                self.seen.add(message.get("id"))
                if message.get("id") == ident:
                    return message

        async def notification(self, method, params=None):
            line = {"jsonrpc": "2.0", "method": method}
            if params is not None:
                line["params"] = params
            self.process.stdin.write((json.dumps(line, separators=(",", ":")) + "\n").encode())
            await self.process.stdin.drain()

        @staticmethod
        def assert_line(raw):
            if not raw:
                raise AssertionError("server closed stdout")
            if len(raw) > 2 * 1024 * 1024:
                raise AssertionError("oversized protocol line")


    class ProtocolTests(unittest.IsolatedAsyncioTestCase):
        async def launch(self, production=False, extra=None):
            root = Path(tempfile.mkdtemp(prefix="nix-mcp-protocol-"))
            (root / "flake.nix").write_text("{}")
            config = root / "config.json"
            config.write_text(json.dumps({"roots": [str(root)], **(extra or {})}, separators=(",", ":")))
            executable = os.environ["NIX_MCP_PRODUCTION_SERVER" if production else "NIX_MCP_TEST_SERVER"]
            process = await asyncio.create_subprocess_exec(
                executable, "--config", str(config), stdin=asyncio.subprocess.PIPE,
                stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE,
                limit=2 * 1024 * 1024)
            return root, process, JsonRpcClient(process)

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
            marker = root / ".nix-mcp-descendant"
            if marker.exists():
                pid = int(marker.read_text())
                with self.assertRaises(ProcessLookupError):
                    os.kill(pid, 0)
            shutil.rmtree(root)

        async def test_installed_server_protocol_and_cancellation(self):
            root, process, client = await self.launch()
            try:
                initialized = await client.request("initialize", {"protocolVersion": "2025-11-25", "capabilities": {}, "clientInfo": {"name": "test", "version": "1"}})
                self.assertEqual(initialized["result"]["protocolVersion"], "2025-11-25")
                await client.notification("notifications/initialized")
                self.assertIn("result", await client.request("ping"))
                listed = (await client.request("tools/list"))["result"]["tools"]
                self.assertEqual({tool["name"] for tool in listed}, {"flake_metadata", "flake_show", "flake_check", "eval", "build", "develop", "run", "sbt", "cabal", "npm", "cargo", "maven", "sql", "python", "make", "gradle", "emacs"})
                for tool in listed:
                    self.assertEqual(tool["inputSchema"]["type"], "object")
                    self.assertIn("root", tool["inputSchema"]["properties"])
                    self.assertFalse(tool["inputSchema"]["additionalProperties"])
                good = await client.request("tools/call", {"name": "flake_metadata", "arguments": {"root": str(root)}})
                content = json.loads(good["result"]["content"][0]["text"])
                self.assertEqual(content["schemaVersion"], 1)
                self.assertFalse(good["result"]["isError"])
                (root / ".nix-mcp-test.json").write_text(json.dumps({"mode": "invalid-json-utf8"}))
                malformed = await client.request("tools/call", {"name": "flake_metadata", "arguments": {"root": str(root)}})
                malformed_content = json.loads(malformed["result"]["content"][0]["text"])
                self.assertEqual(malformed_content["status"], "invalid_output")
                self.assertFalse(malformed_content["jsonParsed"])
                self.assertIsNone(malformed_content["data"])
                self.assertTrue(malformed["result"]["isError"])
                bad = await client.request("tools/call", {"name": "eval", "arguments": {"root": str(root), "attribute": "bad;input"}})
                self.assertTrue(bad["result"]["isError"])
                self.assertEqual(json.loads(bad["result"]["content"][0]["text"])["status"], "invalid_arguments")
                (root / ".nix-mcp-test.json").write_text(json.dumps({"mode": "wait"}))
                request_id = await client.send("tools/call", {"name": "flake_metadata", "arguments": {"root": str(root)}})
                await asyncio.sleep(.2)
                await client.notification("notifications/cancelled", {"requestId": request_id})
                self.assertIn("result", await client.request("ping"))
                (root / ".nix-mcp-test.json").unlink()
                after = await client.request("tools/call", {"name": "flake_metadata", "arguments": {"root": str(root)}}, timeout=15)
                self.assertFalse(after["result"]["isError"])
                self.assertNotIn(request_id, client.seen)
            finally:
                await self.finish(root, process)

        async def test_long_call_reports_progress(self):
            root, process, client = await self.launch()
            try:
                await client.request("initialize", {"protocolVersion": "2025-11-25", "capabilities": {}, "clientInfo": {"name": "test", "version": "1"}})
                await client.notification("notifications/initialized")
                (root / ".nix-mcp-test.json").write_text(json.dumps({"mode": "wait", "seconds": 17}))
                request_id = await client.send("tools/call", {"name": "flake_metadata", "arguments": {"root": str(root)}, "_meta": {"progressToken": "tok"}})
                progress = []
                while True:
                    message = json.loads(await asyncio.wait_for(process.stdout.readline(), 30))
                    if message.get("method") == "notifications/progress":
                        progress.append(message["params"])
                    elif message.get("id") == request_id:
                        break
                self.assertGreaterEqual(len(progress), 1)
                self.assertTrue(all(p["progressToken"] == "tok" for p in progress))
                self.assertGreaterEqual(progress[0]["progress"], 15)
                self.assertIn("flake_metadata running", progress[0]["message"])
            finally:
                await self.finish(root, process)

        async def test_active_eof_exits(self):
            root, process, client = await self.launch()
            try:
                await client.request("initialize", {"protocolVersion": "2025-11-25", "capabilities": {}, "clientInfo": {"name": "test", "version": "1"}})
                await client.notification("notifications/initialized")
            finally:
                await self.finish(root, process)

        async def test_production_initialize_list_ping_invalid_and_eof(self):
            root, process, client = await self.launch(production=True, extra={"maxConcurrentJobs": 1, "slice": "nix-mcp.slice"})
            try:
                await client.request("initialize", {"protocolVersion": "2025-11-25", "capabilities": {}, "clientInfo": {"name": "test", "version": "1"}})
                await client.notification("notifications/initialized")
                self.assertIn("tools", (await client.request("tools/list"))["result"])
                self.assertIn("result", await client.request("ping"))
                bad = await client.request("tools/call", {"name": "eval", "arguments": {"root": str(root), "attribute": "bad;input"}})
                self.assertTrue(bad["result"]["isError"])
            finally:
                await self.finish(root, process)


    if __name__ == "__main__":
        unittest.main()
'';
  };
  testServer = nix-mcp.override { nix = fakeNix; };
  testSource = runCommand "nix-mcp-test-source" {} ''
    mkdir -p $out/tests
    cp ${nix-mcp.src}/server.py $out/server.py
    cp ${fakeNixSource} $out/tests/fake_nix.py
    cp ${fakeBwrapSource} $out/tests/fake_bwrap.py
    cp ${testServerSource} $out/tests/test_server.py
    cp ${testProtocolSource} $out/tests/test_protocol.py
  '';
in
runCommand "nix-mcp-check" {
  src = testSource;
  nativeBuildInputs = [ python nix-mcp testServer ];
} ''
  export PYTHONDONTWRITEBYTECODE=1
  export PYTHONPATH=$src
  export XDG_CACHE_HOME=$(mktemp -d)
  export NIX_MCP_TEST_PYTHON=${python.interpreter}
  export NIX_MCP_TEST_NIX=${fakeNix}/bin/nix
  export NIX_MCP_TEST_SERVER=${testServer}/bin/nix-mcp
  export NIX_MCP_PRODUCTION_SERVER=${nix-mcp}/bin/nix-mcp
  export NIX_MCP_EXPECTED_NIX=${nix}/bin/nix
  export NIX_MCP_EXPECTED_CACERT=${cacert}/etc/ssl/certs/ca-bundle.crt
  export NIX_MCP_TEST_BASH=${bash}/bin/bash
  help="$(${nix-mcp}/bin/nix-mcp --help)"
  printf '%s\n' "$help" | grep -F -- '--config CONFIG'
  grep -F '"${systemd}/bin/systemd-run"' ${nix-mcp}/libexec/nix-mcp/server.py
  grep -F '"${coreutils}/bin/env"' ${nix-mcp}/libexec/nix-mcp/server.py
  if printf '%s\n' "$help" | grep -E -- '--(nix|fake|override|root)'; then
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
