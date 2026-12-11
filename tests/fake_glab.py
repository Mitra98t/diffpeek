#!/usr/bin/env python3
"""Fake glab for the diffpeek tests: serves and mutates a JSON state file."""
import json, os, re, sys

import fcntl
state_path = os.environ["MOCK_STATE"]
# calls come in parallel: serialize read-modify-write
_lock = open(state_path + ".lock", "w")
fcntl.flock(_lock, fcntl.LOCK_EX)
state = json.load(open(state_path))
args = sys.argv[1:]
assert args[0] == "api", args
method, endpoint, has_input = "GET", None, False
i = 1
while i < len(args):
    a = args[i]
    if a == "--method":
        method = args[i + 1]; i += 2
    elif a == "--input":
        has_input = True; i += 2
    elif a == "-H":
        i += 2
    else:
        endpoint = a; i += 1
body = json.loads(sys.stdin.read()) if has_input else None
state["log"].append({"method": method, "endpoint": endpoint, "body": body})

def save():
    # reads leave the file alone: a read still running when a test resets the
    # state would otherwise write the old state back
    if method == "GET":
        return
    tmp = state_path + ".tmp%d" % os.getpid()
    with open(tmp, "w") as f:
        json.dump(state, f, indent=1)
    os.replace(tmp, state_path)

def out(data):
    save()
    if data is not None:
        sys.stdout.write(json.dumps(data))
    sys.exit(0)

def fail(code, msg):
    save()
    sys.stdout.write(json.dumps({"message": msg}))
    sys.stderr.write("glab: %s (HTTP %d)\n" % (msg, code))
    sys.exit(1)

path, _, query = endpoint.partition("?")
page = int((re.search(r"[?&]page=(\d+)", "?" + query) or [0, 1])[1])
me = state["user"]

def note(body, position=None, resolvable=True):
    state["next_id"] += 1
    return {"id": state["next_id"], "type": "DiffNote" if position else "DiscussionNote", "body": body,
            "author": me, "created_at": "2026-12-01T10:00:00.000Z", "system": False,
            "resolvable": resolvable, "resolved": False, "position": position}

if path == "graphql":
    if "mergeRequestRequestChanges" in body["query"]:
        v = body["variables"]
        if v["projectPath"] != state["project"]["path_with_namespace"] or v["iid"] != str(state["mr"]["iid"]):
            out({"data": {"mergeRequestRequestChanges": {"errors": ["Merge request not found"]}}})
        state["changes_requested"] = True
        out({"data": {"mergeRequestRequestChanges": {"errors": []}}})
    out({"errors": [{"message": "unknown query"}]})
if path in ("projects/:id", "projects/:fullpath"):
    out(state["project"])
if path == "user":
    out(me)
m = re.match(r"projects/(\d+)/merge_requests(?:/(\d+))?(.*)$", path)
if not m:
    fail(404, "404 Not found")
iid, rest = m.group(2), m.group(3)
if iid is None:
    out([state["mr"]] if page == 1 else [])
if iid != str(state["mr"]["iid"]):
    fail(404, "404 Not found")
if rest == "":
    out(state["mr"])
if rest == "/discussions":
    if method == "GET":
        out(state["discussions"] if page == 1 else [])
    state["next_id"] += 1
    d = {"id": "disc%d" % state["next_id"], "individual_note": False,
         "notes": [note(body["body"], body.get("position"))]}
    state["discussions"].append(d)
    out(d)
m2 = re.match(r"/discussions/(\w+)(/notes(?:/(\d+))?)?$", rest)
if m2:
    d = next((d for d in state["discussions"] if d["id"] == m2.group(1)), None)
    if not d:
        fail(404, "404 Discussion Not Found")
    if m2.group(3):
        # a single note: edit or delete
        n = next((n for n in d["notes"] if n["id"] == int(m2.group(3))), None)
        if not n:
            fail(404, "404 Note Not Found")
        if n["author"]["id"] != me["id"]:
            fail(403, "403 Forbidden")
        if method == "DELETE":
            d["notes"].remove(n)
            if not d["notes"]:
                state["discussions"].remove(d)
            out(None)
        n["body"] = body["body"]
        out(n)
    if m2.group(2):
        n = note(body["body"], d["notes"][0].get("position"))
        d["notes"].append(n)
        out(n)
    for n in d["notes"]:
        n["resolved"] = body["resolved"]
    out(d)
if rest == "/versions":
    out(state.get("versions", []) if page == 1 else [])
if rest == "/draft_notes":
    if state.get("no_drafts"):
        fail(404, "404 Not Found")
    if method == "GET":
        out(state["drafts"] if page == 1 else [])
    if not body.get("note"):
        fail(400, "note is missing")
    state["next_id"] += 1
    dr = {"id": state["next_id"], "author_id": me["id"], "note": body["note"],
          "discussion_id": body.get("in_reply_to_discussion_id"), "position": body.get("position"),
          "resolve_discussion": False}
    state["drafts"].append(dr)
    out(dr)
if rest == "/draft_notes/bulk_publish":
    for dr in state["drafts"]:
        if dr["discussion_id"]:
            d = next(d for d in state["discussions"] if d["id"] == dr["discussion_id"])
            d["notes"].append(note(dr["note"], d["notes"][0].get("position")))
        else:
            state["next_id"] += 1
            state["discussions"].append({"id": "disc%d" % state["next_id"], "individual_note": False,
                                         "notes": [note(dr["note"], dr.get("position"))]})
    state["drafts"] = []
    out(None)
m3 = re.match(r"/draft_notes/(\d+)(/publish)?$", rest)
if m3:
    dr = next((d for d in state["drafts"] if d["id"] == int(m3.group(1))), None)
    if not dr:
        fail(404, "404 Draft Note Not Found")
    if method == "DELETE" or m3.group(2):
        state["drafts"].remove(dr)
        if m3.group(2):
            state["next_id"] += 1
            state["discussions"].append({"id": "disc%d" % state["next_id"], "individual_note": False,
                                         "notes": [note(dr["note"], dr.get("position"))]})
        out(None)
    dr["note"] = body["note"]
    out(dr)
if rest == "/approve":
    state["approved"] = True
    out({"approved": True})
fail(404, "404 Not found: " + endpoint)
