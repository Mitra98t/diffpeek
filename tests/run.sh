#!/bin/bash
# diffpeek tests: builds a throwaway repo with a fake remote (and a fake `glab`
# and `gh`, tests/fake_glab.py and tests/fake_gh.py) and runs the suites in
# headless nvim.
#
#   ./tests/run.sh
set -euo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
S="$(cd "$(mktemp -d)" && pwd -P)"
trap '[ -n "${KEEP:-}" ] && echo "kept: $S" || rm -rf "$S"' EXIT

mkdir -p "$S/bin" "$S/t"
cp "$HERE/fake_glab.py" "$S/bin/glab" && chmod +x "$S/bin/glab"
cp "$HERE/fake_gh.py" "$S/bin/gh" && chmod +x "$S/bin/gh"

cd "$S/t"
git init -q --bare origin.git
git init -q -b main work
cd work
git config user.email test@example.com
git config user.name Test
git remote add origin "$S/t/origin.git"
for i in $(seq 1 40); do echo "line $i of a"; done > a.txt
printf 'local M = {}\n\nfunction M.hello(name)\n  print("hello " .. name)\nend\n\nfunction M.bye()\n  print("bye")\nend\n\nreturn M\n' > b.lua
mkdir -p sub
for i in $(seq 1 12); do echo "rename me $i"; done > sub/ren_old.txt
echo "to be deleted" > del.txt
printf '\x00\x01\x02bin' > bin.dat
git add -A && git commit -qm init && git push -q origin main

git checkout -q -b feature
python3 - <<'PY'
lines = open("a.txt").read().split("\n")[:-1]
lines[4] = "line 5 of a CHANGED here"
lines[20:20] = ["inserted A", "inserted B"]
lines.remove("line 33 of a")
open("a.txt", "w").write("\n".join(lines) + "\n")
b = open("b.lua").read().replace('print("hello " .. name)', 'print("hello, " .. name .. "!")')
open("b.lua", "w").write(b)
PY
git mv sub/ren_old.txt sub/ren_new.txt
python3 -c 'p="sub/ren_new.txt"; s=open(p).read().replace("rename me 3\n","renamed 3\n"); open(p,"w").write(s)'
git rm -q del.txt
printf 'new file\nsecond line\nthird\n' > new.txt
printf '\x00\x09\x02bin2' > bin.dat
git add -A && git commit -qm feature && git push -q origin feature
# GitLab exposes the head of every MR as refs/merge-requests/<iid>/head
git -C "$S/t/origin.git" update-ref refs/merge-requests/1/head "$(git rev-parse feature)"
# GitHub does the same as refs/pull/<number>/head
git -C "$S/t/origin.git" update-ref refs/pull/1/head "$(git rev-parse feature)"
git checkout -q main

python3 - "$(git merge-base main feature)" "$(git rev-parse feature)" > "$S/state0.json" <<'PY'
import json, sys
base, head = sys.argv[1], sys.argv[2]
def pos(path, old=None, new=None, head_sha=head, old_path=None):
    return {"base_sha": base, "start_sha": base, "head_sha": head_sha, "position_type": "text",
            "old_path": old_path or path, "new_path": path, "old_line": old, "new_line": new}
mario = {"id": 2, "username": "mario", "name": "Mario"}
me = {"id": 1, "username": "me", "name": "Me"}
def note(i, author, body, position=None, resolvable=True, resolved=False, system=False, t="DiffNote"):
    return {"id": i, "type": t if not system else None, "body": body, "author": author,
            "created_at": "2026-11-29T09:00:00.000Z", "system": system, "resolvable": resolvable and not system,
            "resolved": resolved if resolvable else None, "position": position}
