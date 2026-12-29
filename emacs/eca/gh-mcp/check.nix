{ runCommand, writeText, writeTextFile, python3Packages, gh-mcp, gh, gh-stack, git, cacert }:
let
  python = python3Packages.python.withPackages (ps: [ ps.mcp ]);
  fakeGhText = ''
    import json
    import os
    import signal
    import sys
    import time
    from pathlib import Path


    def main():
        home = Path(os.environ["HOME"])
        config_path = home / ".gh-mcp-test.json"
        config = json.loads(config_path.read_text()) if config_path.is_file() else {}
        stdin = sys.stdin.read()
        item = {"program": Path(sys.argv[0]).name, "argv": sys.argv[1:], "cwd": os.getcwd(), "environment": dict(sorted(os.environ.items())), "stdin": stdin}
        with (home / ".gh-mcp-invocations.jsonl").open("a", encoding="utf-8") as stream:
            stream.write(json.dumps(item, sort_keys=True) + "\n")
        mode = config.get("mode", "json")
        if mode == "wait":
            signal.signal(signal.SIGTERM, signal.SIG_IGN)
            time.sleep(float(config.get("seconds", 120)))
        elif mode == "nonzero":
            print("failure", file=sys.stderr)
            return 4
        elif mode == "text":
            print(config.get("text", "not json"))
        elif mode == "flood":
            sys.stdout.write("x" * 300000)
        elif mode == "lines":
            sys.stdout.write("".join(f"{config.get('prefix', 'line')} {i}\n" for i in range(config["count"])))
        elif mode == "sequence":
            calls = len((home / ".gh-mcp-invocations.jsonl").read_text().splitlines())
            results = config["results"]
            result = results[min(calls, len(results)) - 1]
            if isinstance(result, dict) and "exit" in result:
                print(result.get("stderr", ""), file=sys.stderr)
                return result["exit"]
            if isinstance(result, str):
                print(result)
            else:
                json.dump(result, sys.stdout)
        else:
            json.dump(config.get("result", {"ok": True}), sys.stdout)
            return config.get("exit", 0)
        return 0


    if __name__ == "__main__":
        raise SystemExit(main())
  '';
  fakeGhSource = writeText "fake_gh.py" fakeGhText;
  fakeGh = writeTextFile {
    name = "gh-mcp-test-gh";
    destination = "/bin/gh";
    executable = true;
    text = "#!${python.interpreter}\n${fakeGhText}";
  };
  testServerSource = writeText "test_server.py" ''
    import asyncio
    import json
    import os
    import stat
    import sys
    import tempfile
    import unittest
    from pathlib import Path

    sys.path.insert(0, str(Path(__file__).parents[1]))
    import server
    from server import SPECS, TOOLS, GhMcp

    EXPECTED_ENV = {"HOME", "GH_TOKEN", "PATH", "LANG", "LC_ALL", "TMPDIR", "GH_HOST", "GH_PROMPT_DISABLED", "GH_NO_UPDATE_NOTIFIER", "GH_NO_EXTENSION_UPDATE_NOTIFIER", "GH_SPINNER_DISABLED", "NO_COLOR", "GIT_TERMINAL_PROMPT", "SSL_CERT_FILE"}
    URL = "https://github.com/acme/app/issues/7"


    class ServerTests(unittest.IsolatedAsyncioTestCase):
        async def asyncSetUp(self):
            self.d = tempfile.TemporaryDirectory()
            self.home = Path(self.d.name)
            self.saved = dict(os.environ)
            os.environ.clear()
            os.environ.update({"HOME": str(self.home), "GH_TOKEN": "test-token", "UNRELATED_SECRET": "leak", "GH_HOST": "evil.example"})
            self.fake = self.home / "bin" / "gh"
            self.fake.parent.mkdir()
            self.fake.write_text(f"#!{sys.executable}\n" + Path(__file__).with_name("fake_gh.py").read_text())
            self.fake.chmod(self.fake.stat().st_mode | stat.S_IXUSR)
            self.fakeStack = self.home / "stack" / "gh-stack"
            self.fakeStack.parent.mkdir()
            self.fakeStack.write_text(self.fake.read_text())
            self.fakeStack.chmod(self.fake.stat().st_mode)
            self.git = self.home / "git" / "bin" / "git"
            self.app = GhMcp({"owners": ["acme", "Team-X"]}, str(self.fake), str(self.fakeStack), str(self.git))

        async def asyncTearDown(self):
            os.environ.clear()
            os.environ.update(self.saved)
            self.d.cleanup()

        def config(self, value):
            (self.home / ".gh-mcp-test.json").write_text(json.dumps(value))

        def sequence(self, results):
            (self.home / ".gh-mcp-invocations.jsonl").unlink(missing_ok=True)
            self.config({"mode": "sequence", "results": results})

        def records(self):
            path = self.home / ".gh-mcp-invocations.jsonl"
            return [json.loads(line) for line in path.read_text().splitlines()] if path.exists() else []

        async def test_exact_invocations_stdin_and_environment(self):
            cases = [
                ("issue_list", {"repo": "acme/app", "labels": ["bug", "help wanted"], "milestone": "Sprint 3", "search": "no:assignee", "state": "all", "limit": 5},
                 ["issue", "list", "--repo=acme/app", "--state=all", "--limit=5", "--json=number,title,state,labels,assignees,milestone,url,updatedAt", "--label=bug", "--label=help wanted", "--milestone=Sprint 3", "--search=no:assignee"], ""),
                ("issue_view", {"repo": "acme/app", "number": 7},
                 ["issue", "view", "7", "--repo=acme/app", "--json=number,title,body,state,stateReason,labels,assignees,milestone,issueType,parent,subIssues,subIssuesSummary,projectItems,url"], ""),
                ("label_list", {"repo": "acme/app"}, ["label", "list", "--repo=acme/app", "--limit=100", "--json=name,description,color"], ""),
                ("milestone_list", {"repo": "acme/app", "state": "closed"}, ["api", "repos/acme/app/milestones?state=closed&per_page=100"], ""),
                ("project_list", {"owner": "team-x", "closed": True}, ["project", "list", "--owner=team-x", "--limit=100", "--format=json", "--closed"], ""),
                ("project_view", {"owner": "acme", "number": 3}, ["project", "view", "3", "--owner=acme", "--format=json"], ""),
                ("project_field_list", {"owner": "acme", "number": 3}, ["project", "field-list", "3", "--owner=acme", "--limit=100", "--format=json"], ""),
                ("project_item_list", {"owner": "acme", "number": 3, "query": "-status:Done", "limit": 50}, ["project", "item-list", "3", "--owner=acme", "--limit=50", "--format=json", "--query=-status:Done"], ""),
                ("project_item_add", {"owner": "acme", "number": 3, "url": URL}, ["project", "item-add", "3", "--owner=acme", "--url=" + URL, "--format=json"], ""),
                ("project_item_edit", {"owner": "acme", "number": 3, "url": URL, "field": "Status", "value": "In Progress"}, ["project", "item-edit", "3", "--owner=acme", "--url=" + URL, "--field=Status", "--value=In Progress", "--format=json"], ""),
                ("project_item_edit", {"owner": "acme", "number": 3, "url": URL, "field": "Estimate", "numberValue": 2.5}, ["project", "item-edit", "3", "--owner=acme", "--url=" + URL, "--field=Estimate", "--number=2.5", "--format=json"], ""),
                ("project_item_edit", {"owner": "acme", "number": 3, "url": URL, "field": "Sprint", "iterationId": "cfc16e4d"}, ["project", "item-edit", "3", "--owner=acme", "--url=" + URL, "--field=Sprint", "--iteration-id=cfc16e4d", "--format=json"], ""),
                ("project_item_edit", {"owner": "acme", "number": 3, "url": URL, "field": "Due", "clear": True}, ["project", "item-edit", "3", "--owner=acme", "--url=" + URL, "--field=Due", "--clear", "--format=json"], ""),
            ]
            for tool, args, argv, stdin in cases:
                result = await self.app.execute(tool, args)
                self.assertEqual(result["status"], "ok", tool)
                self.assertTrue(result["jsonParsed"], tool)
                record = self.records()[-1]
                self.assertEqual(record["argv"], argv, tool)
                self.assertEqual(record["stdin"], stdin, tool)
                self.assertEqual(set(record["environment"]) - {"PYTHONNOUSERSITE"}, EXPECTED_ENV)
                self.assertEqual(record["environment"]["GH_HOST"], "github.com")
                self.assertEqual(record["environment"]["SSL_CERT_FILE"], "__CACERT__")
                self.assertFalse(Path(record["cwd"]).exists())

        async def test_issue_types_query_is_fixed(self):
            self.assertEqual((await self.app.execute("issue_type_list", {"owner": "acme"}))["status"], "ok")
            argv = self.records()[-1]["argv"]
            self.assertEqual(argv[:2], ["api", "graphql"])
            self.assertTrue(argv[2].startswith("--raw-field=query=query($owner:String!){organization(login:$owner){issueTypes"))
            self.assertEqual(argv[3], "--raw-field=owner=acme")

        async def test_writes_bind_values_and_send_bodies_on_stdin(self):
            self.config({"mode": "text", "text": "Creating issue\nhttps://github.com/acme/app/issues/8"})
            result = await self.app.execute("issue_create", {"repo": "acme/app", "title": "--help", "body": "Line one\n- [ ] item", "labels": ["epic"], "assignees": ["@me", "bob"], "milestone": "Sprint 3", "type": "Epic", "parent": 5, "projects": ["Roadmap"]})
            self.assertEqual(result["status"], "ok")
            self.assertEqual(result["data"], {"url": "https://github.com/acme/app/issues/8"})
            record = self.records()[-1]
            self.assertEqual(record["argv"], ["issue", "create", "--repo=acme/app", "--title=--help", "--body-file=-", "--label=epic", "--assignee=@me,bob", "--project=Roadmap", "--milestone=Sprint 3", "--type=Epic", "--parent=5"])
            self.assertEqual(record["stdin"], "Line one\n- [ ] item")
            self.config({"mode": "text", "text": "https://github.com/acme/app/issues/7"})
            await self.app.execute("issue_edit", {"repo": "acme/app", "number": 7, "body": "new", "addLabels": ["a", "b"], "removeLabels": ["c"], "addAssignees": ["x"], "removeAssignees": ["y"], "addProjects": ["Roadmap"], "addSubIssues": [8, 9], "parent": 2, "milestone": "M", "type": "Task", "title": "T"})
            record = self.records()[-1]
            self.assertEqual(record["argv"], ["issue", "edit", "7", "--repo=acme/app", "--title=T", "--body-file=-", "--add-label=a,b", "--remove-label=c", "--add-assignee=x", "--remove-assignee=y", "--add-project=Roadmap", "--add-sub-issue=8,9", "--parent=2", "--milestone=M", "--type=Task"])
            self.assertEqual(record["stdin"], "new")
            await self.app.execute("issue_comment", {"repo": "acme/app", "number": 7, "body": "Moved to sprint 4"})
            self.assertEqual(self.records()[-1]["argv"], ["issue", "comment", "7", "--repo=acme/app", "--body-file=-"])
            self.assertEqual(self.records()[-1]["stdin"], "Moved to sprint 4")
            self.config({"mode": "text", "text": "https://github.com/acme/app/issues/7#issuecomment-1"})
            edited = await self.app.execute("issue_comment_edit", {"repo": "acme/app", "number": 7, "body": "Flyttet til sprint 4"})
            self.assertEqual(edited["data"], {"url": "https://github.com/acme/app/issues/7#issuecomment-1"})
            self.assertEqual(self.records()[-1]["argv"], ["issue", "comment", "7", "--repo=acme/app", "--edit-last", "--body-file=-"])
            self.assertEqual(self.records()[-1]["stdin"], "Flyttet til sprint 4")
            self.config({"mode": "text", "text": ""})
            close = await self.app.execute("issue_close", {"repo": "acme/app", "number": 7, "reason": "not planned", "comment": "Dropped"})
            self.assertEqual(close["status"], "ok")
            self.assertEqual(self.records()[-1]["argv"], ["issue", "close", "7", "--repo=acme/app", "--reason=not planned", "--comment=Dropped"])
            await self.app.execute("issue_reopen", {"repo": "acme/app", "number": 7})
            self.assertEqual(self.records()[-1]["argv"], ["issue", "reopen", "7", "--repo=acme/app"])

        async def test_pull_request_reads(self):
            cases = [
                ("pr_list", {"repo": "acme/app", "head": "feat/x", "state": "all", "limit": 5},
                 ["pr", "list", "--repo=acme/app", "--state=all", "--limit=5", "--json=number,title,state,isDraft,author,headRefName,headRefOid,baseRefName,url", "--head=feat/x"]),
                ("pr_list", {"repo": "acme/app"},
                 ["pr", "list", "--repo=acme/app", "--state=open", "--limit=30", "--json=number,title,state,isDraft,author,headRefName,headRefOid,baseRefName,url"]),
                ("pr_view", {"repo": "acme/app", "number": 4},
                 ["pr", "view", "4", "--repo=acme/app", "--json=number,title,body,state,isDraft,author,headRefName,headRefOid,baseRefName,baseRefOid,mergeStateStatus,reviewDecision,changedFiles,additions,deletions,url"]),
                ("pr_compare", {"repo": "acme/app", "base": "abc1234", "head": "def5678"},
                 ["api", "repos/acme/app/compare/abc1234...def5678", "--jq=" + server.PR_COMPARE_JQ]),
                ("pr_checks", {"repo": "acme/app", "number": 4},
                 ["pr", "checks", "4", "--repo=acme/app", "--json=name,state,bucket,link,workflow,completedAt"]),
                ("pr_threads", {"repo": "acme/app", "number": 4},
                 ["api", "graphql", "--raw-field=query=" + server.PR_THREADS_QUERY, "--raw-field=owner=acme", "--raw-field=name=app", "--field=number=4"]),
                ("run_view", {"repo": "acme/app", "run": 52003311223},
                 ["run", "view", "52003311223", "--repo=acme/app", "--json=" + server.RUN_VIEW_FIELDS]),
                ("repo_tree", {"repo": "acme/app", "ref": "abc1234"},
                 ["api", "repos/acme/app/git/trees/abc1234?recursive=1", '--jq={truncated,paths:[.tree[]|select(.type=="blob")|.path]}']),
                ("repo_tree", {"repo": "acme/app", "ref": "abc1234", "prefix": "src/\"x"},
                 ["api", "repos/acme/app/git/trees/abc1234?recursive=1", '--jq={truncated,paths:[.tree[]|select(.type=="blob")|.path|select(startswith("src/\\"x"))]}']),
                ("code_search", {"repo": "acme/app", "query": "-fooBar language:scala", "limit": 10},
                 ["search", "code", "--repo=acme/app", "--limit=10", "--json=path,sha,textMatches,url", "--", "-fooBar language:scala"]),
            ]
            for tool, args, argv in cases:
                result = await self.app.execute(tool, args)
                self.assertEqual(result["status"], "ok", tool)
                self.assertTrue(result["jsonParsed"], tool)
                self.assertEqual(self.records()[-1]["argv"], argv, tool)
                self.assertEqual(self.records()[-1]["stdin"], "", tool)
            self.config({"mode": "text", "text": "diff --git a/x b/x"})
            diff = await self.app.execute("pr_diff", {"repo": "acme/app", "number": 4})
            self.assertEqual(diff["status"], "ok")
            self.assertIsNone(diff["data"])
            self.assertIn("diff --git a/x b/x", diff["stdout"]["text"])
            self.assertEqual(self.records()[-1]["argv"], ["pr", "diff", "4", "--repo=acme/app", "--color=never"])
            self.config({"mode": "text", "text": "object Main"})
            source = await self.app.execute("repo_file", {"repo": "acme/app", "ref": "a" * 40, "path": "src/My File#1?.scala"})
            self.assertEqual(source["status"], "ok")
            self.assertIsNone(source["data"])
            self.assertIn("object Main", source["stdout"]["text"])
            self.assertEqual(self.records()[-1]["argv"], ["api", "repos/acme/app/contents/src/My%20File%231%3F.scala?ref=" + "a" * 40, "--header=Accept: application/vnd.github.raw+json"])

        @staticmethod
        def inbox_node(number, **extra):
            return {"number": number, "url": f"https://github.com/acme/app/pull/{number}", "author": {"login": "bob"}, "repository": {"nameWithOwner": "acme/app"}, "labels": {"nodes": [{"name": "bug"}]}, "commits": {"nodes": [{"commit": {"committedDate": "2026-01-02T00:00:00Z", "statusCheckRollup": {"state": "SUCCESS"}}}]}, **extra}

        @staticmethod
        def inbox_page(*nodes, cursor=None):
            return {"data": {"viewer": {"login": "me"}, "search": {"pageInfo": {"hasNextPage": cursor is not None, "endCursor": cursor}, "nodes": list(nodes)}}}

        async def test_pr_inbox_searches_only_configured_owners_one_page_per_request(self):
            self.sequence([self.inbox_page(cursor="abc=="), self.inbox_page()])
            result = await self.app.execute("pr_inbox", {})
            self.assertEqual(result["status"], "ok", result)
            self.assertEqual(result["data"], {"viewer": "me", "truncated": False, "pulls": []})
            requested = "--raw-field=search=is:pr is:open archived:false review-requested:@me user:"
            base = ["api", "graphql", "--raw-field=query=" + server.PR_INBOX_QUERY]
            self.assertEqual([r["argv"] for r in self.records()], [
                [*base, requested + "acme"],
                [*base, requested + "acme", "--raw-field=after=abc=="],
                [*base, requested + "team-x"],
            ])
            self.assertEqual(server.PR_INBOX_QUERY.count("{"), server.PR_INBOX_QUERY.count("}"))
            self.assertIn("search(type:ISSUE,first:25,query:$search,after:$after)", server.PR_INBOX_QUERY)

        async def test_pr_inbox_merges_pages_and_flags_truncation(self):
            bare = self.inbox_node(2, author=None, labels={"nodes": []}, commits={"nodes": [{"commit": {"committedDate": "2026-01-02T00:00:00Z", "statusCheckRollup": None}}]})
            self.sequence([self.inbox_page(bare, cursor="a"), self.inbox_page(self.inbox_node(1)), self.inbox_page(self.inbox_node(1))])
            merged = await self.app.execute("pr_inbox", {})
            self.assertEqual(merged["data"], {"viewer": "me", "truncated": False, "pulls": [
                {"number": 1, "url": "https://github.com/acme/app/pull/1", "author": "bob", "repository": "acme/app", "labels": ["bug"], "lastCommitAt": "2026-01-02T00:00:00Z", "ciState": "SUCCESS"},
                {"number": 2, "url": "https://github.com/acme/app/pull/2", "author": None, "repository": "acme/app", "labels": [], "lastCommitAt": "2026-01-02T00:00:00Z", "ciState": None},
            ]})
            self.sequence([self.inbox_page(self.inbox_node(1), cursor="a"), self.inbox_page(self.inbox_node(2), cursor="b"), self.inbox_page()])
            capped = await self.app.execute("pr_inbox", {})
            self.assertTrue(capped["data"]["truncated"])
            self.assertEqual(len(self.records()), 3)

        async def test_pr_inbox_never_returns_partial_results(self):
            self.sequence([self.inbox_page(self.inbox_node(1)), {"exit": 1, "stderr": "invalid character '<' looking for beginning of value"}])
            failed = await self.app.execute("pr_inbox", {})
            self.assertEqual((failed["status"], failed["data"]), ("execution_error", None))
            self.assertEqual(len(self.records()), 2)
            self.sequence([{"data": None}])
            self.assertEqual((await self.app.execute("pr_inbox", {}))["status"], "invalid_output")

        async def test_job_log_returns_last_lines(self):
            self.config({"mode": "lines", "count": 1000})
            result = await self.app.execute("job_log", {"repo": "acme/app", "job": 150304506967})
            self.assertEqual(result["status"], "ok")
            self.assertIsNone(result["data"])
            self.assertEqual(self.records()[-1]["argv"], ["run", "view", "--job=150304506967", "--repo=acme/app", "--log-failed"])
            lines = result["stdout"]["text"].splitlines()
            self.assertEqual((len(lines), lines[0], lines[-1]), (server.DEFAULT_LOG_LINES, "line 500", "line 999"))
            self.assertTrue(result["stdout"]["truncated"])
            self.assertEqual(result["stdout"]["capturedBytes"] + result["stdout"]["discardedBytes"], sum(len(f"line {i}\n") for i in range(1000)))
            self.config({"mode": "lines", "count": 3})
            short = await self.app.execute("job_log", {"repo": "acme/app", "job": 7, "failedOnly": False, "lines": 10})
            self.assertEqual(short["stdout"]["text"], "line 0\nline 1\nline 2\n")
            self.assertFalse(short["stdout"]["truncated"])
            self.assertEqual(self.records()[-1]["argv"], ["run", "view", "--job=7", "--repo=acme/app", "--log"])
            self.config({"mode": "lines", "count": 100000, "prefix": "\u00e6\u00f8\u00e5"})
            big = await self.app.execute("job_log", {"repo": "acme/app", "job": 7, "lines": 5000})
            self.assertEqual(big["status"], "ok")
            self.assertTrue(big["stdout"]["encodingValid"])
            self.assertEqual(big["stdout"]["text"].splitlines()[-1], "\u00e6\u00f8\u00e5 99999")
            self.assertEqual(len(big["stdout"]["text"].splitlines()), 5000)
            self.config({"mode": "flood"})
            flood = await self.app.execute("job_log", {"repo": "acme/app", "job": 7})
            self.assertEqual(flood["status"], "ok")
            self.assertEqual((flood["stdout"]["capturedBytes"], flood["stdout"]["discardedBytes"]), (server.LIMIT, 300000 - server.LIMIT))
            self.config({"mode": "nonzero"})
            self.assertEqual((await self.app.execute("job_log", {"repo": "acme/app", "job": 7}))["status"], "execution_error")

        async def test_pr_checks_pending_and_failed_exit_codes_are_states(self):
            for code in (1, 8):
                self.config({"result": [{"name": "ci", "bucket": "pending"}], "exit": code})
                result = await self.app.execute("pr_checks", {"repo": "acme/app", "number": 4})
                self.assertEqual(result["status"], "ok", code)
                self.assertEqual(result["data"], [{"name": "ci", "bucket": "pending"}])
            self.config({"result": {}, "exit": 4})
            self.assertEqual((await self.app.execute("pr_checks", {"repo": "acme/app", "number": 4}))["status"], "execution_error")
            self.config({"result": {}, "exit": 8})
            self.assertEqual((await self.app.execute("pr_view", {"repo": "acme/app", "number": 4}))["status"], "execution_error")

        async def test_pr_review_posts_comment_event_on_stdin(self):
            sha = "a" * 40
            self.config({"result": {"id": 1, "state": "COMMENTED", "html_url": "https://github.com/acme/app/pull/4#pullrequestreview-1", "commit_id": sha}})
            result = await self.app.execute("pr_review", {"repo": "acme/app", "number": 4, "commitId": sha, "body": "Summary", "comments": [{"path": "src/a.py", "line": 3, "body": "x"}, {"path": "b.py", "line": 1, "side": "LEFT", "body": "y"}]})
            self.assertEqual(result["status"], "ok")
            self.assertEqual(result["data"]["html_url"], "https://github.com/acme/app/pull/4#pullrequestreview-1")
            record = self.records()[-1]
            self.assertEqual(record["argv"], ["api", "repos/acme/app/pulls/4/reviews", "--method=POST", "--input=-", "--jq=" + server.PR_REVIEW_JQ])
            self.assertEqual(json.loads(record["stdin"]), {"commit_id": sha, "event": "COMMENT", "body": "Summary", "comments": [{"path": "src/a.py", "line": 3, "side": "RIGHT", "body": "x"}, {"path": "b.py", "line": 1, "side": "LEFT", "body": "y"}]})
            await self.app.execute("pr_review", {"repo": "acme/app", "number": 4, "commitId": sha, "body": "No new findings"})
            self.assertEqual(json.loads(self.records()[-1]["stdin"])["comments"], [])
            for event in ("COMMENT", "APPROVE", "REQUEST_CHANGES"):
                result = await self.app.execute("pr_review", {"repo": "acme/app", "number": 4, "commitId": sha, "event": event, "body": "Verdict"})
                self.assertEqual(result["status"], "ok", event)
                self.assertEqual(json.loads(self.records()[-1]["stdin"])["event"], event)

        async def test_pr_create_sends_body_on_stdin(self):
            created = "Creating pull request\nhttps://github.com/acme/app/pull/9"
            self.sequence([[], created])
            result = await self.app.execute("pr_create", {"repo": "acme/app", "base": "stack/one", "head": "stack/two", "title": "--help", "body": "Layer 2 of 3\n\nDepends on #8", "draft": True})
            self.assertEqual(result["status"], "ok", result)
            self.assertEqual(result["data"], {"url": "https://github.com/acme/app/pull/9"})
            lookup, record = self.records()
            self.assertEqual(lookup["argv"], ["api", "graphql", "--raw-field=query=" + server.PR_TEMPLATES_QUERY, "--raw-field=owner=acme", "--raw-field=name=app", "--jq=" + server.PR_TEMPLATES_JQ])
            self.assertEqual(record["program"], "gh")
            self.assertEqual(record["argv"], ["pr", "create", "--repo=acme/app", "--base=stack/one", "--head=stack/two", "--title=--help", "--body-file=-", "--draft"])
            self.assertEqual(record["stdin"], "Layer 2 of 3\n\nDepends on #8")
            self.sequence([[], created])
            await self.app.execute("pr_create", {"repo": "acme/app", "base": "main", "head": "stack/one", "title": "t", "body": ""})
            self.assertNotIn("--draft", self.records()[-1]["argv"])
            self.assertNotIn("GH_REPO", self.records()[-1]["environment"])
            self.assertEqual(self.records()[-1]["environment"]["PATH"].split(os.pathsep), [str(self.fake.parent), str(self.git.parent)])

        async def test_pr_create_requires_template_headings(self):
            template = {"filename": ".github/pull_request_template.md", "body": "## Summary\n<!-- what -->\n\n## Testing  \n- [ ] done\n"}
            other = {"filename": ".github/PULL_REQUEST_TEMPLATE/release.md", "body": "# Release\n### Notes\n"}
            args = {"repo": "acme/app", "base": "main", "head": "stack/one", "title": "t", "body": "Part 1 of 2\n\n## Summary\nAdds the API.\n"}
            self.sequence([[template, other], "https://github.com/acme/app/pull/9"])
            rejected = await self.app.execute("pr_create", args)
            self.assertEqual(rejected["status"], "template_mismatch", rejected)
            self.assertEqual(rejected["tool"], "pr_create")
            self.assertEqual([(t["filename"], t["missingHeadings"]) for t in rejected["data"]["templates"]], [(template["filename"], ["## Testing"]), (other["filename"], ["# Release", "### Notes"])])
            self.assertEqual(rejected["data"]["templates"][0]["body"], template["body"])
            self.assertEqual(len(self.records()), 1)
            self.sequence([[template, other], "https://github.com/acme/app/pull/9"])
            filled = await self.app.execute("pr_create", {**args, "body": "## Summary\nPart 1 of 2\n\n  ## Testing\n- [x] nix flake check\n"})
            self.assertEqual(filled["status"], "ok", filled)
            self.assertEqual(filled["data"], {"url": "https://github.com/acme/app/pull/9"})
            self.assertEqual(self.records()[-1]["argv"][:2], ["pr", "create"])
            self.sequence([[{"filename": "PULL_REQUEST_TEMPLATE.md", "body": "Describe the change."}], "https://github.com/acme/app/pull/9"])
            self.assertEqual((await self.app.execute("pr_create", args))["status"], "ok")

        async def test_pr_create_stops_when_template_lookup_fails(self):
            self.sequence([{"exit": 1, "stderr": "HTTP 502"}, "https://github.com/acme/app/pull/9"])
            failed = await self.app.execute("pr_create", {"repo": "acme/app", "base": "main", "head": "feat", "title": "t", "body": "b"})
            self.assertEqual((failed["status"], failed["tool"]), ("execution_error", "pr_create"))
            self.sequence([{"templates": []}, "https://github.com/acme/app/pull/9"])
            malformed = await self.app.execute("pr_create", {"repo": "acme/app", "base": "main", "head": "feat", "title": "t", "body": "b"})
            self.assertEqual(malformed["status"], "invalid_output")
            self.assertEqual(len(self.records()), 1)

        async def test_pr_template_lists_templates(self):
            templates = [{"filename": ".github/pull_request_template.md", "body": "## Summary\n"}]
            self.config({"result": templates})
            result = await self.app.execute("pr_template", {"repo": "acme/app"})
            self.assertEqual(result["status"], "ok", result)
            self.assertEqual(result["data"], templates)
            self.assertEqual(self.records()[-1]["argv"], ["api", "graphql", "--raw-field=query=" + server.PR_TEMPLATES_QUERY, "--raw-field=owner=acme", "--raw-field=name=app", "--jq=" + server.PR_TEMPLATES_JQ])
            self.assertEqual((await self.app.execute("pr_template", {"repo": "other/app"}))["status"], "unauthorized_owner")

        async def test_stack_link_runs_gh_stack_with_pull_request_urls(self):
            self.config({"mode": "text", "text": "Created stack with 3 PRs (stack #4)"})
            result = await self.app.execute("stack_link", {"repo": "acme/app", "pulls": [8, 9, 10]})
            self.assertEqual(result["status"], "ok", result)
            self.assertIsNone(result["data"])
            self.assertEqual(result["argv"][0], str(self.fakeStack))
            record = self.records()[-1]
            self.assertEqual(record["program"], "gh-stack")
            self.assertEqual(record["argv"], ["link", "--", "https://github.com/acme/app/pull/8", "https://github.com/acme/app/pull/9", "https://github.com/acme/app/pull/10"])
            self.assertEqual(record["stdin"], "")
            self.assertEqual(record["environment"]["GH_REPO"], "acme/app")
            self.assertEqual(set(record["environment"]) - {"PYTHONNOUSERSITE"}, EXPECTED_ENV | {"GH_REPO"})
            self.assertFalse(Path(record["cwd"]).exists())

        async def test_branch_rules(self):
            rules = [{"type": "commit_message_pattern", "parameters": {"operator": "starts_with", "pattern": "feat"}}]
            self.config({"result": rules})
            result = await self.app.execute("branch_rules", {"repo": "acme/app", "branch": "stack/01-api"})
            self.assertEqual(result["status"], "ok", result)
            self.assertEqual(result["data"], rules)
            self.assertEqual(self.records()[-1]["argv"], ["api", "repos/acme/app/rules/branches/stack/01-api?per_page=100"])

        async def test_pr_wait(self):
            saved = server.POLL_SECONDS
            server.POLL_SECONDS = 0
            try:
                old = {"state": "OPEN", "headRefOid": "abc1234" + "0" * 33, "mergeStateStatus": "CLEAN", "url": "https://github.com/acme/app/pull/4"}
                new = {**old, "headRefOid": "def5678" + "0" * 33}
                args = {"repo": "acme/app", "number": 4, "sinceHead": "abc1234", "waitSeconds": 30}
                self.config({"mode": "sequence", "results": [old, old, new]})
                result = await self.app.execute("pr_wait", args)
                self.assertEqual(result["status"], "ok")
                self.assertEqual(result["data"], {**new, "changed": True, "polls": 3})
                self.assertEqual([r["argv"] for r in self.records()], [["pr", "view", "4", "--repo=acme/app", "--json=state,headRefOid,mergeStateStatus,url"]] * 3)
                self.config({"result": old})
                idle = await self.app.execute("pr_wait", {**args, "waitSeconds": 0})
                self.assertEqual(idle["data"], {**old, "changed": False, "polls": 1})
                self.config({"result": {**old, "state": "MERGED"}})
                merged = await self.app.execute("pr_wait", args)
                self.assertTrue(merged["data"]["changed"])
                self.assertEqual(merged["data"]["polls"], 1)
                self.config({"result": ["not", "an", "object"]})
                self.assertEqual((await self.app.execute("pr_wait", args))["status"], "invalid_output")
                self.config({"mode": "nonzero"})
                self.assertEqual((await self.app.execute("pr_wait", args))["status"], "execution_error")
            finally:
                server.POLL_SECONDS = saved

        async def test_rejections_never_spawn(self):
            cases = [
                ("issue_view", {"repo": "other/app", "number": 1}, "unauthorized_owner"),
                ("project_list", {"owner": "other"}, "unauthorized_owner"),
                ("project_item_add", {"owner": "acme", "number": 1, "url": "https://github.com/other/app/issues/1"}, "unauthorized_owner"),
                ("issue_view", {"repo": "acme/..", "number": 1}, "invalid_arguments"),
                ("issue_view", {"repo": "acme/app", "number": True}, "invalid_arguments"),
                ("issue_view", {"repo": "acme/app", "number": 0}, "invalid_arguments"),
                ("issue_view", {"repo": "acme/app", "number": 1, "extra": 1}, "invalid_arguments"),
                ("issue_view", {"repo": "acme/app", "number": 1, "timeoutSeconds": 301}, "invalid_arguments"),
                ("issue_view", {"repo": "acme/app"}, "invalid_arguments"),
                ("issue_create", {"repo": "acme/app", "title": "a\nb", "body": ""}, "invalid_arguments"),
                ("issue_create", {"repo": "acme/app", "title": "t", "body": "\x1b[31m"}, "invalid_arguments"),
                ("issue_create", {"repo": "acme/app", "title": "t", "body": "", "labels": ["a,b"]}, "invalid_arguments"),
                ("issue_create", {"repo": "acme/app", "title": "t", "body": "", "labels": ["a", "a"]}, "invalid_arguments"),
                ("issue_edit", {"repo": "acme/app", "number": 1}, "invalid_arguments"),
                ("project_item_edit", {"owner": "acme", "number": 1, "url": URL, "field": "Status"}, "invalid_arguments"),
                ("project_item_edit", {"owner": "acme", "number": 1, "url": URL, "field": "Status", "value": "A", "text": "B"}, "invalid_arguments"),
                ("project_item_edit", {"owner": "acme", "number": 1, "url": URL, "field": "Status", "clear": False}, "invalid_arguments"),
                ("project_item_edit", {"owner": "acme", "number": 1, "url": URL, "field": "Due", "date": "tomorrow"}, "invalid_arguments"),
                ("project_item_edit", {"owner": "acme", "number": 1, "url": URL, "field": "N", "numberValue": float("nan")}, "invalid_arguments"),
                ("project_item_edit", {"owner": "acme", "number": 1, "url": "https://evil.example/acme/app/issues/1", "field": "S", "value": "x"}, "invalid_arguments"),
                ("issue_close", {"repo": "acme/app", "number": 1, "reason": "duplicate"}, "invalid_arguments"),
                ("issue_comment_edit", {"repo": "other/app", "number": 1, "body": "x"}, "unauthorized_owner"),
                ("issue_comment_edit", {"repo": "acme/app", "number": 1}, "invalid_arguments"),
                ("issue_comment_edit", {"repo": "acme/app", "number": 1, "body": "x", "commentId": 5}, "invalid_arguments"),
                ("pr_list", {"repo": "acme/app", "head": "a/../b"}, "invalid_arguments"),
                ("pr_list", {"repo": "acme/app", "head": "--help"}, "invalid_arguments"),
                ("pr_list", {"repo": "acme/app", "state": "draft"}, "invalid_arguments"),
                ("pr_list", {"repo": "other/app"}, "unauthorized_owner"),
                ("pr_inbox", {"owner": "acme"}, "invalid_arguments"),
                ("pr_compare", {"repo": "acme/app", "base": "HEAD~1", "head": "abc1234"}, "invalid_arguments"),
                ("pr_compare", {"repo": "other/app", "base": "abc1234", "head": "abc1234"}, "unauthorized_owner"),
                ("pr_wait", {"repo": "acme/app", "number": 1, "sinceHead": "abc1234", "waitSeconds": 901}, "invalid_arguments"),
                ("pr_wait", {"repo": "acme/app", "number": 1}, "invalid_arguments"),
                ("pr_review", {"repo": "acme/app", "number": 1, "commitId": "abc1234", "body": "x"}, "invalid_arguments"),
                ("pr_review", {"repo": "acme/app", "number": 1, "commitId": "a" * 40, "body": "  "}, "invalid_arguments"),
                ("pr_review", {"repo": "acme/app", "number": 1, "commitId": "a" * 40, "body": "x", "event": "DISMISS"}, "invalid_arguments"),
                ("pr_review", {"repo": "acme/app", "number": 1, "commitId": "a" * 40, "body": "x", "event": "approve"}, "invalid_arguments"),
                ("pr_review", {"repo": "acme/app", "number": 1, "commitId": "a" * 40, "body": "x", "event": ["APPROVE"]}, "invalid_arguments"),
                ("pr_review", {"repo": "acme/app", "number": 1, "commitId": "a" * 40, "body": "x", "comments": [{"path": "a", "line": 0, "body": "x"}]}, "invalid_arguments"),
                ("pr_review", {"repo": "acme/app", "number": 1, "commitId": "a" * 40, "body": "x", "comments": [{"path": "/etc/passwd", "line": 1, "body": "x"}]}, "invalid_arguments"),
                ("pr_review", {"repo": "acme/app", "number": 1, "commitId": "a" * 40, "body": "x", "comments": [{"path": "a", "line": 1, "side": "BOTH", "body": "x"}]}, "invalid_arguments"),
                ("pr_review", {"repo": "acme/app", "number": 1, "commitId": "a" * 40, "body": "x", "comments": [{"path": "a", "line": 1, "body": "x", "event": "APPROVE"}]}, "invalid_arguments"),
                ("pr_review", {"repo": "other/app", "number": 1, "commitId": "a" * 40, "body": "x"}, "unauthorized_owner"),
                ("pr_create", {"repo": "other/app", "base": "main", "head": "feat", "title": "t", "body": ""}, "unauthorized_owner"),
                ("pr_create", {"repo": "acme/app", "base": "main", "head": "main", "title": "t", "body": ""}, "invalid_arguments"),
                ("pr_create", {"repo": "acme/app", "base": "--force", "head": "feat", "title": "t", "body": ""}, "invalid_arguments"),
                ("pr_create", {"repo": "acme/app", "base": "main", "head": "a..b", "title": "t", "body": ""}, "invalid_arguments"),
                ("pr_create", {"repo": "acme/app", "base": "main", "head": "other:feat", "title": "t", "body": ""}, "invalid_arguments"),
                ("pr_create", {"repo": "acme/app", "base": "main", "head": "feat", "title": "a\nb", "body": ""}, "invalid_arguments"),
                ("pr_create", {"repo": "acme/app", "base": "main", "head": "feat", "title": "t"}, "invalid_arguments"),
                ("pr_create", {"repo": "acme/app", "base": "main", "head": "feat", "title": "t", "body": "", "draft": "yes"}, "invalid_arguments"),
                ("branch_rules", {"repo": "other/app", "branch": "main"}, "unauthorized_owner"),
                ("branch_rules", {"repo": "acme/app", "branch": "a/../b"}, "invalid_arguments"),
                ("branch_rules", {"repo": "acme/app", "branch": "main?x=1"}, "invalid_arguments"),
                ("branch_rules", {"repo": "acme/app"}, "invalid_arguments"),
                ("stack_link", {"repo": "other/app", "pulls": [1, 2]}, "unauthorized_owner"),
                ("stack_link", {"repo": "acme/app", "pulls": [1]}, "invalid_arguments"),
                ("stack_link", {"repo": "acme/app", "pulls": [1, 1]}, "invalid_arguments"),
                ("stack_link", {"repo": "acme/app", "pulls": [1, 0]}, "invalid_arguments"),
                ("stack_link", {"repo": "acme/app", "pulls": ["1", "2"]}, "invalid_arguments"),
                ("stack_link", {"repo": "acme/app", "pulls": list(range(1, 52))}, "invalid_arguments"),
                ("repo_file", {"repo": "acme/app", "ref": "main", "path": "a.py"}, "invalid_arguments"),
                ("repo_file", {"repo": "acme/app", "ref": "abc1234"}, "invalid_arguments"),
                ("repo_file", {"repo": "other/app", "ref": "abc1234", "path": "a.py"}, "unauthorized_owner"),
                ("repo_tree", {"repo": "other/app", "ref": "abc1234"}, "unauthorized_owner"),
                ("code_search", {"repo": "other/app", "query": "x"}, "unauthorized_owner"),
                ("code_search", {"repo": "acme/app", "query": "a\nb"}, "invalid_arguments"),
                ("code_search", {"repo": "acme/app"}, "invalid_arguments"),
                ("run_view", {"repo": "other/app", "run": 1}, "unauthorized_owner"),
                ("run_view", {"repo": "acme/app", "run": 0}, "invalid_arguments"),
                ("run_view", {"repo": "acme/app", "run": 2**53}, "invalid_arguments"),
                ("run_view", {"repo": "acme/app", "run": "1"}, "invalid_arguments"),
                ("job_log", {"repo": "other/app", "job": 1}, "unauthorized_owner"),
                ("job_log", {"repo": "acme/app"}, "invalid_arguments"),
                ("job_log", {"repo": "acme/app", "job": True}, "invalid_arguments"),
                ("job_log", {"repo": "acme/app", "job": 1, "lines": 0}, "invalid_arguments"),
                ("job_log", {"repo": "acme/app", "job": 1, "lines": 5001}, "invalid_arguments"),
                ("job_log", {"repo": "acme/app", "job": 1, "failedOnly": "yes"}, "invalid_arguments"),
            ]
            for path in ("../x", "a/../b", "a/..", "./a", "a/./b", "/etc/passwd", "a//b", "a/", "a\\b", "a\x00b", "", "x" * 1025):
                cases.append(("repo_file", {"repo": "acme/app", "ref": "abc1234", "path": path}, "invalid_arguments"))
                cases.append(("repo_tree", {"repo": "acme/app", "ref": "abc1234", "prefix": path}, "invalid_arguments"))
            cases += [
            ]
            for tool, args, expected in cases:
                self.assertEqual((await self.app.execute(tool, args))["status"], expected, (tool, args))
            self.assertEqual(self.records(), [])

        async def test_status_matrix(self):
            for mode, expected in (("nonzero", "execution_error"), ("text", "invalid_output"), ("flood", "truncated")):
                self.config({"mode": mode})
                self.assertEqual((await self.app.execute("issue_view", {"repo": "acme/app", "number": 1}))["status"], expected, mode)
            self.config({"mode": "wait"})
            result = await self.app.execute("issue_view", {"repo": "acme/app", "number": 1, "timeoutSeconds": 1})
            self.assertEqual(result["status"], "timeout")
            self.config({"mode": "json"})
            self.assertEqual((await self.app.execute("issue_view", {"repo": "acme/app", "number": 1}))["status"], "ok")

        def test_schemas(self):
            self.assertEqual(set(TOOLS), set(SPECS))
            for tool in TOOLS:
                schema = self.app.schema(tool)
                self.assertFalse(schema["additionalProperties"])
                self.assertIn("timeoutSeconds", schema["properties"])
                self.assertTrue(set(schema["required"]) <= set(schema["properties"]))
            self.assertNotIn("delete", " ".join(TOOLS))


    if __name__ == "__main__":
        unittest.main()
  '';
  testProtocolSource = writeText "test_protocol.py" ''
    import asyncio
    import json
    import os
    import shutil
    import tempfile
    import unittest
    from pathlib import Path

    TOOLS = {"issue_list", "issue_view", "label_list", "milestone_list", "issue_type_list", "project_list", "project_view", "project_field_list", "project_item_list", "issue_create", "issue_edit", "issue_close", "issue_reopen", "issue_comment", "issue_comment_edit", "project_item_add", "project_item_edit", "pr_list", "pr_inbox", "pr_view", "pr_diff", "pr_compare", "pr_checks", "pr_threads", "run_view", "job_log", "pr_wait", "pr_review", "pr_create", "stack_link", "repo_tree", "repo_file", "code_search", "branch_rules", "pr_template"}


    class ProtocolTests(unittest.IsolatedAsyncioTestCase):
        async def launch(self, executable):
            home = Path(tempfile.mkdtemp(prefix="gh-mcp-protocol-"))
            config = home / "config.json"
            config.write_text(json.dumps({"owners": ["acme"]}))
            process = await asyncio.create_subprocess_exec(executable, "--config", str(config), stdin=asyncio.subprocess.PIPE, stdout=asyncio.subprocess.PIPE, stderr=asyncio.subprocess.PIPE, env={"HOME": str(home)})
            self.ident = 0
            return home, process

        async def request(self, process, method, params=None):
            self.ident += 1
            message = {"jsonrpc": "2.0", "id": self.ident, "method": method}
            if params is not None:
                message["params"] = params
            process.stdin.write((json.dumps(message) + "\n").encode())
            await process.stdin.drain()
            while True:
                line = await asyncio.wait_for(process.stdout.readline(), 10)
                self.assertTrue(line, "server closed stdout")
                reply = json.loads(line)
                if reply.get("id") == self.ident:
                    return reply

        async def initialize(self, process):
            await self.request(process, "initialize", {"protocolVersion": "2025-11-25", "capabilities": {}, "clientInfo": {"name": "test", "version": "1"}})
            process.stdin.write(b'{"jsonrpc":"2.0","method":"notifications/initialized"}\n')
            await process.stdin.drain()

        async def finish(self, home, process):
            process.stdin.close()
            try:
                await asyncio.wait_for(process.wait(), 5)
            except asyncio.TimeoutError:
                process.kill()
                await process.wait()
                self.fail("server did not exit after stdin EOF")
            shutil.rmtree(home)

        async def test_fake_server_round_trip(self):
            home, process = await self.launch(os.environ["GH_MCP_TEST_SERVER"])
            try:
                await self.initialize(process)
                tools = (await self.request(process, "tools/list"))["result"]["tools"]
                self.assertEqual({tool["name"] for tool in tools}, TOOLS)
                good = await self.request(process, "tools/call", {"name": "issue_view", "arguments": {"repo": "acme/app", "number": 1}})
                self.assertFalse(good["result"]["isError"])
                self.assertEqual(json.loads(good["result"]["content"][0]["text"])["data"], {"ok": True})
                bad = await self.request(process, "tools/call", {"name": "issue_view", "arguments": {"repo": "other/app", "number": 1}})
                self.assertTrue(bad["result"]["isError"])
                self.assertEqual(json.loads(bad["result"]["content"][0]["text"])["status"], "unauthorized_owner")
            finally:
                await self.finish(home, process)

        async def test_long_call_reports_progress(self):
            home, process = await self.launch(os.environ["GH_MCP_TEST_SERVER"])
            try:
                await self.initialize(process)
                (home / ".gh-mcp-test.json").write_text(json.dumps({"mode": "wait", "seconds": 17}))
                self.ident += 1
                message = {"jsonrpc": "2.0", "id": self.ident, "method": "tools/call", "params": {"name": "issue_view", "arguments": {"repo": "acme/app", "number": 1, "timeoutSeconds": 30}, "_meta": {"progressToken": "tok"}}}
                process.stdin.write((json.dumps(message) + "\n").encode())
                await process.stdin.drain()
                progress = []
                while True:
                    reply = json.loads(await asyncio.wait_for(process.stdout.readline(), 30))
                    if reply.get("method") == "notifications/progress":
                        progress.append(reply["params"])
                    elif reply.get("id") == self.ident:
                        break
                self.assertGreaterEqual(len(progress), 1)
                self.assertTrue(all(p["progressToken"] == "tok" for p in progress))
                self.assertGreaterEqual(progress[0]["progress"], 15)
                self.assertIn("issue_view running", progress[0]["message"])
            finally:
                await self.finish(home, process)

        async def test_production_server_lists_and_rejects(self):
            home, process = await self.launch(os.environ["GH_MCP_PRODUCTION_SERVER"])
            try:
                await self.initialize(process)
                tools = (await self.request(process, "tools/list"))["result"]["tools"]
                self.assertEqual({tool["name"] for tool in tools}, TOOLS)
                bad = await self.request(process, "tools/call", {"name": "issue_create", "arguments": {"repo": "acme/app", "title": "t"}})
                self.assertTrue(bad["result"]["isError"])
            finally:
                await self.finish(home, process)


    if __name__ == "__main__":
        unittest.main()
  '';
  testServer = gh-mcp.override { gh = fakeGh; };
  testSource = runCommand "gh-mcp-test-source" { } ''
    mkdir -p $out/tests
    cp ${gh-mcp.src}/server.py $out/server.py
    cp ${fakeGhSource} $out/tests/fake_gh.py
    cp ${testServerSource} $out/tests/test_server.py
    cp ${testProtocolSource} $out/tests/test_protocol.py
  '';
in
runCommand "gh-mcp-check" {
  src = testSource;
  nativeBuildInputs = [ python gh-mcp testServer ];
} ''
  export PYTHONDONTWRITEBYTECODE=1
  export GH_MCP_TEST_SERVER=${testServer}/bin/gh-mcp
  export GH_MCP_PRODUCTION_SERVER=${gh-mcp}/bin/gh-mcp
  grep -F '"${gh}/bin/gh"' ${gh-mcp}/libexec/gh-mcp/server.py
  grep -F '"${gh-stack}/bin/gh-stack"' ${gh-mcp}/libexec/gh-mcp/server.py
  grep -F '"${git}/bin/git"' ${gh-mcp}/libexec/gh-mcp/server.py
  test -x ${git}/bin/git
  grep -F '"${cacert}/etc/ssl/certs/ca-bundle.crt"' ${gh-mcp}/libexec/gh-mcp/server.py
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
