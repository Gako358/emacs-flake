{ python3Packages, git, openssh, coreutils, makeWrapper, writeTextFile }:
let
  python = python3Packages.python.withPackages (ps: [ ps.mcp ]);
  serverSource = writeTextFile {
    name = "git-mcp-source";
    destination = "/server.py";
    text = ''
    #!/usr/bin/env python3
    import argparse
    import asyncio
    import json
    import os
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

    CONTROL = re.compile(r"[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]")
    REMOTE_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$")
    BRANCH_RE = re.compile(r"^(?!-)(?!.*\.\.)(?!.*//)(?!.*@\{)(?!.*\.lock(/|$))(?!/)(?!.*/$)(?!.*\.$)[A-Za-z0-9._/-]{1,200}$")
    KNOWN_HOSTS_RE = re.compile(r"^/[A-Za-z0-9/._-]+$")
    OWNER_RE = r"[A-Za-z0-9][A-Za-z0-9-]{0,38}"
    REPO_RE = r"[A-Za-z0-9._-]+"
    URL_PATTERNS = (
        re.compile(rf"^git@github\.com:({OWNER_RE})/({REPO_RE})$"),
        re.compile(rf"^ssh://git@github\.com(?::22)?/({OWNER_RE})/({REPO_RE})$"),
        re.compile(rf"^https://github\.com/({OWNER_RE})/({REPO_RE})$"),
    )
    TOOLS = ("fetch", "push")
    LIMIT = 65536
    CLEANUP = 2.0
    MAX_TIMEOUT = 600
    DEFAULT_TIMEOUT = {"fetch": 120, "push": 120}
    # ECA abandons a tool call after 120s without a response or progress notification.
    HEARTBEAT = 15.0


    def parse_remote_url(raw: str):
        for pattern in URL_PATTERNS:
            match = pattern.fullmatch(raw)
            if not match:
                continue
            owner, repo = match.group(1), match.group(2)
            if repo.endswith(".git"):
                repo = repo[:-4]
            if not repo or not re.fullmatch(r"[A-Za-z0-9._-]+", repo):
                return None
            return owner, repo
        return None


    class GitMcp:
        def __init__(self, config: dict[str, Any], git: str, ssh: str, true_bin: str, false_bin: str):
            if not isinstance(config, dict):
                raise ValueError("invalid config")
            allowed = {"repos", "owners", "knownHosts", "sshAuthSock", "jail"}
            required = {"repos", "owners", "knownHosts"}
            if set(config) - allowed or not required <= set(config):
                raise ValueError("invalid config")
            repos = config["repos"]
            if not isinstance(repos, list) or not repos:
                raise ValueError("invalid repos")
            self.roots: dict[str, dict[str, str]] = {}
            for repo in repos:
                if not isinstance(repo, dict) or set(repo) != {"root", "gitDir", "commonDir"}:
                    raise ValueError("invalid repo")
                for key in ("root", "gitDir", "commonDir"):
                    value = repo[key]
                    if not isinstance(value, str) or not value.startswith("/") or CONTROL.search(value):
                        raise ValueError("invalid repo path")
                if repo["root"] in self.roots:
                    raise ValueError("duplicate root")
                self.roots[repo["root"]] = {"gitDir": repo["gitDir"], "commonDir": repo["commonDir"]}
            owners = config["owners"]
            if not isinstance(owners, list) or not owners or any(not isinstance(o, str) or not o for o in owners):
                raise ValueError("invalid owners")
            lowered = [o.lower() for o in owners]
            if len(set(lowered)) != len(lowered):
                raise ValueError("duplicate owners")
            self.owners = set(lowered)
            known_hosts = config["knownHosts"]
            if not isinstance(known_hosts, str) or not KNOWN_HOSTS_RE.fullmatch(known_hosts):
                raise ValueError("invalid knownHosts")
            self.known_hosts = known_hosts
            ssh_auth_sock = config.get("sshAuthSock")
            if ssh_auth_sock is not None and (not isinstance(ssh_auth_sock, str) or not ssh_auth_sock.startswith("/") or CONTROL.search(ssh_auth_sock)):
                raise ValueError("invalid sshAuthSock")
            self.ssh_auth_sock = ssh_auth_sock
            jail = config.get("jail")
            if jail is not None:
                if not isinstance(jail, dict) or set(jail) != {"bwrap", "argsFile"}:
                    raise ValueError("invalid jail")
                bwrap, args_file = jail["bwrap"], jail["argsFile"]
                if not isinstance(bwrap, str) or not bwrap.startswith("/") or not isinstance(args_file, str) or not args_file.startswith("/"):
                    raise ValueError("invalid jail")
                self.bwrap = str(Path(bwrap).resolve())
                try:
                    raw = Path(args_file).read_bytes()
                except OSError as exc:
                    raise ValueError("invalid jail") from exc
                parts = raw.split(b"\0")
                if parts and parts[-1] == b"":
                    parts = parts[:-1]
                self.jail_args = [part.decode("utf-8") for part in parts]
            else:
                self.bwrap = None
                self.jail_args = None
            self.git = str(Path(git).resolve())
            self.ssh = str(Path(ssh).resolve())
            self.true_bin = str(Path(true_bin).resolve())
            self.false_bin = str(Path(false_bin).resolve())
            self.locks: dict[str, asyncio.Lock] = {}

        def schema(self, tool: str) -> dict[str, Any]:
            props: dict[str, Any] = {
                "root": {"type": "string", "enum": sorted(self.roots)},
                "remote": {"type": "string", "pattern": REMOTE_RE.pattern, "maxLength": 64},
                "timeoutSeconds": {"type": "integer", "minimum": 1, "maximum": MAX_TIMEOUT},
            }
            required: list[str] = []
            if tool == "fetch":
                props["tags"] = {"type": "boolean"}
            else:
                props["branch"] = {"type": "string", "maxLength": 200}
                props["remoteBranch"] = {"type": "string", "maxLength": 200}
                props["forceWithLease"] = {"type": "boolean"}
                props["setUpstream"] = {"type": "boolean"}
                required = ["branch"]
            return {"type": "object", "properties": props, "required": required, "additionalProperties": False}

        def envelope(self, tool, root=None, status="ok", argv=(), exit_code=None, duration=0, out=None, err=None, error=None):
            blank = {"text": "", "capturedBytes": 0, "discardedBytes": 0, "truncated": False, "encodingValid": True}
            return {"schemaVersion": 1, "tool": tool, "root": root, "status": status, "argv": list(argv), "exitCode": exit_code, "durationMs": duration, "stdout": out or blank, "stderr": err or blank, "error": error}

        def _root(self, args):
            if "root" not in args:
                if len(self.roots) != 1:
                    return None, "root_required"
                return next(iter(self.roots)), None
            raw = args["root"]
            if not isinstance(raw, str) or raw not in self.roots:
                return None, "unauthorized_root"
            return raw, None

        def _harden(self, gitDir: str, root: str) -> list[str]:
            return [
                self.git,
                "-c", "core.hooksPath=/dev/null",
                "-c", "core.fsmonitor=false",
                "-c", "core.askPass=" + self.false_bin,
                "-c", "core.alternateRefsCommand=" + self.true_bin,
                "-c", "credential.helper=",
                "-c", "protocol.allow=never",
                "-c", "protocol.ssh.allow=always",
                "-c", "submodule.recurse=false",
                "-c", "fetch.recurseSubmodules=false",
                "-c", "fetch.writeCommitGraph=false",
                "-c", "push.recurseSubmodules=no",
                "-c", "push.gpgSign=false",
                "-c", "gpg.program=" + self.false_bin,
                "-c", "gc.auto=0",
                "-c", "maintenance.auto=false",
                "--git-dir=" + gitDir,
                "--work-tree=" + root,
            ]

        async def validate(self, tool, args):
            if not isinstance(args, dict):
                return None, None, "invalid_arguments"
            allowed = {"root", "remote", "timeoutSeconds"} | ({"tags"} if tool == "fetch" else {"branch", "remoteBranch", "forceWithLease", "setUpstream"})
            if set(args) - allowed:
                return None, None, "invalid_arguments"
            timeout = args.get("timeoutSeconds", DEFAULT_TIMEOUT[tool])
            if isinstance(timeout, bool) or not isinstance(timeout, int) or not 1 <= timeout <= MAX_TIMEOUT:
                return None, None, "invalid_arguments"
            remote = args.get("remote", "origin")
            if not isinstance(remote, str) or not REMOTE_RE.fullmatch(remote):
                return None, None, "invalid_arguments"
            parsed: dict[str, Any] = {"remote": remote, "timeoutSeconds": timeout}
            if tool == "fetch":
                tags = args.get("tags", False)
                if not isinstance(tags, bool):
                    return None, None, "invalid_arguments"
                parsed["tags"] = tags
            else:
                branch = args.get("branch")
                if not isinstance(branch, str) or not BRANCH_RE.fullmatch(branch):
                    return None, None, "invalid_arguments"
                remote_branch = args.get("remoteBranch", branch)
                if not isinstance(remote_branch, str) or not BRANCH_RE.fullmatch(remote_branch):
                    return None, None, "invalid_arguments"
                for key in ("forceWithLease", "setUpstream"):
                    value = args.get(key, False)
                    if not isinstance(value, bool):
                        return None, None, "invalid_arguments"
                    parsed[key] = value
                parsed["branch"] = branch
                parsed["remoteBranch"] = remote_branch
            root, error = self._root(args)
            if error:
                return root, None, error
            if tool == "push":
                if not await self._check_ref_format(parsed["branch"]):
                    return root, None, "invalid_arguments"
                if parsed["remoteBranch"] != parsed["branch"] and not await self._check_ref_format(parsed["remoteBranch"]):
                    return root, None, "invalid_arguments"
            return root, parsed, None

        def _env(self, commonDir, home):
            env = {
                "PATH": os.path.dirname(self.git) + ":" + os.path.dirname(self.ssh),
                "HOME": home,
                "GIT_CONFIG_NOSYSTEM": "1",
                "GIT_CONFIG_GLOBAL": "/dev/null",
                "GIT_TERMINAL_PROMPT": "0",
                "GIT_ASKPASS": self.false_bin,
                "SSH_ASKPASS": self.false_bin,
                "SSH_ASKPASS_REQUIRE": "never",
                "GIT_ALLOW_PROTOCOL": "ssh",
                "GIT_PROTOCOL_FROM_USER": "0",
                "GIT_NO_REPLACE_OBJECTS": "1",
                "GIT_SSH_VARIANT": "ssh",
                "GIT_SSH_COMMAND": f"{self.ssh} -F /dev/null -o BatchMode=yes -o StrictHostKeyChecking=yes -o UserKnownHostsFile={self.known_hosts} -o ControlMaster=no -o ControlPath=none -o ForwardAgent=no -o ForwardX11=no -o ClearAllForwardings=yes -o PermitLocalCommand=no",
                "LANG": "C.UTF-8",
                "LC_ALL": "C.UTF-8",
            }
            if commonDir is not None:
                env["GIT_COMMON_DIR"] = commonDir
            if self.ssh_auth_sock:
                env["SSH_AUTH_SOCK"] = self.ssh_auth_sock
            return env

        @staticmethod
        async def _drain(stream):
            data = bytearray()
            discarded = 0
            while True:
                chunk = await stream.read(8192)
                if not chunk:
                    break
                room = max(0, LIMIT - len(data))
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

        async def _exec(self, argv, commonDir, timeout):
            home = "/tmp" if self.jail_args is not None else tempfile.mkdtemp(prefix="git-mcp-")
            env = self._env(commonDir, home)
            try:
                if self.jail_args is not None:
                    full = [self.bwrap, *self.jail_args, "--clearenv"]
                    for key, value in env.items():
                        full += ["--setenv", key, value]
                    full += ["--chdir", "/", "--", *argv]
                    process_env: dict[str, str] = {}
                else:
                    full = list(argv)
                    process_env = env
                process = await asyncio.create_subprocess_exec(*full, cwd="/tmp", env=process_env, stdin=asyncio.subprocess.DEVNULL, stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE, start_new_session=True)
                tasks = [asyncio.create_task(self._drain(process.stdout)), asyncio.create_task(self._drain(process.stderr))]
                status = "ok"
                try:
                    await asyncio.wait_for(asyncio.shield(process.wait()), timeout)
                except asyncio.TimeoutError:
                    status = "timeout"
                finally:
                    await self._stop(process, tasks)
                out, err = await asyncio.gather(*tasks)
                code = process.returncode
                if status == "ok" and code != 0:
                    status = "execution_error"
                elif status == "ok" and (out["truncated"] or err["truncated"]):
                    status = "truncated"
                return {"argv": full, "status": status, "exitCode": code, "stdout": out, "stderr": err}
            finally:
                if self.jail_args is None:
                    shutil.rmtree(home, ignore_errors=True)

        async def _check_ref_format(self, branch):
            result = await self._exec([self.git, "check-ref-format", f"refs/heads/{branch}"], None, 10)
            return result["status"] == "ok"

        async def _git_config_get(self, commonDir, remote):
            result = await self._exec([self.git, "config", "--file", f"{commonDir}/config", "--no-includes", "--get", f"remote.{remote}.url"], commonDir, 30)
            if result["status"] != "ok":
                return None
            text = result["stdout"]["text"].strip()
            return text or None

        async def _ls_remote_get_url(self, gitDir, root, commonDir, url):
            argv = self._harden(gitDir, root) + ["ls-remote", "--get-url", url]
            result = await self._exec(argv, commonDir, 30)
            if result["status"] != "ok":
                return None
            return result["stdout"]["text"].strip()

        async def _rev_parse(self, gitDir, root, commonDir, ref):
            argv = self._harden(gitDir, root) + ["rev-parse", "--verify", "--quiet", ref]
            result = await self._exec(argv, commonDir, 30)
            if result["status"] != "ok":
                return None
            text = result["stdout"]["text"].strip()
            return text or None

        async def _update_ref(self, gitDir, root, commonDir, ref, sha):
            argv = self._harden(gitDir, root) + ["update-ref", ref, sha]
            return await self._exec(argv, commonDir, 30)

        async def _set_upstream(self, commonDir, branch, remote, remote_branch):
            for extra in ([f"branch.{branch}.remote", remote], [f"branch.{branch}.merge", f"refs/heads/{remote_branch}"]):
                argv = [self.git, "config", "--file", f"{commonDir}/config", *extra]
                result = await self._exec(argv, commonDir, 30)
                if result["status"] != "ok":
                    return result
            return result

        async def execute(self, tool, args):
            started = time.monotonic()
            if tool not in TOOLS:
                return self.envelope(tool, status="invalid_arguments", error={"message": "unknown tool"})
            root, parsed, invalid = await self.validate(tool, args)
            if invalid:
                return self.envelope(tool, root, invalid, duration=int((time.monotonic() - started) * 1000), error={"message": invalid})
            lock = self.locks.setdefault(root, asyncio.Lock())
            async with lock:
                repo = self.roots[root]
                gitDir, commonDir = repo["gitDir"], repo["commonDir"]
                raw = await self._git_config_get(commonDir, parsed["remote"])
                if raw is None:
                    return self.envelope(tool, root, "remote_not_found", duration=int((time.monotonic() - started) * 1000), error={"message": "remote_not_found"})
                parsed_url = parse_remote_url(raw)
                if parsed_url is None or parsed_url[0].lower() not in self.owners:
                    return self.envelope(tool, root, "unauthorized_remote", duration=int((time.monotonic() - started) * 1000), error={"message": "unauthorized_remote"})
                owner, name = parsed_url
                canonical = f"ssh://git@github.com/{owner}/{name}.git"
                resolved = await self._ls_remote_get_url(gitDir, root, commonDir, canonical)
                if resolved is None or resolved != canonical:
                    return self.envelope(tool, root, "url_rewrite_configured", duration=int((time.monotonic() - started) * 1000), error={"message": "url_rewrite_configured"})
                if tool == "fetch":
                    argv = self._harden(gitDir, root) + ["fetch", "--no-recurse-submodules", "--prune"] + ([] if parsed["tags"] else ["--no-tags"]) + [canonical, f"+refs/heads/*:refs/remotes/{parsed['remote']}/*"] + (["refs/tags/*:refs/tags/*"] if parsed["tags"] else [])
                    result = await self._exec(argv, commonDir, parsed["timeoutSeconds"])
                    return self.envelope(tool, root, result["status"], result["argv"], result["exitCode"], int((time.monotonic() - started) * 1000), result["stdout"], result["stderr"], None if result["status"] == "ok" else {"message": result["status"]})
                branch, remote_branch = parsed["branch"], parsed["remoteBranch"]
                sha = await self._rev_parse(gitDir, root, commonDir, f"refs/heads/{branch}^{{commit}}")
                if sha is None:
                    return self.envelope(tool, root, "unknown_branch", duration=int((time.monotonic() - started) * 1000), error={"message": "unknown_branch"})
                exp = None
                if parsed["forceWithLease"]:
                    exp = await self._rev_parse(gitDir, root, commonDir, f"refs/remotes/{parsed['remote']}/{remote_branch}")
                    if exp is None:
                        return self.envelope(tool, root, "no_remote_tracking_ref", duration=int((time.monotonic() - started) * 1000), error={"message": "no_remote_tracking_ref"})
                argv = self._harden(gitDir, root) + ["push", "--porcelain", "--no-verify"] + ([f"--force-with-lease=refs/heads/{remote_branch}:{exp}"] if parsed["forceWithLease"] else []) + [canonical, f"{sha}:refs/heads/{remote_branch}"]
                result = await self._exec(argv, commonDir, parsed["timeoutSeconds"])
                if result["status"] == "ok":
                    updateResult = await self._update_ref(gitDir, root, commonDir, f"refs/remotes/{parsed['remote']}/{remote_branch}", sha)
                    if updateResult["status"] != "ok":
                        result = updateResult
                    elif parsed["setUpstream"]:
                        upstreamResult = await self._set_upstream(commonDir, branch, parsed["remote"], remote_branch)
                        if upstreamResult["status"] != "ok":
                            result = upstreamResult
                status = "execution_error" if result["status"] != "ok" else "ok"
                return self.envelope(tool, root, status, result["argv"], result["exitCode"], int((time.monotonic() - started) * 1000), result["stdout"], result["stderr"], None if status == "ok" else {"message": status})


    async def heartbeat(session, tool):
        started = time.monotonic()
        while True:
            await anyio.sleep(HEARTBEAT)
            elapsed = int(time.monotonic() - started)
            await session.report_progress(elapsed, message=f"{tool} running for {elapsed}s")


    def make_server(app):
        async def list_tools(ctx, params):
            return ListToolsResult(tools=[Tool(name=t, description="Git fetch and push", input_schema=app.schema(t)) for t in TOOLS])

        async def call_tool(ctx, params):
            if params.name not in TOOLS:
                result = app.envelope(params.name, status="invalid_arguments", error={"message": "unknown tool"})
            else:
                async with anyio.create_task_group() as tg:
                    tg.start_soon(heartbeat, ctx.session, params.name)
                    result = await app.execute(params.name, params.arguments or {})
                    tg.cancel_scope.cancel()
            return CallToolResult(content=[TextContent(type="text", text=json.dumps(result, separators=(",", ":")))], is_error=result["status"] != "ok")

        return Server("git-mcp", on_list_tools=list_tools, on_call_tool=call_tool)


    async def main(app):
        server = make_server(app)
        async with stdio_server() as streams:
            await server.run(streams[0], streams[1], server.create_initialization_options())


    def cli():
        parser = argparse.ArgumentParser()
        parser.add_argument("--config", required=True)
        ns = parser.parse_args()
        try:
            with open(ns.config, encoding="utf-8") as f:
                config = json.load(f)
            app = GitMcp(config, "__PACKAGED_GIT__", "__PACKAGED_SSH__", "__PACKAGED_TRUE__", "__PACKAGED_FALSE__")
        except (OSError, json.JSONDecodeError, ValueError):
            raise SystemExit("invalid config")
        asyncio.run(main(app))


    if __name__ == "__main__":
        cli()
    '';
  };
in
python3Packages.buildPythonApplication {
  pname = "git-mcp";
  version = "0.1.0";
  pyproject = false;
  src = serverSource;
  propagatedBuildInputs = [ python3Packages.mcp ];
  dontUnpack = false;
  installPhase = ''
    install -Dm755 server.py $out/libexec/git-mcp/server.py
    substituteInPlace $out/libexec/git-mcp/server.py \
      --replace-fail '"__PACKAGED_GIT__"' '"${git}/bin/git"' \
      --replace-fail '"__PACKAGED_SSH__"' '"${openssh}/bin/ssh"' \
      --replace-fail '"__PACKAGED_TRUE__"' '"${coreutils}/bin/true"' \
      --replace-fail '"__PACKAGED_FALSE__"' '"${coreutils}/bin/false"'
    makeWrapper ${python.interpreter} $out/bin/git-mcp \
      --add-flags "$out/libexec/git-mcp/server.py"
  '';
  nativeBuildInputs = [ makeWrapper ];
  passthru.python = python3Packages.python;
  meta.mainProgram = "git-mcp";
}
