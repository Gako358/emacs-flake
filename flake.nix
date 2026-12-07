{
  description = "MerrinX's Emacs — editor, server and client as a reusable home-manager module";

  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs/nixos-unstable";
    flake-parts.url = "github:hercules-ci/flake-parts";

    bivrost = {
      url = "github:gako358/bivrost";
      flake = false;
    };

    mugge = {
      url = "github:gako358/elmugge";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    inputs@{ flake-parts, ... }:
    flake-parts.lib.mkFlake { inherit inputs; } {
      systems = [
        "x86_64-linux"
        "aarch64-linux"
      ];

      flake = {
        homeModules.emacs = import ./emacs {
          bivrost = inputs.bivrost;
          mugge = inputs.mugge;
        };
        homeModules.default = import ./emacs {
          bivrost = inputs.bivrost;
          mugge = inputs.mugge;
        };
        nixosModules.eca-docker-proxy = import ./emacs/eca/docker-mcp/nixos-module.nix;
      };

      perSystem =
        { system, ... }:
        let
          # `vue-language-server` / `tailwindcss-language-server` transitively
          # pull in pnpm, currently flagged insecure in nixpkgs (CVE fix not yet
          # released). Allow only pnpm through until the bump lands upstream.
          pkgs = import inputs.nixpkgs {
            inherit system;
            config.allowInsecurePredicate = pkg: builtins.elem (inputs.nixpkgs.lib.getName pkg) [ "pnpm" ];
          };

          emacsLib = import ./emacs/lib.nix {
            inherit pkgs;
            bivrost = inputs.bivrost;
            muggeSrc = inputs.mugge;
          };

          testEmacs = pkgs.writeShellScriptBin "test-emacs" ''
            set -euo pipefail
            tmp="$(mktemp -d)"
            trap 'rm -rf "$tmp"' EXIT
            echo "Launching configured Emacs with HOME=$tmp" >&2
            HOME="$tmp" \
            XDG_CONFIG_HOME="$tmp/.config" \
            XDG_CACHE_HOME="$tmp/.cache" \
            XDG_DATA_HOME="$tmp/.local/share" \
              exec ${emacsLib.emacsWithConfig}/bin/emacs "$@"
          '';

          # A fast, standalone terminal Emacs for quick edits — meant to be
          # aliased to `vim`/`vi`. Always runs in a terminal (`-nw`) and keeps
          # its state in a dedicated directory so it never touches the main
          # Emacs config.
          emacsMinimal = pkgs.writeShellScriptBin "emacs-minimal" ''
            dir="''${XDG_CONFIG_HOME:-$HOME/.config}/emacs-minimal"
            mkdir -p "$dir"
            exec ${emacsLib.emacsMinimal}/bin/emacs --init-directory="$dir" -nw "$@"
          '';

          ecaHooks = import ./emacs/eca/hooks.nix { inherit pkgs; };
          nixMcp = pkgs.callPackage ./emacs/eca/nix-mcp {
            nix = pkgs.nix;
          };
          nixMcpCheck = pkgs.callPackage ./emacs/eca/nix-mcp/check.nix {
            nix-mcp = nixMcp;
          };
          ghMcp = pkgs.callPackage ./emacs/eca/gh-mcp { };
          ghMcpCheck = pkgs.callPackage ./emacs/eca/gh-mcp/check.nix {
            gh-mcp = ghMcp;
          };
          agentBus = pkgs.callPackage ./emacs/eca/agent-bus { };
          agentBusCheck = pkgs.callPackage ./emacs/eca/agent-bus/check.nix {
            agent-bus = agentBus;
          };
          workflowHooksTest = import ./emacs/eca/workflow-hooks-test.nix {
            pkgs = pkgs;
            hooks = ecaHooks;
          };
          ecaJail = pkgs.callPackage ./emacs/eca/jail { };
          ecaJailCheck = pkgs.callPackage ./emacs/eca/jail/check.nix {
            eca-jail = ecaJail;
            agent-bus = agentBus;
          };
          gitMcp = pkgs.callPackage ./emacs/eca/git-mcp { };
          gitMcpCheck = pkgs.callPackage ./emacs/eca/git-mcp/check.nix {
            git-mcp = gitMcp;
          };
          hmModuleTest = import ./emacs/eca/hm-module-test.nix {
            inherit pkgs;
            module = import ./emacs {
              bivrost = inputs.bivrost;
              mugge = inputs.mugge;
            };
          };
          dockerMcp = pkgs.callPackage ./emacs/eca/docker-mcp { };
          dockerMcpCheck = pkgs.callPackage ./emacs/eca/docker-mcp/check.nix {
            docker-mcp = dockerMcp;
          };
          dockerMcpVmCheck = pkgs.callPackage ./emacs/eca/docker-mcp/vm-check.nix {
            docker-mcp = dockerMcp;
          };
          metalsGateTest = import ./emacs/tests/metals-gate-test.nix {
            inherit pkgs;
            emacs = emacsLib.emacsWithConfig;
          };
        in
        {
          packages = {
            default = emacsLib.emacsWithConfig;
            emacs = emacsLib.emacsWithConfig;
            emacs-minimal = emacsMinimal;
            config = emacsLib.configEl;
            config-compiled = emacsLib.configPackage;
            nix-mcp = nixMcp;
            gh-mcp = ghMcp;
            agent-bus = agentBus;
            eca-jail = ecaJail;
            git-mcp = gitMcp;
            docker-mcp = dockerMcp;
          };

          apps = {
            default = {
              type = "app";
              program = "${testEmacs}/bin/test-emacs";
            };
            test = {
              type = "app";
              program = "${testEmacs}/bin/test-emacs";
            };
          };

          devShells.default = pkgs.mkShell {
            name = "emacs-flake";
            packages = [
              emacsLib.emacsWithConfig
              testEmacs
              emacsMinimal
            ]
            ++ emacsLib.emacsOnlyTools;
            shellHook = ''
              echo "emacs-flake dev shell"
              echo "  test-emacs        launch the configured Emacs in a sandboxed HOME"
              echo "  emacs             the configured Emacs (uses your real HOME!)"
            '';
          };

          checks = {
            emacs = emacsLib.emacsWithConfig;
            config-compiles = emacsLib.configPackage;
            workflow-hooks = workflowHooksTest;
            nix-mcp = nixMcpCheck;
            gh-mcp = ghMcpCheck;
            agent-bus = agentBusCheck;
            eca-jail = ecaJailCheck;
            git-mcp = gitMcpCheck;
            hm-module = hmModuleTest;
            docker-mcp = dockerMcpCheck;
            docker-mcp-vm = dockerMcpVmCheck;
            metals-gate = metalsGateTest;
          };
        };
    };
}
