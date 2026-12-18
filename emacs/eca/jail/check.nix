{
  testers,
  eca-jail,
  agent-bus,
  socat,
  git,
  writeShellScript,
  writeText,
  writeTextFile,
  jq,
  python3,
  ...
}:
let
  apiSecret = "eca-jail-check-api-secret";
  ghTokenSecret = "eca-jail-check-gh-token-secret";
  githubTokenSecret = "eca-jail-check-github-token-secret";
  ghConfigDirSecret = "eca-jail-check-gh-config-dir-secret";
  abstractName = "eca-jail-check-abstract";

  # devenv.sh is produced by running this script (it is substituted for the
  # real nix binary) with PATH restricted to its own store directory, so its
  # body must use only bash builtins (printf, no cat/external commands).
  # The emitted devenv.sh is then sourced inside the env-dump jail, whose
  # bwrap --setenv list has no PATH either, so the scan calls python3 by
  # absolute store path rather than relying on bare tr/grep.
  fakeNixOk = writeShellScript "eca-jail-check-nix-ok" ''
    printf '%s\n' \
      "${python3}/bin/python3 -c '" \
      'import glob' \
      'found = 0' \
      'for p in glob.glob("/proc/[0-9]*/environ"):' \
      '    try:' \
      '        with open(p, "rb") as f:' \
      '            if b"API_KEY_TEST" in f.read():' \
      '                found = 1' \
      '    except OSError:' \
      '        pass' \
      'open("env-dump-proc-scan.log", "w").write(str(found))' \
      "'" \
      'export FOO_FROM_DEVSHELL=1'
    exit 0
  '';

  fakeNixFail = writeShellScript "eca-jail-check-nix-fail" ''
    echo "eca-jail-check: fake nix deliberately fails" >&2
    exit 1
  '';

  # mcp.nix / mcp.git command: copies the --config file it was handed into
  # /home/alice/out/<name>-mcp.json, then becomes a working stdio MCP server
  # (agent-bus) so the socat bridge round-trip still works.
  recorder = writeShellScript "eca-jail-check-recorder" ''
    set -u
    name="$1"; shift
    config=""
    while [ "$#" -gt 0 ]; do
      case "$1" in
        --config) config="$2"; shift 2 ;;
        *) shift ;;
      esac
    done
    mkdir -p /home/alice/out
    if [ -n "$config" ]; then
      cp -f "$config" "/home/alice/out/$name-mcp.json"
    fi
    exec ${agent-bus}/bin/agent-bus
  '';

  fakeDockerProxy = writeShellScript "eca-jail-check-docker-proxy" ''
    set -eu
    config=""
    while [ "$#" -gt 0 ]; do
      case "$1" in
        --config) config="$2"; shift 2 ;;
        *) shift ;;
      esac
    done
    mkdir -p /home/alice/out
    cp -f "$config" /home/alice/out/docker-mcp.json
    listen="$(${jq}/bin/jq -r .listen "$config")"
    mode="$(${jq}/bin/jq -r .socketMode "$config")"
    rm -f "$listen"
    exec ${socat}/bin/socat UNIX-LISTEN:"$listen",mode="$mode" EXEC:true
  '';

  fakeDockerProxyFail = writeShellScript "eca-jail-check-docker-proxy-fail" ''
    echo "eca-jail-check: fake docker proxy refuses to start" >&2
    exit 1
  '';

  fakeDockerCleanup = writeShellScript "eca-jail-check-docker-cleanup" ''
    mkdir -p /home/alice/out
    printf '%s\n' "$*" >> /home/alice/out/docker-cleanup.log
    exit 0
  '';

  agentsFileFixture = writeText "eca-jail-check-agents.md" ''
    ## Jail

    This is the jailed AGENTS text used only by the eca-jail check fixture.
  '';

  probeMain = writeTextFile {
    name = "eca-jail-check-probe-main";
    destination = "/bin/probe-main";
    executable = true;
    text = ''
      #!${python3}/bin/python3
      import base64
      import fcntl
      import hashlib
      import json
      import os
      import subprocess
      import sys

      ECA_JAIL_SHELL = "${eca-jail}/bin/eca-jail-shell"
      SOCAT = "${socat}/bin/socat"
      RESULT = "/home/alice/project/probe-result.log"
      ECA_CACHE = "/home/alice/.cache/eca"
      OWN_WORKSPACE = "project_" + base64.urlsafe_b64encode(hashlib.sha256(b"/home/alice/project").digest()).decode()[:8]


      def log(f, name, ok, detail=""):
          f.write("{}:{}:{}\n".format(name, "PASS" if ok else "FAIL", str(detail).replace("\n", " ")[:300]))
          f.flush()


      def check(f, name, fn):
          try:
              ok, detail = fn()
          except Exception as exc:
              ok, detail = False, "exception: {}".format(exc)
          log(f, name, ok, detail)


      def shell(cmd):
          return subprocess.run([ECA_JAIL_SHELL, "-c", cmd], capture_output=True, text=True)


      def write_fails(path):
          try:
              with open(path, "a") as w:
                  w.write("x")
              return False
          except OSError:
              return True


      def main():
          with open(RESULT, "w") as f:
              check(f, "argv", lambda: (sys.argv[1:] == ["--config-file", "/run/eca-jail/eca-config.json"], " ".join(sys.argv)))
              check(f, "eca-config-env-unset", lambda: ("ECA_CONFIG" not in os.environ, ""))
              check(f, "cwd-preserved", lambda: (os.getcwd() == "/home/alice/project", os.getcwd()))
              check(f, "secret-unreachable", lambda: (not os.path.exists("/home/alice/secret"), ""))

              def root_writable():
                  with open("/home/alice/project/probe-write-test", "w") as w:
                      w.write("ok")
                  return True, ""
              check(f, "root-writable", root_writable)

              check(f, "nix-store-listable", lambda: (len(os.listdir("/nix/store")) > 0, ""))
              check(f, "api-key-present-outer", lambda: (os.environ.get("API_KEY_TEST") == "${apiSecret}", ""))

              def gh_token_absent_outer():
                  names = ("GH_TOKEN", "GITHUB_TOKEN", "GH_CONFIG_DIR")
                  present = [n for n in names if n in os.environ]
                  return present == [], str(present)
              check(f, "gh-token-absent-outer", gh_token_absent_outer)

              def api_key_absent_inner():
                  r = shell("env")
                  return "API_KEY_TEST" not in r.stdout, r.stdout
              check(f, "api-key-absent-inner-env", api_key_absent_inner)

              def api_key_absent_proc():
                  r = shell(
                      "found=0; for p in /proc/[0-9]*/environ; do "
                      "if tr '\\0' '\\n' < \"$p\" 2>/dev/null | grep -qF API_KEY_TEST; then "
                      "found=1; pid=$(basename \"$(dirname \"$p\")\"); "
                      "printf 'pid=%s comm=%s cmdline=' \"$pid\" \"$(cat /proc/$pid/comm 2>/dev/null)\"; "
                      "tr '\\0' ' ' < /proc/$pid/cmdline 2>/dev/null; printf '\\n'; "
                      "fi; done; [ \"$found\" -eq 0 ]"
                  )
                  return r.returncode == 0, r.stdout
              check(f, "api-key-absent-proc-environ", api_key_absent_proc)

              def devshell_var():
                  r = shell("printf '%s' \"$FOO_FROM_DEVSHELL\"")
                  return r.stdout.strip() == "1", r.stdout
              check(f, "devshell-var-present", devshell_var)

              def inner_home():
                  r = shell("printf '%s' \"$HOME\"")
                  return r.stdout.strip() == "/home/alice", r.stdout
              check(f, "inner-home", inner_home)

              def mcp_hidden_inner():
                  r = shell("ls /run/eca-jail/mcp")
                  return r.returncode != 0, r.stdout
              check(f, "mcp-dir-hidden-inner", mcp_hidden_inner)

              def mcp_initialize(sock):
                  proc = subprocess.Popen([SOCAT, "-", "UNIX-CONNECT:" + sock],
                                           stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True)
                  try:
                      req = {"jsonrpc": "2.0", "id": 1, "method": "initialize",
                             "params": {"protocolVersion": "2025-11-25", "capabilities": {},
                                        "clientInfo": {"name": "probe", "version": "1"}}}
                      proc.stdin.write(json.dumps(req) + "\n")
                      proc.stdin.flush()
                      line = proc.stdout.readline()
                  finally:
                      proc.terminate()
                  resp = json.loads(line)
                  return resp.get("result", {}).get("protocolVersion") == "2025-11-25", line
              check(f, "bus-initialize", lambda: mcp_initialize("/run/eca-jail/mcp/bus.sock"))
              # Connecting to git.sock makes the launcher's "recorder" fixture
              # actually copy git-mcp.json to /home/alice/out, just like a
              # real MCP client would on startup.
              check(f, "git-initialize", lambda: mcp_initialize("/run/eca-jail/mcp/git.sock"))

              def agents_jail_view():
                  text = open("/home/alice/.config/eca/AGENTS.md").read()
                  return "## Jail" in text and "HOST-AGENTS" not in text, text[:80]
              check(f, "agents-jail-view", agents_jail_view)

              def config_matches_runtime():
                  jailed = open("/home/alice/.config/eca/config.json").read()
                  runtime = open("/run/eca-jail/eca-config.json").read()
                  return jailed == runtime, ""
              check(f, "config-matches-runtime", config_matches_runtime)

              check(f, "agents-readonly", lambda: (write_fails("/home/alice/.config/eca/AGENTS.md"), ""))
              check(f, "config-readonly", lambda: (write_fails("/home/alice/.config/eca/config.json"), ""))
              check(f, "db-transit-outer", lambda: (open(ECA_CACHE + "/db.transit.json").read() == "{}", ""))

              def db_transit_replace():
                  tmp = ECA_CACHE + "/db.transit.json.probe.tmp"
                  with open(tmp, "w") as w:
                      w.write('{"jail": 1}')
                  os.replace(tmp, ECA_CACHE + "/db.transit.json")
                  return True, ""
              check(f, "db-transit-replace-outer", db_transit_replace)

              def db_lock():
                  with open(ECA_CACHE + "/db.transit.json.lock", "a") as l:
                      fcntl.lockf(l, fcntl.LOCK_EX)
                  return True, ""
              check(f, "db-lock-outer", db_lock)

              check(f, "db-transit-absent-inner", lambda: (shell("test ! -e /home/alice/.cache/eca/db.transit.json").returncode == 0, ""))
              check(f, "eca-cache-other-project-hidden", lambda: (os.listdir(ECA_CACHE + "/other_proj") == [], ""))
              def other_file_hidden():
                  try:
                      content = open(ECA_CACHE + "/stray.txt").read()
                  except OSError:
                      return True, ""
                  return content == "", content
              check(f, "eca-cache-other-file-hidden", other_file_hidden)
              check(f, "eca-cache-tool-outputs-private", lambda: (os.listdir(ECA_CACHE + "/toolCallOutputs") == [], ""))
              check(f, "eca-cache-models-copied", lambda: (open(ECA_CACHE + "/models-dev.json").read() == "host-models", ""))

              def eca_cache_private_writes():
                  with open(ECA_CACHE + "/" + OWN_WORKSPACE + "/probe-marker", "w") as w:
                      w.write("jail")
                  with open(ECA_CACHE + "/models-dev.json", "w") as w:
                      w.write("jail-models")
                  return True, OWN_WORKSPACE
              check(f, "eca-cache-private-writes", eca_cache_private_writes)

              def no_nix_server():
                  cfg = json.loads(open("/run/eca-jail/eca-config.json").read())
                  servers = cfg.get("mcpServers", {})
                  return "nix" not in servers and "bus" in servers and "git" in servers, json.dumps(sorted(servers))
              check(f, "no-nix-server-but-bus-and-git", no_nix_server)

              check(f, "git-config-readonly-outer", lambda: (write_fails("/home/alice/project/.git/config"), ""))

              def standards_writable_outer():
                  try:
                      with open("/home/alice/std/SKILL.md", "a") as w:
                          w.write("x")
                      return True, ""
                  except OSError as exc:
                      return False, str(exc)
              check(f, "standards-writable-outer", standards_writable_outer)

              def standards_writable_inner():
                  r = shell("printf x >> /home/alice/std/SKILL.md")
                  return r.returncode == 0, r.stderr
              check(f, "standards-writable-inner", standards_writable_inner)

              def git_config_readonly_inner():
                  r = shell("printf x >> /home/alice/project/.git/config")
                  return r.returncode != 0, r.stdout + r.stderr
              check(f, "git-config-readonly-inner", git_config_readonly_inner)

              def tmp_shared():
                  marker = "/tmp/probe-shared-marker"
                  with open(marker, "w") as w:
                      w.write("outer")
                  r = shell("cat " + marker)
                  return r.stdout.strip() == "outer", r.stdout
              check(f, "tmp-shared-outer-inner", tmp_shared)

              def abstract_socket_blocked():
                  r = subprocess.run([SOCAT, "-u", "OPEN:/dev/null", "ABSTRACT-CONNECT:${abstractName}"],
                                      capture_output=True, text=True, timeout=5)
                  return r.returncode != 0, r.stderr
              check(f, "abstract-socket-connect-blocked", abstract_socket_blocked)

              def worktree_git_status():
                  r = shell("cd /home/alice/worktree && git status --short --branch")
                  return r.returncode == 0, r.stdout + r.stderr
              check(f, "worktree-git-status", worktree_git_status)

              def bin_sh_git_hook():
                  r = shell(
                      "set -e; mkdir -p /tmp/sh-hooks; "
                      "printf '#!/bin/sh\\ntouch /tmp/sh-hook-ran\\n' > /tmp/sh-hooks/pre-commit; "
                      "chmod +x /tmp/sh-hooks/pre-commit; "
                      "cd /home/alice/project; "
                      "git -c core.hooksPath=/tmp/sh-hooks commit -q --allow-empty -m bin-sh-hook; "
                      "test -e /tmp/sh-hook-ran"
                  )
                  return r.returncode == 0, r.stdout + r.stderr
              check(f, "bin-sh-git-hook-inner", bin_sh_git_hook)

              def usr_bin_env_shebang():
                  r = shell(
                      "set -e; mkdir -p /tmp/env-shebang; "
                      "printf '#!/usr/bin/env bash\\necho env-shebang-ok\\n' > /tmp/env-shebang/run; "
                      "chmod +x /tmp/env-shebang/run; /tmp/env-shebang/run"
                  )
                  return r.returncode == 0 and r.stdout.strip() == "env-shebang-ok", r.stdout + r.stderr
              check(f, "usr-bin-env-shebang-inner", usr_bin_env_shebang)

          sys.exit(0)


      if __name__ == "__main__":
          main()
    '';
  };

  probeF2 = writeTextFile {
    name = "eca-jail-check-probe-f2";
    destination = "/bin/probe-f2";
    executable = true;
    text = ''
      #!${python3}/bin/python3
      import subprocess
      import sys

      ECA_JAIL_SHELL = "${eca-jail}/bin/eca-jail-shell"
      RESULT = "/home/alice/f2project/probe-result.log"


      def main():
          r = subprocess.run([ECA_JAIL_SHELL, "-c", "printf '%s' \"$FOO_FROM_DEVSHELL\""], capture_output=True, text=True)
          with open(RESULT, "w") as f:
              f.write("devshell-absent:{}:{}\n".format("PASS" if r.stdout == "" else "FAIL", r.stdout))
          sys.exit(0)


      if __name__ == "__main__":
          main()
    '';
  };

  probeTrivial = writeShellScript "eca-jail-check-probe-trivial" "exit 0";

  probeDockerLive = writeTextFile {
    name = "eca-jail-check-probe-docker-live";
    destination = "/bin/probe-docker-live";
    executable = true;
    text = ''
      #!${python3}/bin/python3
      import os
      import subprocess
      import sys
      import time

      ECA_JAIL_SHELL = "${eca-jail}/bin/eca-jail-shell"
      RESULT = "/home/alice/docker-project/probe-result.log"
      READY = "/home/alice/docker-project/probe-ready"


      def shell(cmd):
          return subprocess.run([ECA_JAIL_SHELL, "-c", cmd], capture_output=True, text=True)


      def main():
          with open(RESULT, "w") as f:
              f.write("docker-dir-absent-outer:{}\n".format("PASS" if not os.path.exists("/run/eca-jail/docker") else "FAIL"))
              r = shell("[ ! -e /run/eca-jail/docker ]")
              f.write("docker-dir-absent-inner:{}\n".format("PASS" if r.returncode == 0 else "FAIL"))
          open(READY, "w").close()
          time.sleep(5)
          sys.exit(0)


      if __name__ == "__main__":
          main()
    '';
  };

  probeDockerSleep = writeTextFile {
    name = "eca-jail-check-probe-docker-sleep";
    destination = "/bin/probe-docker-sleep";
    executable = true;
    text = ''
      #!${python3}/bin/python3
      import sys
      import time

      open("/home/alice/docker-project2/probe-ready", "w").close()
      time.sleep(300)
      sys.exit(0)
    '';
  };

  probeReadySleep = writeTextFile {
    name = "eca-jail-check-probe-ready-sleep";
    destination = "/bin/probe-ready-sleep";
    executable = true;
    text = ''
      #!${python3}/bin/python3
      import sys
      import time

      open(sys.argv[1], "w").close()
      time.sleep(5)
      sys.exit(0)
    '';
  };

  checkGitJailArgsSshBind = writeTextFile {
    name = "eca-jail-check-git-jail-args-ssh-bind";
    destination = "/bin/check-git-jail-args-ssh-bind";
    executable = true;
    text = ''
      #!${python3}/bin/python3
      import sys

      args_file, sock = sys.argv[1], sys.argv[2]
      tokens = [t.decode() for t in open(args_file, "rb").read().split(b"\0") if t]
      needle = ["--bind", sock, sock]
      present = any(tokens[i : i + 3] == needle for i in range(len(tokens)))
      sys.exit(0 if present else 1)
    '';
  };

  mkEcaConfig =
    { withDocker }:
    writeText "eca-jail-check-eca-config.json" (
      builtins.toJSON {
        mcpServers =
          {
            nix = {
              command = "${socat}/bin/socat";
              args = [
                "STDIO"
                "UNIX-CONNECT:/run/eca-jail/mcp/nix.sock"
              ];
              env = { };
              disabled = false;
            };
            bus = {
              command = "${socat}/bin/socat";
              args = [
                "STDIO"
                "UNIX-CONNECT:/run/eca-jail/mcp/bus.sock"
              ];
              env = { };
              disabled = false;
            };
            git = {
              command = "${socat}/bin/socat";
              args = [
                "STDIO"
                "UNIX-CONNECT:/run/eca-jail/mcp/git.sock"
              ];
              env = { };
              disabled = false;
            };
          }
          // (
            if withDocker then
              {
                docker = {
                  command = "${socat}/bin/socat";
                  args = [
                    "STDIO"
                    "UNIX-CONNECT:/run/eca-jail/mcp/docker.sock"
                  ];
                  env = { };
                  disabled = false;
                };
              }
            else
              { }
          );
        marker = "eca-jail-check";
      }
    );

  mkLauncherConfig =
    {
      nix,
      mcpNixRoots,
      docker,
      reviewStandardsFile,
    }:
    writeText "eca-jail-check-launcher-config.json" (
      builtins.toJSON {
        schemaVersion = 1;
        ecaConfig = "${mkEcaConfig { withDocker = docker != null; }}";
        agentsFile = "${agentsFileFixture}";
        cacheDir = "/home/alice/.cache/eca-jail";
        nix = "${nix}";
        reviewStandardsFile = reviewStandardsFile;
        mcp = {
          nix = {
            command = [
              "${recorder}"
              "nix"
            ];
            roots = mcpNixRoots;
            rootParents = [ ];
            maxConcurrentJobs = null;
            slice = null;
          };
          gh = null;
          bus = {
            command = [ "${agent-bus}/bin/agent-bus" ];
          };
          git = {
            command = [
              "${recorder}"
              "git"
            ];
            owners = [ "alice" ];
          };
          docker = docker;
        };
      }
    );

  configMain = mkLauncherConfig {
    nix = fakeNixOk;
    mcpNixRoots = [ ];
    docker = null;
    reviewStandardsFile = "/home/alice/std/SKILL.md";
  };

  configF2 = mkLauncherConfig {
    nix = fakeNixFail;
    mcpNixRoots = [ ];
    docker = null;
    reviewStandardsFile = null;
  };

  dockerValueFor =
    upstream:
    {
      command = [ "${agent-bus}/bin/agent-bus" ];
      proxyCommand = [ "${fakeDockerProxy}" ];
      cleanupCommand = [ "${fakeDockerCleanup}" ];
      upstream = upstream;
      allowHostNetwork = true;
    };

  configDockerPresent = mkLauncherConfig {
    nix = fakeNixOk;
    mcpNixRoots = [ "/home/alice/docker-project" ];
    docker = dockerValueFor "/home/alice/docker-upstream.sock";
    reviewStandardsFile = null;
  };

  configDockerAbsent = mkLauncherConfig {
    nix = fakeNixOk;
    mcpNixRoots = [ "/home/alice/docker-project" ];
    docker = dockerValueFor "/home/alice/missing-docker.sock";
    reviewStandardsFile = null;
  };

  configDockerStale = mkLauncherConfig {
    nix = fakeNixOk;
    mcpNixRoots = [ "/home/alice/docker-project2" ];
    docker = dockerValueFor "/home/alice/docker-upstream.sock";
    reviewStandardsFile = null;
  };

  configDockerProxyFails = mkLauncherConfig {
    nix = fakeNixOk;
    mcpNixRoots = [ "/home/alice/docker-project3" ];
    docker = {
      command = [ "${agent-bus}/bin/agent-bus" ];
      proxyCommand = [ "${fakeDockerProxyFail}" ];
      cleanupCommand = [ "${fakeDockerCleanup}" ];
      upstream = "/home/alice/docker-upstream.sock";
      allowHostNetwork = true;
    };
    reviewStandardsFile = null;
  };

  launcher = "${eca-jail}/bin/eca-jail-launch";

  mainExpected = [
    "argv"
    "eca-config-env-unset"
    "cwd-preserved"
    "secret-unreachable"
    "root-writable"
    "nix-store-listable"
    "api-key-present-outer"
    "gh-token-absent-outer"
    "api-key-absent-inner-env"
    "api-key-absent-proc-environ"
    "devshell-var-present"
    "inner-home"
    "mcp-dir-hidden-inner"
    "bus-initialize"
    "git-initialize"
    "agents-jail-view"
    "config-matches-runtime"
    "agents-readonly"
    "config-readonly"
    "db-transit-outer"
    "db-transit-replace-outer"
    "db-lock-outer"
    "db-transit-absent-inner"
    "eca-cache-other-project-hidden"
    "eca-cache-other-file-hidden"
    "eca-cache-tool-outputs-private"
    "eca-cache-models-copied"
    "eca-cache-private-writes"
    "no-nix-server-but-bus-and-git"
    "git-config-readonly-outer"
    "standards-writable-outer"
    "standards-writable-inner"
    "git-config-readonly-inner"
    "tmp-shared-outer-inner"
    "abstract-socket-connect-blocked"
    "worktree-git-status"
    "bin-sh-git-hook-inner"
    "usr-bin-env-shebang-inner"
  ];
