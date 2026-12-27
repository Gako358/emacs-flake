{ bivrost, mugge }:
{
  lib,
  pkgs,
  config,
  ...
}:
let
  cfg = config.programs.merrinx-emacs;
  defaultEcaSettings = {
    defaultAgent = "lead";
    toolCall.approval = {
      byDefault = "ask";
      allow = {
        eca__shell_command.argsMatchers.command = [
          "^nix flake check[^;&|<>`$()]*$"
          "^nix build( [^-][^;&|<>`$()]*)?$"
          "^nix eval( [^-][^;&|<>`$()]*)?$"
          "^nix develop(?!.*\\s(-c|--command)\\s)[^;&|<>`$()]*$"
          "^nix develop[^;&|<>`$()]*\\s(-c|--command)\\s(sbt|sbtn|scalafmt|scalafix|cargo|pytest|ruff|black|npm|pnpm|yarn|mvn|\\./mvnw|make)[^;&|<>`$()]*$"
          "^nix fmt[^;&|<>`$()]*$"
          "^(sbt|sbtn) (compile|test|testQuick|scalafmtCheckAll|scalafixAll( --check)?)[^;&|<>`$()]*$"
          "^(sbt|sbtn) [a-zA-Z0-9._-]+/(compile|test|testQuick|scalafmtCheckAll|scalafixAll( --check)?)[^;&|<>`$()]*$"
          "^scalafmt --check[^;&|<>`$()]*$"
          "^scalafix --check[^;&|<>`$()]*$"
          "^cargo (test|clippy|check|build|fmt)[^;&|<>`$()]*$"
          "^mvn (verify|test|compile)[^;&|<>`$()]*$"
          "^./mvnw (verify|test|compile)[^;&|<>`$()]*$"
          "^pytest[^;&|<>`$()]*$"
          "^ruff (check|format --check)[^;&|<>`$()]*$"
          "^black --check[^;&|<>`$()]*$"
          "^npm run (test|typecheck|lint|build|check)[^;&|<>`$()]*$"
          "^pnpm (test|typecheck|lint|build|check)[^;&|<>`$()]*$"
          "^yarn (test|typecheck|lint|build|check)[^;&|<>`$()]*$"
          "^npx (tsc|vue-tsc|eslint|vitest)[^;&|<>`$()]*$"
          "^git (status|diff|log|show|rev-parse)[^;&|<>`$()]*$"
        ];
        eca__git.argsMatchers.command = [
          "^git (status|diff|log|show|rev-parse)[^;&|<>`$()]*$"
          "^gh (pr|issue|run) (view|diff|list)[^;&|<>`$()]*$"
        ];
      };
      deny = {
        eca__shell_command.argsMatchers.command = [
          ".*\\bnix\\b.*--expr\\b.*"
          "^(.*[;&|(]\\s*|.*\\s(-c|--command)\\s+)?(ghc|ghci|runghc|runhaskell|cabal|stack|haskell-language-server(-wrapper)?|nix-direnv-reload|direnv\\s+(reload|exec))(\\s.*)?$"
        ];
        eca__git.argsMatchers.command = [ ];
      };
    };
    hooks = {
      version-git-approval = {
        type = "preToolCall";
        matcher = "eca__git|eca__shell_command";
        visible = false;
        description = "Auto-approve version-agent Git commands";
        actions = [ { type = "shell"; file = "${ecaHooks.gitApproval}/bin/eca-version-git-approval"; } ];
      };
      lead-workflow-record = {
        type = "postToolCall";
        matcher = "eca__spawn_agent";
        visible = false;
        description = "Track which subagents ran in a lead chat";
        actions = [ { type = "shell"; file = "${ecaHooks.record}/bin/eca-lead-workflow-record"; } ];
      };
      lead-workflow-verify = {
        type = "postRequest";
        visible = false;
        description = "Force a verification turn after implementation subagents ran";
        actions = [ { type = "shell"; file = "${ecaHooks.verify}/bin/eca-lead-workflow-verify"; } ];
      };
    };
  };
  emacsLib = import ./lib.nix {
    inherit pkgs bivrost;
    muggeSrc = mugge;
  };

  ecaHooks = import ./eca/hooks.nix { inherit pkgs; };

  # PATH segments the Emacs server and the `ec` client should see.
  systemToolsPath = "/run/current-system/sw/bin";
  wrappersPath = "/run/wrappers/bin";
  homeManagerPath = "/etc/profiles/per-user/${config.home.username}/bin";

  fullPath = "${emacsLib.emacsOnlyPath}:${wrappersPath}:${systemToolsPath}:${homeManagerPath}:$PATH";
  nixMcpManaged = cfg.eca.settings != null && cfg.eca.nixMcp.enable;
  rootsJson =
    if nixMcpManaged then
      pkgs.writeText "nix-mcp-roots.json" (
        builtins.toJSON (
          {
            roots = cfg.eca.nixMcp.roots;
            rootParents = cfg.eca.nixMcp.rootParents;
          }
          // lib.optionalAttrs (cfg.eca.nixMcp.maxConcurrentJobs != null) {
            maxConcurrentJobs = cfg.eca.nixMcp.maxConcurrentJobs;
          }
          // lib.optionalAttrs (cfg.eca.nixMcp.slice != null) {
            slice = "nix-mcp.slice";
          }
        )
      )
    else null;
  nixMcpSettings = lib.optionalAttrs nixMcpManaged {
    mcpServers.nix = {
      command = lib.getExe cfg.eca.nixMcp.package;
      args = [ "--config" rootsJson ];
      env = { };
      disabled = false;
    };
    toolCall.approval.allow = {
      nix__flake_metadata = { };
      nix__flake_show = { };
      nix__flake_check = { };
      nix__eval = { };
      nix__build = { };
      nix__develop = { };
      nix__run = { };
      nix__sbt = { };
      nix__cabal = { };
      nix__npm = { };
      nix__cargo = { };
      nix__maven = { };
      nix__sql = { };
      nix__python = { };
      nix__make = { };
      nix__gradle = { };
      nix__emacs = { };
    };
  };
  ghMcpManaged = cfg.eca.settings != null && cfg.eca.ghMcp.enable;
  ghOwnersFile = pkgs.writeText "gh-mcp-owners.json" (builtins.toJSON { owners = cfg.eca.ghMcp.owners; });
  ghMcpSettings = lib.optionalAttrs ghMcpManaged {
    mcpServers.gh = {
      command = lib.getExe cfg.eca.ghMcp.package;
      args = [
        "--config"
        ghOwnersFile
      ];
      env = { };
      disabled = false;
    };
    toolCall.approval.allow = {
      gh__issue_list = { };
      gh__issue_view = { };
      gh__label_list = { };
      gh__milestone_list = { };
      gh__issue_type_list = { };
      gh__project_list = { };
      gh__project_view = { };
      gh__project_field_list = { };
      gh__project_item_list = { };
      gh__pr_list = { };
      gh__pr_view = { };
      gh__pr_diff = { };
      gh__pr_compare = { };
      gh__pr_checks = { };
      gh__pr_threads = { };
      gh__run_view = { };
      gh__job_log = { };
      gh__pr_wait = { };
      gh__repo_tree = { };
      gh__repo_file = { };
      gh__code_search = { };
      gh__branch_rules = { };
      gh__pr_template = { };
    };
    hooks.pr-review-approval = {
      type = "preToolCall";
      matcher = "gh__pr_review";
      visible = false;
      description = "Auto-approve PR reviews posted by the version agent and COMMENT reviews posted by the watcher agent";
      actions = [ { type = "shell"; file = "${ecaHooks.prReviewApproval}/bin/eca-pr-review-approval"; } ];
    };
    hooks.gh-stack-approval = {
      type = "preToolCall";
      matcher = "gh__(pr_create|stack_link)";
      visible = false;
      description = "Auto-approve pull request and stack creation by the lead and version agents";
      actions = [ { type = "shell"; file = "${ecaHooks.ghStackApproval}/bin/eca-gh-stack-approval"; } ];
    };
  };
  busManaged = cfg.eca.settings != null && cfg.eca.agentBus.enable;
  agentBusSettings = lib.optionalAttrs busManaged {
    mcpServers.bus = {
      command = lib.getExe cfg.eca.agentBus.package;
      args = [ ];
      env = { };
      disabled = false;
    };
    toolCall.approval.allow = {
      bus__post = { };
      bus__read = { };
    };
  };
  reviewStandardsSettings = lib.optionalAttrs (cfg.eca.settings != null && cfg.eca.reviewStandardsFile != null) {
    hooks.review-standards-approval = {
      type = "preToolCall";
      matcher = "eca__edit_file";
      visible = false;
      description = "Auto-approve version-agent edits to the learned review standards file";
      actions = [ { type = "shell"; file = "${ecaHooks.reviewStandardsApproval cfg.eca.reviewStandardsFile}/bin/eca-review-standards-approval"; } ];
    };
  };
  effectiveEcaSettings =
    if cfg.eca.settings == null then null
    else
      lib.foldl' lib.recursiveUpdate cfg.eca.settings [
        nixMcpSettings
        ghMcpSettings
        agentBusSettings
        reviewStandardsSettings
        cfg.eca.extraSettings
      ];

  jailManaged = cfg.eca.settings != null && cfg.eca.jail.enable;
  gitMcpManaged = jailManaged && cfg.eca.gitMcp.enable;
  dockerMcpManaged = jailManaged && cfg.eca.dockerMcp.enable;

  gitMcpSettings = lib.optionalAttrs gitMcpManaged {
    toolCall.approval.allow.git__fetch = { };
    hooks.version-git-mcp-approval = {
      type = "preToolCall";
      matcher = "git__(push|commit|switch)";
      visible = false;
      description = "Auto-approve git__push, git__commit and git__switch calls by the version agent and non-force calls by the lead agent";
      actions = [ { type = "shell"; file = "${ecaHooks.gitMcpApproval}/bin/eca-version-git-mcp-approval"; } ];
    };
  };

  dockerMcpSettings = lib.optionalAttrs dockerMcpManaged {
    toolCall.approval.allow = {
      docker__ps = { };
      docker__logs = { };
      docker__rm = { };
    };
  };

  jailPathGuardHook = {
    type = "preToolCall";
    matcher = "eca__(read_file|write_file|edit_file|preview_file_change|grep|directory_tree|move_file|editor_definition|editor_references|editor_diagnostics)";
    visible = false;
    description = "Deny jailed file and editor tool access outside the session roots";
    actions = [ { type = "shell"; file = "${ecaHooks.jailPathGuard}/bin/eca-jail-path-guard"; } ];
  };

  jailDenyRegex = "^/(proc|sys|dev|run)(/|$)";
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
  jailBridge = name: {
    command = "${pkgs.socat}/bin/socat";
    args = [ "STDIO" "UNIX-CONNECT:/run/eca-jail/mcp/${name}.sock" ];
    env = { };
    disabled = false;
  };
  jailBridges = lib.genAttrs (
    lib.optional nixMcpManaged "nix"
    ++ lib.optional ghMcpManaged "gh"
    ++ lib.optional busManaged "bus"
    ++ lib.optional gitMcpManaged "git"
    ++ lib.optional dockerMcpManaged "docker"
  ) jailBridge;
  jailFolded = builtins.removeAttrs (
    lib.foldl' lib.recursiveUpdate cfg.eca.settings [
      nixMcpSettings
      ghMcpSettings
      agentBusSettings
      gitMcpSettings
      dockerMcpSettings
      reviewStandardsSettings
      cfg.eca.extraSettings
    ]
  ) [ "extraConfigs" ];
  jailDenyFor =
    tool:
    let
      existing = jailFolded.toolCall.approval.deny.${tool} or null;
    in
    if existing == null then
      { argsMatchers.path = [ jailDenyRegex ]; }
    else if existing == { } then
      existing
    else if
      builtins.attrNames existing == [ "argsMatchers" ] && builtins.attrNames existing.argsMatchers == [ "path" ]
    then
      { argsMatchers.path = [ jailDenyRegex ] ++ existing.argsMatchers.path; }
    else
      throw "programs.merrinx-emacs: cannot merge the jail deny rule for ${tool}";
  jailEcaSettings =
    let
      toolCall = jailFolded.toolCall or { };
      approval = toolCall.approval or { };
    in
    jailFolded
    // {
      mcpServers = (jailFolded.mcpServers or { }) // jailBridges;
      hooks = (jailFolded.hooks or { }) // { jail-path-guard = jailPathGuardHook; };
      toolCall = toolCall // {
        shellCommand = {
          path = "${cfg.eca.jail.package}/bin/eca-jail-shell";
          args = [ "-c" ];
        };
        approval = approval // {
          deny = (approval.deny or { }) // lib.genAttrs jailGuardedTools jailDenyFor;
        };
      };
    };

  ecaConfigFile = pkgs.writeText "eca-config.json" (builtins.toJSON jailEcaSettings);

  baseAgentsText = lib.optionalString (cfg.eca.globalAgentsFile != null) (
    builtins.readFile cfg.eca.globalAgentsFile
    + lib.optionalString (cfg.eca.reviewStandardsFile != null) ''

      Learned review standards file: `${cfg.eca.reviewStandardsFile}`
    ''
  );

  jailAgentsFile = pkgs.writeText "eca-jail-AGENTS.md" (
    baseAgentsText
    + builtins.readFile ./eca/AGENTS-jail.md
    + lib.optionalString dockerMcpManaged (builtins.readFile ./eca/AGENTS-jail-docker.md)
  );

  dockerMcpExe = lib.getExe cfg.eca.dockerMcp.package;

  jailLauncherConfig = {
    schemaVersion = 1;
    ecaConfig = "${ecaConfigFile}";
    agentsFile = "${jailAgentsFile}";
    cacheDir = cfg.eca.jail.cacheDir;
    nix = "${pkgs.nix}/bin/nix";
    reviewStandardsFile = cfg.eca.reviewStandardsFile;
    mcp = {
      nix =
        if nixMcpManaged then
          {
            command = [ (lib.getExe cfg.eca.nixMcp.package) ];
            roots = cfg.eca.nixMcp.roots;
            rootParents = cfg.eca.nixMcp.rootParents;
            maxConcurrentJobs = cfg.eca.nixMcp.maxConcurrentJobs;
            slice = if cfg.eca.nixMcp.slice != null then "nix-mcp.slice" else null;
          }
        else
          null;
      gh =
        if ghMcpManaged then
          { command = [ (lib.getExe cfg.eca.ghMcp.package) "--config" "${ghOwnersFile}" ]; }
        else
          null;
      bus = if busManaged then { command = [ (lib.getExe cfg.eca.agentBus.package) ]; } else null;
      git =
        if gitMcpManaged then
          {
            command = [ (lib.getExe cfg.eca.gitMcp.package) ];
            owners = cfg.eca.gitMcp.owners;
          }
        else
          null;
      docker =
        if dockerMcpManaged then
          {
            command = [ dockerMcpExe "mcp" ];
            proxyCommand = [ dockerMcpExe "proxy" ];
            cleanupCommand = [ dockerMcpExe "cleanup" ];
            upstream = cfg.eca.dockerMcp.upstream;
            allowHostNetwork = cfg.eca.dockerMcp.allowHostNetwork;
          }
        else
          null;
    };
  };

  jailConfigJson = pkgs.writeText "eca-jail-launch-config.json" (builtins.toJSON jailLauncherConfig);

  jailLauncher = pkgs.writeShellScript "eca-jail-launch" ''
    exec ${cfg.eca.jail.package}/bin/eca-jail-launch --config ${jailConfigJson} "$@"
  '';

  jailCacheRelative =
    if jailManaged && lib.hasPrefix (config.home.homeDirectory + "/") cfg.eca.jail.cacheDir then
      lib.removePrefix (config.home.homeDirectory + "/") cfg.eca.jail.cacheDir
    else
      null;