state = {
  "project": {"id": 7, "path_with_namespace": "group/proj", "default_branch": "main", "web_url": "https://gitlab.example/group/proj"},
  "user": me,
  "mr": {"iid": 1, "title": "Add the feature", "state": "opened", "draft": False, "source_branch": "feature", "target_branch": "main",
         "author": mario, "sha": head, "description": "## Why\n\nAdds **the feature**.\r\n\n- word0 word1 word2 word3 word4 word5 word6 word7 word8 word9 word10 word11 word12 word13 word14 word15 word16 word17 word18 word19 word20 word21 word22 word23 word24 word25 word26 word27 word28 word29 word30 word31 word32 word33 word34 word35 word36 word37 word38 word39\n\n| n | text |\n|---|---|\n| 1 | cell0 cell1 cell2 cell3 cell4 cell5 cell6 cell7 cell8 cell9 cell10 cell11 cell12 cell13 cell14 cell15 cell16 cell17 cell18 cell19 cell20 cell21 cell22 cell23 cell24 cell25 cell26 cell27 cell28 cell29 cell30 cell31 cell32 cell33 cell34 cell35 cell36 cell37 cell38 cell39 |\n", "web_url": "https://gitlab.example/group/proj/-/merge_requests/1",
         "diff_refs": {"base_sha": base, "start_sha": base, "head_sha": head}},
  "discussions": [
    {"id": "sys1", "individual_note": True, "notes": [note(10, mario, "added 1 commit", system=True)]},
    {"id": "d1", "individual_note": False, "notes": [
        note(11, me, "Why two lines here?\nSecond line of the comment.", pos("a.txt", new=22)),
        note(12, mario, "Both are needed.", pos("a.txt", new=22))]},
    {"id": "d2", "individual_note": False, "notes": [note(13, mario, "Was this line needed?", pos("a.txt", old=33))]},
    {"id": "d3", "individual_note": False, "notes": [note(14, mario, "Old resolved comment", pos("b.lua", old=4, new=4), resolved=True)]},
    {"id": "d4", "individual_note": False, "notes": [note(15, mario, "General discussion about the MR", t="DiscussionNote")]},
    {"id": "d5", "individual_note": True, "notes": [note(16, mario, "LGTM apart from the comments", resolvable=False, t=None)]},
    {"id": "d6", "individual_note": False, "notes": [note(17, mario, "Comment on an old version", pos("gone.txt", new=3, head_sha="0"*40))]},
    {"id": "d7", "individual_note": False, "notes": [note(18, mario, "Better name?", pos("sub/ren_new.txt", old=3, new=3, old_path="sub/ren_old.txt"))]},
  ],
  "versions": [{"id": 1, "head_commit_sha": head, "base_commit_sha": base, "start_commit_sha": base,
                "created_at": "2026-11-28T09:00:00.000Z", "state": "collected"}],
  "drafts": [], "next_id": 100, "log": [],
}
json.dump(state, sys.stdout, indent=1)
PY

python3 - "$(git rev-parse main)" "$(git rev-parse feature)" > "$S/state0_gh.json" <<'PY'
import json, sys
target, head = sys.argv[1], sys.argv[2]
mario, me = {"login": "mario"}, {"login": "me"}
T = "2026-11-29T09:00:00Z"
def c(i, author, body, commit=head):
    return {"id": "PRRC_%d" % i, "databaseId": i, "body": body, "url": "https://github.example/o/r/pull/1#discussion_r%d" % i,
            "createdAt": T, "state": "SUBMITTED", "author": author, "commit": {"oid": commit}, "originalCommit": {"oid": commit}}
def th(i, path, line, side, comments, resolved=False, outdated=False):
    return {"id": "PRRT_%d" % i, "isResolved": resolved, "path": path, "line": None if outdated else line,
            "originalLine": line, "startLine": None, "originalStartLine": None, "diffSide": side,
            "startDiffSide": None, "subjectType": "LINE", "comments": {"nodes": comments}}
old = c(17, mario, "Comment on an old version")
old["commit"], old["originalCommit"] = None, {"oid": "0" * 40}
state = {
  "repo": {"nameWithOwner": "o/r", "url": "https://github.example/o/r"},
  "user": me,
  "pr": {"id": "PR_1", "number": 1, "title": "Add the feature", "body": "Adds **the feature**.", "isDraft": False,
         "url": "https://github.example/o/r/pull/1", "createdAt": "2026-11-28T08:00:00Z", "state": "OPEN",
         "headRefName": "feature", "baseRefName": "main", "headRefOid": head, "baseRefOid": target, "author": mario},
  "threads": [
    th(1, "a.txt", 22, "RIGHT", [c(11, me, "Why two lines here?"), c(12, mario, "Both are needed.")]),
    th(2, "a.txt", 33, "LEFT", [c(13, mario, "Was this line needed?")]),
    th(3, "b.lua", 4, "RIGHT", [c(14, mario, "Old resolved comment")], resolved=True),
    th(4, "gone.txt", 3, "RIGHT", [old], outdated=True),
  ],
  "comments": [{"id": "IC_15", "databaseId": 15, "body": "General discussion about the PR",
                "url": "https://github.example/o/r/pull/1#issuecomment-15", "createdAt": T, "author": mario}],
  "events": [
    {"__typename": "PullRequestReview", "id": "PRR_16", "state": "APPROVED", "body": "LGTM apart from the comments",
     "url": "", "createdAt": T, "submittedAt": T, "author": mario},
    {"__typename": "HeadRefForcePushedEvent", "id": "FP_1", "createdAt": "2026-11-28T09:00:00Z", "actor": mario,
     "beforeCommit": {"oid": "1" * 40}, "afterCommit": {"oid": head}},
  ],
  "pending_review": None, "next_id": 100, "log": [],
}
json.dump(state, sys.stdout, indent=1)
PY

status=0
for spec in diff_spec history_spec review_spec github_spec; do
  echo "== $spec"
  # XDG_STATE_HOME: the "viewed files" store must not touch the real one
  out="$(cd "$S" && S="$S" XDG_STATE_HOME="$S/state" nvim --headless -u NONE -l "$HERE/$spec.lua" 2>&1)" || true
  echo "$out" | grep -E "^(FAIL|ERROR|ALL OK|[0-9]+ FAILED)" || true
  echo "$out" | grep -q "^ALL OK" || status=1
done
exit $status
