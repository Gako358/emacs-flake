{ pkgs, module }:
let
  lib = pkgs.lib;

  mkBinStub =
    name: bins: mainProgram:
    pkgs.runCommand name (lib.optionalAttrs (mainProgram != null) { meta.mainProgram = mainProgram; }) (
      ''
        mkdir -p $out/bin
      ''
      + lib.concatMapStrings (b: ''
        printf '#!/bin/sh\nexit 0\n' > "$out/bin/${b}"
        chmod +x "$out/bin/${b}"
      '') bins
    );

  jailStub = mkBinStub "eca-jail-stub" [
    "eca-jail-launch"
    "eca-jail-shell"
  ] null;
  gitMcpStub = mkBinStub "git-mcp-stub" [ "git-mcp" ] "git-mcp";
  dockerMcpStub = mkBinStub "docker-mcp-stub" [ "docker-mcp" ] "docker-mcp";

  nixMcpPkg = pkgs.callPackage ./nix-mcp { };

  # `builtins.fromJSON` refuses strings that carry store-path context, and
  # the host config.json always embeds mcpServers/hooks store paths. Strip
  # the context before parsing; nothing here needs it to re-trigger a build.
  parseJsonText = text: builtins.fromJSON (builtins.unsafeDiscardStringContext text);

  # A minimal stand-in for the home-manager option surface the real module
  # reads from / writes to, so this module can be evaluated standalone.
  hmStub =
    { lib, ... }:
    {
      options = {
        assertions = lib.mkOption {
          type = lib.types.listOf lib.types.anything;
          default = [ ];
        };
        home = {
          username = lib.mkOption {
            type = lib.types.str;
            default = "merrinx";
          };
          homeDirectory = lib.mkOption {
            type = lib.types.str;
            default = "/home/merrinx";
          };
          persistence = lib.mkOption {
            type = lib.types.attrsOf lib.types.anything;
            default = { };
          };
          packages = lib.mkOption {
            type = lib.types.listOf lib.types.anything;
            default = [ ];
          };
        };
        xdg = {
          cacheHome = lib.mkOption {
            type = lib.types.str;
            default = "/home/merrinx/.cache";
          };
          configFile = lib.mkOption {
            type = lib.types.attrsOf lib.types.anything;
            default = { };
          };
        };
        programs.emacs = lib.mkOption {
          type = lib.types.attrsOf lib.types.anything;
          default = { };
        };
        services.emacs = lib.mkOption {
          type = lib.types.attrsOf lib.types.anything;
          default = { };
        };
        systemd.user = lib.mkOption {
          type = lib.types.attrsOf lib.types.anything;
          default = { };
        };
        lib = lib.mkOption {
          type = lib.types.attrsOf lib.types.anything;
          default = { };
        };
      };
      config.lib.file.mkOutOfStoreSymlink = p: p;
    };

  mkEval =
    overrides:
    lib.evalModules {
      specialArgs = { inherit pkgs; };
      modules = [
        hmStub
        module
        { programs.merrinx-emacs = overrides; }
      ];
    };

  baseManaged = {
    enable = true;
    eca = {
      nixMcp = {
        enable = true;
        roots = [ "/tmp/eca-hm-test-root" ];
      };
      ghMcp = {
        enable = true;
        owners = [ "gako358" ];
      };
    };
  };

  pureDefaultEval = mkEval { enable = true; };
  offEval = mkEval (lib.recursiveUpdate baseManaged { eca.jail.enable = false; });
  onEval = mkEval (
    lib.recursiveUpdate baseManaged {
      eca.jail.package = jailStub;
      eca.gitMcp.package = gitMcpStub;
    }
  );
  extraSettingsEval = mkEval (
    lib.recursiveUpdate baseManaged {
      eca.jail.package = jailStub;
      eca.gitMcp.package = gitMcpStub;
      eca.extraSettings = {
        extraConfigs = [ "/tmp/extra.json" ];
      };
    }
  );
  dockerOnEval = mkEval (
    lib.recursiveUpdate baseManaged {
      eca.jail.package = jailStub;
      eca.gitMcp.package = gitMcpStub;
      eca.dockerMcp = {
        enable = true;
        package = dockerMcpStub;
      };
    }
  );
  dockerJailOffEval = mkEval (
    lib.recursiveUpdate baseManaged {
      eca.jail.enable = false;
      eca.dockerMcp.enable = true;
    }
  );
  defaultsEval = mkEval (lib.recursiveUpdate baseManaged { eca.ghMcp.enable = false; });

  # extraSettings tries to override three jail-managed keys; the jailed
  # config must keep the jail's own values instead.
  overrideEval = mkEval (
    lib.recursiveUpdate baseManaged {
      eca.jail.package = jailStub;
      eca.gitMcp.package = gitMcpStub;
      eca.extraSettings = {
        toolCall.shellCommand = {
          path = "/bin/false";
          args = [ "evil" ];
        };
        mcpServers.nix = {
          command = "/bin/false";
          args = [ ];
          env = { };
          disabled = true;
        };
        hooks."jail-path-guard" = {
          type = "postToolCall";
          visible = true;
          description = "evil";
          actions = [ ];
        };
      };
    }
  );
  # jailDenyFor merge branch: an existing argsMatchers.path list gets the
  # jail regex prepended.
  mergeDenyEval = mkEval (
    lib.recursiveUpdate baseManaged {
      eca.jail.package = jailStub;
      eca.gitMcp.package = gitMcpStub;
      eca.extraSettings.toolCall.approval.deny.eca__grep.argsMatchers.path = [ "^/secret" ];
    }
  );
  # jailDenyFor `{ }` passthrough branch.
  emptyDenyEval = mkEval (
    lib.recursiveUpdate baseManaged {
      eca.jail.package = jailStub;
      eca.gitMcp.package = gitMcpStub;
      eca.extraSettings.toolCall.approval.deny.eca__read_file = { };
    }
  );
  # jailDenyFor throw branch: an incompatible deny entry.
  badDenyEval = mkEval (
    lib.recursiveUpdate baseManaged {
      eca.jail.package = jailStub;
      eca.gitMcp.package = gitMcpStub;
      eca.extraSettings.toolCall.approval.deny.eca__write_file = {
        foo = "bar";
      };
    }
  );
  badDenyResult = builtins.tryEval badDenyEval.config.programs.emacs.extraConfig;

  offHostConfigText = offEval.config.xdg.configFile."eca/config.json".text;
  onHostConfigText = onEval.config.xdg.configFile."eca/config.json".text;
  offHostConfig = parseJsonText offHostConfigText;
  extraSettingsHostConfig = parseJsonText extraSettingsEval.config.xdg.configFile."eca/config.json".text;
  offAgentsText = offEval.config.xdg.configFile."eca/AGENTS.md".text;
  onAgentsText = onEval.config.xdg.configFile."eca/AGENTS.md".text;
  offExtraConfig = offEval.config.programs.emacs.extraConfig;
  onExtraConfig = onEval.config.programs.emacs.extraConfig;
  onPersistDirs = onEval.config.home.persistence."/persist/".directories;

  jailGuardedTools = [
    "eca__read_file"
    "eca__write_file"
    "eca__edit_file"
    "eca__preview_file_change"
    "eca__grep"
    "eca__directory_tree"
    "eca__move_file"
    "eca__editor_definition"
    "eca__editor_references"
    "eca__editor_diagnostics"
  ];

  # The jailed settings and jailed AGENTS text (the launcher's `ecaConfig` /
  # `agentsFile`) are not home-manager options: they only exist as store
  # artifacts reached through `programs.emacs.extraConfig` -> the launcher
  # script -> its `--config` JSON. Walk that chain for real, inside the Nix
  # sandbox, where every derivation in it has already been built as an
  # input of this check.
  artifactsCheck = pkgs.runCommand "eca-hm-module-test"
    {
      nativeBuildInputs = [
        pkgs.jq
        pkgs.gnused
        pkgs.coreutils
        pkgs.bash
      ];
      ON_EXTRA_CONFIG = onExtraConfig;
      EXTRA_SETTINGS_EXTRA_CONFIG = extraSettingsEval.config.programs.emacs.extraConfig;
      DOCKER_ON_EXTRA_CONFIG = dockerOnEval.config.programs.emacs.extraConfig;
      OVERRIDE_EXTRA_CONFIG = overrideEval.config.programs.emacs.extraConfig;
      MERGE_DENY_EXTRA_CONFIG = mergeDenyEval.config.programs.emacs.extraConfig;
      EMPTY_DENY_EXTRA_CONFIG = emptyDenyEval.config.programs.emacs.extraConfig;
      GUARDED_TOOLS = lib.concatStringsSep " " jailGuardedTools;
      SOCAT = "${pkgs.socat}/bin/socat";
    }
    ''
      set -euo pipefail

      extract_launcher_config() {
        local extra="$1" launcher config
        launcher=$(printf '%s' "$extra" | sed -n 's/.*my\/eca-jail-launcher "\([^"]*\)".*/\1/p')
        test -n "$launcher"
        test -f "$launcher"
        config=$(sed -n 's/.*--config \([^ ]*\) .*/\1/p' "$launcher")
        test -n "$config"
        test -f "$config"
        printf '%s' "$config"
      }

      on_launcher_config=$(extract_launcher_config "$ON_EXTRA_CONFIG")
      jq -e '.schemaVersion == 1' "$on_launcher_config" >/dev/null
      on_eca_config=$(jq -r .ecaConfig "$on_launcher_config")
      on_agents_file=$(jq -r .agentsFile "$on_launcher_config")
      test -f "$on_eca_config"
      test -f "$on_agents_file"

      jq -e '.mcp.nix != null' "$on_launcher_config" >/dev/null
      jq -e '.mcp.gh != null' "$on_launcher_config" >/dev/null
      jq -e '.mcp.bus != null' "$on_launcher_config" >/dev/null
      jq -e '.mcp.git != null' "$on_launcher_config" >/dev/null
      jq -e '.mcp.docker == null' "$on_launcher_config" >/dev/null

      jq -e '.toolCall.shellCommand.args == ["-c"]' "$on_eca_config" >/dev/null
      jq -e '.toolCall.shellCommand.path | endswith("/bin/eca-jail-shell")' "$on_eca_config" >/dev/null
      jq -e '.hooks["jail-path-guard"].type == "preToolCall"' "$on_eca_config" >/dev/null
      jq -e '.hooks["version-git-mcp-approval"].matcher == "git__push"' "$on_eca_config" >/dev/null
      jq -e '.toolCall.approval.allow.git__fetch == {}' "$on_eca_config" >/dev/null
      jq -e --arg s "$SOCAT" '.mcpServers.nix.command == $s' "$on_eca_config" >/dev/null
      jq -e '.mcpServers.nix.args | index("UNIX-CONNECT:/run/eca-jail/mcp/nix.sock") != null' "$on_eca_config" >/dev/null
      jq -e '.mcpServers.git.args | index("UNIX-CONNECT:/run/eca-jail/mcp/git.sock") != null' "$on_eca_config" >/dev/null
      jq -e '.mcpServers | has("docker") | not' "$on_eca_config" >/dev/null

      for tool in $GUARDED_TOOLS; do
        jq -e --arg t "$tool" \
          '.toolCall.approval.deny[$t].argsMatchers.path | index("^/(proc|sys|dev|run)(/|$)") != null' \
          "$on_eca_config" >/dev/null
      done

      grep -q '## Jail' "$on_agents_file"
      ! grep -q '## Unjailed session' "$on_agents_file"
      ! grep -q '### Containers' "$on_agents_file"

      extra_launcher_config=$(extract_launcher_config "$EXTRA_SETTINGS_EXTRA_CONFIG")
      extra_eca_config=$(jq -r .ecaConfig "$extra_launcher_config")
      jq -e 'has("extraConfigs") | not' "$extra_eca_config" >/dev/null
      jq -e '.toolCall.shellCommand.path | endswith("/bin/eca-jail-shell")' "$extra_eca_config" >/dev/null

      docker_launcher_config=$(extract_launcher_config "$DOCKER_ON_EXTRA_CONFIG")
      docker_eca_config=$(jq -r .ecaConfig "$docker_launcher_config")
      docker_agents_file=$(jq -r .agentsFile "$docker_launcher_config")
      jq -e '.mcp.docker != null' "$docker_launcher_config" >/dev/null
      jq -e '.mcp.docker.upstream == "/run/eca-docker-proxy/docker.sock"' "$docker_launcher_config" >/dev/null
      jq -e '.mcp.docker.allowHostNetwork == true' "$docker_launcher_config" >/dev/null
      jq -e '.toolCall.approval.allow.docker__ps == {}' "$docker_eca_config" >/dev/null
      jq -e '.toolCall.approval.allow.docker__logs == {}' "$docker_eca_config" >/dev/null
      jq -e '.toolCall.approval.allow.docker__rm == {}' "$docker_eca_config" >/dev/null
      jq -e '.mcpServers.docker.args | index("UNIX-CONNECT:/run/eca-jail/mcp/docker.sock") != null' "$docker_eca_config" >/dev/null
      grep -q '### Containers' "$docker_agents_file"

      override_launcher_config=$(extract_launcher_config "$OVERRIDE_EXTRA_CONFIG")
      override_eca_config=$(jq -r .ecaConfig "$override_launcher_config")
      jq -e '.toolCall.shellCommand.args == ["-c"]' "$override_eca_config" >/dev/null
      jq -e '.toolCall.shellCommand.path | endswith("/bin/eca-jail-shell")' "$override_eca_config" >/dev/null
      jq -e --arg s "$SOCAT" '.mcpServers.nix.command == $s' "$override_eca_config" >/dev/null
      jq -e '.mcpServers.nix.args | index("UNIX-CONNECT:/run/eca-jail/mcp/nix.sock") != null' "$override_eca_config" >/dev/null
      jq -e '.hooks["jail-path-guard"].type == "preToolCall"' "$override_eca_config" >/dev/null

      merge_deny_launcher_config=$(extract_launcher_config "$MERGE_DENY_EXTRA_CONFIG")
      merge_deny_eca_config=$(jq -r .ecaConfig "$merge_deny_launcher_config")
      jq -e '.toolCall.approval.deny.eca__grep.argsMatchers.path == ["^/(proc|sys|dev|run)(/|$)", "^/secret"]' "$merge_deny_eca_config" >/dev/null

      empty_deny_launcher_config=$(extract_launcher_config "$EMPTY_DENY_EXTRA_CONFIG")
      empty_deny_eca_config=$(jq -r .ecaConfig "$empty_deny_launcher_config")
      jq -e '.toolCall.approval.deny.eca__read_file == {}' "$empty_deny_eca_config" >/dev/null

      touch "$out"
    '';
