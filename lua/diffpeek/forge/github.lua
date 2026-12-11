--- diffpeek.forge.github: pull requests through `gh`.
---
--- GitHub's data is turned into the review's model (see diffpeek.forge):
---   review threads      → discussions (resolvable), their comments → notes
---   PR comments         → general discussions of one note (not resolvable)
---   review summaries    → the same, plus an activity note for the verdict
---   pending comments    → drafts (GitHub keeps them in your pending review)
---   timeline events     → system notes (activity in the timeline)
--- GitHub has no versions of the diff: the timeline lists the commits.

local config = require("diffpeek.config")
local gh = require("diffpeek.gh")
local git = require("diffpeek.git")

local Forge = {}
Forge.__index = Forge

local M = {}

M.kind = "github"
M.cli = function()
  return config.options.review.gh
end
M.installed = gh.installed

function M.probe(root, cb)
  gh.repo(root, function(err, repo)
    if err then
      return cb(err)
    end
    local owner, name = repo.nameWithOwner:match("^([^/]+)/(.+)$")
    local project = {
      id = repo.nameWithOwner,
      path = repo.nameWithOwner,
      web_url = repo.url,
      owner = owner,
      name = name,
      host = (repo.url or ""):match("^https?://([^/]+)"),
    }
    -- per pull request: its node id and the id of your pending review
    cb(nil, setmetatable({ root = root, project = project, prs = {}, pending = {} }, Forge))
  end)
end

Forge.kind = "github"
Forge.name = "GitHub"
Forge.noun = "pull request"
Forge.abbr = "PR"
Forge.sigil = "#"

function Forge:head_ref(iid)
  return ("refs/pull/%d/head"):format(iid)
end

function Forge:note_url(mr, _, note)
  return note and note.web_url or mr.web_url
end

---------------------------------------------------------------------------
-- transport
---------------------------------------------------------------------------

function Forge:graphql(query, variables, cb)
  gh.graphql(self.root, self.project.host, query, variables, cb)
end

function Forge:rest(method, endpoint, body, cb)
  gh.api(self.root, self.project.host, method, endpoint, body, cb)
end

function Forge:vars(iid)
  return { owner = self.project.owner, name = self.project.name, number = iid }
end

function Forge:connection(query, iid, get, cb)
  gh.connection(self.root, self.project.host, query, self:vars(iid), get, cb)
end

-- repos/<owner>/<name>/<rest>
function Forge:repo_path(rest)
  return ("repos/%s/%s"):format(self.project.path, rest)
end

---------------------------------------------------------------------------
-- reading
---------------------------------------------------------------------------

local PULL_FIELDS = [[
  id number title body isDraft url createdAt state
  headRefName baseRefName headRefOid baseRefOid
  author { login }
]]

local function login(actor)
  return { username = type(actor) == "table" and actor.login or "ghost" }
end

local function normalize_pr(pr)
  return {
    node_id = pr.id,
    iid = pr.number,
    title = pr.title,
    description = pr.body,
    draft = pr.isDraft,
    web_url = pr.url,
    created_at = pr.createdAt,
    state = (pr.state or ""):lower(),
    source_branch = pr.headRefName,
    target_branch = pr.baseRefName,
    author = login(pr.author),
    sha = pr.headRefOid,
    -- the tip of the target branch: the base of the diff is its merge base
    target_sha = pr.baseRefOid,
    diff_refs = { head_sha = pr.headRefOid },
  }
end

function Forge:user(cb)
  self:rest("GET", "user", nil, function(err, user)
    if err then
      return cb(err)
    end
    cb(nil, { username = user and user.login })
  end)
end

local LIST = [[
query DiffPeekPulls($owner: String!, $name: String!, $after: String) {
  repository(owner: $owner, name: $name) {
    pullRequests(states: OPEN, first: 100, after: $after, orderBy: { field: UPDATED_AT, direction: DESC }) {
      pageInfo { hasNextPage endCursor }
      nodes { ]] .. PULL_FIELDS .. [[ }
    }
  }
}]]

function Forge:list(cb)
  self:connection(LIST, nil, function(data)
    return data and data.repository and data.repository.pullRequests
  end, function(err, nodes)
    if err then
      return cb(err)
    end
    cb(nil, vim.tbl_map(normalize_pr, nodes))
  end)
end

local PULL = [[
query DiffPeekPull($owner: String!, $name: String!, $number: Int!) {
  repository(owner: $owner, name: $name) {
    pullRequest(number: $number) { ]] .. PULL_FIELDS .. [[ }
  }
}]]

