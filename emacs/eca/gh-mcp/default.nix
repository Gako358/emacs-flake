{ python3Packages, gh, gh-stack, git, cacert, makeWrapper, writeTextFile }:
let
  python = python3Packages.python.withPackages (ps: [ ps.mcp ]);
  serverSource = writeTextFile {
    name = "gh-mcp-source";
    destination = "/server.py";
    text = ''
    #!/usr/bin/env python3
    import argparse
    import asyncio
    import json
    import math
    import os
    import re
    import shutil
    import signal
    import tempfile
    import time
    from pathlib import Path
    from typing import Any
    from urllib.parse import quote

    import anyio
    from mcp.server.lowlevel import Server
    from mcp.server.stdio import stdio_server
    from mcp.types import CallToolResult, ListToolsResult, TextContent, Tool

    LOGIN = r"[A-Za-z0-9](?:[A-Za-z0-9-]{0,38})"
    OWNER = re.compile(rf"^{LOGIN}$")
    REPO = re.compile(rf"^({LOGIN})/((?!\.+$)[A-Za-z0-9._-]{{1,100}})$")
    ISSUE_URL = re.compile(rf"^https://github\.com/({LOGIN})/(?!\.+/)[A-Za-z0-9._-]{{1,100}}/(?:issues|pull)/[1-9][0-9]{{0,9}}$")
    NODE_ID = re.compile(r"^[A-Za-z0-9_=-]{1,128}$")
    DATE = re.compile(r"^[0-9]{4}-[0-9]{2}-[0-9]{2}$")
    SHA = re.compile(r"^[0-9a-f]{7,40}$")
    FULL_SHA = re.compile(r"^[0-9a-f]{40}$")
    BRANCH = re.compile(r"^(?![-/])(?!.*\.\.)[A-Za-z0-9._/-]{1,255}$")
    REPO_PATH = re.compile(r"^(?!/)(?!.*//)(?!.*/$)(?!(?:.*/)?\.\.?(?:/|$))[^\x00-\x1f\x7f\\]{1,1024}$")
    TEXT_CONTROL = re.compile(r"[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]")
    LINE_CONTROL = re.compile(r"[\x00-\x1f\x7f]")
    LIMIT = 262144
    CLEANUP = 2.0
    MAX_TIMEOUT = 300
    DEFAULT_TIMEOUT = 60
    MAX_INT = 2**31 - 1
    # Actions run and job IDs exceed 2**31.
    MAX_ID = 2**53 - 1
    MAX_LOG_LINES = 5000
    DEFAULT_LOG_LINES = 500
    MAX_WAIT = 900
    DEFAULT_WAIT = 600
    POLL_SECONDS = 30
    # ECA abandons a tool call after 120s without a response or progress notification.
    HEARTBEAT = 15.0
    MAX_REVIEW_COMMENTS = 50
    REVIEW_EVENTS = ("COMMENT", "APPROVE", "REQUEST_CHANGES")
    INHERITED_ENV = ("HOME", "XDG_CONFIG_HOME", "XDG_DATA_HOME", "XDG_STATE_HOME", "XDG_CACHE_HOME", "XDG_RUNTIME_DIR", "DBUS_SESSION_BUS_ADDRESS", "GH_CONFIG_DIR", "GH_TOKEN", "GITHUB_TOKEN")
    ISSUE_LIST_FIELDS = "number,title,state,labels,assignees,milestone,url,updatedAt"
    ISSUE_VIEW_FIELDS = "number,title,body,state,stateReason,labels,assignees,milestone,issueType,parent,subIssues,subIssuesSummary,projectItems,url"
    ISSUE_TYPES_QUERY = "query($owner:String!){organization(login:$owner){issueTypes(first:50){nodes{id name description isEnabled}}}}"
    PR_LIST_FIELDS = "number,title,state,isDraft,author,headRefName,headRefOid,baseRefName,url"
    PR_VIEW_FIELDS = "number,title,body,state,isDraft,author,headRefName,headRefOid,baseRefName,baseRefOid,mergeStateStatus,reviewDecision,changedFiles,additions,deletions,url"
    PR_WAIT_FIELDS = "state,headRefOid,mergeStateStatus,url"
    PR_CHECK_FIELDS = "name,state,bucket,link,workflow,completedAt"
    PR_COMPARE_JQ = "{status,ahead_by,behind_by,commits:[.commits[]|{sha,message:.commit.message}],files:[.files[]|{filename,status,additions,deletions,patch}]}"
    PR_THREADS_QUERY = "query($owner:String!,$name:String!,$number:Int!){viewer{login} repository(owner:$owner,name:$name){pullRequest(number:$number){url state headRefOid author{login} reviews(last:50){nodes{id state body submittedAt commit{oid} author{login}}} comments(last:50){nodes{id body createdAt author{login}}} reviewThreads(last:100){nodes{id isResolved isOutdated path line comments(first:20){nodes{id body createdAt author{login}}}}}}}}"
    PR_INBOX_FIELDS = "number title url isDraft createdAt updatedAt additions deletions changedFiles headRefName headRefOid baseRefName mergeable reviewDecision author{login} repository{nameWithOwner} milestone{title dueOn} labels(first:20){nodes{name}} viewerLatestReview{state submittedAt commit{oid}} commits(last:1){nodes{commit{committedDate statusCheckRollup{state}}}}"
    # GitHub aborts API requests after 10s, so each search page is its own request.
    PR_INBOX_PAGE = 25
    PR_INBOX_MAX_PAGES = 2
    PR_INBOX_QUERY = f"query($search:String!,$after:String){{viewer{{login}} search(type:ISSUE,first:{PR_INBOX_PAGE},query:$search,after:$after){{pageInfo{{hasNextPage endCursor}} nodes{{...on PullRequest{{{PR_INBOX_FIELDS}}}}}}}}}"
    PR_REVIEW_JQ = "{id,state,html_url,commit_id}"
    RUN_VIEW_FIELDS = "databaseId,name,displayTitle,workflowName,event,headBranch,headSha,status,conclusion,attempt,url,createdAt,updatedAt,jobs"
    CODE_SEARCH_FIELDS = "path,sha,textMatches,url"
    PR_TEMPLATES_QUERY = "query($owner:String!,$name:String!){repository(owner:$owner,name:$name){pullRequestTemplates{filename body}}}"
    PR_TEMPLATES_JQ = ".data.repository.pullRequestTemplates // []"
    HEADING = re.compile(r"^#{1,6}\s+\S")

    REPO_ARG = {"repo": "repo"}
    ISSUE_ARG = {"repo": "repo", "number": "int"}
    PROJECT_ARG = {"owner": "owner", "number": "int"}
    EDIT_KEYS = ("title", "body", "addLabels", "removeLabels", "addAssignees", "removeAssignees", "addProjects", "addSubIssues", "parent", "milestone", "type")
    VALUE_KEYS = ("value", "text", "numberValue", "date", "iterationId", "clear")

    SPECS: dict[str, tuple[str, dict[str, str], list[str]]] = {
        "issue_list": ("List issues in a repository", {**REPO_ARG, "state": "state", "labels": "names", "milestone": "line", "search": "line", "limit": "limit"}, ["repo"]),
        "issue_view": ("View an issue with its parent, sub-issues, type and project items", ISSUE_ARG, ["repo", "number"]),
        "label_list": ("List repository labels", {**REPO_ARG, "limit": "limit"}, ["repo"]),
        "milestone_list": ("List repository milestones", {**REPO_ARG, "state": "state"}, ["repo"]),
        "issue_type_list": ("List an organization's issue types", {"owner": "owner"}, ["owner"]),
        "project_list": ("List an owner's GitHub Projects", {"owner": "owner", "closed": "bool", "limit": "limit"}, ["owner"]),
        "project_view": ("View a GitHub Project", PROJECT_ARG, ["owner", "number"]),
        "project_field_list": ("List a project's fields, options and iterations", {**PROJECT_ARG, "limit": "limit"}, ["owner", "number"]),
        "project_item_list": ("List a project's items, optionally filtered", {**PROJECT_ARG, "query": "line", "limit": "limit"}, ["owner", "number"]),
        "issue_create": ("Create an issue, optionally as a sub-issue and on projects", {**REPO_ARG, "title": "line", "body": "text", "labels": "names", "assignees": "names", "milestone": "line", "type": "line", "parent": "int", "projects": "names"}, ["repo", "title", "body"]),
        "issue_edit": ("Edit an issue's fields, labels, assignees, projects, parent or sub-issues", {**ISSUE_ARG, "title": "line", "body": "text", "addLabels": "names", "removeLabels": "names", "addAssignees": "names", "removeAssignees": "names", "addProjects": "names", "addSubIssues": "ints", "parent": "int", "milestone": "line", "type": "line"}, ["repo", "number"]),
        "issue_close": ("Close an issue", {**ISSUE_ARG, "reason": "reason", "comment": "text"}, ["repo", "number"]),
        "issue_reopen": ("Reopen an issue", ISSUE_ARG, ["repo", "number"]),
        "issue_comment": ("Comment on an issue", {**ISSUE_ARG, "body": "text"}, ["repo", "number", "body"]),
        "issue_comment_edit": ("Replace the body of the authenticated user's last comment on an issue or pull request", {**ISSUE_ARG, "body": "text"}, ["repo", "number", "body"]),
        "project_item_add": ("Add an issue or pull request to a project", {**PROJECT_ARG, "url": "url"}, ["owner", "number", "url"]),
        "project_item_edit": ("Set one field value on a project item by field name", {**PROJECT_ARG, "url": "url", "field": "line", "value": "line", "text": "line", "numberValue": "float", "date": "date", "iterationId": "nodeid", "clear": "bool"}, ["owner", "number", "url", "field"]),
        "pr_list": ("List pull requests, optionally only those whose head is one branch", {**REPO_ARG, "head": "branch", "state": "prstate", "limit": "limit"}, ["repo"]),
        "pr_inbox": ("List open pull requests of all configured owners that request the authenticated user's review, with size, CI state, mergeability and the user's latest review; truncated is true when a search matched more than it returned", {}, []),
        "pr_view": ("View a pull request's description, state, head and base commits", ISSUE_ARG, ["repo", "number"]),
        "pr_diff": ("Show a pull request's full unified diff as stdout text", ISSUE_ARG, ["repo", "number"]),
        "pr_compare": ("Compare two commits of a repository with per-file patches", {**REPO_ARG, "base": "sha", "head": "sha"}, ["repo", "base", "head"]),
        "pr_checks": ("List a pull request's CI checks; bucket is pass, fail, pending, skipping or cancel", ISSUE_ARG, ["repo", "number"]),
        "pr_threads": ("List a pull request's reviews, comments and review threads, with the authenticated viewer login", ISSUE_ARG, ["repo", "number"]),
        "run_view": ("View a GitHub Actions workflow run with its jobs and steps; run is the ID after /actions/runs/ in a check link", {**REPO_ARG, "run": "id"}, ["repo", "run"]),
        "job_log": ("Show the last lines of a GitHub Actions job log as stdout text, only failed steps unless failedOnly is false; job is the ID after /job/ in a check link", {**REPO_ARG, "job": "id", "failedOnly": "bool", "lines": "lines"}, ["repo", "job"]),
        "pr_wait": ("Wait until a pull request's head commit no longer starts with sinceHead or it is no longer open", {**ISSUE_ARG, "sinceHead": "sha", "waitSeconds": "wait"}, ["repo", "number", "sinceHead"]),
        "pr_review": ("Submit a review on a pull request at commitId; event is COMMENT (default), APPROVE or REQUEST_CHANGES, with optional inline comments on diff lines", {**ISSUE_ARG, "commitId": "fullsha", "event": "reviewevent", "body": "text", "comments": "reviewcomments"}, ["repo", "number", "commitId", "body"]),
        "pr_create": ("Open a pull request from an already pushed head branch into base; for a stack, base is the branch of the layer below. When the repository has pull request templates, body must keep every heading of one of them, otherwise status is template_mismatch and data lists the templates", {**REPO_ARG, "base": "branch", "head": "branch", "title": "line", "body": "text", "draft": "bool"}, ["repo", "base", "head", "title", "body"]),
        "stack_link": ("Link open pull requests, ordered bottom to top, into a GitHub stack; pull requests already in the stack are kept", {**REPO_ARG, "pulls": "pulls"}, ["repo", "pulls"]),
        "repo_tree": ("List file paths of a repository at commit ref, optionally only those under prefix", {**REPO_ARG, "ref": "sha", "prefix": "repopath"}, ["repo", "ref"]),
        "repo_file": ("Show one file of a repository at commit ref as raw stdout text", {**REPO_ARG, "ref": "sha", "path": "repopath"}, ["repo", "ref", "path"]),
        "code_search": ("Search code on a repository's default branch with GitHub code search syntax", {**REPO_ARG, "query": "line", "limit": "limit"}, ["repo", "query"]),
        "branch_rules": ("List the active repository and organization ruleset rules that apply to a branch name, such as pull request, commit message pattern, signed commit and required check rules", {**REPO_ARG, "branch": "branch"}, ["repo", "branch"]),
        "pr_template": ("List the repository's pull request templates with filename and body; pr_create rejects a body that does not keep every heading of one of them", REPO_ARG, ["repo"]),
    }
    TOOLS = tuple(SPECS)
    URL_OUTPUT = {"issue_create", "issue_edit", "issue_comment", "issue_comment_edit", "pr_create"}
    NO_DATA = {"issue_close", "issue_reopen", "pr_diff", "repo_file", "job_log", "stack_link"}
    STACK_TOOLS = {"stack_link"}
    OK_EXIT = {"pr_checks": (0, 1, 8)}
    TAIL_OUTPUT = {"job_log"}


    class GhMcp:
        def __init__(self, config: dict[str, Any], gh: str, gh_stack: str, git: str):
            self.gh = str(Path(gh).resolve())
            self.gh_stack = str(Path(gh_stack).resolve())
            # gh pr create shells out to git even with --repo and --head.
            self.git = git
            owners = config["owners"]
            if any(not isinstance(o, str) or not OWNER.fullmatch(o) for o in owners):
                raise ValueError("invalid owner")
            self.owners = {o.lower() for o in owners}
            self.lock = asyncio.Lock()

        @staticmethod
        def property_schema(kind):
            line = {"type": "string", "minLength": 1, "maxLength": 256}
            name = {"type": "string", "minLength": 1, "maxLength": 100, "pattern": "^[^,\\x00-\\x1f\\x7f]+$"}
            return {
                "repo": {"type": "string", "pattern": REPO.pattern, "maxLength": 140},
                "owner": {"type": "string", "pattern": OWNER.pattern},
                "int": {"type": "integer", "minimum": 1, "maximum": MAX_INT},
                "id": {"type": "integer", "minimum": 1, "maximum": MAX_ID},
                "lines": {"type": "integer", "minimum": 1, "maximum": MAX_LOG_LINES},
                "ints": {"type": "array", "items": {"type": "integer", "minimum": 1, "maximum": MAX_INT}, "minItems": 1, "maxItems": 50, "uniqueItems": True},
                "pulls": {"type": "array", "items": {"type": "integer", "minimum": 1, "maximum": MAX_INT}, "minItems": 2, "maxItems": 50, "uniqueItems": True},
                "limit": {"type": "integer", "minimum": 1, "maximum": 500},
                "line": line,
                "names": {"type": "array", "items": name, "minItems": 1, "maxItems": 20, "uniqueItems": True},
                "text": {"type": "string", "maxLength": 65536},
                "state": {"type": "string", "enum": ["open", "closed", "all"]},
                "reason": {"type": "string", "enum": ["completed", "not planned"]},
                "bool": {"type": "boolean"},
                "url": {"type": "string", "pattern": ISSUE_URL.pattern},
                "nodeid": {"type": "string", "pattern": NODE_ID.pattern},
                "date": {"type": "string", "pattern": DATE.pattern},
                "float": {"type": "number"},
                "sha": {"type": "string", "pattern": SHA.pattern},
                "fullsha": {"type": "string", "pattern": FULL_SHA.pattern},
                "branch": {"type": "string", "pattern": BRANCH.pattern},
                "prstate": {"type": "string", "enum": ["open", "closed", "merged", "all"]},
                "reviewevent": {"type": "string", "enum": list(REVIEW_EVENTS)},
                "repopath": {"type": "string", "pattern": REPO_PATH.pattern, "maxLength": 1024},
                "wait": {"type": "integer", "minimum": 0, "maximum": MAX_WAIT},
                "reviewcomments": {"type": "array", "maxItems": MAX_REVIEW_COMMENTS, "items": {"type": "object", "properties": {"path": {"type": "string", "minLength": 1, "maxLength": 1024}, "line": {"type": "integer", "minimum": 1, "maximum": MAX_INT}, "side": {"type": "string", "enum": ["LEFT", "RIGHT"]}, "body": {"type": "string", "minLength": 1, "maxLength": 65536}}, "required": ["path", "line", "body"], "additionalProperties": False}},
            }[kind]

        def schema(self, tool):
            _, props, required = SPECS[tool]
            properties = {key: self.property_schema(kind) for key, kind in props.items()}
            properties["timeoutSeconds"] = {"type": "integer", "minimum": 1, "maximum": MAX_TIMEOUT}
            return {"type": "object", "properties": properties, "required": required, "additionalProperties": False}

        @staticmethod
        def valid_value(kind, value):
            if kind in {"int", "limit", "id", "lines"}:
                return isinstance(value, int) and not isinstance(value, bool) and 1 <= value <= {"int": MAX_INT, "limit": 500, "id": MAX_ID, "lines": MAX_LOG_LINES}[kind]
            if kind in {"ints", "pulls"}:
                return isinstance(value, list) and (1 if kind == "ints" else 2) <= len(value) <= 50 and len(set(value)) == len(value) and all(isinstance(v, int) and not isinstance(v, bool) and 1 <= v <= MAX_INT for v in value)
            if kind == "bool":
                return isinstance(value, bool)
            if kind == "float":
                return isinstance(value, (int, float)) and not isinstance(value, bool) and math.isfinite(value)
            if kind == "wait":
                return isinstance(value, int) and not isinstance(value, bool) and 0 <= value <= MAX_WAIT
            if kind == "reviewcomments":
                return isinstance(value, list) and len(value) <= MAX_REVIEW_COMMENTS and all(GhMcp.valid_review_comment(c) for c in value)
            if not isinstance(value, (str, list)):
                return False
            if kind == "names":
                return isinstance(value, list) and 1 <= len(value) <= 20 and len(set(value)) == len(value) and all(isinstance(v, str) and 1 <= len(v) <= 100 and "," not in v and not LINE_CONTROL.search(v) for v in value)
            if not isinstance(value, str):
                return False
            if kind == "line":
                return 1 <= len(value) <= 256 and not LINE_CONTROL.search(value)
            if kind == "text":
                return len(value) <= 65536 and not TEXT_CONTROL.search(value)
            if kind == "repo":
                return len(value) <= 140 and REPO.fullmatch(value) is not None
            if kind == "owner":
                return OWNER.fullmatch(value) is not None
            if kind == "url":
                return ISSUE_URL.fullmatch(value) is not None
            if kind == "nodeid":
                return NODE_ID.fullmatch(value) is not None
            if kind == "date":
                return DATE.fullmatch(value) is not None
            if kind == "state":
                return value in {"open", "closed", "all"}
            if kind == "reason":
                return value in {"completed", "not planned"}
            if kind == "sha":
                return SHA.fullmatch(value) is not None
            if kind == "fullsha":
                return FULL_SHA.fullmatch(value) is not None
            if kind == "branch":
                return BRANCH.fullmatch(value) is not None
            if kind == "prstate":
                return value in {"open", "closed", "merged", "all"}
            if kind == "reviewevent":
                return value in REVIEW_EVENTS
            if kind == "repopath":
                return REPO_PATH.fullmatch(value) is not None
            return False

        @staticmethod
        def valid_review_comment(comment):
            if not isinstance(comment, dict) or set(comment) - {"path", "line", "side", "body"} or any(key not in comment for key in ("path", "line", "body")):
                return False
            path, line, body = comment["path"], comment["line"], comment["body"]
            return (
                isinstance(path, str) and 1 <= len(path) <= 1024 and not LINE_CONTROL.search(path) and not path.startswith("/")
                and isinstance(line, int) and not isinstance(line, bool) and 1 <= line <= MAX_INT
                and comment.get("side", "RIGHT") in {"LEFT", "RIGHT"}
                and isinstance(body, str) and 1 <= len(body) <= 65536 and not TEXT_CONTROL.search(body)
            )

        def validate(self, tool, args):
            if not isinstance(args, dict):
                return "invalid_arguments"
            _, props, required = SPECS[tool]
            if set(args) - set(props) - {"timeoutSeconds"} or any(key not in args for key in required):
                return "invalid_arguments"
            timeout = args.get("timeoutSeconds")
            if timeout is not None and (isinstance(timeout, bool) or not isinstance(timeout, int) or not 1 <= timeout <= MAX_TIMEOUT):
                return "invalid_arguments"
            if any(not self.valid_value(props[key], value) for key, value in args.items() if key != "timeoutSeconds"):
                return "invalid_arguments"
            if tool == "issue_edit" and not any(key in args for key in EDIT_KEYS):
                return "invalid_arguments"
            if tool == "pr_review" and not args["body"].strip():
                return "invalid_arguments"
            if tool == "pr_create" and args["base"] == args["head"]:
                return "invalid_arguments"
            if tool == "project_item_edit":
                chosen = [key for key in VALUE_KEYS if key in args]
                if len(chosen) != 1 or args.get("clear") is False:
                    return "invalid_arguments"
            owners = []
            if "repo" in args:
                owners.append(REPO.fullmatch(args["repo"]).group(1))
            if "owner" in args:
                owners.append(args["owner"])
            if "url" in args:
                owners.append(ISSUE_URL.fullmatch(args["url"]).group(1))
            if any(owner.lower() not in self.owners for owner in owners):
                return "unauthorized_owner"
            return None

        def command(self, tool, args):
            stdin = None
            if tool == "issue_list":
                argv = ["issue", "list", f"--repo={args['repo']}", f"--state={args.get('state', 'open')}", f"--limit={args.get('limit', 100)}", f"--json={ISSUE_LIST_FIELDS}"]
                argv += [f"--label={label}" for label in args.get("labels", [])]
                if "milestone" in args: argv.append(f"--milestone={args['milestone']}")
                if "search" in args: argv.append(f"--search={args['search']}")
            elif tool == "issue_view":
                argv = ["issue", "view", str(args["number"]), f"--repo={args['repo']}", f"--json={ISSUE_VIEW_FIELDS}"]
            elif tool == "label_list":
                argv = ["label", "list", f"--repo={args['repo']}", f"--limit={args.get('limit', 100)}", "--json=name,description,color"]
            elif tool == "milestone_list":
                argv = ["api", f"repos/{args['repo']}/milestones?state={args.get('state', 'open')}&per_page=100"]
            elif tool == "issue_type_list":
                argv = ["api", "graphql", f"--raw-field=query={ISSUE_TYPES_QUERY}", f"--raw-field=owner={args['owner']}"]
            elif tool == "project_list":
                argv = ["project", "list", f"--owner={args['owner']}", f"--limit={args.get('limit', 100)}", "--format=json"]
                if args.get("closed"): argv.append("--closed")
            elif tool == "project_view":
                argv = ["project", "view", str(args["number"]), f"--owner={args['owner']}", "--format=json"]
            elif tool == "project_field_list":
                argv = ["project", "field-list", str(args["number"]), f"--owner={args['owner']}", f"--limit={args.get('limit', 100)}", "--format=json"]
            elif tool == "project_item_list":
                argv = ["project", "item-list", str(args["number"]), f"--owner={args['owner']}", f"--limit={args.get('limit', 100)}", "--format=json"]
                if "query" in args: argv.append(f"--query={args['query']}")
            elif tool == "issue_create":
                argv = ["issue", "create", f"--repo={args['repo']}", f"--title={args['title']}", "--body-file=-"]
                stdin = args["body"]
                for key, flag in (("labels", "label"), ("assignees", "assignee"), ("projects", "project")):
                    if key in args: argv.append(f"--{flag}={','.join(args[key])}")
                for key in ("milestone", "type", "parent"):
                    if key in args: argv.append(f"--{key}={args[key]}")
            elif tool == "issue_edit":
                argv = ["issue", "edit", str(args["number"]), f"--repo={args['repo']}"]
                if "title" in args: argv.append(f"--title={args['title']}")
                if "body" in args:
                    argv.append("--body-file=-")
                    stdin = args["body"]
                for key, flag in (("addLabels", "add-label"), ("removeLabels", "remove-label"), ("addAssignees", "add-assignee"), ("removeAssignees", "remove-assignee"), ("addProjects", "add-project"), ("addSubIssues", "add-sub-issue")):
                    if key in args: argv.append(f"--{flag}={','.join(str(v) for v in args[key])}")
                for key in ("parent", "milestone", "type"):
                    if key in args: argv.append(f"--{key}={args[key]}")
            elif tool == "issue_close":
                argv = ["issue", "close", str(args["number"]), f"--repo={args['repo']}"]
                if "reason" in args: argv.append(f"--reason={args['reason']}")
                if "comment" in args: argv.append(f"--comment={args['comment']}")
            elif tool == "issue_reopen":
                argv = ["issue", "reopen", str(args["number"]), f"--repo={args['repo']}"]
            elif tool == "issue_comment":
                argv = ["issue", "comment", str(args["number"]), f"--repo={args['repo']}", "--body-file=-"]
                stdin = args["body"]
            elif tool == "issue_comment_edit":
                argv = ["issue", "comment", str(args["number"]), f"--repo={args['repo']}", "--edit-last", "--body-file=-"]
                stdin = args["body"]
            elif tool == "project_item_add":
                argv = ["project", "item-add", str(args["number"]), f"--owner={args['owner']}", f"--url={args['url']}", "--format=json"]
            elif tool == "pr_list":
                argv = ["pr", "list", f"--repo={args['repo']}", f"--state={args.get('state', 'open')}", f"--limit={args.get('limit', 30)}", f"--json={PR_LIST_FIELDS}"]
                if "head" in args: argv.append(f"--head={args['head']}")
            elif tool in {"pr_view", "pr_wait"}:
                argv = ["pr", "view", str(args["number"]), f"--repo={args['repo']}", f"--json={PR_VIEW_FIELDS if tool == 'pr_view' else PR_WAIT_FIELDS}"]
            elif tool == "pr_diff":
                argv = ["pr", "diff", str(args["number"]), f"--repo={args['repo']}", "--color=never"]
            elif tool == "pr_compare":
                argv = ["api", f"repos/{args['repo']}/compare/{args['base']}...{args['head']}", f"--jq={PR_COMPARE_JQ}"]
            elif tool == "pr_checks":
                argv = ["pr", "checks", str(args["number"]), f"--repo={args['repo']}", f"--json={PR_CHECK_FIELDS}"]
            elif tool == "pr_threads":
                owner, name = REPO.fullmatch(args["repo"]).groups()
                argv = ["api", "graphql", f"--raw-field=query={PR_THREADS_QUERY}", f"--raw-field=owner={owner}", f"--raw-field=name={name}", f"--field=number={args['number']}"]
            elif tool == "run_view":
                argv = ["run", "view", str(args["run"]), f"--repo={args['repo']}", f"--json={RUN_VIEW_FIELDS}"]
            elif tool == "job_log":
                argv = ["run", "view", f"--job={args['job']}", f"--repo={args['repo']}", "--log-failed" if args.get("failedOnly", True) else "--log"]
            elif tool == "pr_review":
                argv = ["api", f"repos/{args['repo']}/pulls/{args['number']}/reviews", "--method=POST", "--input=-", f"--jq={PR_REVIEW_JQ}"]
                comments = [{"path": c["path"], "line": c["line"], "side": c.get("side", "RIGHT"), "body": c["body"]} for c in args.get("comments", [])]
                stdin = json.dumps({"commit_id": args["commitId"], "event": args.get("event", "COMMENT"), "body": args["body"], "comments": comments})
            elif tool == "pr_create":
                argv = ["pr", "create", f"--repo={args['repo']}", f"--base={args['base']}", f"--head={args['head']}", f"--title={args['title']}", "--body-file=-"]
                stdin = args["body"]
                if args.get("draft"): argv.append("--draft")
            elif tool == "stack_link":
                # URLs, unlike bare numbers, are never reinterpreted as branch names to push.
                argv = ["link", "--", *(f"https://github.com/{args['repo']}/pull/{n}" for n in args["pulls"])]
            elif tool == "repo_tree":
                paths = '.tree[]|select(.type=="blob")|.path'
                if "prefix" in args: paths += f"|select(startswith({json.dumps(args['prefix'])}))"
                argv = ["api", f"repos/{args['repo']}/git/trees/{args['ref']}?recursive=1", f"--jq={{truncated,paths:[{paths}]}}"]
            elif tool == "repo_file":
                argv = ["api", f"repos/{args['repo']}/contents/{quote(args['path'], safe='/')}?ref={args['ref']}", "--header=Accept: application/vnd.github.raw+json"]
            elif tool == "code_search":
                argv = ["search", "code", f"--repo={args['repo']}", f"--limit={args.get('limit', 30)}", f"--json={CODE_SEARCH_FIELDS}", "--", args["query"]]
            elif tool == "branch_rules":
                argv = ["api", f"repos/{args['repo']}/rules/branches/{args['branch']}?per_page=100"]
            elif tool == "pr_template":
                owner, name = REPO.fullmatch(args["repo"]).groups()
                argv = ["api", "graphql", f"--raw-field=query={PR_TEMPLATES_QUERY}", f"--raw-field=owner={owner}", f"--raw-field=name={name}", f"--jq={PR_TEMPLATES_JQ}"]
            else:
                argv = ["project", "item-edit", str(args["number"]), f"--owner={args['owner']}", f"--url={args['url']}", f"--field={args['field']}"]
                if "value" in args: argv.append(f"--value={args['value']}")
                elif "text" in args: argv.append(f"--text={args['text']}")
                elif "numberValue" in args: argv.append(f"--number={args['numberValue']!r}")
                elif "date" in args: argv.append(f"--date={args['date']}")
                elif "iterationId" in args: argv.append(f"--iteration-id={args['iterationId']}")
                else: argv.append("--clear")
                argv.append("--format=json")
            return argv, stdin

        @staticmethod
        def envelope(tool, status="ok", argv=(), exit_code=None, duration=0, out=None, err=None, parsed=False, data=None, error=None):
            blank = {"text": "", "capturedBytes": 0, "discardedBytes": 0, "truncated": False, "encodingValid": True}
            return {"schemaVersion": 1, "tool": tool, "status": status, "argv": list(argv), "exitCode": exit_code, "durationMs": duration, "stdout": out or blank, "stderr": err or blank, "jsonParsed": parsed, "data": data, "error": error}

        @staticmethod
        async def _drain(stream, tail=False):
            data = bytearray()
            discarded = 0
            while True:
                chunk = await stream.read(8192)
                if not chunk:
                    break
                if tail:
                    data.extend(chunk)
                    if len(data) > 2 * LIMIT:
                        discarded += len(data) - LIMIT
                        del data[:-LIMIT]
                    continue
                room = max(0, LIMIT - len(data))
                data.extend(chunk[:room])
                discarded += max(0, len(chunk) - room)
            if tail and len(data) > LIMIT:
                discarded += len(data) - LIMIT
                del data[:-LIMIT]
            if tail and discarded:
                skip = 0
                while skip < min(3, len(data)) and data[skip] & 0xC0 == 0x80:
                    skip += 1
                discarded += skip
                del data[:skip]
            raw = bytes(data)
            try:
                text = raw.decode("utf-8")
                valid = True
            except UnicodeDecodeError:
                text = raw.decode("utf-8", "replace")
                valid = False
            return {"text": text, "capturedBytes": len(data), "discardedBytes": discarded, "truncated": discarded > 0, "encodingValid": valid}

        @staticmethod
        async def _feed(stream, payload):
            try:
                if payload:
                    stream.write(payload)
                    await stream.drain()
            except (BrokenPipeError, ConnectionResetError):
                pass
            finally:
                stream.close()

        @staticmethod
        async def _stop(process, tasks):
            for sig in (signal.SIGTERM, signal.SIGKILL):
                try:
                    os.killpg(process.pid, sig)
                except ProcessLookupError:
                    pass
                try:
                    await asyncio.wait_for(asyncio.shield(process.wait()), CLEANUP)
                    break
                except asyncio.TimeoutError:
                    continue
            done = asyncio.gather(*tasks, return_exceptions=True)
            try:
                await asyncio.wait_for(asyncio.shield(done), CLEANUP)
            except asyncio.TimeoutError:
                for task in tasks:
                    task.cancel()
                await asyncio.gather(*tasks, return_exceptions=True)

        def environment(self, temp, repo=None):
            env = {key: os.environ[key] for key in INHERITED_ENV if key in os.environ}
            if repo is not None:
                env["GH_REPO"] = repo
            env.update({"PATH": os.pathsep.join((os.path.dirname(self.gh), os.path.dirname(self.git))), "LANG": "C.UTF-8", "LC_ALL": "C.UTF-8", "TMPDIR": temp, "GH_HOST": "github.com", "GH_PROMPT_DISABLED": "1", "GH_NO_UPDATE_NOTIFIER": "1", "GH_NO_EXTENSION_UPDATE_NOTIFIER": "1", "GH_SPINNER_DISABLED": "1", "NO_COLOR": "1", "GIT_TERMINAL_PROMPT": "0", "SSL_CERT_FILE": "__CACERT__"})
            return env

        async def execute(self, tool, args):
            started = time.monotonic()
            invalid = self.validate(tool, args)
            if invalid:
                return self.envelope(tool, invalid, duration=int((time.monotonic() - started) * 1000), error={"message": invalid})
            timeout = args.get("timeoutSeconds", DEFAULT_TIMEOUT)
            if tool == "pr_inbox":
                return await self.inbox(timeout, started)
            argv, stdin = self.command(tool, args)
            if tool == "pr_wait":
                return await self.wait(args, argv, timeout, started)
            if tool == "pr_create":
                rejected = await self.check_template(args, timeout, started)
                if rejected:
                    return rejected
            result = await self.run(tool, argv, stdin, timeout, started, args.get("repo") if tool in STACK_TOOLS else None)
            if tool in TAIL_OUTPUT and result["status"] == "ok":
                result["stdout"] = self.last_lines(result["stdout"], args.get("lines", DEFAULT_LOG_LINES))
            return result

        @staticmethod
        def missing_headings(template, body):
            present = {line.strip() for line in body.splitlines()}
            return [line.strip() for line in template.splitlines() if HEADING.match(line.strip()) and line.strip() not in present]

        async def check_template(self, args, timeout, started):
            argv, _ = self.command("pr_template", args)
            result = await self.run("pr_template", argv, None, timeout, started)
            if result["status"] != "ok":
                return {**result, "tool": "pr_create"}
            templates = result["data"]
            if not isinstance(templates, list) or any(not isinstance(t, dict) or not isinstance(t.get("body"), str) for t in templates):
                return {**result, "tool": "pr_create", "status": "invalid_output", "error": {"message": "invalid_output"}}
            checked = [{"filename": t.get("filename"), "body": t["body"], "missingHeadings": self.missing_headings(t["body"], args["body"])} for t in templates]
            if not checked or any(not t["missingHeadings"] for t in checked):
                return None
            message = "body must keep every heading of one pull request template; fill its sections and retry"
            return self.envelope("pr_create", "template_mismatch", result["argv"], result["exitCode"], result["durationMs"], parsed=True, data={"templates": checked}, error={"message": message})

        @staticmethod
        def last_lines(out, count):
            lines = out["text"].splitlines()
            if len(lines) <= count:
                return out
            kept = "\n".join(lines[-count:])
            size = len(kept.encode("utf-8"))
            return {**out, "text": kept, "capturedBytes": size, "discardedBytes": out["discardedBytes"] + out["capturedBytes"] - size, "truncated": True}

        @staticmethod
        def inbox_pull(node):
            commit = node["commits"]["nodes"][0]["commit"]
            return {
                **{key: value for key, value in node.items() if key != "commits"},
                "author": (node["author"] or {}).get("login"),
                "repository": node["repository"]["nameWithOwner"],
                "labels": [label["name"] for label in node["labels"]["nodes"]],
                "lastCommitAt": commit["committedDate"],
                "ciState": (commit["statusCheckRollup"] or {}).get("state"),
            }

        async def inbox(self, timeout, started):
            deadline = started + timeout
            pulls = {}
            truncated = False
            for owner in sorted(self.owners):
                argv = ["api", "graphql", f"--raw-field=query={PR_INBOX_QUERY}", f"--raw-field=search=is:pr is:open archived:false review-requested:@me user:{owner}"]
                cursor = []
                for _ in range(PR_INBOX_MAX_PAGES):
                    result = await self.run("pr_inbox", argv + cursor, None, max(0, deadline - time.monotonic()), started)
                    if result["status"] != "ok":
                        return result
                    try:
                        data = result["data"]["data"]
                        viewer = data["viewer"]["login"]
                        page = data["search"]["pageInfo"]
                        more = page["hasNextPage"]
                        cursor = [f"--raw-field=after={page['endCursor']}"]
                        pulls.update((node["url"], self.inbox_pull(node)) for node in data["search"]["nodes"])
                    except (AttributeError, IndexError, KeyError, TypeError):
                        return {**result, "status": "invalid_output", "error": {"message": "invalid_output"}}
                    if not more:
                        break
                truncated = truncated or more
            data = {"viewer": viewer, "truncated": truncated, "pulls": [pulls[url] for url in sorted(pulls)]}
            return self.envelope("pr_inbox", argv=result["argv"], exit_code=result["exitCode"], duration=result["durationMs"], parsed=True, data=data)

        async def wait(self, args, argv, timeout, started):
            deadline = started + args.get("waitSeconds", DEFAULT_WAIT)
            polls = 0
            while True:
                result = await self.run("pr_wait", argv, None, timeout, started)
                polls += 1
                if result["status"] != "ok":
                    return result
                pr = result["data"]
                if not isinstance(pr, dict):
                    return {**result, "status": "invalid_output", "error": {"message": "invalid_output"}}
                changed = pr.get("state") != "OPEN" or not str(pr.get("headRefOid", "")).startswith(args["sinceHead"])
                remaining = deadline - time.monotonic()
                if changed or remaining <= 0:
                    return {**result, "data": {**pr, "changed": changed, "polls": polls}}
                await asyncio.sleep(min(POLL_SECONDS, remaining))

        async def run(self, tool, argv, stdin, timeout, started, repo=None):
            elapsed = lambda: int((time.monotonic() - started) * 1000)
            program = self.gh_stack if tool in STACK_TOOLS else self.gh
            async with self.lock:
                process = None
                tasks = []
                temp = tempfile.mkdtemp(prefix="gh-mcp-")
                try:
                    process = await asyncio.create_subprocess_exec(program, *argv, cwd=temp, env=self.environment(temp, repo), stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE, start_new_session=True)
                    tasks = [asyncio.create_task(self._drain(process.stdout, tool in TAIL_OUTPUT)), asyncio.create_task(self._drain(process.stderr)), asyncio.create_task(self._feed(process.stdin, (stdin or "").encode("utf-8")))]
                    status = "ok"
                    try:
                        await asyncio.wait_for(asyncio.shield(process.wait()), timeout)
                    except asyncio.TimeoutError:
                        status = "timeout"
                    except asyncio.CancelledError:
                        await asyncio.shield(self._stop(process, tasks))
                        raise
                    await self._stop(process, tasks)
                    blank = {"text": "", "capturedBytes": 0, "discardedBytes": 0, "truncated": False, "encodingValid": True}
                    out, err = [task.result() if task.done() and not task.cancelled() and task.exception() is None else blank for task in tasks[:2]]
                    code = process.returncode
                    if status == "ok" and code not in OK_EXIT.get(tool, (0,)): status = "execution_error"
                    elif status == "ok" and ((out["truncated"] and tool not in TAIL_OUTPUT) or err["truncated"]): status = "truncated"
                    elif status == "ok" and (not out["encodingValid"] or not err["encodingValid"]): status = "invalid_output"
                    data = None
                    parsed = False
                    if status == "ok" and tool in URL_OUTPUT:
                        urls = [line for line in out["text"].splitlines() if line.startswith("https://github.com/")]
                        data = {"url": urls[-1]} if urls else None
                    elif status == "ok" and tool not in NO_DATA:
                        try:
                            data = json.loads(out["text"])
                            parsed = True
                        except json.JSONDecodeError:
                            status = "invalid_output"
                    return self.envelope(tool, status, [program, *argv], code, elapsed(), out, err, parsed, data, None if status == "ok" else {"message": status})
                except asyncio.CancelledError:
                    raise
                except Exception as exc:
                    if process is not None:
                        await self._stop(process, tasks)
                    return self.envelope(tool, "execution_error", duration=elapsed(), error={"message": str(exc)})
                finally:
                    shutil.rmtree(temp, ignore_errors=True)


    async def heartbeat(session, tool):
        started = time.monotonic()
        while True:
            await anyio.sleep(HEARTBEAT)
            elapsed = int(time.monotonic() - started)
            await session.report_progress(elapsed, message=f"{tool} running for {elapsed}s")


    def make_server(app):
        async def list_tools(ctx, params):
            return ListToolsResult(tools=[Tool(name=name, description=SPECS[name][0], input_schema=app.schema(name)) for name in TOOLS])

        async def call_tool(ctx, params):
            if params.name not in TOOLS:
                result = app.envelope(params.name, status="invalid_arguments", error={"message": "unknown tool"})
            else:
                async with anyio.create_task_group() as tg:
                    tg.start_soon(heartbeat, ctx.session, params.name)
                    result = await app.execute(params.name, params.arguments or {})
                    tg.cancel_scope.cancel()
            return CallToolResult(content=[TextContent(type="text", text=json.dumps(result, separators=(",", ":")))], is_error=result["status"] != "ok")

        return Server("gh-mcp", on_list_tools=list_tools, on_call_tool=call_tool)


    async def main(config, gh, gh_stack, git):
        app = GhMcp(config, gh, gh_stack, git)
        server = make_server(app)
        async with stdio_server() as streams:
            await server.run(streams[0], streams[1], server.create_initialization_options())


    def cli():
        parser = argparse.ArgumentParser()
        parser.add_argument("--config", required=True)
        ns = parser.parse_args()
        with open(ns.config, encoding="utf-8") as f: config = json.load(f)
        if set(config) != {"owners"} or not isinstance(config["owners"], list) or not config["owners"] or any(not isinstance(x, str) or not OWNER.fullmatch(x) for x in config["owners"]) or len({x.lower() for x in config["owners"]}) != len(config["owners"]):
            raise SystemExit("invalid config")
        asyncio.run(main(config, "__PACKAGED_GH__", "__PACKAGED_GH_STACK__", "__PACKAGED_GIT__"))


    if __name__ == "__main__": cli()
    '';
  };
in
python3Packages.buildPythonApplication {
  pname = "gh-mcp";
  version = "0.1.0";
  pyproject = false;
  src = serverSource;
  propagatedBuildInputs = [ python3Packages.mcp ];
  dontUnpack = false;
  installPhase = ''
    install -Dm755 server.py $out/libexec/gh-mcp/server.py
    substituteInPlace $out/libexec/gh-mcp/server.py \
      --replace-fail '"__PACKAGED_GH__"' '"${gh}/bin/gh"' \
      --replace-fail '"__PACKAGED_GH_STACK__"' '"${gh-stack}/bin/gh-stack"' \
      --replace-fail '"__PACKAGED_GIT__"' '"${git}/bin/git"' \
      --replace-fail '"__CACERT__"' '"${cacert}/etc/ssl/certs/ca-bundle.crt"'
    makeWrapper ${python.interpreter} $out/bin/gh-mcp \
      --add-flags "$out/libexec/gh-mcp/server.py"
  '';
  nativeBuildInputs = [ makeWrapper ];
  meta.mainProgram = "gh-mcp";
}