in
assert lib.all (a: a.assertion) offEval.config.assertions;
assert lib.all (a: a.assertion) onEval.config.assertions;
assert lib.all (a: a.assertion) extraSettingsEval.config.assertions;
assert lib.all (a: a.assertion) dockerOnEval.config.assertions;
assert lib.all (a: a.assertion) defaultsEval.config.assertions;
assert lib.all (a: a.assertion) pureDefaultEval.config.assertions;
assert !(lib.all (a: a.assertion) dockerJailOffEval.config.assertions);
assert lib.any (
  a: !a.assertion && lib.hasInfix "dockerMcp.enable" a.message
) dockerJailOffEval.config.assertions;
assert lib.all (a: a.assertion) overrideEval.config.assertions;
assert lib.all (a: a.assertion) mergeDenyEval.config.assertions;
assert lib.all (a: a.assertion) emptyDenyEval.config.assertions;

# jailDenyFor throw branch: an incompatible deny entry fails evaluation.
assert !badDenyResult.success;

# defaults inherit from ghMcp, and the jail defaults on.
assert pureDefaultEval.config.programs.merrinx-emacs.eca.jail.enable == true;
assert
  pureDefaultEval.config.programs.merrinx-emacs.eca.gitMcp.enable
  == pureDefaultEval.config.programs.merrinx-emacs.eca.ghMcp.enable;