in
{
  options.programs.merrinx-emacs = {
    enable = lib.mkEnableOption "MerrinX's Emacs (editor, server and client)";

    package = lib.mkOption {
      type = lib.types.package;
      default = emacsLib.emacsBase;
      defaultText = lib.literalExpression "pkgs.emacs31";
      description = "The base Emacs package to build the configuration on.";
    };

    defaultEditor = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Whether to set the Emacs client as the default editor (EDITOR).";
    };

    minimal.enable = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Whether to install the `emacs-minimal` launcher on PATH. It starts a
        fast, standalone terminal Emacs (`-nw`) built from a curated subset of
        this configuration (base settings, evil, theme and modeline), with its
        own state directory so it never touches your main Emacs config. Handy
        as a `vim`/`vi` replacement for quick edits.
      '';
    };

    persistence = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = ''
        Whether to register impermanence persistence directories used by
        Emacs (ECA cache, GitHub Copilot config). Only takes effect when the
        impermanence home-manager module is also imported by the consumer.
      '';
    };

    eca = {
      globalAgentsFile = lib.mkOption {
        type = lib.types.nullOr lib.types.path;
        default = ./eca/AGENTS.md;
        defaultText = lib.literalExpression "./eca/AGENTS.md";
        description = ''
          A markdown file installed as `~/.config/eca/AGENTS.md`. ECA
          auto-loads this file as context for every chat in every project,
          which means you don't have to drop a per-repo `AGENTS.md` /
          `CLAUDE.md` everywhere just for personal preferences. Custom agents
          are configured separately with `eca.agentsDir`. Set to `null` to
          disable.
        '';
      };

      reviewStandardsFile = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        example = "/home/user/Projects/emacs-flake/emacs/eca/skills/review-standards/SKILL.md";
        description = ''
          Absolute path to the writable checkout of the `review-standards`
          skill. When set, it is named in `~/.config/eca/AGENTS.md` and the
          `version` agent records the review conventions it learns from
          engineers' pull request comments there, with its edits to that one
          file auto-approved, then commits and pushes that file alone. When `null`, learned conventions are only reported.
        '';
      };

      rulesDir = lib.mkOption {
        type = lib.types.nullOr lib.types.path;
        default = ./eca/rules;
        defaultText = lib.literalExpression "./eca/rules";
        description = ''
          Directory of `*.md` rule files installed under
          `~/.config/eca/rules/`. Rules are smaller, focused instruction
          snippets that ECA can pull in. Set to `null` to disable.
        '';
      };

      agentsDir = lib.mkOption {
        type = lib.types.nullOr lib.types.path;
        default = ./eca/agents;
        defaultText = lib.literalExpression "./eca/agents";
        description = ''
          Directory of `*.md` custom agent and subagent definitions installed
          under `~/.config/eca/agents/`. Set to `null` to disable.
        '';
      };

      settings = lib.mkOption {
        type = lib.types.nullOr (lib.types.attrsOf lib.types.anything);
        default = defaultEcaSettings;
        description = ''
          Attribute set serialized to `~/.config/eca/config.json`. Notably
          `defaultAgent` decides which primary agent new chats start with;
          the custom subagents in `eca.agentsDir` are restricted via
          `spawnableBy` and are only discoverable from that agent. The
          default hooks record lead workflow progress and keep incomplete
          implementation turns running through verification and review. Agent
          instructions enforce sequencing and evidence requirements without a
          pre-tool hook that can reject the lead's own recovery invocation.
          Set to `null` to not manage the file.
        '';
      };

      extraSettings = lib.mkOption {
        type = lib.types.attrsOf lib.types.anything;
        default = { };
        description = "Additional ECA settings recursively overlaid on the managed settings.";
      };

      nixMcp = {
        enable = lib.mkEnableOption "the Nix MCP server";
        package = lib.mkOption {
          type = lib.types.package;
          default = pkgs.callPackage ./eca/nix-mcp { };
          defaultText = lib.literalExpression "pkgs.callPackage ./eca/nix-mcp { }";
          description = "The Nix MCP server package.";
        };
        roots = lib.mkOption {
          type = lib.types.listOf lib.types.str;
          default = [ ];
          description = "Absolute canonical flake roots exposed to the Nix MCP server.";
        };
        rootParents = lib.mkOption {
          type = lib.types.listOf lib.types.str;
          default = [ ];
          example = [ "/home/user/Projects" ];
          description = ''
            Absolute canonical directories whose descendant flake directories
            (for example Git worktrees) are also exposed to the Nix MCP server.
          '';
        };
        maxConcurrentJobs = lib.mkOption {
          type = lib.types.nullOr (lib.types.ints.between 1 64);
          default = 1;
          description = ''
            How many heavy Nix MCP jobs (flake checks, builds, dev shells,
            runs, sbt and cabal) may run at once across all ECA sessions.
            Further jobs queue until a slot frees. `null` removes the limit.
          '';
        };
        slice = lib.mkOption {
          type = lib.types.nullOr (lib.types.attrsOf (lib.types.oneOf [ lib.types.str lib.types.int lib.types.bool ]));
          default = {
            CPUWeight = 20;
            MemoryHigh = "6G";
            MemoryMax = "10G";
          };
          description = ''
            systemd `[Slice]` settings for the user unit `nix-mcp.slice`.
            Every Nix MCP command runs in a scope under it, so the limits
            cap all agent work together. Builds executed by the Nix daemon
            run outside it. `null` runs commands without a slice.
          '';
        };
      };

      ghMcp = {
        enable = lib.mkEnableOption "the GitHub MCP server for issues, sub-issues, Projects and pull requests";
        package = lib.mkOption {
          type = lib.types.package;
          default = pkgs.callPackage ./eca/gh-mcp { };
          defaultText = lib.literalExpression "pkgs.callPackage ./eca/gh-mcp { }";
          description = "The GitHub MCP server package.";
        };
        owners = lib.mkOption {
          type = lib.types.listOf lib.types.str;
          default = [ ];
          example = [ "gako358" ];
          description = ''
            GitHub users or organizations whose repositories and Projects the
            GitHub MCP server may access. Read tools are auto-approved; write
            tools follow the default approval policy, except that
            `gh__pr_review` is auto-approved for the `version` agent and,
            for `COMMENT` reviews only, the `watcher` agent.
          '';
        };
      };

      agentBus = {
        enable = lib.mkOption {
          type = lib.types.bool;
          default = true;
          description = ''
            Whether to run the agent-bus MCP server, an in-memory message bus
            that lets concurrently running subagents (for example the lead's
            parallel implementors) post and read coordination messages on a
            shared channel. Its `bus__post` and `bus__read` tools are
            auto-approved.
          '';
        };
        package = lib.mkOption {
          type = lib.types.package;
          default = pkgs.callPackage ./eca/agent-bus { };
          defaultText = lib.literalExpression "pkgs.callPackage ./eca/agent-bus { }";
          description = "The agent-bus MCP server package.";
        };
      };

      jail = {
        enable = lib.mkOption {
          type = lib.types.bool;
          default = true;
          description = ''
            Whether to run every ECA session through the per-project
            bubblewrap jail (`eca-jail-launch`). Only takes effect when
            `eca.settings` is managed (not `null`).
          '';
        };
        package = lib.mkOption {
          type = lib.types.package;
          default = pkgs.callPackage ./eca/jail { };
          defaultText = lib.literalExpression "pkgs.callPackage ./eca/jail { }";
          description = "The ECA jail launcher, inner wrapper and Landlock helper package.";
        };
        cacheDir = lib.mkOption {
          type = lib.types.str;
          default = "${config.xdg.cacheHome}/eca-jail";
          defaultText = lib.literalExpression ''"''${config.xdg.cacheHome}/eca-jail"'';
          description = "Absolute directory holding per-project jailed ECA state.";
        };
      };

      gitMcp = {
        enable = lib.mkOption {
          type = lib.types.bool;
          default = cfg.eca.ghMcp.enable;
          defaultText = lib.literalExpression "cfg.eca.ghMcp.enable";
          description = ''
            Whether to run the jailed git MCP server (fetch and push against
            GitHub remotes owned by `gitMcp.owners`). Only takes effect when
            the jail is managed.
          '';
        };
        package = lib.mkOption {
          type = lib.types.package;
          default = pkgs.callPackage ./eca/git-mcp { };
          defaultText = lib.literalExpression "pkgs.callPackage ./eca/git-mcp { }";
          description = "The git MCP server package.";
        };
        owners = lib.mkOption {
          type = lib.types.listOf lib.types.str;
          default = cfg.eca.ghMcp.owners;
          defaultText = lib.literalExpression "cfg.eca.ghMcp.owners";
          description = "GitHub users or organizations whose remotes the git MCP server may fetch from and push to.";
        };
      };

      dockerMcp = {
        enable = lib.mkOption {
          type = lib.types.bool;
          default = false;
          description = ''
            Whether to run the jailed Docker MCP server (`docker__ps`,
            `docker__logs`, `docker__rm`) against a session-scoped Docker
            proxy. Requires the jail to be managed.
          '';
        };
        package = lib.mkOption {
          type = lib.types.package;
          default = pkgs.callPackage ./eca/docker-mcp { };
          defaultText = lib.literalExpression "pkgs.callPackage ./eca/docker-mcp { }";
          description = "The docker-mcp proxy and MCP server package.";
        };
        upstream = lib.mkOption {
          type = lib.types.str;
          default = "/run/eca-docker-proxy/docker.sock";
          description = "Absolute path of the system eca-docker-proxy socket the session proxy forwards to.";
        };
        allowHostNetwork = lib.mkOption {
          type = lib.types.bool;
          default = true;
          description = "Whether containers created through the Docker MCP server may use host networking.";
        };
      };

      commandsDir = lib.mkOption {
        type = lib.types.nullOr lib.types.path;
        default = ./eca/commands;
        defaultText = lib.literalExpression "./eca/commands";
        description = ''
          Directory of `*.md` custom slash-command prompts installed under
          `~/.config/eca/commands/`. Each `foo.md` becomes a `/foo`
          command in ECA chat. Set to `null` to disable.
        '';
      };

      skillsDir = lib.mkOption {
        type = lib.types.nullOr lib.types.path;
        default = ./eca/skills;
        defaultText = lib.literalExpression "./eca/skills";
        description = ''
          Directory of reusable ECA skills installed under
          `~/.config/eca/skills/`. Set to `null` to disable.
        '';
      };
    };
  };

  config = lib.mkIf cfg.enable {
    assertions =
      lib.optional (cfg.eca.settings != null && cfg.eca.nixMcp.enable) {
        assertion =
          cfg.eca.nixMcp.roots != [ ]
          && lib.all (root: lib.hasPrefix "/" root) cfg.eca.nixMcp.roots
          && lib.length (lib.unique cfg.eca.nixMcp.roots) == lib.length cfg.eca.nixMcp.roots
          && lib.all (parent: lib.hasPrefix "/" parent) cfg.eca.nixMcp.rootParents
          && lib.length (lib.unique cfg.eca.nixMcp.rootParents) == lib.length cfg.eca.nixMcp.rootParents;
        message = "programs.merrinx-emacs.eca.nixMcp.roots must be nonempty, unique, and absolute, and rootParents unique and absolute, when Nix MCP is enabled.";
      }
      ++ lib.optional ghMcpManaged {
        assertion =
          cfg.eca.ghMcp.owners != [ ]
          && lib.all (owner: builtins.match "[A-Za-z0-9][A-Za-z0-9-]{0,38}" owner != null) cfg.eca.ghMcp.owners
          && lib.length (lib.unique (map lib.toLower cfg.eca.ghMcp.owners)) == lib.length cfg.eca.ghMcp.owners;
        message = "programs.merrinx-emacs.eca.ghMcp.owners must be a nonempty list of unique GitHub logins when GitHub MCP is enabled.";
      }
      ++ lib.optional (cfg.eca.reviewStandardsFile != null) {
        assertion = lib.hasPrefix "/" cfg.eca.reviewStandardsFile;
        message = "programs.merrinx-emacs.eca.reviewStandardsFile must be an absolute path.";
      }
      ++ lib.optional jailManaged {
        assertion = lib.hasPrefix "/" cfg.eca.jail.cacheDir;
        message = "programs.merrinx-emacs.eca.jail.cacheDir must be an absolute path when the jail is managed.";
      }
      ++ lib.optional gitMcpManaged {
        assertion =
          cfg.eca.gitMcp.owners != [ ]
          && lib.all (owner: builtins.match "[A-Za-z0-9][A-Za-z0-9-]{0,38}" owner != null) cfg.eca.gitMcp.owners
          && lib.length (lib.unique (map lib.toLower cfg.eca.gitMcp.owners)) == lib.length cfg.eca.gitMcp.owners;
        message = "programs.merrinx-emacs.eca.gitMcp.owners must be a nonempty list of unique GitHub logins when git MCP is managed.";
      }
      ++ [
        {
          assertion = !cfg.eca.dockerMcp.enable || jailManaged;
          message = "programs.merrinx-emacs.eca.dockerMcp.enable requires the jail to be managed (eca.settings != null && eca.jail.enable).";
        }
      ];

    programs.emacs = {
      enable = true;
      package = cfg.package;
      extraPackages = emacsLib.emacsPackagesWithConfig;
      extraConfig = emacsLib.extraConfig + lib.optionalString jailManaged "\n(setq my/eca-jail-launcher \"${jailLauncher}\")\n";
    };

    # Emacs server (daemon) + client integration.
    services.emacs = {
      enable = true;
      client.enable = true;
      defaultEditor = cfg.defaultEditor;
      socketActivation.enable = true;
    };

    systemd.user.slices.nix-mcp = lib.mkIf (nixMcpManaged && cfg.eca.nixMcp.slice != null) {
      Unit.Description = "Nix MCP commands run by ECA agents";
      Slice = cfg.eca.nixMcp.slice;
    };

    # Ensure the Emacs server sees all the language tooling on PATH.
    systemd.user.services.emacs = {
      Service = {
        Environment = [
          "PATH=${fullPath}"
        ];
      };
    };

    home = {
      persistence = lib.mkIf cfg.persistence {
        "/persist/" = {
          directories = [
            ".cache/eca"
            ".config/github-copilot"
          ]
          ++ lib.optional nixMcpManaged ".cache/nix-mcp"
          ++ lib.optional (jailCacheRelative != null) jailCacheRelative;
        };
      };

      packages = [
        (pkgs.writeShellScriptBin "ec" ''
          export PATH="${fullPath}"
          exec ${cfg.package}/bin/emacsclient "$@"
        '')
      ]
      ++ lib.optional cfg.minimal.enable (
        pkgs.writeShellScriptBin "emacs-minimal" ''
          export PATH="${fullPath}"
          dir="''${XDG_CONFIG_HOME:-$HOME/.config}/emacs-minimal"
          mkdir -p "$dir"
          exec ${emacsLib.emacsMinimal}/bin/emacs --init-directory="$dir" -nw "$@"
        ''
      );
    };

    # Ship ECA's global agent context (AGENTS.md), agents, rules, commands and
    # skills directly from the flake, so every project automatically gets the
    # same baseline instructions without a per-repo CLAUDE.md / AGENTS.md.
    xdg.configFile = lib.mkMerge [
      (lib.mkIf (cfg.eca.globalAgentsFile != null) {
        "eca/AGENTS.md".text =
          baseAgentsText + lib.optionalString jailManaged (builtins.readFile ./eca/AGENTS-unjailed.md);
      })
      (lib.mkIf (effectiveEcaSettings != null) {
        "eca/config.json".text = builtins.toJSON effectiveEcaSettings;
      })
      (lib.mkIf (cfg.eca.agentsDir != null) {
        "eca/agents" = {
          source = cfg.eca.agentsDir;
          recursive = true;
        };
      })
      (lib.mkIf (cfg.eca.rulesDir != null) {
        "eca/rules" = {
          source = cfg.eca.rulesDir;
          recursive = true;
        };
      })
      (lib.mkIf (cfg.eca.commandsDir != null) {
        "eca/commands" = {
          source = cfg.eca.commandsDir;
          recursive = true;
        };
      })
      (lib.mkIf (cfg.eca.skillsDir != null) {
        "eca/skills" = {
          source =
            if cfg.eca.reviewStandardsFile == null then
              cfg.eca.skillsDir
            else
              builtins.path {
                name = "eca-skills";
                path = cfg.eca.skillsDir;
                filter = path: _: baseNameOf path != "review-standards";
              };
          recursive = true;
        };
      })
      (lib.mkIf (cfg.eca.reviewStandardsFile != null) {
        "eca/skills/review-standards/SKILL.md".source =
          config.lib.file.mkOutOfStoreSymlink cfg.eca.reviewStandardsFile;
      })
    ];
  };
}
