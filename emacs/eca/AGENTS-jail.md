## Jail

This session is sandboxed: only the workspace roots, a per-session `/tmp` and read-only `/nix/store` exist; the rest of `$HOME` is an empty per-project directory.

- `eca__shell_command` and `eca__git` run in a nested jail with the default dev shell environment, no credentials and no Nix daemon; the rule to run dev-shell builds and tests through `nix__*` still applies.
- `nix__develop`, `nix__sbt`, `nix__cabal`, `nix__npm`, `nix__cargo`, `nix__maven`, `nix__sql`, `nix__python`, `nix__make`, `nix__gradle`, `nix__emacs` and `nix__run` run jailed and see the same `/tmp`; `nix__build` ignores `devShell`.
- Use `git__fetch` then a local `git rebase` or `git merge` instead of `git pull`, `git__push` instead of `git push`, and `gh__*` tools instead of the `gh` CLI.
- `.git/config` and `.git/hooks` are read-only: create branches with `--no-track` and set upstreams through `git__push` with `setUpstream`.
- Workspace folders added after start are not visible; ask the user to restart the session.
- Paths outside the jail fail or are denied; report what you need instead of working around it.