function Forge:mr(iid, cb)
  self:graphql(PULL, self:vars(iid), function(err, data)
    local pr = not err and data and data.repository and data.repository.pullRequest
    if not pr then
      return cb(err or { msg = "pull request not found" })
    end
    self.prs[iid] = pr.id
    cb(nil, normalize_pr(pr))
  end)
end

local THREADS = [[
query DiffPeekThreads($owner: String!, $name: String!, $number: Int!, $after: String) {
  repository(owner: $owner, name: $name) {
    pullRequest(number: $number) {
      id
      reviews(states: PENDING, first: 1) { nodes { id } }
      reviewThreads(first: 100, after: $after) {
        pageInfo { hasNextPage endCursor }
        nodes {
          id isResolved path line originalLine startLine originalStartLine
          diffSide startDiffSide subjectType
          comments(first: 100) {
            nodes {
              id databaseId body url createdAt state author { login }
              commit { oid } originalCommit { oid }
            }
          }
        }
      }
    }
  }
}]]

local COMMENTS = [[
query DiffPeekComments($owner: String!, $name: String!, $number: Int!, $after: String) {
  repository(owner: $owner, name: $name) {
    pullRequest(number: $number) {
      comments(first: 100, after: $after) {
        pageInfo { hasNextPage endCursor }
        nodes { id databaseId body url createdAt author { login } }
      }
    }
  }
}]]

local EVENTS = [[
query DiffPeekEvents($owner: String!, $name: String!, $number: Int!, $after: String) {
  repository(owner: $owner, name: $name) {
    pullRequest(number: $number) {
      timelineItems(first: 100, after: $after, itemTypes: [
        PULL_REQUEST_REVIEW, HEAD_REF_FORCE_PUSHED_EVENT, RENAMED_TITLE_EVENT,
        READY_FOR_REVIEW_EVENT, CONVERT_TO_DRAFT_EVENT, REVIEW_REQUESTED_EVENT,
        MERGED_EVENT, CLOSED_EVENT, REOPENED_EVENT
      ]) {
        pageInfo { hasNextPage endCursor }
        nodes {
          __typename
          ... on PullRequestReview { id state body url createdAt submittedAt author { login } }
          ... on HeadRefForcePushedEvent { id createdAt actor { login } beforeCommit { oid } afterCommit { oid } }
          ... on RenamedTitleEvent { id createdAt actor { login } currentTitle }
          ... on ReadyForReviewEvent { id createdAt actor { login } }
          ... on ConvertToDraftEvent { id createdAt actor { login } }
          ... on ReviewRequestedEvent {
            id createdAt actor { login }
            requestedReviewer { ... on User { login } ... on Team { name } }
          }
          ... on MergedEvent { id createdAt actor { login } }
          ... on ClosedEvent { id createdAt actor { login } }
          ... on ReopenedEvent { id createdAt actor { login } }
        }
      }
    }
  }
}]]

--- Where a review thread sits, as a diff position: on the head when GitHub
--- still places it there, otherwise on the commit it was written on (the
--- review carries it from there).
local function position_of(th, c)
  local line, commit, start = th.line, c.commit and c.commit.oid, th.startLine
  if line == vim.NIL or line == nil then
    line, commit, start = th.originalLine, c.originalCommit and c.originalCommit.oid, th.originalStartLine
  end
  local pos = { new_path = th.path, old_path = th.path, head_sha = commit }
  if th.subjectType == "FILE" or not line then
    return pos
  end
  local side = th.diffSide == "LEFT" and "old_line" or "new_line"
  pos[side] = line
  if start and start ~= line then
    local start_side = th.startDiffSide == "LEFT" and "old_line" or "new_line"
    pos.line_range = { start = { [start_side] = start } }
  end
  return pos
end

local function note_of(c, kind)
  return {
    id = c.id,
    kind = kind,
    database_id = c.databaseId,
    body = c.body,
    author = login(c.author),
    created_at = c.createdAt,
    web_url = c.url,
    system = false,
    resolvable = false,
  }
end

local function system_note(id, actor, time, body)
  return {
    id = "sys:" .. id,
    notes = { { id = "sys:" .. id, system = true, body = body, author = login(actor), created_at = time } },
  }
end

local REVIEW_VERDICT = { APPROVED = "approved", CHANGES_REQUESTED = "requested changes", DISMISSED = "review dismissed" }

