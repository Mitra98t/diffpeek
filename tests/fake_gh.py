#!/usr/bin/env python3
"""Fake gh for the diffpeek tests: serves and mutates a JSON state file."""
import json, os, re, sys

import fcntl
state_path = os.environ["MOCK_GH_STATE"]
# calls come in parallel: serialize read-modify-write
_lock = open(state_path + ".lock", "w")
fcntl.flock(_lock, fcntl.LOCK_EX)
state = json.load(open(state_path))
args = sys.argv[1:]

def save():
    tmp = state_path + ".tmp%d" % os.getpid()
    with open(tmp, "w") as f:
        json.dump(state, f, indent=1)
    os.replace(tmp, state_path)

def out(data, write=True):
    if write:
        save()
    if data is not None:
        sys.stdout.write(json.dumps(data))
    sys.exit(0)

def fail(code, msg):
    save()
    sys.stdout.write(json.dumps({"message": msg}))
    sys.stderr.write("gh: %s (HTTP %d)\n" % (msg, code))
    sys.exit(1)

if args[:2] == ["repo", "view"]:
    out(state["repo"], write=False)

assert args[0] == "api", args
method, endpoint, has_input = "GET", None, False
i = 1
while i < len(args):
    a = args[i]
    if a == "--method":
        method = args[i + 1]; i += 2
    elif a in ("--input", "-H", "--hostname"):
        has_input = has_input or a == "--input"; i += 2
    else:
        endpoint = a; i += 1
body = json.loads(sys.stdin.read()) if has_input else None
me = state["user"]
NOW = "2026-12-01T10:00:00Z"

def next_id(prefix):
    state["next_id"] += 1
    return "%s_%d" % (prefix, state["next_id"]), state["next_id"]

def comment(text, pending=False):
    node, db = next_id("PRRC")
    return {"id": node, "databaseId": db, "body": text, "url": "https://github.example/o/r/pull/1#discussion_r%d" % db,
            "createdAt": NOW, "state": "PENDING" if pending else "SUBMITTED", "author": me,
            "commit": {"oid": state["pr"]["headRefOid"]}, "originalCommit": {"oid": state["pr"]["headRefOid"]}}

def thread(path, line, side, start_line, start_side, first):
    node, _ = next_id("PRRT")
    return {"id": node, "isResolved": False, "path": path, "line": line, "originalLine": line,
            "startLine": start_line, "originalStartLine": start_line, "diffSide": side or "RIGHT",
            "startDiffSide": start_side, "subjectType": "LINE", "comments": {"nodes": [first]}}

def find_comment(pred):
    for th in state["threads"]:
        for c in th["comments"]["nodes"]:
            if pred(c):
                return th, c
    return None, None

def page(nodes):
    return {"pageInfo": {"hasNextPage": False, "endCursor": None}, "nodes": nodes}

def visible(th):
    # pending comments are only visible to their author (always "me" here)
    return th