in
testers.runNixOSTest {
  name = "eca-jail";

  nodes.machine =
    { pkgs, ... }:
    {
      boot.kernelPackages = pkgs.linuxPackages_latest;
      users.users.alice = {
        isNormalUser = true;
        uid = 1000;
      };
      environment.systemPackages = [
        eca-jail
        agent-bus
        socat
        git
        jq
        python3
        pkgs.procps
        pkgs.util-linux
      ];
      virtualisation.memorySize = 1536;
    };

  testScript = ''
    import shlex


    def expect_all_pass(path, expected):
        content = machine.succeed("cat " + path)
        lines = [l for l in content.splitlines() if l.strip()]
        seen = {}
        for line in lines:
            name, status, detail = (line.split(":", 2) + ["", ""])[:3]
            seen[name] = (status, detail)
        missing = set(expected) - set(seen)
        if missing:
            raise Exception("missing checks in {}: {}".format(path, missing))
        failed = {n: d for n, (s, d) in seen.items() if s != "PASS"}
        if failed:
            raise Exception("failed checks in {}: {}".format(path, failed))


    def as_alice(cmd):
        return "runuser -l alice -c " + shlex.quote(cmd)


    failures = []


    def phase(name, fn):
        try:
            fn()
        except Exception as exc:
            failures.append("{}: {}".format(name, exc))


    machine.wait_for_unit("multi-user.target")
    machine.succeed("install -d -m 0700 -o alice -g users /run/user/1000")

    # Project fixtures: plain repo + linked worktree, secrets, std file,
    # host AGENTS/config.json carrying the pre-jail markers.
    machine.succeed(
        as_alice(
            "set -e; "
            "mkdir -p ~/project ~/std ~/out; "
            "cd ~/project; "
            "git init -q; "
            "git config user.email alice@example.com; "
            "git config user.name alice; "
            "echo '{}' > flake.nix; "
            "git add flake.nix; "
            "git commit -q -m init; "
            "git worktree add -q ../worktree -b feature; "
            "echo standards > ~/std/SKILL.md; "
            "echo secret > ~/secret; "
            "mkdir -p ~/.config/eca ~/.cache/eca; "
            "printf '## HOST-AGENTS\\n\\nhost agents text\\n' > ~/.config/eca/AGENTS.md; "
            "printf '{\"host\": true}\\n' > ~/.config/eca/config.json; "
            "printf '{}' > ~/.cache/eca/db.transit.json; "
            "mkdir -p ~/.cache/eca/other_proj ~/.cache/eca/toolCallOutputs; "
            "echo chat > ~/.cache/eca/other_proj/secret-chat; "
            "echo output > ~/.cache/eca/toolCallOutputs/host-output.txt; "
            "echo stray > ~/.cache/eca/stray.txt; "
            "printf host-models > ~/.cache/eca/models-dev.json"
        )
    )

    # Host-side abstract unix socket listener (outside every jail), for the
    # Landlock abstract-unix-socket scope probe.
    machine.succeed(
        "systemd-run --unit=eca-jail-check-abstract --uid=1000 -- "
        "${socat}/bin/socat ABSTRACT-LISTEN:${abstractName},fork EXEC:true"
    )
    abstract_pid = machine.succeed("systemctl show -p MainPID --value eca-jail-check-abstract").strip()

    def check_home_itself():
        machine.succeed(as_alice("touch ~/flake.nix"))
        code, out = machine.execute(
            as_alice(
                "XDG_RUNTIME_DIR=/run/user/1000 ${launcher} --config ${configMain} --check --root /home/alice 2>&1"
            )
        )
        if code != 3 or "root /home/alice is not strictly below $HOME" not in out:
            raise Exception("expected exit 3 / strictly-below message, got {} {!r}".format(code, out))

    phase("root-check: $HOME itself", check_home_itself)

    def check_symlinked_root():
        machine.succeed(
            as_alice(
                "set -e; mkdir -p ~/real-root ~/sym-root-parent; echo '{}' > ~/real-root/flake.nix; ln -sfn ~/real-root ~/sym-root"
            )
        )
        code, out = machine.execute(
            as_alice(
                "XDG_RUNTIME_DIR=/run/user/1000 ${launcher} --config ${configMain} --check --root /home/alice/sym-root 2>&1"
            )
        )
        if code != 3 or "is not canonical (resolves to /home/alice/real-root)" not in out:
            raise Exception("expected exit 3 / not-canonical message, got {} {!r}".format(code, out))

    phase("root-check: symlinked root", check_symlinked_root)

    def check_no_flake():
        machine.succeed(as_alice("mkdir -p ~/no-flake"))
        code, out = machine.execute(
            as_alice(
                "XDG_RUNTIME_DIR=/run/user/1000 ${launcher} --config ${configMain} --check --root /home/alice/no-flake 2>&1"
            )
        )
        if code != 3 or "root /home/alice/no-flake has no flake.nix" not in out:
            raise Exception("expected exit 3 / no-flake message, got {} {!r}".format(code, out))

    phase("root-check: no flake.nix", check_no_flake)

    def check_dot_dir():
        machine.succeed(as_alice("set -e; mkdir -p ~/.hidden/x; echo '{}' > ~/.hidden/x/flake.nix"))
        code, out = machine.execute(
            as_alice(
                "XDG_RUNTIME_DIR=/run/user/1000 ${launcher} --config ${configMain} --check --root /home/alice/.hidden/x 2>&1"
            )
        )
        if code != 3 or "is inside a dot-directory of $HOME" not in out:
            raise Exception("expected exit 3 / dot-directory message, got {} {!r}".format(code, out))

    phase("root-check: dot-directory", check_dot_dir)

    def check_forged_git():
        machine.succeed(
            as_alice(
                "set -e; mkdir -p ~/forged-git; echo '{}' > ~/forged-git/flake.nix; echo 'not a real gitdir pointer' > ~/forged-git/.git"
            )
        )
        code, out = machine.execute(
            as_alice(
                "XDG_RUNTIME_DIR=/run/user/1000 ${launcher} --config ${configMain} --check --root /home/alice/forged-git 2>&1"
            )
        )
        if code != 3 or "/home/alice/forged-git/.git is a file but not a valid linked worktree" not in out:
            raise Exception("expected exit 3 / forged .git message, got {} {!r}".format(code, out))

    phase("root-check: forged .git file", check_forged_git)

    def check_hooks_symlink():
        machine.succeed(
            as_alice(
                "set -e; mkdir -p ~/hooks-outside ~/hooks-symlink-root; "
                "cd ~/hooks-symlink-root; git init -q; echo '{}' > flake.nix; "
                "rm -rf .git/hooks; ln -sfn ~/hooks-outside .git/hooks"
            )
        )
        code, out = machine.execute(
            as_alice(
                "XDG_RUNTIME_DIR=/run/user/1000 ${launcher} --config ${configMain} --check --root /home/alice/hooks-symlink-root 2>&1"
            )
        )
        if code != 3:
            raise Exception("expected exit 3 for symlinked .git/hooks (--check), got {} {!r}".format(code, out))
        code, out = machine.execute(
            as_alice(
                "XDG_RUNTIME_DIR=/run/user/1000 ${launcher} --config ${configMain} --root /home/alice/hooks-symlink-root -- ${probeTrivial} 2>&1"
            )
        )
        if code != 3:
            raise Exception("expected exit 3 for symlinked .git/hooks (run), got {} {!r}".format(code, out))
        listing = machine.succeed(as_alice("ls -A ~/hooks-outside")).strip()
        if listing != "":
            raise Exception("expected nothing created at symlinked .git/hooks target, found: {!r}".format(listing))

    phase("root-check: symlinked .git/hooks", check_hooks_symlink)

    def check_config_symlink():
        machine.succeed(
            as_alice(
                "set -e; : > ~/config-outside-target; mkdir -p ~/config-symlink-root; "
                "cd ~/config-symlink-root; git init -q; echo '{}' > flake.nix; "
                "rm -f .git/config; ln -sfn ~/config-outside-target .git/config"
            )
        )
        code, out = machine.execute(
            as_alice(
                "XDG_RUNTIME_DIR=/run/user/1000 ${launcher} --config ${configMain} --check --root /home/alice/config-symlink-root 2>&1"
            )
        )
        if code != 3:
            raise Exception("expected exit 3 for symlinked .git/config (--check), got {} {!r}".format(code, out))
        code, out = machine.execute(
            as_alice(
                "XDG_RUNTIME_DIR=/run/user/1000 ${launcher} --config ${configMain} --root /home/alice/config-symlink-root -- ${probeTrivial} 2>&1"
            )
        )
        if code != 3:
            raise Exception("expected exit 3 for symlinked .git/config (run), got {} {!r}".format(code, out))
        content = machine.succeed(as_alice("cat ~/config-outside-target")).strip()
        if content != "":
            raise Exception("expected nothing written to symlinked .git/config target, found: {!r}".format(content))

    phase("root-check: symlinked .git/config", check_config_symlink)

    phase(
        "preflight: nested bubblewrap on a valid project",
        lambda: machine.succeed(
            as_alice(
                "XDG_RUNTIME_DIR=/run/user/1000 ${launcher} --config ${configMain} --check --root /home/alice/project"
            )
        ),
    )

    def main_flow():
        code, out = machine.execute(
            as_alice(
                "XDG_RUNTIME_DIR=/run/user/1000 API_KEY_TEST=${apiSecret} "
                "GH_TOKEN=${ghTokenSecret} GITHUB_TOKEN=${githubTokenSecret} GH_CONFIG_DIR=${ghConfigDirSecret} "
                "${launcher} --config ${configMain} --root /home/alice/project --root /home/alice/worktree -- ${probeMain}/bin/probe-main 2>&1"
            )
        )
        if code != 0:
            raise Exception("main session exited {}: {}".format(code, out))
        if "eca-jail: warning: dev environment evaluation failed" in out:
            raise Exception("main flow unexpectedly fell back to the base environment (configMain uses a fake nix that always succeeds): {}".format(out))
        expect_all_pass("/home/alice/project/probe-result.log", ${builtins.toJSON mainExpected})
        machine.succeed(
            "[ \"$(cat /home/alice/project/env-dump-proc-scan.log)\" = 0 ]"
        )

        # Host assertions: cleanup, and the recorded per-session MCP configs.
        # cleanup's SIGTERM to the listener socats is asynchronous (no wait),
        # so give it a brief moment rather than racing the session exit.
        # Exclude the host-side abstract-socket listener, which intentionally
        # runs for the whole test.
        machine.wait_until_fails("pgrep -x socat | grep -qvx " + abstract_pid, timeout=10)
        machine.succeed(
            "[ ! -e /run/user/1000/eca-jail ] || [ -z \"$(ls -A /run/user/1000/eca-jail)\" ]"
        )
        machine.succeed(
            "! find /home/alice/.cache/eca-jail -mindepth 1 -path '*/tmp/*' -type d 2>/dev/null | grep -q ."
        )
        machine.fail("test -f /home/alice/out/nix-mcp.json")
        machine.succeed("test -f /home/alice/out/git-mcp.json")
        machine.succeed(
            "[ \"$(${jq}/bin/jq '.repos | length' /home/alice/out/git-mcp.json)\" = 2 ]"
        )
        machine.succeed(
            "[ \"$(${jq}/bin/jq -c '.owners' /home/alice/out/git-mcp.json)\" = '[\"alice\"]' ]"
        )
        machine.succeed(
            "${jq}/bin/jq -e '.jail.bwrap and .jail.argsFile' /home/alice/out/git-mcp.json"
        )
        machine.succeed(
            "${jq}/bin/jq -e '.identity == {\"name\": \"alice\", \"email\": \"alice@example.com\"}' /home/alice/out/git-mcp.json"
        )

        # Host config files are never touched by the jailed session.
        machine.succeed("grep -q HOST-AGENTS /home/alice/.config/eca/AGENTS.md")
        machine.succeed("grep -q '\"host\": true' /home/alice/.config/eca/config.json")

        # Logins saved in the jail reach the host cache; nothing else does.
        machine.succeed("grep -qF '{\"jail\": 1}' /home/alice/.cache/eca/db.transit.json")
        machine.succeed("test -f /home/alice/.cache/eca/db.transit.json.lock")
        machine.succeed("grep -qx chat /home/alice/.cache/eca/other_proj/secret-chat")
        machine.succeed("grep -qx output /home/alice/.cache/eca/toolCallOutputs/host-output.txt")
        machine.succeed("grep -qx stray /home/alice/.cache/eca/stray.txt")
        machine.succeed("[ \"$(cat /home/alice/.cache/eca/models-dev.json)\" = host-models ]")
        machine.succeed("! find /home/alice/.cache/eca -name probe-marker | grep -q .")
        machine.succeed("find /home/alice/.cache/eca-jail -path '*/eca-home/.cache/eca/project_*/probe-marker' | grep -q .")

    phase("main flow (AC2/3/5/10/11/12/15/17)", main_flow)

    def f2_flow():
        machine.succeed(as_alice("set -e; mkdir -p ~/f2project; echo '{}' > ~/f2project/flake.nix"))
        code, out = machine.execute(
            as_alice(
                "XDG_RUNTIME_DIR=/run/user/1000 "
                "${launcher} --config ${configF2} --root /home/alice/f2project -- ${probeF2}/bin/probe-f2 2>&1"
            )
        )
        if code != 0:
            raise Exception("F2 session exited {}: {}".format(code, out))
        if "eca-jail: warning: dev environment evaluation failed for /home/alice/f2project; starting with the base environment:" not in out:
            raise Exception("expected F2 warning, got {!r}".format(out))
        expect_all_pass("/home/alice/f2project/probe-result.log", ["devshell-absent"])

    phase("F2 dev-env failure warning (AC4)", f2_flow)

    machine.succeed(
        "systemd-run --unit=eca-jail-check-docker-daemon --uid=1000 -- "
        "${socat}/bin/socat UNIX-LISTEN:/home/alice/docker-upstream.sock,fork EXEC:true"
    )
    machine.wait_until_succeeds("test -S /home/alice/docker-upstream.sock")

    def docker_present():
        machine.succeed(as_alice("set -e; mkdir -p ~/docker-project; echo '{}' > ~/docker-project/flake.nix"))
        machine.succeed(
            as_alice(
                "rm -f ~/out/docker-mcp.json ~/out/docker-cleanup.log ~/out/nix-mcp.json; "
                "setsid env XDG_RUNTIME_DIR=/run/user/1000 "
                "${launcher} --config ${configDockerPresent} --root /home/alice/docker-project -- ${probeDockerLive}/bin/probe-docker-live "
                "> ~/out/docker-present.log 2>&1 & echo $! > ~/out/docker-present.pid"
            )
        )
        machine.wait_until_succeeds("test -f /home/alice/docker-project/probe-ready")
        rt_pid = machine.succeed("cat /home/alice/out/docker-present.pid").strip()
        rt_glob = machine.succeed(
            "ls -d /run/user/1000/eca-jail/*.{} 2>/dev/null".format(rt_pid)
        ).strip()
        rt_dir = rt_glob.splitlines()[0]
        mode = machine.succeed("stat -c %a " + rt_dir + "/docker").strip()
        if mode != "700":
            raise Exception("RT/docker mode expected 700, got {}".format(mode))
        sock_mode = machine.succeed(
            "stat -c %a " + rt_dir + "/docker/docker.sock"
        ).strip()
        if sock_mode != "600":
            raise Exception("docker.sock mode expected 600, got {}".format(sock_mode))
        # mcpServers.docker is present in the jailed settings view while the session is live.
        machine.succeed("${jq}/bin/jq -e '.mcpServers.docker' " + rt_dir + "/eca-config.json")
        # nix-mcp.json (including jail.docker.socketDir) must be checked while
        # the session is still live: cleanup on session exit rm -rf's RT.
        machine.succeed("${jq}/bin/jq -e '.jail.docker.socketDir' " + rt_dir + "/nix-mcp.json")
        machine.wait_until_fails("kill -0 " + rt_pid)
        expect_all_pass(
            "/home/alice/docker-project/probe-result.log",
            ["docker-dir-absent-outer", "docker-dir-absent-inner"],
        )
        machine.succeed(
            "${jq}/bin/jq -e "
            "'.role == \"session\" and .socketMode == \"0600\" and .labelKey == \"eca-jail.session\"' "
            "/home/alice/out/docker-mcp.json"
        )
        machine.succeed(
            "${jq}/bin/jq -r .labelValue /home/alice/out/docker-mcp.json "
            "| grep -E '^[0-9a-f]{16}\\.[0-9]{1,10}\\.[0-9a-f]{16}$'"
        )
        machine.succeed("grep -q docker-mcp.json /home/alice/out/docker-cleanup.log")

    phase("docker delta: present (AC22/23)", docker_present)

    def docker_absent():
        machine.succeed(as_alice("set -e; mkdir -p ~/docker-project; rm -f /home/alice/missing-docker.sock"))
        code, out = machine.execute(
            as_alice(
                "XDG_RUNTIME_DIR=/run/user/1000 "
                "${launcher} --config ${configDockerAbsent} --root /home/alice/docker-project -- ${probeTrivial} 2>&1"
            )
        )
        if code != 0:
            raise Exception("docker-absent session exited {}: {}".format(code, out))
        if "eca-jail: warning: docker proxy socket /home/alice/missing-docker.sock not usable; docker tools are disabled for this session" not in out:
            raise Exception("expected docker-absent warning, got {!r}".format(out))

    phase("docker delta: absent (AC22)", docker_absent)

    def docker_stale():
        machine.succeed(as_alice("set -e; mkdir -p ~/docker-project2; echo '{}' > ~/docker-project2/flake.nix"))
        machine.succeed(
            as_alice(
                "rm -f ~/out/docker-cleanup.log; "
                "setsid env XDG_RUNTIME_DIR=/run/user/1000 "
                "${launcher} --config ${configDockerStale} --root /home/alice/docker-project2 -- ${probeDockerSleep}/bin/probe-docker-sleep "
                "> ~/out/docker-stale.log 2>&1 & echo $! > ~/out/docker-stale.pid"
            )
        )
        machine.wait_until_succeeds("test -f /home/alice/docker-project2/probe-ready")
        stale_pid = machine.succeed("cat /home/alice/out/docker-stale.pid").strip()
        stale_rt = machine.succeed(
            "ls -d /run/user/1000/eca-jail/*.{} 2>/dev/null".format(stale_pid)
        ).strip().splitlines()[0]
        machine.succeed("kill -9 -" + stale_pid)
        machine.wait_until_fails("kill -0 " + stale_pid)
        machine.succeed("test -d " + stale_rt)

        code, out = machine.execute(
            as_alice(
                "XDG_RUNTIME_DIR=/run/user/1000 "
                "${launcher} --config ${configDockerStale} --root /home/alice/docker-project2 -- ${probeTrivial} 2>&1"
            )
        )
        if code != 0:
            raise Exception("docker-stale second session exited {}: {}".format(code, out))
        machine.succeed("test ! -d " + stale_rt)
        machine.succeed("grep -q " + stale_rt + "/docker-mcp.json /home/alice/out/docker-cleanup.log")

    phase("docker delta: stale (AC23)", docker_stale)

    def docker_proxy_fails():
        machine.succeed(as_alice("set -e; mkdir -p ~/docker-project3; echo '{}' > ~/docker-project3/flake.nix"))
        code, out = machine.execute(
            as_alice(
                "XDG_RUNTIME_DIR=/run/user/1000 "
                "${launcher} --config ${configDockerProxyFails} --root /home/alice/docker-project3 -- ${probeTrivial} 2>&1"
            )
        )
        if code != 4 or "eca-jail: docker proxy did not start" not in out:
            raise Exception("expected exit 4 / docker-proxy-did-not-start, got {} {!r}".format(code, out))

    phase("docker delta: proxy fails (AC22)", docker_proxy_fails)

    machine.succeed(
        "systemd-run --unit=eca-jail-check-ssh-agent --uid=1000 -- "
        "${socat}/bin/socat UNIX-LISTEN:/home/alice/ssh-agent.sock,fork EXEC:true"
    )
    machine.wait_until_succeeds("test -S /home/alice/ssh-agent.sock")

    def git_jail_args_ssh_bind(with_sock):
        sock = "/home/alice/ssh-agent.sock"
        tag = "with" if with_sock else "without"
        root = "/home/alice/sshsock-project" if with_sock else "/home/alice/nosock-project"
        pidfile = "/home/alice/out/git-jail-args-{}.pid".format(tag)
        logfile = "/home/alice/out/git-jail-args-{}.log".format(tag)
        readyfile = root + "/probe-ready"
        machine.succeed(as_alice("set -e; mkdir -p " + root + "; cd " + root + "; git init -q; echo '{}' > flake.nix"))
        env_prefix = "SSH_AUTH_SOCK=" + sock + " " if with_sock else ""
        machine.succeed(
            as_alice(
                "rm -f " + pidfile + " " + readyfile + "; "
                "setsid env XDG_RUNTIME_DIR=/run/user/1000 " + env_prefix +
                "${launcher} --config ${configMain} --root " + root + " -- ${probeReadySleep}/bin/probe-ready-sleep " + readyfile + " "
                "> " + logfile + " 2>&1 & echo $! > " + pidfile
            )
        )
        machine.wait_until_succeeds("test -f " + readyfile)
        pid = machine.succeed("cat " + pidfile).strip()
        rt_dir = machine.succeed(
            "ls -d /run/user/1000/eca-jail/*.{} 2>/dev/null".format(pid)
        ).strip().splitlines()[0]
        check_cmd = "${checkGitJailArgsSshBind}/bin/check-git-jail-args-ssh-bind " + rt_dir + "/git-jail.args " + sock
        if with_sock:
            machine.succeed(check_cmd)
        else:
            machine.fail(check_cmd)
        machine.wait_until_fails("kill -0 " + pid)

    phase("git jail args: SSH_AUTH_SOCK bind present", lambda: git_jail_args_ssh_bind(True))
    phase("git jail args: SSH_AUTH_SOCK bind absent", lambda: git_jail_args_ssh_bind(False))

    if failures:
        raise Exception("eca-jail check failures:\n" + "\n".join(failures))
  '';
}
