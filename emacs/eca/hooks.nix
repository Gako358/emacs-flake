{ pkgs }:
let
  implementationAgents = "implementor|refactorer|docs|remediator";
  stateSnippet = ''
    umask 077
    state_dir() {
      local root="''${XDG_RUNTIME_DIR:-/tmp}/eca-lead-workflow-$UID"
      printf '%s/%s/%s' "$root" "''${1//[^a-zA-Z0-9_-]/_}" "''${2//[^a-zA-Z0-9_-]/_}"
    }
  '';
  mkHook = name: text: pkgs.writeShellApplication {
    inherit name;
    runtimeInputs = [ pkgs.jq pkgs.coreutils pkgs.gnugrep pkgs.gnused ];
    text = stateSnippet + text;
  };
  gitApproval = mkHook "eca-version-git-approval" ''
    input=$(cat)
    actor=$(jq -r '.agent // ""' <<< "$input")
    [ "$actor" = version ] || exit 0
    command=$(jq -r '.tool_input.command // ""' <<< "$input")
    case "$command" in *"'"*|*"\\"*) exit 0 ;; esac
    # Without single quotes or backslashes, double-quoted segments free of $ and backticks are inert in bash and fish.
    # shellcheck disable=SC2016
    unquoted=$(printf '%s\n' "$command" | sed -E 's/"[^"$`]*"/Q/g')
    # shellcheck disable=SC2016
    if printf '%s\n' "$unquoted" | grep -Eq '[;&|<>`$()"]'; then
      exit 0
    fi
    if printf '%s\n' "$command" | grep -Eq '^git[[:space:]]+(fetch|pull|branch|switch|checkout|merge|rebase|cherry-pick|bisect|add|restore|commit|push|reset|clean|reflog|status|diff|log|show|rev-parse)([[:space:]]|$)'; then
      jq -n '{approval:"allow"}'
    fi
  '';
  gate = mkHook "eca-lead-workflow-gate" ''
    cat >/dev/null
  '';
  prReviewApproval = mkHook "eca-pr-review-approval" ''
    input=$(cat)
    actor=$(jq -r '.agent // ""' <<< "$input")
    event=$(jq -r '.tool_input.event // "COMMENT"' <<< "$input")
    case "$actor" in
      version) ;;
      watcher) [ "$event" = COMMENT ] || exit 0 ;;
      *) exit 0 ;;
    esac
    jq -n '{approval:"allow"}'
  '';
  reviewStandardsApproval = file: mkHook "eca-review-standards-approval" ''
    input=$(cat)
    actor=$(jq -r '.agent // ""' <<< "$input")
    [ "$actor" = version ] || exit 0
    path=$(jq -r '.tool_input.path // ""' <<< "$input")
    [ "$path" = ${pkgs.lib.escapeShellArg file} ] || exit 0
    jq -n '{approval:"allow"}'
  '';
  gitMcpApproval = mkHook "eca-version-git-mcp-approval" ''
    input=$(cat)
    actor=$(jq -r '.agent // ""' <<< "$input")
    case "$actor" in
      version) ;;
      lead) [ "$(jq -r '.tool_input.forceWithLease // false' <<< "$input")" = false ] || exit 0 ;;
      *) exit 0 ;;
    esac
    jq -n '{approval:"allow"}'
  '';
  ghStackApproval = mkHook "eca-gh-stack-approval" ''
    input=$(cat)
    actor=$(jq -r '.agent // ""' <<< "$input")
    case "$actor" in
      version|lead) jq -n '{approval:"allow"}' ;;
    esac
  '';
  jailPathGuard = mkHook "eca-jail-path-guard" ''
    input=$(cat)
    session="''${ECA_JAIL_SESSION:-/run/eca-jail/session.json}"
    session_json=$(cat "$session" 2>/dev/null) || { echo "eca-jail: path guard could not read session file" >&2; exit 2; }
    jq -e . >/dev/null 2>&1 <<< "$session_json" || { echo "eca-jail: path guard could not parse session file" >&2; exit 2; }
    tool=$(jq -r '.tool // ""' <<< "$input")
    collected=$(jq -c '[.tool_input.path, .tool_input.source, .tool_input.destination, .tool_input.target, .tool_input.file_path, .tool_input.directory] | map(select(type == "string"))' <<< "$input")
    [ "$(jq -r 'length' <<< "$collected")" -eq 0 ] && exit 0
    if jq -e 'any(.[]; test("[\u0000-\u001f\u007f]"))' <<< "$collected" > /dev/null; then
      p=$(jq -r 'first(.[] | select(test("[\u0000-\u001f\u007f]")))' <<< "$collected")
      echo "eca-jail: $tool path $p is outside the jail" >&2
      exit 2
    fi
    mapfile -d ''' -t paths < <(jq -j '.[] | . + "\u0000"' <<< "$collected")
    review_file=$(jq -r '.reviewStandardsFile // ""' <<< "$session_json")
    for p in "''${paths[@]}"; do
      case "$p" in
        /*) ;;
        *) echo "eca-jail: $tool path $p is outside the jail" >&2; exit 2 ;;
      esac
      resolved=$(realpath -m -- "$p") || { echo "eca-jail: $tool path $p is outside the jail" >&2; exit 2; }
      allowed=0
      while IFS= read -r base; do
        [ -n "$base" ] || continue
        case "$resolved" in
          "$base"|"$base"/*) allowed=1; break ;;
        esac
      done < <(jq -r '(.roots // []) + (.gitDirs // []) + ["/tmp", "/nix/store"] | .[]' <<< "$session_json")
      if [ "$allowed" -eq 0 ] && [ -n "$review_file" ] && [ "$resolved" = "$review_file" ]; then
        allowed=1
      fi
      if [ "$allowed" -eq 0 ]; then
        echo "eca-jail: $tool path $p is outside the jail" >&2
        exit 2
      fi
    done
  '';
in
{
  inherit gitApproval gate prReviewApproval reviewStandardsApproval gitMcpApproval ghStackApproval jailPathGuard;

  record = mkHook "eca-lead-workflow-record" ''
    input=$(cat)
    actor=$(jq -r '.agent // ""' <<< "$input")
    [ "$actor" = lead ] || exit 0
    session=$(jq -r '.session_id // ""' <<< "$input")
    chat=$(jq -r '.chat_id // ""' <<< "$input")
    [ -n "$session" ] && [ -n "$chat" ] || exit 0
    target=$(jq -r '.tool_input.agent // ""' <<< "$input")
    case "$target" in ${implementationAgents}|verifier|reviewer|security|summary|architect) ;; *) exit 0 ;; esac
    task=$(jq -r '.tool_input.task // ""' <<< "$input")
    dir=$(state_dir "$session" "$chat")
    mkdir -p "$dir"
    chmod 700 "''${dir%/*}" "$dir"
    if [ "$target" = architect ] && [ -e "$dir/summary-invoked" ]; then
      rm -f "$dir"/*-invoked "$dir"/security-required
    fi
    : > "$dir/$target-invoked"
    case "$target" in
      architect) : > "$dir/architect-invoked" ;;
      ${implementationAgents})
        : > "$dir/implementation-invoked"
        rm -f "$dir/verifier-invoked" "$dir/reviewer-invoked" "$dir/security-invoked" "$dir/summary-invoked"
        ;;
      verifier)
        if printf '%s\n' "$task" | grep -Eq '^[[:space:]]*Security review:[[:space:]]*required[[:space:]]*$'; then
          : > "$dir/security-required"
        fi
        ;;
    esac
  '';

  verify = mkHook "eca-lead-workflow-verify" ''
    input=$(cat)
    actor=$(jq -r '.agent // ""' <<< "$input")
    [ "$actor" = lead ] || exit 0
    [ "$(jq -r '.follow_up_active // false' <<< "$input")" = true ] && exit 0
    session=$(jq -r '.session_id // ""' <<< "$input")
    chat=$(jq -r '.chat_id // ""' <<< "$input")
    [ -n "$session" ] && [ -n "$chat" ] || exit 0
    dir=$(state_dir "$session" "$chat")
    if [ -e "$dir/implementation-invoked" ] && [ ! -e "$dir/verifier-invoked" ]; then
      jq -n '{followUp:"Implementation was invoked but you have not spawned a verifier since. Spawn a verifier for every completed task that lacks a paired verifier report ending in an Overall verdict line; once every task has a PASSED verifier report, spawn the integrated verifier over the complete change set together with reviewer and required security.",systemMessage:"Workflow: continue with verification."}'
    elif [ -e "$dir/verifier-invoked" ] && [ ! -e "$dir/reviewer-invoked" ]; then
      jq -n '{followUp:"Verifier was invoked but reviewer is missing. Remediate FAILED tasks, dispatch newly ready tasks, and verify every completed task. Once every task has a PASSED verifier report, spawn the integrated verifier, reviewer, and required security in one parallel message.",systemMessage:"Workflow: continue with verification or review."}'
    elif [ -e "$dir/reviewer-invoked" ] && [ -e "$dir/security-required" ] && [ ! -e "$dir/security-invoked" ]; then
      jq -n '{followUp:"Reviewer was invoked and security review is required. Spawn security and inspect its actual CLEAR/FINDINGS report.",systemMessage:"Workflow: continue with security review."}'
    elif [ -e "$dir/verifier-invoked" ] && [ -e "$dir/reviewer-invoked" ] && [ ! -e "$dir/summary-invoked" ] && { [ ! -e "$dir/security-required" ] || [ -e "$dir/security-invoked" ]; }; then
      jq -n '{followUp:"All required gate invocations are present. Inspect the latest reports, continue with a consolidated remediation batch while findings remain, or spawn summary after PASSED and CLEAR outcomes.",systemMessage:"Workflow: continue until the plan is complete."}'
    fi
  '';
}