if endpoint == "graphql":
    q, v = body["query"], body.get("variables") or {}
    state["log"].append({"method": "POST", "endpoint": "graphql", "query": q, "variables": v})
    pr = state["pr"]
    def data(d):
        out({"data": d})
    def err(msg):
        out({"errors": [{"message": msg}]})
    if "query DiffPeekPulls" in q:
        data({"repository": {"pullRequests": page([pr])}})
    if "query DiffPeekPull(" in q:
        if v["number"] != pr["number"]:
            err("Could not resolve to a PullRequest with the number of %d." % v["number"])
        data({"repository": {"pullRequest": pr}})
    if "query DiffPeekThreads" in q:
        pending = [{"id": state["pending_review"]}] if state.get("pending_review") else []
        data({"repository": {"pullRequest": {"id": pr["id"], "reviews": {"nodes": pending},
                                             "reviewThreads": page(state["threads"])}}})
    if "query DiffPeekComments" in q:
        data({"repository": {"pullRequest": {"comments": page(state["comments"])}}})
    if "query DiffPeekEvents" in q:
        data({"repository": {"pullRequest": {"timelineItems": page(state["events"])}}})
    if "addPullRequestReviewThreadReply(" in q:
        if v["review"] != state.get("pending_review"):
            err("review not found")
        th = next((t for t in state["threads"] if t["id"] == v["thread"]), None)
        c = comment(v["body"], pending=True)
        th["comments"]["nodes"].append(c)
        data({"addPullRequestReviewThreadReply": {"comment": {"id": c["id"]}}})
    if "addPullRequestReviewThread(" in q:
        if v["review"] != state.get("pending_review"):
            err("review not found")
        th = thread(v["path"], v["line"], v["side"], v.get("startLine"), v.get("startSide"),
                    comment(v["body"], pending=True))
        state["threads"].append(th)
        data({"addPullRequestReviewThread": {"thread": {"id": th["id"]}}})
    if "addPullRequestReview(" in q:
        if v.get("event"):
            if v["event"] == "REQUEST_CHANGES" and not v.get("body"):
                err("Review body is required")
            node, _ = next_id("PRR")
            state["events"].append({"__typename": "PullRequestReview", "id": node,
                                    "state": {"APPROVE": "APPROVED", "REQUEST_CHANGES": "CHANGES_REQUESTED"}.get(v["event"], "COMMENTED"),
                                    "body": v.get("body") or "", "url": "", "createdAt": NOW, "submittedAt": NOW, "author": me})
            data({"addPullRequestReview": {"pullRequestReview": {"id": node}}})
        if state.get("pending_review"):
            err("User can only have one pending review per pull request")
        node, _ = next_id("PRR")
        state["pending_review"] = node
        data({"addPullRequestReview": {"pullRequestReview": {"id": node}}})
    if "submitPullRequestReview(" in q:
        if v["review"] != state.get("pending_review"):
            err("review not found")
        for th in state["threads"]:
            for c in th["comments"]["nodes"]:
                c["state"] = "SUBMITTED"
        state["events"].append({"__typename": "PullRequestReview", "id": v["review"],
                                "state": {"APPROVE": "APPROVED", "REQUEST_CHANGES": "CHANGES_REQUESTED"}.get(v["event"], "COMMENTED"),
                                "body": v.get("body") or "", "url": "", "createdAt": NOW, "submittedAt": NOW, "author": me})
        state["pending_review"] = None
        data({"submitPullRequestReview": {"pullRequestReview": {"id": v["review"]}}})
    if "updatePullRequestReviewComment(" in q:
        th, c = find_comment(lambda c: c["id"] == v["id"])
        if not c:
            err("not found")
        if c["author"]["login"] != me["login"]:
            err("forbidden")
        c["body"] = v["body"]
        data({"updatePullRequestReviewComment": {"clientMutationId": None}})
    if "deletePullRequestReviewComment(" in q:
        th, c = find_comment(lambda c: c["id"] == v["id"])
        if not c:
            err("not found")
        th["comments"]["nodes"].remove(c)
        if not th["comments"]["nodes"]:
            state["threads"].remove(th)
        data({"deletePullRequestReviewComment": {"clientMutationId": None}})
    if "updateIssueComment(" in q:
        c = next((c for c in state["comments"] if c["id"] == v["id"]), None)
        c["body"] = v["body"]
        data({"updateIssueComment": {"clientMutationId": None}})
    if "deleteIssueComment(" in q:
        state["comments"] = [c for c in state["comments"] if c["id"] != v["id"]]
        data({"deleteIssueComment": {"clientMutationId": None}})
    if "resolveReviewThread(" in q or "unresolveReviewThread(" in q:
        th = next((t for t in state["threads"] if t["id"] == v["id"]), None)
        th["isResolved"] = "unresolveReviewThread(" not in q
        data({"x": {"clientMutationId": None}})
    err("unknown query: " + q[:60])

state["log"].append({"method": method, "endpoint": endpoint, "body": body})
if endpoint == "user":
    out({"login": me["login"]}, write=False)
repo = state["repo"]["nameWithOwner"]
m = re.match(r"repos/%s/(issues|pulls)/(\d+)/comments(?:/(\d+)/replies)?$" % re.escape(repo), endpoint)
if not m or int(m.group(2)) != state["pr"]["number"] or method != "POST":
    fail(404, "Not Found")
if m.group(1) == "issues":
    node, db = next_id("IC")
    c = {"id": node, "databaseId": db, "body": body["body"], "url": "https://github.example/o/r/pull/1#issuecomment-%d" % db,
         "createdAt": NOW, "author": me}
    state["comments"].append(c)
    out(c)
if m.group(3):
    th, parent = find_comment(lambda c: c["databaseId"] == int(m.group(3)))
    if not parent:
        fail(404, "Not Found")
    c = comment(body["body"])
    th["comments"]["nodes"].append(c)
    out(c)
if body.get("commit_id") != state["pr"]["headRefOid"]:
    fail(422, "commit_id is not part of the pull request")
th = thread(body["path"], body["line"], body["side"], body.get("start_line"), body.get("start_side"), comment(body["body"]))
state["threads"].append(th)
out(th["comments"]["nodes"][0])