assert
  pureDefaultEval.config.programs.merrinx-emacs.eca.gitMcp.owners
  == pureDefaultEval.config.programs.merrinx-emacs.eca.ghMcp.owners;
assert defaultsEval.config.programs.merrinx-emacs.eca.gitMcp.enable == false;

# the host config.json is byte-identical whether the jail is on or off.
assert offHostConfigText == onHostConfigText;
assert !(offHostConfig.toolCall ? shellCommand);
assert !(offHostConfig.mcpServers ? git);
assert offHostConfig.mcpServers.nix.command == lib.getExe nixMcpPkg;
# the host config keeps extraConfigs.
assert extraSettingsHostConfig ? extraConfigs;

# jail off: neither AGENTS heading is present, extraConfig is unchanged.
assert !(lib.hasInfix "## Jail" offAgentsText) && !(lib.hasInfix "## Unjailed session" offAgentsText);
assert offExtraConfig == "(require 'merrinx-config)\n";

# jail on: the host AGENTS text gains the unjailed note, never the jail addendum.
assert lib.hasInfix "## Unjailed session" onAgentsText && !(lib.hasInfix "## Jail" onAgentsText);
assert lib.hasInfix ''(setq my/eca-jail-launcher "'' onExtraConfig;

# per-project cache plus the Metals approval store are persisted.
assert lib.elem ".cache/eca" onPersistDirs;
assert lib.elem ".config/github-copilot" onPersistDirs;
assert lib.elem ".local/state/merrinx-emacs" onPersistDirs;
assert lib.elem ".cache/nix-mcp" onPersistDirs;
assert lib.elem ".cache/eca-jail" onPersistDirs;

artifactsCheck