-- An event of the timeline as discussions: activity, or a review summary.
local function event_discussions(ev)
  local t = ev.__typename
  if t == "PullRequestReview" then
    local out, time = {}, ev.submittedAt or ev.createdAt
    if ev.state == "PENDING" then
      return out
    end
    if ev.body and vim.trim(ev.body) ~= "" then
      local note = note_of(ev, "review")
      note.created_at = time
      out[#out + 1] = { id = ev.id, kind = "review", notes = { note } }
    end
    if REVIEW_VERDICT[ev.state] then
      out[#out + 1] = system_note(ev.id, ev.author, time, REVIEW_VERDICT[ev.state])
    end
    return out
  end
  local body
  if t == "HeadRefForcePushedEvent" then
    local before, after = ev.beforeCommit and ev.beforeCommit.oid, ev.afterCommit and ev.afterCommit.oid
    body = ("force-pushed %s → %s"):format(git.short(before or "?"), git.short(after or "?"))
  elseif t == "RenamedTitleEvent" then
    body = "changed the title to " .. (ev.currentTitle or "")
  elseif t == "ReadyForReviewEvent" then
    body = "marked as ready for review"
  elseif t == "ConvertToDraftEvent" then
    body = "marked as draft"
  elseif t == "ReviewRequestedEvent" then
    local who = ev.requestedReviewer or {}
    body = "requested a review from " .. (who.login and ("@" .. who.login) or who.name or "someone")
  elseif t == "MergedEvent" then
    body = "merged"
  elseif t == "ClosedEvent" then
    body = "closed"
  elseif t == "ReopenedEvent" then
    body = "reopened"
  end
  return body and { system_note(ev.id, ev.actor, ev.createdAt, body) } or {}
end

--- Discussions and drafts of the pull request.
function Forge:comments(iid, cb)
  local threads, comments, events, pending_review
  local left, first_err = 3, nil
  local function done(err)
    first_err = first_err or err
    left = left - 1
    if left > 0 then
      return
    end
    if first_err then
      return cb(first_err)
    end
    self.pending[iid] = pending_review
    cb(nil, self:normalize(threads, comments, events))
  end
  self:connection(THREADS, iid, function(data)
    local pr = data and data.repository and data.repository.pullRequest
    if pr then
      self.prs[iid] = pr.id
      local reviews = pr.reviews and pr.reviews.nodes or {}
      pending_review = reviews[1] and reviews[1].id or nil
    end
    return pr and pr.reviewThreads
  end, function(err, nodes)
    threads = nodes
    done(err)
  end)
  self:connection(COMMENTS, iid, function(data)
    local pr = data and data.repository and data.repository.pullRequest
    return pr and pr.comments
  end, function(err, nodes)
    comments = nodes
    done(err)
  end)
  self:connection(EVENTS, iid, function(data)
    local pr = data and data.repository and data.repository.pullRequest
    return pr and pr.timelineItems
  end, function(err, nodes)
    events = nodes
    done(err)
  end)
end

function Forge:normalize(threads, comments, events)
  local discussions, drafts = {}, {}
  for _, th in ipairs(threads or {}) do
    local published, pending = {}, {}
    for _, c in ipairs(th.comments and th.comments.nodes or {}) do
      table.insert(c.state == "PENDING" and pending or published, c)
    end
    local first = published[1] or pending[1]
    if first then
      local position = position_of(th, first)
      if #published > 0 then
        local notes = {}
        for i, c in ipairs(published) do
          local note = note_of(c, "review_comment")
          note.resolvable, note.resolved = true, th.isResolved == true
          note.position = i == 1 and position or nil
          notes[i] = note
        end
        discussions[#discussions + 1] = { id = th.id, kind = "thread", notes = notes }
      end
      for _, c in ipairs(pending) do
        drafts[#drafts + 1] = {
          id = c.id,
          note = c.body,
          discussion_id = #published > 0 and th.id or nil,
          position = #published == 0 and position or nil,
          -- what the draft answers, to publish it on its own
          reply_to = published[1] and published[1].databaseId or nil,
        }
      end
    end
  end
  for _, c in ipairs(comments or {}) do
    discussions[#discussions + 1] = { id = c.id, kind = "comment", notes = { note_of(c, "issue_comment") } }
  end
  for _, ev in ipairs(events or {}) do
    vim.list_extend(discussions, event_discussions(ev))
  end
  -- oldest first, like GitLab's
  for i, d in ipairs(discussions) do
    d.seq = i
  end
  table.sort(discussions, function(a, b)
    local ta, tb = a.notes[1].created_at or "", b.notes[1].created_at or ""
    if ta ~= tb then
      return ta < tb
    end
    return a.seq < b.seq
  end)
  return { discussions = discussions, drafts = drafts }
end

function Forge:versions(_, cb)
  cb(nil, {})
end

---------------------------------------------------------------------------
-- writing
---------------------------------------------------------------------------

-- GitHub side and line of a GitLab-style diff line.
local function anchor(c)
  if c.new_line then
    return "RIGHT", c.new_line
  end
  return "LEFT", c.old_line
end

--- Path, side and lines (REST names) of a diff position.
local function placement(position)
  local side, line = anchor(position)
  local p = { path = position.new_path or position.old_path, side = side, line = line }
  local range = position.line_range
  if range and range.start then
    local start_side, start_line = anchor(range.start)
    if start_line and (start_side ~= side or start_line ~= line) then
      p.start_side, p.start_line = start_side, start_line
    end
  end
  return p
end

-- "> " before every line of `text`.
local function quote(text)
  local lines = vim.split(vim.trim((text or ""):gsub("\r", "")), "\n", { plain = true })
  return table.concat(
    vim.tbl_map(function(l)
      return l == "" and ">" or ("> " .. l)
    end, lines),
    "\n"
  )
end

--- Line comments and replies in a review thread can be drafts; PR comments
--- (general ones, and answers to them) cannot.
function Forge:can_draft(target)
  if target.kind == "line" then
    return true
  end
  return target.kind == "reply" and target.thread.kind == "thread"
end

function Forge:create_discussion(iid, body, position, cb)
  if not position then
    return self:rest("POST", self:repo_path(("issues/%d/comments"):format(iid)), { body = body }, cb)
  end
  local p = placement(position)
  self:rest("POST", self:repo_path(("pulls/%d/comments"):format(iid)), {
    body = body,
    commit_id = position.head_sha,
    path = p.path,
    line = p.line,
    side = p.side,
    start_line = p.start_line,
    start_side = p.start_side,
  }, cb)
end

-- Answer to the review comment `database_id`, sent right away.
function Forge:reply_to(iid, database_id, body, cb)
  local path = self:repo_path(("pulls/%d/comments/%s/replies"):format(iid, database_id))
  self:rest("POST", path, { body = body }, cb)
end

function Forge:reply(iid, thread, body, cb)
  if thread.kind == "thread" then
    return self:reply_to(iid, thread.notes[1].database_id, body, cb)
  end
  -- PR comments have no threads: a new comment quoting the last one
  local last = thread.notes[#thread.notes]
  self:create_discussion(iid, ("%s\n\n%s"):format(quote(last and last.body), body), nil, cb)
end

local UPDATE = {
  review_comment = [[
mutation($id: ID!, $body: String!) {
  updatePullRequestReviewComment(input: { pullRequestReviewCommentId: $id, body: $body }) { clientMutationId }
}]],
  issue_comment = [[
mutation($id: ID!, $body: String!) {
  updateIssueComment(input: { id: $id, body: $body }) { clientMutationId }
}]],
  review = [[
mutation($id: ID!, $body: String!) {
  updatePullRequestReview(input: { pullRequestReviewId: $id, body: $body }) { clientMutationId }
}]],
}

local DELETE = {
  review_comment = [[
mutation($id: ID!) { deletePullRequestReviewComment(input: { id: $id }) { clientMutationId } }]],
  issue_comment = [[
mutation($id: ID!) { deleteIssueComment(input: { id: $id }) { clientMutationId } }]],
}

function Forge:update_note(_, _, note, body, cb)
  self:graphql(UPDATE[note.kind], { id = note.id, body = body }, cb)
end

function Forge:delete_note(_, _, note, cb)
  if not DELETE[note.kind] then
    return cb({ msg = "GitHub cannot delete the summary of a review (edit it instead)" })
  end
  self:graphql(DELETE[note.kind], { id = note.id }, cb)
end

local RESOLVE = [[
mutation($id: ID!) { resolveReviewThread(input: { threadId: $id }) { clientMutationId } }]]
local UNRESOLVE = [[
mutation($id: ID!) { unresolveReviewThread(input: { threadId: $id }) { clientMutationId } }]]

function Forge:resolve(_, thread, resolved, cb)
  self:graphql(resolved and RESOLVE or UNRESOLVE, { id = thread.id }, cb)
end

local START_REVIEW = [[
mutation($pr: ID!) {
  addPullRequestReview(input: { pullRequestId: $pr }) { pullRequestReview { id } }
}]]

--- Node id of the pull request (cached by `mr`).
function Forge:pr_id(iid, cb)
  if self.prs[iid] then
    return cb(nil, self.prs[iid])
  end
  self:mr(iid, function(err)
    cb(err, self.prs[iid])
  end)
end

--- Your pending review, started when there is none: drafts live in it.
function Forge:pending_review(iid, cb)
  if self.pending[iid] then
    return cb(nil, self.pending[iid])
  end
  self:pr_id(iid, function(err, pr)
    if err then
      return cb(err)
    end
    self:graphql(START_REVIEW, { pr = pr }, function(err2, data)
      local review = data and data.addPullRequestReview and data.addPullRequestReview.pullRequestReview
      if err2 or not review then
        return cb(err2 or { msg = "could not start a review" })
      end
      self.pending[iid] = review.id
      cb(nil, review.id)
    end)
  end)
end

local ADD_THREAD = [[
mutation($review: ID!, $path: String!, $body: String!, $line: Int!, $side: DiffSide!, $startLine: Int, $startSide: DiffSide) {
  addPullRequestReviewThread(input: {
    pullRequestReviewId: $review, path: $path, body: $body,
    line: $line, side: $side, startLine: $startLine, startSide: $startSide
  }) { thread { id } }
}]]

local ADD_REPLY = [[
mutation($review: ID!, $thread: ID!, $body: String!) {
  addPullRequestReviewThreadReply(input: {
    pullRequestReviewId: $review, pullRequestReviewThreadId: $thread, body: $body
  }) { comment { id } }
}]]

---@param draft { body: string, thread?: table, position?: table }
function Forge:create_draft(iid, draft, cb)
  self:pending_review(iid, function(err, review)
    if err then
      return cb(err)
    end
    if draft.thread then
      return self:graphql(ADD_REPLY, { review = review, thread = draft.thread.id, body = draft.body }, cb)
    end
    local p = placement(draft.position)
    self:graphql(ADD_THREAD, {
      review = review,
      path = p.path,
      body = draft.body,
      line = p.line,
      side = p.side,
      startLine = p.start_line,
      startSide = p.start_side,
    }, cb)
  end)
end

function Forge:update_draft(_, draft, body, cb)
  self:graphql(UPDATE.review_comment, { id = draft.id, body = body }, cb)
end

function Forge:delete_draft(_, draft, cb)
  self:graphql(DELETE.review_comment, { id = draft.id }, cb)
end

--- GitHub cannot publish one comment of a pending review: it is sent again
--- on its own, then the draft is deleted.
function Forge:publish_draft(iid, draft, cb)
  local function drop(err)
    if err then
      return cb(err)
    end
    self:delete_draft(iid, draft, cb)
  end
  if draft.reply_to then
    return self:reply_to(iid, draft.reply_to, draft.note, drop)
  end
  self:create_discussion(iid, draft.note, draft.position, drop)
end

--- GitHub wants a summary to request changes without comments.
---@param opts { drafts: integer, verdict?: string }
function Forge:needs_summary(opts)
  return opts.verdict == "request_changes" and opts.drafts == 0
end

local EVENT = { approve = "APPROVE", request_changes = "REQUEST_CHANGES" }

local SUBMIT = [[
mutation($review: ID!, $event: PullRequestReviewEvent!, $body: String) {
  submitPullRequestReview(input: { pullRequestReviewId: $review, event: $event, body: $body }) {
    pullRequestReview { id }
  }
}]]

local REVIEW_NOW = [[
mutation($pr: ID!, $event: PullRequestReviewEvent!, $body: String) {
  addPullRequestReview(input: { pullRequestId: $pr, event: $event, body: $body }) {
    pullRequestReview { id }
  }
}]]

--- Submits your pending review (its drafts) with the verdict, in one go.
---@param opts { drafts: integer, verdict?: "approve"|"request_changes", body?: string }
function Forge:submit(iid, opts, cb)
  local event = EVENT[opts.verdict] or "COMMENT"
  local function done(err)
    if not err then
      self.pending[iid] = nil
    end
    cb(err)
  end
  local pending = self.pending[iid]
  if pending then
    return self:graphql(SUBMIT, { review = pending, event = event, body = opts.body }, done)
  end
  if not opts.verdict then
    return cb()
  end
  self:pr_id(iid, function(err, pr)
    if err then
      return cb(err)
    end
    self:graphql(REVIEW_NOW, { pr = pr, event = event, body = opts.body }, done)
  end)
end

return M
