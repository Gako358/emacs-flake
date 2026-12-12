{ python3Packages, nix, cacert, coreutils, systemd, makeWrapper, writeTextFile }:
let
  python = python3Packages.python.withPackages (ps: [ ps.mcp ]);
  serverSource = writeTextFile {
    name = "nix-mcp-source";
    destination = "/server.py";
    text = ''
    #!/usr/bin/env python3
    import argparse
    import asyncio
    import fcntl
    import json
    import os
    import platform
    import re
    import shutil
    import signal
    import sys
    import tempfile
    import time
    from pathlib import Path
    from typing import Any

    import anyio
    from mcp.server.lowlevel import Server
    from mcp.server.stdio import stdio_server
    from mcp.types import CallToolResult, ListToolsResult, TextContent, Tool

    ATTR = re.compile(r"^[A-Za-z_][A-Za-z0-9_-]*(\.[A-Za-z_][A-Za-z0-9_-]*)*$")
    SBT_TASK = re.compile(r"^([A-Za-z0-9_.-]+/)?([A-Z][A-Za-z0-9]*/)?(compile|test|testQuick( [A-Za-z0-9_*][A-Za-z0-9_.*$]*)*|testOnly( [A-Za-z0-9_*][A-Za-z0-9_.*$]*)+|scalafixAll( --check)?|scalafmt|scalafmtAll|scalafmtCheckAll)$")
    CABAL_TARGET = re.compile(r"^(all|[A-Za-z0-9_][A-Za-z0-9_-]*(:[A-Za-z0-9_][A-Za-z0-9_-]*){0,2})$")
    RELATIVE_DIR = re.compile(r"^[A-Za-z0-9_-][A-Za-z0-9_.-]*(/[A-Za-z0-9_-][A-Za-z0-9_.-]*)*$")
    NPM_FILE = re.compile(r"^[A-Za-z0-9_][A-Za-z0-9_.-]*(/[A-Za-z0-9_][A-Za-z0-9_.-]*)*$")
    # `exec --no` refuses to download packages that are not already installed in the project.
    NPM_COMMANDS = {
        "ci": ["ci"],
        "vitest": ["exec", "--no", "--", "vitest", "run"],
        "vue-tsc": ["exec", "--no", "--", "vue-tsc", "--noEmit"],
        "eslint": ["exec", "--no", "--", "eslint", ".", "--no-cache"],
        "prettier": ["exec", "--no", "--", "prettier", "--check", "."],
        "vite-build": ["exec", "--no", "--", "vite", "build"],
        "tsc": ["exec", "--no", "--", "tsc", "--noEmit"],
        "script": ["run"],
    }
    NPM_SCRIPT = re.compile(r"^[A-Za-z0-9_-]+(:[A-Za-z0-9_-]+)*$")
    # A script runs when one of its `:`-separated segments names a check and none names
    # an interactive, long-running or file-rewriting variant.
    NPM_SCRIPT_KINDS = frozenset({"test", "lint", "typecheck", "type-check", "build", "check"})
    NPM_SCRIPT_BLOCKED = frozenset({"watch", "ui", "headed", "dev", "fix", "serve", "preview", "start", "debug"})
    # --locked keeps cargo and uv from rewriting their lockfiles.
    CARGO_COMMANDS = {
        "build": ["build", "--locked"],
        "test": ["test", "--locked"],
        "clippy": ["clippy", "--locked", "--all-targets"],
        "fmt-check": ["fmt", "--check"],
    }
    CARGO_FILTER = re.compile(r"^[A-Za-z0-9_][A-Za-z0-9_:]*$")
    MAVEN_GOALS = ("compile", "test", "verify")
    MAVEN_TEST = re.compile(r"^[A-Za-z0-9_*][A-Za-z0-9_.*#$]*$")
    SQL_COMMANDS = {
        "sqlfluff-lint": ["sqlfluff", "lint", "--nocolor"],
        "pg-prove": ["pg_prove", "--nocolor", "--recurse", "--ext", ".sql"],
    }
    SQL_DIALECT = re.compile(r"^[a-z][a-z0-9_]*$")
    PYTHON_COMMANDS = {
        "pytest": ["uv", "run", "--locked", "pytest"],
        "ruff-check": ["uv", "run", "--locked", "ruff", "check"],
        "ruff-format-check": ["uv", "run", "--locked", "ruff", "format", "--check"],
        "mypy": ["uv", "run", "--locked", "mypy"],
    }
    PYTEST_MARKER = re.compile(r"^[A-Za-z_][A-Za-z0-9_ ()]*$")
    MAKE_TARGETS = ("check", "lint", "test", "typecheck", "format-check", "compile", "test-compile", "build", "frontend-check", "backend-lint", "e2e", "test-e2e")
    ELISP_FILE = re.compile(r"^[A-Za-z0-9_][A-Za-z0-9_.-]*(/[A-Za-z0-9_][A-Za-z0-9_.-]*)*\.el$")
    GRADLE_COMMANDS = ("build", "test", "check")
    PROJECT_TOOLS = frozenset({"cargo", "maven", "sql", "python", "make", "gradle", "emacs"})
    PROJECT_MARKERS = {
        "npm": ("package.json",),
        "cargo": ("Cargo.toml",),
        "maven": ("pom.xml",),
        "python": ("pyproject.toml",),
        "make": ("Makefile", "makefile", "GNUmakefile"),
        "gradle": ("settings.gradle.kts", "settings.gradle", "build.gradle.kts", "build.gradle"),
    }
    CONTROL = re.compile(r"[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]")
    SLICE = re.compile(r"^[A-Za-z0-9_][A-Za-z0-9_.-]{0,63}\.slice$")
    STORE_PATH = re.compile(r"^/nix/store/[^/]+/.+")
    TOOLS = ("flake_metadata", "flake_show", "flake_check", "eval", "build", "develop", "run", "sbt", "cabal", "npm", "cargo", "maven", "sql", "python", "make", "gradle", "emacs")
    HEAVY = frozenset({"flake_check", "build", "develop", "run", "sbt", "cabal", "npm", "cargo", "maven", "sql", "python", "make", "gradle", "emacs"})
    DEV_SHELL_TOOLS = frozenset({"build", "develop", "sbt", "cabal", "npm", "cargo", "maven", "sql", "python", "make", "gradle", "emacs"})
    LIMIT = 65536
    DEVENV_LIMIT = 32 * 1024 * 1024
    CACERT = "__CACERT__"
    CLEANUP = 2.0
    SLOT_POLL = 0.5
    # ECA abandons a tool call after 120s without a response or progress notification.
    HEARTBEAT = 15.0
    MAX_JOBS = 64
    MAX_TIMEOUT = 1800
    EMACS_INIT = "(progn (require (quote package)) (package-initialize) (require (quote merrinx-config)))"
    ELISP_PATHS = {"/tmp/org-planning-validation.el", "/tmp/org-roam-first-use.el"}


    class NixMcp:
        def __init__(self, config: dict[str, Any], nix: str, cache: str, systemd_run: str | None = None, env_bin: str | None = None):
            self.nix = str(Path(nix).resolve())
            if not Path(cache).is_absolute() or CONTROL.search(cache):
                raise ValueError("invalid cache directory")
            # Persistent so dependency caches (coursier, sbt, cabal, nix eval) survive between calls.
            self.home = Path(cache) / "home"
            self.roots: dict[str, str] = {}
            for raw in config["roots"]:
                if not isinstance(raw, str) or not Path(raw).is_absolute() or CONTROL.search(raw) or any(c in raw for c in "#?"):
                    raise ValueError("invalid root")
                path = Path(raw)
                canonical = str(path.resolve(strict=True))
                if canonical != raw or not path.is_dir() or not (path / "flake.nix").is_file():
                    raise ValueError("roots must be canonical flake directories")
                if canonical in self.roots.values():
                    raise ValueError("duplicate root")
                self.roots[raw] = canonical
            self.canonical = set(self.roots.values())
            parents = []
            for raw in config.get("rootParents", []):
                if not isinstance(raw, str) or not Path(raw).is_absolute() or CONTROL.search(raw) or any(c in raw for c in "#?"):
                    raise ValueError("invalid root parent")
                if str(Path(raw).resolve(strict=True)) != raw or not Path(raw).is_dir() or raw in parents:
                    raise ValueError("root parents must be unique canonical directories")
                parents.append(raw)
            self.parents = tuple(parents)
            cwd = str(Path.cwd().resolve())
            candidates = [root for root in self.canonical if cwd == root or cwd.startswith(root + os.sep)]
            self.active = max(candidates, key=len) if candidates else None
            self.locks: dict[str, asyncio.Lock] = {}
            jobs = config.get("maxConcurrentJobs")
            if jobs is not None and (isinstance(jobs, bool) or not isinstance(jobs, int) or not 1 <= jobs <= MAX_JOBS):
                raise ValueError("invalid maxConcurrentJobs")
            self.jobs = jobs
            # Lock files live in the per-user cache so every ECA session's server shares the same slots.
            self.slots = Path(cache) / "jobs"
            slice_name = config.get("slice")
            if slice_name is not None and (not isinstance(slice_name, str) or not SLICE.fullmatch(slice_name) or ".." in slice_name):
                raise ValueError("invalid slice")
            if slice_name is not None and (not systemd_run or not env_bin):
                raise ValueError("slice requires systemd-run")
            self.scope = [str(systemd_run), "--user", "--scope", "--quiet", "--collect", "--slice=" + slice_name, "--", str(env_bin), "-u", "XDG_RUNTIME_DIR"] if slice_name else []
            jail = config.get("jail")
            if jail is None:
                self.jail = None
            else:
                if not isinstance(jail, dict) or set(jail) - {"bwrap", "bash", "argsFile", "home", "docker"} or not {"bwrap", "bash", "argsFile", "home"} <= set(jail):
                    raise ValueError("invalid jail")
                bwrap, bash_path, args_file, home = jail["bwrap"], jail["bash"], jail["argsFile"], jail["home"]
                for value in (bwrap, bash_path, args_file, home):
                    if not isinstance(value, str) or not Path(value).is_absolute() or CONTROL.search(value):
                        raise ValueError("invalid jail")
                try:
                    raw_args = Path(args_file).read_bytes()
                except OSError as exc:
                    raise ValueError("invalid jail") from exc
                parts = raw_args.split(b"\x00")
                if parts and parts[-1] == b"":
                    parts = parts[:-1]
                try:
                    jail_args = [part.decode("utf-8") for part in parts]
                except UnicodeDecodeError as exc:
                    raise ValueError("invalid jail") from exc
                docker = jail.get("docker")
                if docker is not None:
                    if not isinstance(docker, dict) or set(docker) != {"socketDir"}:
                        raise ValueError("invalid jail")
                    socket_dir = docker["socketDir"]
                    if not isinstance(socket_dir, str) or not Path(socket_dir).is_absolute() or CONTROL.search(socket_dir):
                        raise ValueError("invalid jail")
                self.jail = {"bwrap": bwrap, "bash": bash_path, "args": jail_args, "home": home, "docker": docker}

        def schema(self, tool: str) -> dict[str, Any]:
            if self.parents:
                root = {"type": "string", "maxLength": 4096, "description": "One of " + ", ".join(sorted(self.canonical)) + " or a canonical flake directory below " + ", ".join(self.parents)}
            else:
                root = {"type": "string", "enum": sorted(self.canonical)}
            props: dict[str, Any] = {"root": root, "timeoutSeconds": {"type": "integer", "minimum": 1, "maximum": MAX_TIMEOUT}}
            required: list[str] = []
            if tool == "eval":
                props["attribute"] = {"type": "string", "pattern": ATTR.pattern, "maxLength": 512}
                required = ["attribute"]
            if tool == "build":
                props["attributes"] = {"type": "array", "items": {"type": "string", "pattern": ATTR.pattern, "maxLength": 512}, "minItems": 1, "maxItems": 16, "uniqueItems": True}
                required = ["attributes"]
            if tool in DEV_SHELL_TOOLS:
                props["devShell"] = {"type": "string", "pattern": ATTR.pattern, "maxLength": 512}
            if tool == "run":
                props["app"] = {"type": "string", "enum": ["test"]}
                props["emacsArguments"] = {"type": "array", "items": {"type": "string", "maxLength": 4096}, "minItems": 1, "maxItems": 64}
                required = ["app", "emacsArguments"]
            if tool == "sbt":
                props["tasks"] = {"type": "array", "items": {"type": "string", "pattern": SBT_TASK.pattern, "maxLength": 512}, "minItems": 1, "maxItems": 16}
                required = ["tasks"]
            if tool == "cabal":
                props["projectDir"] = {"type": "string", "pattern": RELATIVE_DIR.pattern, "maxLength": 512}
                props["command"] = {"type": "string", "enum": ["build", "test"]}
                props["targets"] = {"type": "array", "items": {"type": "string", "pattern": CABAL_TARGET.pattern, "maxLength": 512}, "minItems": 1, "maxItems": 16, "uniqueItems": True}
                required = ["command", "targets"]
            if tool == "npm":
                props["projectDir"] = {"type": "string", "pattern": RELATIVE_DIR.pattern, "maxLength": 512}
                props["command"] = {"type": "string", "enum": list(NPM_COMMANDS)}
                props["files"] = {"type": "array", "items": {"type": "string", "pattern": NPM_FILE.pattern, "maxLength": 512}, "minItems": 1, "maxItems": 16, "uniqueItems": True}
                props["script"] = {"type": "string", "pattern": NPM_SCRIPT.pattern, "maxLength": 128}
                required = ["command"]
            if tool in PROJECT_TOOLS:
                props["projectDir"] = {"type": "string", "pattern": RELATIVE_DIR.pattern, "maxLength": 512}
                required = ["command"]
            if tool == "cargo":
                props["command"] = {"type": "string", "enum": list(CARGO_COMMANDS)}
                props["filter"] = {"type": "string", "pattern": CARGO_FILTER.pattern, "maxLength": 256}
            if tool == "maven":
                props["command"] = {"type": "string", "enum": list(MAVEN_GOALS)}
                props["tests"] = {"type": "array", "items": {"type": "string", "pattern": MAVEN_TEST.pattern, "maxLength": 512}, "minItems": 1, "maxItems": 16, "uniqueItems": True}
            if tool == "sql":
                props["command"] = {"type": "string", "enum": list(SQL_COMMANDS)}
                props["paths"] = {"type": "array", "items": {"type": "string", "pattern": NPM_FILE.pattern, "maxLength": 512}, "minItems": 1, "maxItems": 16, "uniqueItems": True}
                props["dialect"] = {"type": "string", "pattern": SQL_DIALECT.pattern, "maxLength": 64}
            if tool == "python":
                props["command"] = {"type": "string", "enum": list(PYTHON_COMMANDS)}
                props["paths"] = {"type": "array", "items": {"type": "string", "pattern": NPM_FILE.pattern, "maxLength": 512}, "minItems": 1, "maxItems": 16, "uniqueItems": True}
                props["marker"] = {"type": "string", "pattern": PYTEST_MARKER.pattern, "maxLength": 256}
            if tool == "make":
                props["targets"] = {"type": "array", "items": {"type": "string", "enum": list(MAKE_TARGETS)}, "minItems": 1, "maxItems": 8, "uniqueItems": True}
                required = ["targets"]
            if tool == "emacs":
                step = {"type": "object", "oneOf": [
                    {"properties": {"load": {"type": "string", "pattern": ELISP_FILE.pattern, "maxLength": 512}}, "required": ["load"], "additionalProperties": False},
                    {"properties": {"eval": {"type": "string", "minLength": 1, "maxLength": 8192}}, "required": ["eval"], "additionalProperties": False},
                ]}
                props["steps"] = {"type": "array", "items": step, "minItems": 1, "maxItems": 32}
                props["ert"] = {"type": "boolean"}
                required = ["steps"]
            if tool == "gradle":
                props["command"] = {"type": "string", "enum": list(GRADLE_COMMANDS)}
                props["tests"] = {"type": "array", "items": {"type": "string", "pattern": MAVEN_TEST.pattern, "maxLength": 512}, "minItems": 1, "maxItems": 16, "uniqueItems": True}
            return {"type": "object", "properties": props, "required": required, "additionalProperties": False}

        def envelope(self, tool, root=None, attrs=(), status="ok", argv=(), exit_code=None, duration=0, out=None, err=None, parsed=False, data=None, error=None):
            blank = {"text": "", "capturedBytes": 0, "discardedBytes": 0, "truncated": False, "encodingValid": True}
            return {"schemaVersion": 1, "tool": tool, "root": root, "attributes": list(attrs), "status": status, "argv": list(argv), "exitCode": exit_code, "durationMs": duration, "stdout": out or blank, "stderr": err or blank, "jsonParsed": parsed, "data": data, "error": error}

        def root(self, args):
            if "root" not in args:
                if self.active is None:
                    return None, "root_required"
                canonical = self.active
            else:
                raw = args["root"]
                if not isinstance(raw, str) or not (raw in self.canonical or self.below_parent(raw)):
                    return None, "unauthorized_root"
                canonical = raw
            try:
                current = str(Path(canonical).resolve(strict=True))
            except OSError:
                return None, "root_changed"
            if current != canonical or CONTROL.search(current) or any(c in current for c in "#?") or not Path(current, "flake.nix").is_file():
                return None, "root_changed"
            return canonical, None

        def below_parent(self, raw):
            if len(raw) > 4096 or not Path(raw).is_absolute() or CONTROL.search(raw) or any(c in raw for c in "#?"):
                return False
            if not any(raw.startswith(parent + os.sep) for parent in self.parents):
                return False
            try:
                return str(Path(raw).resolve(strict=True)) == raw and Path(raw, "flake.nix").is_file()
            except OSError:
                return False

        @staticmethod
        def valid_emacs_arguments(args):
            if not isinstance(args, list) or not 1 <= len(args) <= 64 or any(not isinstance(arg, str) or len(arg) > 4096 or CONTROL.search(arg) for arg in args):
                return False
            index = 0
            if args[index] != "--batch":
                return False
            index += 1
            if index + 1 >= len(args) or args[index:index + 2] != ["--eval", EMACS_INIT]:
                return False
            index += 2
            if index + 1 >= len(args) or args[index] != "--load" or args[index + 1] not in ELISP_PATHS:
                return False
            index += 2
            if index < len(args):
                if args[index:] != ["--funcall", "ert-run-tests-batch-and-exit"]:
                    return False
                index += 2
            return index == len(args)

        def validate(self, tool, args):
            if not isinstance(args, dict):
                return None, (), "invalid_arguments"
            allowed = {"root", "timeoutSeconds"} | ({"attribute"} if tool == "eval" else set()) | ({"attributes"} if tool == "build" else set()) | ({"devShell"} if tool in DEV_SHELL_TOOLS else set()) | ({"app", "emacsArguments"} if tool == "run" else set()) | ({"tasks"} if tool == "sbt" else set()) | ({"projectDir", "command", "targets"} if tool == "cabal" else set()) | ({"projectDir", "command", "files", "script"} if tool == "npm" else set()) | ({"projectDir", "command", "filter"} if tool == "cargo" else set()) | ({"projectDir", "command", "tests"} if tool in {"maven", "gradle"} else set()) | ({"projectDir", "command", "paths", "dialect"} if tool == "sql" else set()) | ({"projectDir", "command", "paths", "marker"} if tool == "python" else set()) | ({"projectDir", "targets"} if tool == "make" else set()) | ({"projectDir", "steps", "ert"} if tool == "emacs" else set())
            if set(args) - allowed:
                return None, (), "invalid_arguments"
            if "root" in args and args["root"] is None:
                return None, (), "invalid_arguments"
            timeout = args.get("timeoutSeconds")
            if isinstance(timeout, bool) or (timeout is not None and (not isinstance(timeout, int) or not 1 <= timeout <= MAX_TIMEOUT)):
                return None, (), "invalid_arguments"
            if tool == "run":
                app = args.get("app")
                emacs_args = args.get("emacsArguments")
                if app != "test" or not self.valid_emacs_arguments(emacs_args):
                    return None, (), "invalid_arguments"
            shell = args.get("devShell")
            if shell is not None and (not isinstance(shell, str) or not ATTR.fullmatch(shell) or len(shell) > 512):
                return None, (), "invalid_arguments"
            attrs = [args.get("attribute")] if tool == "eval" else args.get("attributes", [])
            if tool == "eval" and (not isinstance(attrs[0], str) or not ATTR.fullmatch(attrs[0]) or len(attrs[0]) > 512):
                return None, (), "invalid_arguments"
            if tool == "build":
                if not isinstance(attrs, list) or not 1 <= len(attrs) <= 16:
                    return None, (), "invalid_arguments"
                if any(not isinstance(a, str) or not ATTR.fullmatch(a) or len(a) > 512 for a in attrs):
                    return None, (), "invalid_arguments"
                if len(set(attrs)) != len(attrs):
                    return None, (), "invalid_arguments"
            if tool == "sbt":
                attrs = args.get("tasks", [])
                if not isinstance(attrs, list) or not 1 <= len(attrs) <= 16:
                    return None, (), "invalid_arguments"
                if any(not isinstance(task, str) or not SBT_TASK.fullmatch(task) or len(task) > 512 for task in attrs):
                    return None, (), "invalid_arguments"
            if tool == "cabal":
                attrs = args.get("targets", [])
                if args.get("command") not in ("build", "test"):
                    return None, (), "invalid_arguments"
                if not isinstance(attrs, list) or not 1 <= len(attrs) <= 16 or any(not isinstance(t, str) or not CABAL_TARGET.fullmatch(t) or len(t) > 512 for t in attrs) or len(set(attrs)) != len(attrs):
                    return None, (), "invalid_arguments"
            if tool == "npm":
                attrs = args.get("files", [])
                if not isinstance(args.get("command"), str) or args["command"] not in NPM_COMMANDS:
                    return None, (), "invalid_arguments"
                if "files" in args and (args["command"] != "vitest" or not isinstance(attrs, list) or not 1 <= len(attrs) <= 16 or any(not isinstance(f, str) or not NPM_FILE.fullmatch(f) or len(f) > 512 for f in attrs) or len(set(attrs)) != len(attrs)):
                    return None, (), "invalid_arguments"
                if (args["command"] == "script") != ("script" in args):
                    return None, (), "invalid_arguments"
                if "script" in args:
                    script = args["script"]
                    if not isinstance(script, str) or len(script) > 128 or not NPM_SCRIPT.fullmatch(script):
                        return None, (), "invalid_arguments"
                    segments = set(script.split(":"))
                    if not segments & NPM_SCRIPT_KINDS or segments & NPM_SCRIPT_BLOCKED:
                        return None, (), "invalid_arguments"
                    attrs = [script]
            if tool == "cargo":
                attrs = [args["filter"]] if "filter" in args else []
                if not isinstance(args.get("command"), str) or args["command"] not in CARGO_COMMANDS:
                    return None, (), "invalid_arguments"
                if "filter" in args and (args["command"] != "test" or not isinstance(args["filter"], str) or not CARGO_FILTER.fullmatch(args["filter"]) or len(args["filter"]) > 256):
                    return None, (), "invalid_arguments"
            if tool == "maven":
                attrs = args.get("tests", [])
                if not isinstance(args.get("command"), str) or args["command"] not in MAVEN_GOALS:
                    return None, (), "invalid_arguments"
                if "tests" in args and (args["command"] == "compile" or not isinstance(attrs, list) or not 1 <= len(attrs) <= 16 or any(not isinstance(t, str) or not MAVEN_TEST.fullmatch(t) or len(t) > 512 for t in attrs) or len(set(attrs)) != len(attrs)):
                    return None, (), "invalid_arguments"
            if tool == "sql":
                attrs = args.get("paths", [])
                if not isinstance(args.get("command"), str) or args["command"] not in SQL_COMMANDS:
                    return None, (), "invalid_arguments"
                if "paths" in args and (not isinstance(attrs, list) or not 1 <= len(attrs) <= 16 or any(not isinstance(p, str) or not NPM_FILE.fullmatch(p) or len(p) > 512 for p in attrs) or len(set(attrs)) != len(attrs)):
                    return None, (), "invalid_arguments"
                if args["command"] == "pg-prove" and "paths" not in args:
                    return None, (), "invalid_arguments"
                if "dialect" in args and (args["command"] != "sqlfluff-lint" or not isinstance(args["dialect"], str) or not SQL_DIALECT.fullmatch(args["dialect"]) or len(args["dialect"]) > 64):
                    return None, (), "invalid_arguments"
            if tool == "python":
                attrs = args.get("paths", [])
                if not isinstance(args.get("command"), str) or args["command"] not in PYTHON_COMMANDS:
                    return None, (), "invalid_arguments"
                if "paths" in args and (not isinstance(attrs, list) or not 1 <= len(attrs) <= 16 or any(not isinstance(p, str) or not NPM_FILE.fullmatch(p) or len(p) > 512 for p in attrs) or len(set(attrs)) != len(attrs)):
                    return None, (), "invalid_arguments"
                if "marker" in args and (args["command"] != "pytest" or not isinstance(args["marker"], str) or not PYTEST_MARKER.fullmatch(args["marker"]) or len(args["marker"]) > 256):
                    return None, (), "invalid_arguments"
            if tool == "make":
                attrs = args.get("targets", [])
                if not isinstance(attrs, list) or not 1 <= len(attrs) <= 8 or any(not isinstance(t, str) or t not in MAKE_TARGETS for t in attrs) or len(set(attrs)) != len(attrs):
                    return None, (), "invalid_arguments"
            if tool == "emacs":
                steps = args.get("steps")
                if not isinstance(steps, list) or not 1 <= len(steps) <= 32:
                    return None, (), "invalid_arguments"
                for step in steps:
                    if not isinstance(step, dict) or len(step) != 1:
                        return None, (), "invalid_arguments"
                    kind, value = next(iter(step.items()))
                    if kind == "load":
                        if not isinstance(value, str) or len(value) > 512 or not ELISP_FILE.fullmatch(value):
                            return None, (), "invalid_arguments"
                    elif kind == "eval":
                        if not isinstance(value, str) or not 1 <= len(value) <= 8192 or CONTROL.search(value):
                            return None, (), "invalid_arguments"
                    else:
                        return None, (), "invalid_arguments"
                if "ert" in args and not isinstance(args["ert"], bool):
                    return None, (), "invalid_arguments"
                attrs = [step["load"] for step in steps if "load" in step]
            if tool == "gradle":
                attrs = args.get("tests", [])
                if not isinstance(args.get("command"), str) or args["command"] not in GRADLE_COMMANDS:
                    return None, (), "invalid_arguments"
                if "tests" in args and (args["command"] != "test" or not isinstance(attrs, list) or not 1 <= len(attrs) <= 16 or any(not isinstance(t, str) or not MAVEN_TEST.fullmatch(t) or len(t) > 512 for t in attrs) or len(set(attrs)) != len(attrs)):
                    return None, (), "invalid_arguments"
            if tool in {"cabal", "npm"} | PROJECT_TOOLS:
                project = args.get("projectDir")
                if project is not None and (not isinstance(project, str) or not RELATIVE_DIR.fullmatch(project) or len(project) > 512):
                    return None, (), "invalid_arguments"
            root, error = self.root(args)
            if error is None and tool in {"cabal", "npm"} | PROJECT_TOOLS and args.get("projectDir") is not None:
                try:
                    project = Path(root, args["projectDir"]).resolve(strict=True)
                except OSError:
                    return root, tuple(attrs), "invalid_arguments"
                if not str(project).startswith(root + os.sep) or not project.is_dir():
                    return root, tuple(attrs), "invalid_arguments"
            if error is None and tool in PROJECT_MARKERS and not any(Path(root, args.get("projectDir") or "", marker).is_file() for marker in PROJECT_MARKERS[tool]):
                return root, tuple(attrs), "invalid_arguments"
            if error is None and tool == "npm" and "script" in args:
                try:
                    scripts = json.loads(Path(root, args.get("projectDir") or "", "package.json").read_text(encoding="utf-8")).get("scripts")
                except (OSError, ValueError, AttributeError):
                    scripts = None
                if not isinstance(scripts, dict) or args["script"] not in scripts:
                    return root, tuple(attrs), "invalid_arguments"
            if error is None and tool == "emacs":
                for step in args["steps"]:
                    if "load" not in step:
                        continue
                    try:
                        loaded = Path(root, args.get("projectDir") or "", step["load"]).resolve(strict=True)
                    except OSError:
                        return root, tuple(attrs), "invalid_arguments"
                    if not str(loaded).startswith(root + os.sep) or not loaded.is_file():
                        return root, tuple(attrs), "invalid_arguments"
            return root, tuple(attrs), error

        @staticmethod
        def project_command(tool, args, attrs, root):
            # Dev shell hooks run at the flake root; only the tool moves into the project.
            chdir = ["env", "--chdir=" + args["projectDir"]] if args.get("projectDir") is not None else []
            if tool == "cargo":
                return [*chdir, "cargo", *CARGO_COMMANDS[args["command"]], *attrs]
            if tool == "maven":
                tests = ["-Dtest=" + ",".join(attrs), "-Dsurefire.failIfNoSpecifiedTests=false"] if attrs else []
                return [*chdir, "mvn", "-B", "--no-transfer-progress", args["command"], *tests]
            if tool == "python":
                marker = ["-m", args["marker"]] if "marker" in args else []
                return [*chdir, *PYTHON_COMMANDS[args["command"]], *marker, *attrs]
            if tool == "make":
                return [*chdir, "make", *attrs]
            if tool == "emacs":
                steps = [arg for step in args["steps"] for arg in (("--load", step["load"]) if "load" in step else ("--eval", step["eval"]))]
                ert = ["--funcall", "ert-run-tests-batch-and-exit"] if args.get("ert") else []
                return [*chdir, "emacs", "--batch", "-L", ".", *steps, *ert]
            if tool == "gradle":
                gradlew = Path(root, args.get("projectDir") or "", "gradlew").is_file()
                tests = [arg for test in attrs for arg in ("--tests", test)]
                # A daemon would outlive the job's process group and its slot.
                return [*chdir, "./gradlew" if gradlew else "gradle", "--no-daemon", "--console=plain", args["command"], *tests]
            dialect = ["--dialect", args["dialect"]] if "dialect" in args else []
            return [*chdir, *SQL_COMMANDS[args["command"]], *dialect, *(attrs or ["."])]

        @staticmethod
        async def _drain(stream, limit=LIMIT):
            data = bytearray()
            discarded = 0
            while True:
                chunk = await stream.read(8192)
                if not chunk:
                    break
                room = max(0, limit - len(data))
                data.extend(chunk[:room])
                discarded += max(0, len(chunk) - room)
            raw = bytes(data)
            try:
                text = raw.decode("utf-8")
                encoding_valid = True
            except UnicodeDecodeError:
                text = raw.decode("utf-8", "replace")
                encoding_valid = False
            return {"text": text, "capturedBytes": len(data), "discardedBytes": discarded, "truncated": discarded > 0, "encodingValid": encoding_valid}

        async def _stop(self, process, tasks):
            try:
                os.killpg(process.pid, signal.SIGTERM)
            except ProcessLookupError:
                pass
            try:
                await asyncio.wait_for(asyncio.shield(process.wait()), CLEANUP)
            except asyncio.TimeoutError:
                pass
            drains = asyncio.gather(*tasks, return_exceptions=True)
            try:
                await asyncio.wait_for(asyncio.shield(drains), CLEANUP)
            except asyncio.TimeoutError:
                try:
                    os.killpg(process.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
            try:
                await asyncio.wait_for(asyncio.shield(process.wait()), CLEANUP)
            except asyncio.TimeoutError:
                pass
            try:
                await asyncio.wait_for(asyncio.shield(drains), CLEANUP)
            except asyncio.TimeoutError:
                for task in tasks:
                    if not task.done():
                        task.cancel()
                await asyncio.gather(*tasks, return_exceptions=True)

        async def _cleanup(self, process, tasks):
            cleanup = asyncio.create_task(self._stop(process, tasks))
            try:
                await asyncio.shield(cleanup)
            except asyncio.CancelledError:
                await asyncio.shield(cleanup)
                raise

        async def _slot(self):
            self.slots.mkdir(mode=0o700, parents=True, exist_ok=True)
            while True:
                for index in range(self.jobs):
                    fd = os.open(self.slots / f"{index}.lock", os.O_RDWR | os.O_CREAT | os.O_CLOEXEC, 0o600)
                    try:
                        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                        return fd
                    except BlockingIOError:
                        os.close(fd)
                    except BaseException:
                        os.close(fd)
                        raise
                await asyncio.sleep(SLOT_POLL)

        async def _run(self, argv, env, cwd, timeout, stdout_limit=LIMIT, stderr_limit=LIMIT):
            process = await asyncio.create_subprocess_exec(*argv, cwd=cwd, env=env, stdin=asyncio.subprocess.DEVNULL, stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE, start_new_session=True)
            tasks = [asyncio.create_task(self._drain(process.stdout, stdout_limit)), asyncio.create_task(self._drain(process.stderr, stderr_limit))]
            try:
                timed_out = False
                try:
                    await asyncio.wait_for(asyncio.shield(process.wait()), timeout)
                except asyncio.TimeoutError:
                    timed_out = True
                except asyncio.CancelledError:
                    await self._cleanup(process, tasks)
                    raise
                finally:
                    try:
                        await self._cleanup(process, tasks)
                    except Exception:
                        if not timed_out:
                            raise
                results = await asyncio.wait_for(asyncio.gather(*tasks, return_exceptions=True), CLEANUP)
                blank = {"text": "", "capturedBytes": 0, "discardedBytes": 0, "truncated": False, "encodingValid": True}
                out, err = [value if isinstance(value, dict) else blank for value in results]
                return timed_out, process.returncode, out, err
            except asyncio.CancelledError:
                await self._cleanup(process, tasks)
                raise
            except Exception:
                await self._cleanup(process, tasks)
                raise

        async def execute(self, tool, args):
            started = time.monotonic()
            root, attrs, invalid = self.validate(tool, args)
            if invalid:
                return self.envelope(tool, root, attrs, invalid, duration=int((time.monotonic() - started) * 1000), error={"message": invalid})
            timeout = args.get("timeoutSeconds", {"flake_metadata": 30, "flake_show": 60, "flake_check": 600, "eval": 60, "build": 600, "develop": 60, "run": 600, "sbt": 600, "cabal": 600, "npm": 600, "cargo": 600, "maven": 600, "sql": 600, "python": 600, "make": 600, "gradle": 600, "emacs": 600}[tool])
            lock = self.locks.setdefault(root, asyncio.Lock())
            await lock.acquire()
            temp = None
            slot = None
            try:
                if self.jobs is not None and tool in HEAVY:
                    slot = await self._slot()
                prefix = [self.nix, "--option", "pure-eval", "true", "--option", "accept-flake-config", "false", "--option", "use-registries", "false", "--option", "allow-import-from-derivation", "true", "--option", "sandbox", "true"]
                locks = ["--no-update-lock-file", "--no-write-lock-file"]
                target = root + ("#" + args["devShell"] if args.get("devShell") else "")
                temp = tempfile.mkdtemp(prefix="nix-mcp-")
                env = {"PATH": os.path.dirname(self.nix), "LANG": "C.UTF-8", "LC_ALL": "C.UTF-8", "GIT_TERMINAL_PROMPT": "0"}
                self.home.mkdir(mode=0o700, parents=True, exist_ok=True)
                env["HOME"] = str(self.home)
                env["XDG_CACHE_HOME"] = str(self.home / ".cache")
                for key in ("TMPDIR", "XDG_CONFIG_HOME", "XDG_DATA_HOME", "NIX_USER_CONF_FILES"):
                    env[key] = temp
                env["NIX_SSL_CERT_FILE"] = CACERT
                if self.scope and "XDG_RUNTIME_DIR" in os.environ:
                    env["XDG_RUNTIME_DIR"] = os.environ["XDG_RUNTIME_DIR"]

                def scoped(spawn_argv):
                    return self.scope + spawn_argv if self.scope else spawn_argv

                def fail(status, step_argv, code, out, err):
                    return self.envelope(tool, root, attrs, status, step_argv, code, int((time.monotonic() - started) * 1000), out, err, False, None, {"message": status})

                jailed = self.jail is not None and tool in DEV_SHELL_TOOLS | {"run"}
                if jailed:
                    deadline = started + timeout

                    def remaining():
                        return max(0.0, deadline - time.monotonic())

                    if tool == "build":
                        argv = scoped(prefix + ["build", "--json", "--no-link"] + locks + [root + "#" + a for a in attrs])
                    elif tool == "run":
                        system = platform.machine() + "-linux"
                        installable = root + "#apps." + system + "." + args["app"] + ".program"
                        a1 = scoped(prefix + ["build", "--no-link"] + locks + [installable])
                        timed_out, code, out, err = await self._run(a1, env, root, remaining())
                        if timed_out: return fail("timeout", a1, None, out, err)
                        if out["truncated"] or err["truncated"]: return fail("invalid_output", a1, code, out, err)
                        if code != 0: return fail("execution_error", a1, code, out, err)
                        if not out["encodingValid"] or not err["encodingValid"]: return fail("invalid_output", a1, code, out, err)
                        a2 = scoped(prefix + ["eval", "--raw"] + locks + [installable])
                        timed_out, code, out, err = await self._run(a2, env, root, remaining())
                        if timed_out: return fail("timeout", a2, None, out, err)
                        if out["truncated"] or err["truncated"]: return fail("invalid_output", a2, code, out, err)
                        if code != 0: return fail("execution_error", a2, code, out, err)
                        program = out["text"].rstrip("\n")
                        if not out["encodingValid"] or not STORE_PATH.fullmatch(program): return fail("invalid_output", a2, code, out, err)
                        argv = scoped([self.jail["bwrap"], *self.jail["args"], "--clearenv", "--setenv", "HOME", self.jail["home"], "--setenv", "TMPDIR", "/tmp", "--setenv", "LANG", "C.UTF-8", "--setenv", "PATH", os.path.dirname(self.jail["bash"]), "--chdir", root, "--", program, *args["emacsArguments"]])
                        timeout = remaining()
                    else:
                        def suppressed(blob):
                            discarded = blob["capturedBytes"] + blob["discardedBytes"]
                            return {"text": "", "capturedBytes": 0, "discardedBytes": discarded, "truncated": discarded > 0, "encodingValid": True}

                        a = scoped(prefix + ["print-dev-env"] + locks + [target])
                        timed_out, code, out, err = await self._run(a, env, root, remaining(), DEVENV_LIMIT, LIMIT)
                        if timed_out: return fail("timeout", a, None, suppressed(out), err)
                        if out["truncated"] or err["truncated"]: return fail("invalid_output", a, code, suppressed(out), err)
                        if code != 0: return fail("execution_error", a, code, suppressed(out), err)
                        if not out["encodingValid"] or not err["encodingValid"]: return fail("invalid_output", a, code, suppressed(out), err)
                        env_sh = str(Path(temp, "env.sh"))
                        Path(env_sh).write_text(out["text"])
                        if tool == "develop": cmd = ["true"]
                        elif tool == "sbt": cmd = ["sbtn", *attrs]
                        elif tool == "cabal":
                            project = ["--project-dir=" + args["projectDir"]] if args.get("projectDir") is not None else []
                            details = ["--test-show-details=streaming"] if args["command"] == "test" else []
                            cmd = ["cabal", *project, args["command"], *attrs, *details]
                        elif tool in PROJECT_TOOLS: cmd = self.project_command(tool, args, attrs, root)
                        else:
                            chdir = ["env", "--chdir=" + args["projectDir"]] if args.get("projectDir") is not None else []
                            cmd = [*chdir, "npm", *NPM_COMMANDS[args["command"]], *attrs]
                        docker = self.jail["docker"]
                        docker_active = docker is not None and tool != "develop"
                        docker_ro_bind = ["--ro-bind", docker["socketDir"], "/run/eca-jail/docker"] if docker_active else []
                        docker_setenv = ["--setenv", "DOCKER_HOST", "unix:///run/eca-jail/docker/docker.sock", "--setenv", "TESTCONTAINERS_RYUK_DISABLED", "true", "--setenv", "TESTCONTAINERS_HOST_OVERRIDE", "127.0.0.1"] if docker_active else []
                        argv = scoped([self.jail["bwrap"], *self.jail["args"], *docker_ro_bind, "--ro-bind", env_sh, "/run/nix-mcp/env.sh", "--clearenv", "--setenv", "HOME", self.jail["home"], "--setenv", "TMPDIR", "/tmp", "--setenv", "LANG", "C.UTF-8", "--setenv", "LC_ALL", "C.UTF-8", "--setenv", "GIT_TERMINAL_PROMPT", "0", "--setenv", "SSL_CERT_FILE", CACERT, "--setenv", "NIX_SSL_CERT_FILE", CACERT, *docker_setenv, "--setenv", "PATH", os.path.dirname(self.jail["bash"]), "--chdir", root, "--", self.jail["bash"], "--noprofile", "--norc", "-c", 'source /run/nix-mcp/env.sh; exec "$@"', "nix-mcp", *cmd])
                        timeout = remaining()
                else:
                    if tool == "flake_metadata": argv = prefix + ["flake", "metadata", "--json"] + locks + [root]
                    elif tool == "flake_show": argv = prefix + ["flake", "show", "--json"] + locks + [root]
                    elif tool == "flake_check": argv = prefix + ["flake", "check", "--keep-going"] + locks + [root]
                    elif tool == "eval": argv = prefix + ["eval", "--json"] + locks + [root + "#" + attrs[0]]
                    elif tool == "build": argv = prefix + ["develop"] + locks + [target, "--command"] + prefix + ["build", "--json", "--no-link"] + locks + [root + "#" + a for a in attrs]
                    elif tool == "develop": argv = prefix + ["develop"] + locks + [target, "--command", "true"]
                    elif tool == "run": argv = prefix + ["run"] + locks + [root + "#" + args["app"], "--", *args["emacsArguments"]]
                    elif tool == "cabal":
                        project = ["--project-dir=" + args["projectDir"]] if args.get("projectDir") is not None else []
                        details = ["--test-show-details=streaming"] if args["command"] == "test" else []
                        argv = prefix + ["develop"] + locks + [target, "--command", "cabal", *project, args["command"], *attrs, *details]
                    elif tool == "npm":
                        # Shell hooks of the dev shell run at the flake root; only npm moves into the package.
                        chdir = ["env", "--chdir=" + args["projectDir"]] if args.get("projectDir") is not None else []
                        argv = prefix + ["develop"] + locks + [target, "--command", *chdir, "npm", *NPM_COMMANDS[args["command"]], *attrs]
                    elif tool in PROJECT_TOOLS: argv = prefix + ["develop"] + locks + [target, "--command", *self.project_command(tool, args, attrs, root)]
                    else: argv = prefix + ["develop"] + locks + [target, "--command", "sbtn", *attrs]
                    argv = scoped(argv)
                timed_out, code, out, err = await self._run(argv, env, root, timeout)
                status = "timeout" if timed_out else "ok"
                if status == "ok" and code != 0: status = "execution_error"
                elif status == "ok" and (out["truncated"] or err["truncated"]): status = "truncated"
                elif status == "ok" and (not out["encodingValid"] or not err["encodingValid"]): status = "invalid_output"
                if status == "ok" and tool in {"flake_check", "develop", "run", "sbt", "cabal", "npm"} | PROJECT_TOOLS:
                    data = None; parsed = False
                else:
                    data = None; parsed = False
                    if status == "ok":
                        # Dev shell hooks may print to stdout before nix build emits its single JSON line.
                        text = (out["text"].strip().splitlines() or [""])[-1] if tool == "build" else out["text"]
                        try: data = json.loads(text); parsed = True
                        except json.JSONDecodeError: status = "invalid_output"
                return self.envelope(tool, root, attrs, status, argv, code, int((time.monotonic() - started) * 1000), out, err, parsed, data, None if status == "ok" else {"message": status})
            except asyncio.CancelledError:
                raise
            except Exception as exc:
                return self.envelope(tool, root, attrs, "execution_error", duration=int((time.monotonic() - started) * 1000), error={"message": str(exc)})
            finally:
                if temp: shutil.rmtree(temp, ignore_errors=True)
                if slot is not None: os.close(slot)
                lock.release()


    async def heartbeat(session, tool):
        started = time.monotonic()
        while True:
            await anyio.sleep(HEARTBEAT)
            elapsed = int(time.monotonic() - started)
            await session.report_progress(elapsed, message=f"{tool} running for {elapsed}s")


    def make_server(app):
        async def list_tools(ctx, params):
            return ListToolsResult(tools=[Tool(name=t, description="Safe Nix operation", input_schema=app.schema(t)) for t in TOOLS])
        async def call_tool(ctx, params):
            if params.name not in TOOLS:
                result = app.envelope(params.name, status="invalid_arguments", error={"message": "unknown tool"})
            else:
                async with anyio.create_task_group() as tg:
                    tg.start_soon(heartbeat, ctx.session, params.name)
                    result = await app.execute(params.name, params.arguments or {})
                    tg.cancel_scope.cancel()
            return CallToolResult(content=[TextContent(type="text", text=json.dumps(result, separators=(",", ":")))], is_error=result["status"] != "ok")
        return Server("nix-mcp", on_list_tools=list_tools, on_call_tool=call_tool)


    async def main(config, nix, cache, systemd_run, env_bin):
        app = NixMcp(config, nix, cache, systemd_run, env_bin)
        server = make_server(app)
        async with stdio_server() as streams:
            await server.run(streams[0], streams[1], server.create_initialization_options())


    def cli():
        parser = argparse.ArgumentParser()
        parser.add_argument("--config", required=True)
        ns = parser.parse_args()
        with open(ns.config, encoding="utf-8") as f: config = json.load(f)
        if not {"roots"} <= set(config) <= {"roots", "rootParents", "maxConcurrentJobs", "slice", "jail"} or not config["roots"]:
            raise SystemExit("invalid config")
        for key in ("roots", "rootParents"):
            values = config.get(key, [])
            if not isinstance(values, list) or any(not isinstance(x, str) or not x for x in values) or len(set(values)) != len(values):
                raise SystemExit("invalid config")
        xdg = os.environ.get("XDG_CACHE_HOME", "")
        base = Path(xdg) if os.path.isabs(xdg) else Path.home() / ".cache"
        asyncio.run(main(config, "__PACKAGED_NIX__", str(base / "nix-mcp"), "__PACKAGED_SYSTEMD_RUN__", "__PACKAGED_ENV__"))


    if __name__ == "__main__": cli()
    '';
  };
in
python3Packages.buildPythonApplication {
  pname = "nix-mcp";
  version = "0.1.0";
  pyproject = false;
  src = serverSource;
  propagatedBuildInputs = [ python3Packages.mcp ];
  dontUnpack = false;
  installPhase = ''
    install -Dm755 server.py $out/libexec/nix-mcp/server.py
    substituteInPlace $out/libexec/nix-mcp/server.py \
      --replace-fail '"__PACKAGED_NIX__"' '"${nix}/bin/nix"' \
      --replace-fail '"__PACKAGED_SYSTEMD_RUN__"' '"${systemd}/bin/systemd-run"' \
      --replace-fail '"__PACKAGED_ENV__"' '"${coreutils}/bin/env"' \
      --replace-fail '"__CACERT__"' '"${cacert}/etc/ssl/certs/ca-bundle.crt"'
    makeWrapper ${python.interpreter} $out/bin/nix-mcp \
      --add-flags "$out/libexec/nix-mcp/server.py"
  '';
  nativeBuildInputs = [ makeWrapper ];
  passthru.python = python3Packages.python;
  meta.mainProgram = "nix-mcp";
}
