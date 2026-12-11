--- diffpeek.review: review of a GitLab merge request or a GitHub pull request
--- inside the view (the forge, see diffpeek.forge, talks to the server).
---
--- The diff shown is the remote one (base → head of the merge request), so
--- comment positions match the server's. Drafts stay on the server until the
--- review is submitted (GitLab draft notes, the pending review on GitHub), and
--- show up in the web UI too.

local complete = require("diffpeek.complete")
local config = require("diffpeek.config")
local diff = require("diffpeek.diff")
local git = require("diffpeek.git")
local forge_mod = require("diffpeek.forge")
local timeline_mod = require("diffpeek.timeline")
local util = require("diffpeek.util")
local view_mod = require("diffpeek.view")

local api = vim.api

local M = {}

local Review = {}
Review.__index = Review

local ns = api.nvim_create_namespace("diffpeek_review")
local compose_seq = 0

local ICON = { open = "●", resolved = "✓", draft = "✎", note = "○" }
-- for the key guide
M.ICON = ICON

---------------------------------------------------------------------------
-- helpers
---------------------------------------------------------------------------

local function valid_win(win)
  return win ~= nil and api.nvim_win_is_valid(win)
end

local function valid_buf(buf)
  return buf ~= nil and api.nvim_buf_is_valid(buf)
end

-- First key of an entry of a group, for hints shown to the user.
local function hint(kind, name)
  return config.lhs(kind, name)[1] or "?"
end

local function body_lines(text, max)
  local clean = (text or ""):gsub("\r", "")
  local lines = vim.split(clean, "\n", { plain = true })
  while #lines > 0 and vim.trim(lines[#lines]) == "" do
    lines[#lines] = nil
  end
  if max and #lines > max then
    local rest = #lines - max
    lines = vim.list_slice(lines, 1, max)
    lines[#lines + 1] = ("… (+%s)"):format(util.plural(rest, "line"))
  end
  return lines
end

local function first_line(text)
  return vim.trim((text or ""):match("^[^\r\n]*") or "")
end

-- Accumulates lines made of { text, highlight } chunks.
local function builder()
  local b = { lines = {}, hls = {}, map = {} }
  function b:add(chunks, item)
    local row, text = #self.lines, ""
    for _, chunk in ipairs(chunks) do
      local s, hl = chunk[1], chunk[2]
      if hl and s ~= "" then
        self.hls[#self.hls + 1] = { row, #text, #text + #s, hl }
      end
      text = text .. s
    end
    self.lines[row + 1] = text
    self.map[row + 1] = item
  end
  return b
end

local function paint(buf, hls)
  api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  for _, h in ipairs(hls) do
    api.nvim_buf_set_extmark(buf, ns, h[1], h[2], { end_col = h[3], hl_group = h[4] })
  end
end

local function open_float(lines, hls, enter, win_config)
  local buf = api.nvim_create_buf(false, true)
  api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  paint(buf, hls or {})
  vim.bo[buf].modifiable = false
  vim.bo[buf].bufhidden = "wipe"
  local win = api.nvim_open_win(
    buf,
    enter,
    vim.tbl_extend("force", { style = "minimal", border = "rounded", zindex = 60 }, win_config)
  )
  vim.wo[win].wrap = true
  vim.wo[win].linebreak = true
  return buf, win
end

local function pick_remote(root, project)
  local remotes = git.remotes(root)
  local path = (project.path or ""):lower()
  for _, remote in ipairs(remotes) do
    local url = remote.url:lower():gsub("%.git$", ""):gsub("/+$", "")
    if path ~= "" and url:sub(-#path) == path then
      return remote.name
    end
  end
  for _, remote in ipairs(remotes) do
    if remote.name == "origin" then
      return "origin"
    end
  end
  return remotes[1] and remotes[1].name
end

---------------------------------------------------------------------------
-- viewed files (kept locally, per merge request)
---------------------------------------------------------------------------

local function viewed_path()
  return vim.fn.stdpath("state") .. "/diffpeek/viewed.json"
end

local function load_viewed()
  local ok, lines = pcall(vim.fn.readfile, viewed_path())
  if not ok then
    return {}
  end
  local decoded, data = pcall(vim.json.decode, table.concat(lines, "\n"))
  return (decoded and type(data) == "table") and data or {}
end

local function save_viewed(store)
  local path = viewed_path()
  vim.fn.mkdir(vim.fs.dirname(path), "p")
  pcall(vim.fn.writefile, { vim.json.encode(store) }, path)
end

-- What "this file, as I read it" means: the blobs on both sides of its diff
-- (of the whole MR diff, even while a part of it is on screen: `sig`).
local function signature(e)
  return e.sig or ((e.old_blob or "") .. ":" .. (e.new_blob or ""))
end

---------------------------------------------------------------------------
-- start
---------------------------------------------------------------------------

--- Opens the review of MR `iid` (or lets you pick one of the open ones).
function M.start(iid)
  local root = git.root()
  if not root then
    return util.err("Not inside a git repo.")
  end
  forge_mod.detect(root, function(err, forge)
    if err then
      return util.err(
        ("Reviews are not available in this repo:\n%s\n\nCheck the remote and `glab auth status` / `gh auth status` (:checkhealth diffpeek)."):format(
          err
        )
      )
    end
    if iid then
      return M.load(forge, iid)
    end
    M.pick(forge)
  end)
end

function M.pick(forge)
  local root = forge.root
  forge:list(function(err, mrs)
    if err then
      return util.err(("Cannot list %ss: %s"):format(forge.noun, err.msg))
    end
    if #mrs == 0 then
      return util.notify(("No open %ss in %s."):format(forge.noun, forge.project.path))
    end
    -- the one of the current branch first
    local branch = git.current_branch(root)
    local sorted = {}
    for _, mr in ipairs(mrs) do
      if mr.source_branch == branch then
        sorted[#sorted + 1] = mr
      end
    end
    for _, mr in ipairs(mrs) do
      if mr.source_branch ~= branch then
        sorted[#sorted + 1] = mr
      end
    end
    vim.ui.select(sorted, {
      prompt = ("%s to review"):format(forge.noun:gsub("^%l", string.upper)),
      format_item = function(mr)
        return ("%s%s%d  %s  (%s → %s)  @%s"):format(
          mr.source_branch == branch and "● " or "  ",
          forge.sigil,
          mr.iid,
          mr.title,
          mr.source_branch,
          mr.target_branch,
          mr.author and mr.author.username or "?"
        )
      end,
    }, function(mr)
      if mr then
        M.load(forge, mr.iid)
      end
    end)
  end)
end

function M.load(forge, iid)
  local root, project = forge.root, forge.project
  util.notify(("Loading %s %s%s…"):format(forge.noun, forge.sigil, iid))
  forge:mr(iid, function(err, mr)
    if err then
      return util.err(("%s %s%s is not available: %s"):format(forge.noun, forge.sigil, iid, err.msg))
    end
    local self = setmetatable({
      root = root,
      forge = forge,
      project = project,
      iid = mr.iid,
      mr = mr,
      remote = pick_remote(root, project),
      discussions = {},
      drafts = {},
      threads = {},
      groups = {},
      expanded = {},
      started = false,
      hide_viewed = config.options.review.hide_viewed,
    }, Review)
    self.timeline = timeline_mod.new(self)
    self.viewed_key = ("%s%s%d"):format(project.web_url or project.path or "?", forge.sigil, mr.iid)
    self.viewed = load_viewed()[self.viewed_key] or {}
    self:fetch_refs(function()
      if not self:resolve_refs() then
        return
      end
      self:compute_sync()
      self:fetch_comments(function(cerr)
        if cerr then
          util.warn("Comments not loaded: " .. cerr.msg)
        end
        self:open()
      end)
    end)
  end)
end

--- Fetches the MR commits without touching local branches: the head lands in
--- refs/diffpeek/mr/<iid>, the target only updates its remote-tracking branch.
--- GitLab names the head refs/merge-requests/<iid>/head, GitHub refs/pull/<iid>/head.
function Review:fetch_refs(cb)
  if not self.remote then
    return cb()
  end
  local mr = self.mr
  local head = ("+%s:refs/diffpeek/mr/%d"):format(self.forge:head_ref(mr.iid), mr.iid)
  local target = ("+refs/heads/%s:refs/remotes/%s/%s"):format(mr.target_branch, self.remote, mr.target_branch)
  local function fetch(refspecs, done)
    local cmd = { "git", "-C", self.root, "fetch", "--quiet", "--no-tags", self.remote }
    vim.list_extend(cmd, refspecs)
    util.run_async(cmd, { env = { GIT_TERMINAL_PROMPT = "0" } }, done)
  end
  fetch({ head, target }, function(res)
    if res.code == 0 then
      return cb()
    end
    -- the target branch may be gone: retry with the head alone
    fetch({ head }, function(res2)
      if res2.code ~= 0 then
        self.fetch_error = vim.trim(res2.stderr)
      end
      cb()
    end)
  end)
end

function Review:resolve_refs()
  local refs = self.mr.diff_refs or {}
  local head = refs.head_sha or self.mr.sha
  local why = self.fetch_error and (":\n" .. self.fetch_error) or "."
  if not head or not git.rev_parse(self.root, head) then
    util.err(("Commit %s of the %s is not available locally%s"):format(git.short(head), self.forge.noun, why))
    return false
  end
  local base = refs.base_sha
  if not base or not git.rev_parse(self.root, base) then
    -- GitHub gives the tip of the target branch: the base is its merge base
    base = self.mr.target_sha and git.merge_base(self.root, self.mr.target_sha, head)
    base = base or (self.remote and git.merge_base(self.root, self.remote .. "/" .. self.mr.target_branch, head))
    if not base then
      util.err(("Cannot determine the base of the %s%s"):format(self.forge.noun, why))
      return false
    end
  end
  self.head_sha, self.base_sha, self.start_sha = head, base, refs.start_sha or base
  if self.fetch_error then
    util.warn("git fetch failed, using the commits already available locally:\n" .. self.fetch_error)
  end
  return true
end

--- Compares the local source branch with the remote head of the MR.
function Review:compute_sync()
  local branch = self.mr.source_branch
  local sync = { branch = branch, ahead = 0, behind = 0 }
  local local_sha = git.rev_parse(self.root, "refs/heads/" .. branch)
  sync.on_branch = git.current_branch(self.root) == branch
  sync.dirty = sync.on_branch and git.is_dirty(self.root)
  if not local_sha then
    sync.state = "missing"
  elseif local_sha == self.head_sha then
    sync.state = "synced"
  else
    sync.ahead, sync.behind = git.ahead_behind(self.root, local_sha, self.head_sha)
    sync.ahead, sync.behind = sync.ahead or 0, sync.behind or 0
    if sync.ahead > 0 and sync.behind > 0 then
      sync.state = "diverged"
    elseif sync.behind > 0 then
      sync.state = "behind"
    else
      sync.state = "ahead"
    end
  end
  self.sync = sync
end

--- Text + highlight describing local vs remote; `warn` when they differ.
function Review:sync_message()
  local s = self.sync
  if not s then
    return "", "DiffPeekDim", false
  end
  local msg
  if s.state == "missing" then
    return "branch not checked out locally", "DiffPeekDim", false
  elseif s.state == "synced" then
    if not s.dirty then
      return ICON.resolved .. " local branch in sync with the remote", "DiffPeekThreadResolved", false
    end
    msg = "local branch in sync, but with uncommitted changes"
  elseif s.state == "ahead" then
    msg = ("local is %s ahead (not pushed)"):format(util.plural(s.ahead, "commit"))
  elseif s.state == "behind" then
    msg = ("local is %s behind the remote"):format(util.plural(s.behind, "commit"))
  else
    msg = ("local and remote have diverged (%d ahead, %d behind)"):format(s.ahead, s.behind)
  end
  if s.dirty and s.state ~= "synced" then
    msg = msg .. ", with uncommitted changes"
  end
  return "⚠ " .. msg, "DiffPeekWarn", true
end

function Review:winbar_note()
  local msg, _, warn = self:sync_message()
  if not warn then
    return ""
  end
  return "  %#DiffPeekWarn#" .. util.stl_escape(msg) .. "%*"
end

--- Files, labels and title of the view for the changes on screen: all of
--- them (base → head) or those after a point of the timeline (`self.range`).
function Review:content(files)
  local mr = self.mr
  return {
    files = files,
    labels = {
      a = self.range and self.range.label or mr.target_branch,
      b = self.range and self.range.end_label or (mr.source_branch .. " (remote)"),
    },
    title = ("%s %s"):format(self:ref(), mr.title),
    subtitle = self.range and self.range.title or nil,
  }
end

--- "!12" on GitLab, "#12" on GitHub.
function Review:ref()
  return self.forge.sigil .. self.iid
end

function Review:open()
  local files, err = view_mod.entries(self.root, self.base_sha, self.head_sha)
  if not files then
    return util.err("git diff failed: " .. tostring(err))
  end
  local mr = self.mr
  if #self.drafts > 0 then
    self.started = true
  end
  self.full_files = files
  self:apply_viewed(files)
  view_mod.open(vim.tbl_extend("force", self:content(files), { root = self.root, review = self }))
  self.timeline:load()
  self:start_polling()
  local msg, _, warn = self:sync_message()
  if warn then
    local detail = msg:gsub("^⚠ ", "")
    util.warn(("%s %s\nThe review shows the remote state: %s."):format(self:ref(), mr.source_branch, detail))
  end
  if #self.drafts > 0 then
    util.notify(
      ("You have %s: %s submits them."):format(util.plural(#self.drafts, "pending draft"), hint("action", "submit"))
    )
  end
end

---------------------------------------------------------------------------
-- changes from a point of the timeline on
---------------------------------------------------------------------------

--- Fetches the commits of `shas` missing locally: older pushes of the MR are
--- not on any branch after a rebase. Best effort: `cb` runs in any case.
function Review:fetch_commits(shas, cb)
  local missing, seen = {}, {}
  for _, sha in ipairs(shas) do
    if type(sha) == "string" and not seen[sha] and not git.rev_parse(self.root, sha) then
      seen[sha] = true
      missing[#missing + 1] = sha
    end
  end
  if #missing == 0 or not self.remote then
    return cb()
  end
  local left = #missing
  for _, sha in ipairs(missing) do
    local cmd = { "git", "-C", self.root, "fetch", "--quiet", "--no-tags", self.remote, sha }
    util.run_async(cmd, { env = { GIT_TERMINAL_PROMPT = "0" } }, function()
      left = left - 1
      if left == 0 then
        cb()
      end
    end)
  end
end

--- In a partial diff the "viewed" marks keep referring to the whole MR diff.
function Review:sign_entries(files)
  for _, e in ipairs(files) do
    e.sig = nil
    if self.range then
      local full = self:full_entry(e.path)
      e.sig = full and signature(full) or ("range:" .. signature(e))
    end
  end
end

--- Shows the changes from commit `range.sha` to the head of the MR (nil: all
--- of them, base → head). `opts.key` is the timeline row it comes from,
--- `opts.after` runs once the diff is on screen. `opts.force` rebuilds it even
--- when the range is the same; `opts.moved_from` is the previous head, when
--- the MR got new commits: the cursor is carried onto the new one.
---@param range? { sha: string, label: string, title: string }
---@param opts? { key?: string, after?: fun(), fetched?: boolean, force?: boolean, moved_from?: string }
function Review:set_range(range, opts)
  opts = opts or {}
  local view = self.view
  if not view or view.closed then
    return
  end
  local function done()
    self.timeline.selected, self.timeline.selected_to = opts.key, opts.to_key
    self:refresh_ui()
    if opts.after then
      opts.after()
    end
  end
  local function ends(r)
    return (r and r.sha or "") .. ":" .. (r and r.head or "")
  end
  if not opts.force and ends(range) == ends(self.range) then
    self.range = range
    return done()
  end
  for _, sha in ipairs(range and { range.sha, range.head } or {}) do
    if not git.rev_parse(self.root, sha) then
      if opts.fetched then
        return util.err(("Commit %s is not available: the remote did not send it."):format(git.short(sha)))
      end
      return self:fetch_commits({ range.sha, range.head }, function()
        self:set_range(range, vim.tbl_extend("force", opts, { fetched = true }))
      end)
    end
  end
  local full, err = view_mod.entries(self.root, self.base_sha, self.head_sha)
  local files = full
  if full and range then
    files, err = view_mod.entries(self.root, range.sha, range.head or self.head_sha)
  end
  if not files then
    return util.err("git diff failed: " .. tostring(err))
  end
  self.range, self.full_files = range, full
  self:sign_entries(files)
  self:apply_viewed(files)
  local current = view:entry()
  -- rebuilding the same range (new commits): stay where you were
  local pos = opts.force and view:cursor_pos() or nil
  local stale = view:set_content(self:content(files))
  self:organize()
  local idx = current and view:find(current.path, current.old_path)
  local show_opts = { focus = false }
  if idx and pos then
    local line = pos.line
    -- a part ending before the head keeps its right side
    if opts.moved_from and pos.side == "new" and not (range and range.head) then
      local hunks = self:carry(opts.moved_from, self.head_sha, current.path, view.files[idx].path)
      line = hunks and diff.counterpart(hunks, "old", line) or line
    end
    show_opts.side, show_opts.line = pos.side, line
  end
  view:show(idx or view:first_visible(), show_opts)
  for _, buf in ipairs(stale) do
    if valid_buf(buf) and #vim.fn.win_findbuf(buf) == 0 then
      pcall(api.nvim_buf_delete, buf, { force = true })
    end
  end
  done()
end

---------------------------------------------------------------------------
-- comments
---------------------------------------------------------------------------

function Review:fetch_comments(cb)
  -- refreshes may overlap: only the last one started counts
  self.fetch_seq = (self.fetch_seq or 0) + 1
  local seq = self.fetch_seq
  local pending, first_err = self.me and 1 or 2, nil
  local res = {}
  local function done(err)
    first_err = first_err or err
    pending = pending - 1
    if pending > 0 then
      return
    end
    if seq == self.fetch_seq then
      self.discussions = res.discussions or self.discussions
      self.drafts = res.drafts or self.drafts
      if res.drafts_supported == false then
        -- GitLab too old (or not enough permissions): no drafts
        self.drafts_supported = false
      end
      self:index()
    end
    cb(first_err)
  end
  self.forge:comments(self.iid, function(err, data)
    res = data or {}
    done(err)
  end)
  if not self.me then
    self.forge:user(function(err, user)
      if user then
        self.me = user.username
      end
      done(err)
    end)
  end
end

--- Turns discussions and drafts into "threads" ready to be shown.
function Review:index()
  local threads, by_id = {}, {}
  local function locate(t, pos)
    if not pos then
      return
    end
    t.position = pos
    t.path, t.old_path = pos.new_path or pos.old_path, pos.old_path
    if pos.new_line then
      t.side, t.line = "new", pos.new_line
    elseif pos.old_line then
      t.side, t.line = "old", pos.old_line
    end
    t.outdated = pos.head_sha ~= nil and pos.head_sha ~= self.head_sha
  end

  for _, d in ipairs(self.discussions) do
    local notes = {}
    for _, note in ipairs(d.notes or {}) do
      if not note.system then
        notes[#notes + 1] = note
      end
    end
    if #notes > 0 then
      -- kind: what the forge calls it (GitHub: review "thread" or PR "comment")
      local t = { id = d.id, kind = d.kind, notes = notes, drafts = {}, seq = #threads + 1 }
      t.resolvable = notes[1].resolvable == true
      t.resolved = t.resolvable
      for _, note in ipairs(notes) do
        if note.resolvable and not note.resolved then
          t.resolved = false
        end
      end
      locate(t, notes[1].position)
      threads[#threads + 1] = t
      by_id[d.id] = t
    end
  end

  for _, d in ipairs(self.drafts) do
    local parent = d.discussion_id and by_id[d.discussion_id]
    if parent then
      parent.drafts[#parent.drafts + 1] = d
    else
      local t = { id = "draft:" .. d.id, notes = {}, drafts = { d }, draft_only = true, seq = #threads + 1 }
      locate(t, d.position)
      threads[#threads + 1] = t
    end
  end
  self.threads = threads
end

---------------------------------------------------------------------------
-- where the comments land
---------------------------------------------------------------------------

-- A thread is "changed" in a partial diff when a change on screen comes this
-- close to its line.
local NEAR = 2

local function near_change(hunks, side, line)
  for _, h in ipairs(hunks) do
    local start, count = h[3], h[4]
    if side == "old" then
      start, count = h[1], h[2]
    end
    local first, last = start, start + count - 1
    if count == 0 then
      -- nothing left on this side: the change sits between two lines
      first, last = start + 1, start
    end
    if line >= first - NEAR and line <= last + NEAR then
      return true
    end
  end
  return false
end

--- Hunks carrying the lines of `path` at commit `from` onto `to_path` at `to`
--- (cached); nil when one of the two commits is not available locally.
function Review:carry(from, to, path, to_path)
  self.carry_cache = self.carry_cache or {}
  local key = table.concat({ from, to, path, to_path }, "\0")
  local hunks = self.carry_cache[key]
  if hunks == nil then
    hunks = false
    if git.rev_parse(self.root, from) and git.rev_parse(self.root, to) then
      hunks = git.hunks(self.root, from, to, path, to_path)
    end
    self.carry_cache[key] = hunks
  end
  return hunks or nil
end

--- Where thread `t` lands in entry `e` of the diff on screen: the commented
--- line is carried from the commit it was written on to the one shown, through
--- the changes made in between. Returns the side, the line and whether that
--- line itself changed on the way (nil: unknown, a commit is missing).
function Review:place(t, e)
  local pos = t.position
  if not (t.line and pos and e) or e.binary then
    return nil
  end
  local side = t.side
  local src = side == "new" and pos.head_sha or pos.base_sha
  local src_path = side == "new" and pos.new_path or pos.old_path
  local dst = side == "new" and e.b or e.a
  if dst.kind ~= "rev" then
    -- that side is empty here (a file the changes on screen add or delete)
    side = side == "new" and "old" or "new"
    dst = side == "new" and e.b or e.a
    if dst.kind ~= "rev" then
      return nil
    end
  end
  if not src or src == dst.rev then
    return side, t.line, false
  end
  local hunks = self:carry(src, dst.rev, src_path or dst.path, dst.path)
  if not hunks then
    return side, t.line, nil
  end
  local line, h = diff.old_to_new(hunks, t.line)
  if line then
    return side, line, false
  end
  return side, math.max(h[4] > 0 and h[3] or h[3] + 1, 1), true
end

--- Entry of the whole MR diff for `path`.
function Review:full_entry(path)
  for _, e in ipairs(self.full_files or {}) do
    if e.path == path or e.old_path == path then
      return e
    end
  end
end

--- Groups the threads by file, in the order of the view's file list, and
--- places them in the diff on screen (`view_side`, `view_line`).
function Review:organize()
  local view = self.view
  local by_idx, orphans, general = {}, {}, { threads = {} }
  for _, t in ipairs(self.threads) do
    t.file_idx = t.path and view and view:find(t.path, t.old_path) or nil
    t.view_side, t.view_line, t.touched = nil, nil, false
    local e = t.file_idx and view.files[t.file_idx]
    if e then
      local side, line, changed = self:place(t, e)
      t.view_side, t.view_line = side, line
      if t.side == "new" and side == "new" and changed ~= nil and e.b.rev == self.head_sha then
        -- outdated only when the line itself changed after the comment
        t.outdated = changed
      end
      if self.range and line then
        t.touched = near_change(view:hunks(e), side, line)
      end
    end
    if not t.path then
      table.insert(general.threads, t)
    elseif t.file_idx then
      by_idx[t.file_idx] = by_idx[t.file_idx] or { path = t.path, idx = t.file_idx, threads = {} }
      table.insert(by_idx[t.file_idx].threads, t)
    else
      orphans[t.path] = orphans[t.path] or { path = t.path, orphan = true, threads = {} }
      table.insert(orphans[t.path].threads, t)
    end
  end
  local function by_line(a, b)
    local la, lb = a.view_line or a.line or 0, b.view_line or b.line or 0
    if la ~= lb then
      return la < lb
    end
    return a.seq < b.seq
  end
  local groups, ordered = {}, {}
  -- files in the order of the list (a tree sorts them differently)
  local rank = {}
  for k, idx in ipairs(view and view:order() or {}) do
    rank[idx] = k
  end
  local idxs = vim.tbl_keys(by_idx)
  table.sort(idxs, function(a, b)
    return (rank[a] or a) < (rank[b] or b)
  end)
  for _, idx in ipairs(idxs) do
    table.sort(by_idx[idx].threads, by_line)
    groups[#groups + 1] = by_idx[idx]
    for _, t in ipairs(by_idx[idx].threads) do
      if t.view_line then
        ordered[#ordered + 1] = t
      end
    end
  end
  local paths = vim.tbl_keys(orphans)
  table.sort(paths)
  for _, path in ipairs(paths) do
    table.sort(orphans[path].threads, by_line)
    groups[#groups + 1] = orphans[path]
  end
  if #general.threads > 0 then
    groups[#groups + 1] = general
  end
  self.groups, self.ordered = groups, ordered
end

function Review:thread_icon(t)
  if t.draft_only then
    return ICON.draft, "DiffPeekDraft"
  elseif t.resolved then
    return ICON.resolved, "DiffPeekThreadResolved"
  elseif t.resolvable then
    return ICON.open, "DiffPeekThreadOpen"
  end
  return ICON.note, "DiffPeekDim"
end

--- Where a thread sits: "line 22", "line −33" (old side), "lines 5–9"…
function Review:where(t)
  if not t.line then
    if t.path then
      return "file"
    end
    return (t.resolvable and not t.draft_only) and "discussion" or "comment"
  end
  local range = t.position and t.position.line_range
  local start = range and range.start and (range.start.new_line or range.start.old_line)
  if start and start ~= t.line then
    return ("lines %d–%d"):format(math.min(start, t.line), math.max(start, t.line))
  end
  return (t.side == "old" and "line −" or "line ") .. t.line
end

--- How a thread starts: who opened it and its first line.
function Review:opening(t)
  local note = t.notes[1]
  if note then
    return ("@%s: %s"):format(note.author.username, first_line(note.body))
  end
  return "draft: " .. first_line(t.drafts[1].note)
end

function Review:summary(t)
  return ("%s %s · %s"):format(t.path or "general", self:where(t), self:opening(t))
end

function Review:counts()
  local open, resolved = 0, 0
  for _, t in ipairs(self.threads) do
    if t.resolved then
      resolved = resolved + 1
    elseif t.resolvable then
      open = open + 1
    end
  end
  return open, resolved, #self.drafts
end

--- Badge for the file list: open discussions and drafts of the file.
function Review:file_badge(idx)
  local open, drafts = 0, 0
  for _, t in ipairs(self.threads) do
    if t.file_idx == idx then
      if t.resolvable and not t.resolved then
        open = open + 1
      end
      drafts = drafts + #t.drafts
    end
  end
  local chunks = {}
  if open > 0 then
    chunks[#chunks + 1] = { (" %s%d"):format(ICON.open, open), "DiffPeekThreadOpen" }
  end
  if drafts > 0 then
    chunks[#chunks + 1] = { (" %s%d"):format(ICON.draft, drafts), "DiffPeekDraft" }
  end
  return chunks
end

---------------------------------------------------------------------------
-- viewed files
---------------------------------------------------------------------------

--- Sets `viewed` / `changed_since_viewed` / `hidden` on the entries.
function Review:apply_viewed(files)
  for _, e in ipairs(files or (self.view and self.view.files) or {}) do
    local seen = self.viewed[e.path]
    e.viewed = seen ~= nil and seen == signature(e)
    e.changed_since_viewed = seen ~= nil and seen ~= signature(e)
    e.hidden = e.viewed and self.hide_viewed
  end
end

--- Marks the file as viewed (or not): the one under the cursor in the file
--- list, the current one elsewhere. A viewed file comes back when it changes.
function Review:toggle_viewed()
  local view = self.view
  local idx = view.idx
  local in_list = api.nvim_get_current_win() == view.files_win
  if in_list then
    idx = view.file_rows[api.nvim_win_get_cursor(0)[1]] or idx
  end
  local e = view.files[idx]
  if not e then
    return
  end
  self.viewed[e.path] = (not e.viewed) and signature(e) or nil
  local store = load_viewed()
  store[self.viewed_key] = next(self.viewed) and self.viewed or nil
  save_viewed(store)
  self:apply_viewed()

  if e.viewed and idx == view.idx then
    -- on to the next file still to read
    local nxt = view:step_index(idx, 1, function(other)
      return other.viewed
    end)
    if nxt then
      return view:show(nxt, { focus = not in_list })
    end
    util.notify("All files viewed.")
  end
  view:render_files()
end

function Review:toggle_hide_viewed()
  self.hide_viewed = not self.hide_viewed
  self:apply_viewed()
  self.view:render_files()
  util.notify(self.hide_viewed and "Viewed files hidden." or "Viewed files shown.")
end

---------------------------------------------------------------------------
-- comments panel
---------------------------------------------------------------------------

function Review:attach_view(view)
  self.view = view
  self:open_panel()
  if config.options.review.timeline then
    self.timeline:open()
  end
end

--- Window of the timeline (under the file list), if open.
function Review:timeline_win()
  return self.timeline and self.timeline:win_valid() and self.timeline.win or nil
end

function Review:open_panel()
  local view = self.view
  local buf, fresh = view:scratch("comments", "comments")
  self.panel_buf = buf
  self.panel_win = api.nvim_open_win(buf, false, {
    split = "right",
    win = -1,
    width = config.options.review.width,
  })
  view_mod.panel_winopts(self.panel_win, true)
  if fresh then
    vim.bo[buf].filetype = "diffpeek-comments"
    view:attach(buf, { panel = "comments" })
    api.nvim_create_autocmd("CursorMoved", {
      group = view.augroup,
      buffer = buf,
      callback = function()
        self:follow()
      end,
    })
  end
  self:render()
end

function Review:toggle_panel()
  if valid_win(self.panel_win) then
    api.nvim_win_close(self.panel_win, true)
    self.panel_win = nil
    return
  end
  self:open_panel()
end

--- Panel item under the cursor.
function Review:item()
  if not valid_win(self.panel_win) or not self.panel_map then
    return nil
  end
  return self.panel_map[api.nvim_win_get_cursor(self.panel_win)[1]]
end

-- Discussions stay collapsed until you expand them.
function Review:is_expanded(t)
  return self.expanded[t.id] == true
end

function Review:render_thread(b, t)
  local max = config.options.review.max_body_lines
  local icon, hl = self:thread_icon(t)
  local expanded = self:is_expanded(t)
  local head = { { "  " .. icon .. " ", hl }, { self:where(t), "DiffPeekLine" } }
  if t.draft_only and expanded then
    head[#head + 1] = { " · draft", "DiffPeekDraft" }
  end
  if t.resolved then
    head[#head + 1] = { " · resolved", "DiffPeekThreadResolved" }
  end
  if t.outdated then
    head[#head + 1] = { " · outdated", "DiffPeekWarn" }
  end
  if t.touched then
    head[#head + 1] = { " · changed", "DiffPeekStatusM" }
  end
  if not t.draft_only and #t.drafts > 0 then
    head[#head + 1] = { " · " .. ICON.draft .. " draft reply", "DiffPeekDraft" }
  end
  if not expanded then
    -- collapsed: where it is and how it starts, on one line
    local count = #t.notes > 1 and (" (%d)"):format(#t.notes) or ""
    local used = 0
    for _, chunk in ipairs(head) do
      used = used + vim.fn.strdisplaywidth(chunk[1])
    end
    local room = config.options.review.width - used - 3 - #count
    head[#head + 1] = {
      " · " .. util.truncate(self:opening(t), math.max(room, 12)),
      t.draft_only and "DiffPeekDraftText" or "DiffPeekDim",
    }
    head[#head + 1] = { count, "DiffPeekDim" }
  end
  b:add(head, { kind = "thread", thread = t })
  if expanded then
    for _, note in ipairs(t.notes) do
      local item = { kind = "note", thread = t, note = note }
      b:add({
        { "    @" .. note.author.username, "DiffPeekAuthor" },
        { " · " .. util.time_ago(note.created_at), "DiffPeekDim" },
      }, item)
      for _, line in ipairs(body_lines(note.body, max)) do
        b:add({ { "    " .. line } }, item)
      end
    end
    for _, draft in ipairs(t.drafts) do
      local item = { kind = "draft", thread = t, draft = draft }
      b:add({ { ("    %s draft%s"):format(ICON.draft, t.draft_only and "" or " (reply)"), "DiffPeekDraft" } }, item)
      for _, line in ipairs(body_lines(draft.note, max)) do
        b:add({ { "    " .. line, "DiffPeekDraftText" } }, item)
      end
    end
    -- the blank line belongs to the thread too: keys work there as well
    b:add({ { "" } }, { kind = "gap", thread = t })
  end
end

function Review:render()
  local buf = self.panel_buf
  if not valid_buf(buf) then
    return
  end
  self:organize()
  local keep = self:item()
  local keep_row = valid_win(self.panel_win) and api.nvim_win_get_cursor(self.panel_win)[1] or 1

  local mr = self.mr
  local b = builder()
  b:add({ { (" %s %s"):format(self:ref(), mr.title), "DiffPeekTitle" } })
  b:add({ { (" %s → %s"):format(mr.source_branch, mr.target_branch), "DiffPeekPath" } })
  b:add({
    { (" @%s%s"):format(mr.author and mr.author.username or "?", mr.draft and " · draft" or ""), "DiffPeekDim" },
  })
  local sync_msg, sync_hl = self:sync_message()
  b:add({ { " " .. sync_msg, sync_hl } })
  if self.stale then
    b:add({ { (" ⚠ the %s has new commits not available here: reopen the review"):format(self.forge.abbr), "DiffPeekWarn" } })
  end
  if self.range then
    b:add({
      { " ▶ " .. self.range.title, "DiffPeekDraft" },
      { (" · %s all"):format(hint("view", "all_changes")), "DiffPeekDim" },
    })
  end
  local open, resolved, drafts = self:counts()
  b:add({
    { (" %d open · %d resolved · %s"):format(open, resolved, util.plural(drafts, "draft")), "DiffPeekDim" },
  })
  local help = hint("view", "help")
  if self.drafts_supported == false then
    b:add({ { (" %s comment · %s help"):format(hint("action", "comment"), help), "DiffPeekDim" } })
  elseif self.started then
    b:add({ { (" ▶ Review in progress · %s to submit"):format(hint("action", "submit")), "DiffPeekDraft" } })
  else
    b:add({ { (" %s starts a review · %s help"):format(hint("action", "submit"), help), "DiffPeekDim" } })
  end

  for _, group in ipairs(self.groups) do
    b:add({ { "" } })
    if group.path then
      local dir = vim.fs.dirname(group.path)
      b:add({
        { " " .. vim.fs.basename(group.path), "DiffPeekFile" },
        { (dir ~= "." and dir) and ("  " .. dir .. "/") or "", "DiffPeekDim" },
        { group.orphan and ("  " .. self:orphan_note(group.path)) or "", "DiffPeekWarn" },
      }, { kind = "file", idx = group.idx })
    else
      b:add({ { " General", "DiffPeekFile" } }, { kind = "file" })
    end
    for _, t in ipairs(group.threads) do
      self:render_thread(b, t)
    end
  end
  if #self.groups == 0 then
    b:add({ { "" } })
    b:add({ { "  No comments.", "DiffPeekDim" } })
  end

  vim.bo[buf].modifiable = true
  api.nvim_buf_set_lines(buf, 0, -1, false, b.lines)
  vim.bo[buf].modifiable = false
  paint(buf, b.hls)
  self.panel_map = b.map

  -- put the cursor back on the same item
  if valid_win(self.panel_win) then
    local row = math.min(keep_row, #b.lines)
    if keep and keep.thread then
      for r = 1, #b.lines do
        local item = b.map[r]
        if item and item.thread and item.thread.id == keep.thread.id then
          row = r
          if item.kind == keep.kind then
            break
          end
        end
      end
    end
    pcall(api.nvim_win_set_cursor, self.panel_win, { row, 0 })
    local item = b.map[row]
    self.followed = item and item.thread and item.thread.id or nil
  end
end

--- Why the file of a discussion is not in the list.
function Review:orphan_note(path)
  if self.range and self:full_entry(path) then
    if self.range.head then
      return "(unchanged in this part)"
    end
    return "(unchanged since " .. self.range.label .. ")"
  end
  return "(not in the diff)"
end

--- Moves the panel cursor onto the thread, without triggering the follow.
function Review:reveal(t)
  if not valid_win(self.panel_win) or not self.panel_map then
    return
  end
  for row = 1, api.nvim_buf_line_count(self.panel_buf) do
    local item = self.panel_map[row]
    if item and item.kind == "thread" and item.thread.id == t.id then
      self.followed = t.id
      pcall(api.nvim_win_set_cursor, self.panel_win, { row, 0 })
      return
    end
  end
end

--- The cursor moved in the panel: the diff follows the comment.
function Review:follow()
  if not config.options.review.follow then
    return
  end
  local item = self:item()
  local t = item and item.thread
  if not t or t.id == self.followed then
    return
  end
  self.followed = t.id
  if t.view_line and t.file_idx then
    self:jump_to_thread(t, false)
  end
end

function Review:jump_to_thread(t, focus)
  local view = self.view
  if not t.file_idx then
    if focus and self.range and t.path and self:full_entry(t.path) then
      util.warn(
        ("%s has no %s: %s shows all the changes."):format(t.path, self.range.title, hint("view", "all_changes"))
      )
    elseif focus then
      util.warn("The file is not part of the current diff: " .. (t.path or "?"))
    end
    return
  end
  if view.idx ~= t.file_idx then
    view:show(t.file_idx, { side = t.view_side, line = t.view_line, focus = focus })
  elseif t.view_line then
    local win = view:goto_line(t.view_side, t.view_line)
    if focus and valid_win(win) then
      api.nvim_set_current_win(win)
    end
  elseif focus then
    api.nvim_set_current_win(view.win_b)
  end
end

--- Enter on a panel item: go to where the comment is in the code.
function Review:jump_to_item(item)
  if not item then
    return
  end
  if item.kind == "file" and item.idx then
    return self.view:show(item.idx)
  end
  local t = item.thread
  if not t then
    return
  end
  if t.path then
    self:jump_to_thread(t, true)
  else
    self:show_threads({ t })
  end
end

--- Next/previous discussion, in file order.
function Review:jump_thread(dir)
  local list = self.ordered or {}
  if #list == 0 then
    return util.notify("No comments on the diff.")
  end
  local view = self.view
  local cur_idx, cur_line = view.idx, 0
  local in_panel = api.nvim_get_current_win() == self.panel_win
  local item = in_panel and self:item()
  if item and item.thread and item.thread.file_idx then
    cur_idx, cur_line = item.thread.file_idx, item.thread.view_line or 0
  elseif not in_panel then
    local pos = view:cursor_pos()
    local e = view:entry()
    if pos and e then
      cur_line = pos.side == "new" and pos.line or diff.counterpart(view:hunks(e), "old", pos.line)
    end
  end
  -- files in the order of the list
  local rank = {}
  for k, idx in ipairs(view:order()) do
    rank[idx] = k
  end
  cur_idx = rank[cur_idx] or 0
  local function after(t)
    local r = rank[t.file_idx]
    return r > cur_idx or (r == cur_idx and t.view_line > cur_line)
  end
  local function before(t)
    local r = rank[t.file_idx]
    return r < cur_idx or (r == cur_idx and t.view_line < cur_line)
  end
  local target
  if dir > 0 then
    for _, t in ipairs(list) do
      if after(t) then
        target = t
        break
      end
    end
    target = target or list[1]
  else
    for i = #list, 1, -1 do
      if before(list[i]) then
        target = list[i]
        break
      end
    end
    target = target or list[#list]
  end
  self:reveal(target)
  self:jump_to_thread(target, not in_panel)
end

---------------------------------------------------------------------------
-- signs in the diff
---------------------------------------------------------------------------

function Review:decorate(view, e)
  -- win_a is missing in the inline layout: no ipairs over a list with holes
  for _, side in ipairs({ "win_a", "win_b" }) do
    local win = view[side]
    if valid_win(win) then
      api.nvim_buf_clear_namespace(api.nvim_win_get_buf(win), ns, 0, -1)
    end
  end
  if not e or e.binary or not valid_win(view.win_b) then
    return
  end
  local st = view:inline()
  for _, t in ipairs(self.threads) do
    if t.file_idx == view.idx and t.view_line then
      local buf, row
      if st then
        buf = api.nvim_win_get_buf(view.win_b)
        row = (t.view_side == "old" and st.old_row[t.view_line]) or st.new_row[t.view_line]
      elseif view.layout == "split" then
        local win = t.view_side == "old" and view.win_a or view.win_b
        if valid_win(win) then
          buf, row = api.nvim_win_get_buf(win), t.view_line
        end
      end
      if buf and row and row <= api.nvim_buf_line_count(buf) then
        local icon, hl = self:thread_icon(t)
        local text = self:opening(t)
        local extra = #t.notes + #t.drafts - 1
        if extra > 0 then
          text = text .. (" (+%d)"):format(extra)
        end
        api.nvim_buf_set_extmark(buf, ns, row - 1, 0, {
          sign_text = icon,
          sign_hl_group = hl,
          virt_text = { { "  " .. util.truncate(text, 70), "DiffPeekVirt" } },
          virt_text_pos = "eol",
          priority = 200,
        })
      end
    end
  end
end

--- After the comments changed: redraw panel, file list and signs.
function Review:refresh_ui()
  local view = self.view
  if self.closed or not view or view.closed then
    return
  end
  self:render()
  view:render_files()
  self:decorate(view, view:entry())
  self.timeline:refresh()
end

--- Ids of the notes known so far.
function Review:note_ids()
  local ids = {}
  for _, d in ipairs(self.discussions) do
    for _, note in ipairs(d.notes or {}) do
      ids[note.id] = true
    end
  end
  return ids
end

--- Tells about the comments others wrote since `known` was taken.
function Review:announce(known)
  local count, authors, seen = 0, {}, {}
  for _, d in ipairs(self.discussions) do
    for _, note in ipairs(d.notes or {}) do
      local who = note.author and note.author.username
      if not known[note.id] and not note.system and who ~= self.me then
        count = count + 1
        if who and not seen[who] then
          seen[who] = true
          authors[#authors + 1] = "@" .. who
        end
      end
    end
  end
  if count > 0 then
    util.notify(("%s: %s from %s."):format(self:ref(), util.plural(count, "new comment"), table.concat(authors, ", ")))
  end
end

--- The MR got new commits (`head`): fetches them and moves the diff on to the
--- new head, keeping the part on screen and the cursor.
function Review:follow_head(head, cb)
  local old = self.head_sha
  self.fetch_error = nil
  self:fetch_refs(function()
    if self.closed then
      return cb()
    end
    if not self:resolve_refs() then
      -- not again on every refresh: only when the head moves once more
      self.failed_head, self.stale = head, true
      return cb()
    end
    self.stale = false
    self:set_range(self.range, { force = true, moved_from = old, key = self.timeline.selected })
    self.timeline:load()
    util.notify(("%s has new commits: the diff now goes up to %s."):format(self:ref(), git.short(self.head_sha)))
    cb()
  end)
end

--- Brings what is on screen up to date with the remote: the merge request
--- (new commits move the diff on), its comments and the timeline.
function Review:reload(cb)
  local known = self:note_ids()
  self.forge:mr(self.iid, function(_, mr)
    if self.closed then
      return cb and cb()
    end
    local function comments()
      self:fetch_comments(function(err)
        if err then
          util.warn("Could not refresh the comments: " .. err.msg)
        end
        if not self.closed then
          self:announce(known)
          self:compute_sync()
          self:refresh_ui()
        end
        if cb then
          cb()
        end
      end)
    end
    if mr then
      self.mr = mr
      local head = (mr.diff_refs or {}).head_sha or mr.sha
      -- not while a comment is being written: its position names the old
      -- head; the next refresh moves on
      if head and head ~= self.head_sha and head ~= self.failed_head and not self.composing then
        return self:follow_head(head, comments)
      end
    end
    comments()
  end)
end

--- Refreshes everything from the remote every `review.poll` seconds while the
--- review is open.
function Review:start_polling()
  local every = tonumber(config.options.review.poll)
  if not every or every <= 0 or self.poll_timer then
    return
  end
  self.poll_timer = vim.uv.new_timer()
  self.poll_timer:start(every * 1000, every * 1000, vim.schedule_wrap(function()
    self:poll()
  end))
end

--- One refresh from the remote, unless the previous one is still running.
function Review:poll()
  if self.closed or self.polling then
    return
  end
  self.polling = true
  self:reload(function()
    self.polling = false
  end)
end

function Review:on_close()
  self.closed = true
  if self.poll_timer then
    self.poll_timer:stop()
    self.poll_timer:close()
    self.poll_timer = nil
  end
  if valid_win(self.description_win) then
    pcall(api.nvim_win_close, self.description_win, true)
  end
  -- signs may sit on real (working tree) buffers, which outlive the view
  for _, buf in ipairs(api.nvim_list_bufs()) do
    if api.nvim_buf_is_loaded(buf) then
      api.nvim_buf_clear_namespace(buf, ns, 0, -1)
    end
  end
  if #self.drafts > 0 then
    util.notify(("%s: %s (kept on %s)."):format(self:ref(), util.plural(#self.drafts, "unsent draft"), self.forge.name))
  end
end

---------------------------------------------------------------------------
-- what is under the cursor
---------------------------------------------------------------------------

-- Key of a diff line: context lines are the same on both sides.
local function line_key(hunks, side, line)
  if side == "old" then
    local new = diff.old_to_new(hunks, line)
    if new then
      return "new:" .. new
    end
    return "old:" .. line
  end
  return "new:" .. line
end

--- Threads under the cursor (panel: the current item; diff: those on the line).
function Review:threads_at_cursor()
  if api.nvim_get_current_win() == self.panel_win then
    local item = self:item()
    return (item and item.thread) and { item.thread } or {}
  end
  local view = self.view
  local e, pos = view:entry(), view:cursor_pos()
  if not e or not pos then
    return {}
  end
  local hunks = view:hunks(e)
  local key = line_key(hunks, pos.side, pos.line)
  local found = {}
  for _, t in ipairs(self.threads) do
    if t.file_idx == view.idx and t.view_line and line_key(hunks, t.view_side, t.view_line) == key then
      found[#found + 1] = t
    end
  end
  return found
end

function Review:pick_thread(threads, fn)
  if #threads == 1 then
    return fn(threads[1])
  end
  vim.ui.select(threads, {
    prompt = "Which discussion?",
    format_item = function(t)
      return self:summary(t)
    end,
  }, function(t)
    if t then
      fn(t)
    end
  end)
end

function Review:with_thread(fn)
  local threads = self:threads_at_cursor()
  if #threads == 0 then
    return util.warn("No discussion under the cursor.")
  end
  self:pick_thread(threads, fn)
end

--- Your own draft or published note under the cursor: { draft } or
--- { note, thread }. On a whole thread: its draft, else your last note.
function Review:own_item()
  local function in_thread(t)
    if #t.drafts > 0 then
      return { draft = t.drafts[#t.drafts] }
    end
    for i = #t.notes, 1, -1 do
      if t.notes[i].author.username == self.me then
        return { note = t.notes[i], thread = t }
      end
    end
  end
  if api.nvim_get_current_win() == self.panel_win then
    local item = self:item()
    if not item or not item.thread then
      return nil
    end
    if item.draft then
      return { draft = item.draft }
    elseif item.note then
      return item.note.author.username == self.me and { note = item.note, thread = item.thread } or nil
    end
    return in_thread(item.thread)
  end
  for _, t in ipairs(self:threads_at_cursor()) do
    local own = in_thread(t)
    if own then
      return own
    end
  end
end

function Review:thread_lines(t)
  local b = builder()
  for _, note in ipairs(t.notes) do
    if #b.lines > 0 then
      b:add({ { "" } })
    end
    b:add({
      { "@" .. note.author.username, "DiffPeekAuthor" },
      { " · " .. util.time_ago(note.created_at), "DiffPeekDim" },
    })
    for _, line in ipairs(body_lines(note.body)) do
      b:add({ { line } })
    end
  end
  for _, draft in ipairs(t.drafts) do
    if #b.lines > 0 then
      b:add({ { "" } })
    end
    b:add({ { ICON.draft .. " draft", "DiffPeekDraft" } })
    for _, line in ipairs(body_lines(draft.note)) do
      b:add({ { line, "DiffPeekDraftText" } })
    end
  end
  return b.lines, b.hls
end

--- Floating window with the given discussions.
function Review:show_threads(threads)
  if #threads == 0 then
    return util.notify("No discussion on this line.")
  end
  local b = builder()
  for i, t in ipairs(threads) do
    if i > 1 then
      b:add({ { "" } })
      b:add({ { string.rep("─", 30), "DiffPeekDim" } })
    end
    local icon, hl = self:thread_icon(t)
    b:add({ { icon .. " ", hl }, { self:where(t), "DiffPeekLine" }, { t.resolved and " · resolved" or "", hl } })
    local lines, hls = self:thread_lines(t)
    local offset = #b.lines
    for _, h in ipairs(hls) do
      b.hls[#b.hls + 1] = { h[1] + offset, h[2], h[3], h[4] }
    end
    vim.list_extend(b.lines, lines)
  end
  local width = 0
  for _, line in ipairs(b.lines) do
    width = math.max(width, vim.fn.strdisplaywidth(line))
  end
  width = math.max(math.min(width, 90, vim.o.columns - 6), 30)
  local reply_keys, reply_now_keys = config.lhs("action", "reply"), config.lhs("action", "reply_now")
  local buf, win = open_float(b.lines, b.hls, true, {
    relative = "cursor",
    row = 1,
    col = 0,
    width = width,
    height = math.max(math.min(#b.lines, math.floor(vim.o.lines / 2)), 1),
    title = " discussion ",
    footer = (" %s reply · q close "):format(reply_keys[1] or "?"),
    footer_pos = "right",
  })
  local function close()
    pcall(api.nvim_win_close, win, true)
  end
  for _, lhs in ipairs(vim.list_extend({ "q", "<Esc>" }, config.lhs("action", "thread"))) do
    vim.keymap.set("n", lhs, close, { buffer = buf, nowait = true })
  end
  local function reply(now)
    close()
    self:pick_thread(threads, function(t)
      self:reply_to(t, now)
    end)
  end
  for _, lhs in ipairs(reply_keys) do
    vim.keymap.set("n", lhs, function()
      reply(false)
    end, { buffer = buf, nowait = true })
  end
  for _, lhs in ipairs(reply_now_keys) do
    vim.keymap.set("n", lhs, function()
      reply(true)
    end, { buffer = buf, nowait = true })
  end
end

---------------------------------------------------------------------------
-- comment editor
---------------------------------------------------------------------------

--- Working tree buffer of the file a diff position points at (loaded if
--- needed, so its language servers start), or nil when it is not on disk.
function Review:source_buf(position)
  if not (position and self.view) then
    return
  end
  for _, path in ipairs({ position.new_path, position.old_path }) do
    local full = path and vim.fs.joinpath(self.root, path)
    if full and vim.fn.filereadable(full) == 1 then
      return self.view:file_buf(full)
    end
  end
end

--- Editor for writing or reworking a comment, in the lower third of the screen.
--- `position` (a diff position) names the file whose language servers
--- feed the completion.
---@param opts { title: string, position?: table, context?: string[], context_hls?: table, initial?: string, skip?: boolean, on_submit: fun(text: string), on_skip?: fun(), on_cancel?: fun() }
function Review:compose(opts)
  if self.composing then
    return
  end
  local height = math.max(math.floor(vim.o.lines / 3) - 2, 4)
  local width = math.max(math.min(vim.o.columns - 8, 120), 20)
  -- above the statusline and the command line, borders included
  local row = math.max(vim.o.lines - height - 4, 0)
  local col = math.max(math.floor((vim.o.columns - width) / 2), 0)

  local ctx_win
  local ctx_h = 0
  if opts.context and #opts.context > 0 then
    ctx_h = math.max(math.min(#opts.context, 12, row - 3), 0)
  end
  if ctx_h > 0 then
    _, ctx_win = open_float(opts.context, opts.context_hls, false, {
      relative = "editor",
      row = row - ctx_h - 2,
      col = col,
      width = width,
      height = ctx_h,
      focusable = false,
      title = " discussion ",
    })
    -- the last note is the one being answered: show the tail
    pcall(api.nvim_win_set_cursor, ctx_win, { #opts.context, 0 })
  end

  compose_seq = compose_seq + 1
  local buf = api.nvim_create_buf(false, true)
  api.nvim_buf_set_name(buf, "diffpeek://comment/" .. compose_seq)
  vim.bo[buf].buftype = "acwrite"
  -- deleted once its window is closed (see WinClosed below)
  vim.bo[buf].bufhidden = "hide"
  if opts.initial and opts.initial ~= "" then
    api.nvim_buf_set_lines(buf, 0, -1, false, vim.split(opts.initial, "\n", { plain = true }))
  end
  vim.bo[buf].modified = false
  pcall(vim.treesitter.start, buf, "markdown")

  local footer = " <C-s> / :w send · q cancel "
  if opts.skip then
    footer = " <C-s> / :w send · <Tab> skip · q stop "
  end
  local win = api.nvim_open_win(buf, true, {
    relative = "editor",
    row = row,
    col = col,
    width = width,
    height = height,
    style = "minimal",
    border = "rounded",
    title = opts.title,
    footer = footer,
    footer_pos = "right",
    zindex = 60,
  })
  vim.wo[win].wrap = true
  vim.wo[win].linebreak = true
  self.composing = true
  if config.options.review.complete then
    complete.attach(buf, { root = self.root, file_buf = self:source_buf(opts.position) })
  end

  local done = false
  local function finish(action, quiet)
    if done then
      return
    end
    local text = valid_buf(buf) and vim.trim(table.concat(api.nvim_buf_get_lines(buf, 0, -1, false), "\n")) or ""
    if action == "submit" and text == "" then
      if not opts.skip then
        return util.warn("Empty comment.")
      end
      action = "skip"
    end
    if action == "cancel" and not quiet and text ~= "" and text ~= vim.trim(opts.initial or "") then
      if vim.fn.confirm("Discard the comment?", "&Yes\n&No", 2) ~= 1 then
        return
      end
    end
    done = true
    self.composing = false
    vim.cmd("stopinsert")
    if valid_buf(buf) then
      vim.bo[buf].modified = false
    end
    pcall(api.nvim_win_close, win, true)
    if ctx_win then
      pcall(api.nvim_win_close, ctx_win, true)
    end
    if action == "submit" then
      opts.on_submit(text)
    elseif action == "skip" then
      if opts.on_skip then
        opts.on_skip()
      end
    elseif opts.on_cancel then
      opts.on_cancel()
    end
  end

  local function map(mode, lhs, action)
    vim.keymap.set(mode, lhs, function()
      finish(action)
    end, { buffer = buf, nowait = true, silent = true })
  end
  map({ "n", "i" }, "<C-s>", "submit")
  map("n", "q", "cancel")
  if opts.skip then
    map("n", "<Tab>", "skip")
  end
  api.nvim_create_autocmd("BufWriteCmd", {
    buffer = buf,
    callback = function()
      vim.schedule(function()
        finish("submit")
      end)
    end,
  })
  api.nvim_create_autocmd("WinClosed", {
    pattern = tostring(win),
    once = true,
    callback = function()
      vim.schedule(function()
        finish("cancel", true)
        -- wiped only now, not along with the window: unloading a buffer with a
        -- language server attached while its window closes crashes Neovim
        -- (LspDetach redraws mid-close)
        if valid_buf(buf) then
          pcall(api.nvim_buf_delete, buf, { force = true })
        end
      end)
    end,
  })
  vim.cmd(opts.initial and opts.initial ~= "" and "startinsert!" or "startinsert")
end

---------------------------------------------------------------------------
-- sending comments and drafts
---------------------------------------------------------------------------

--- true when the next comment (on `target`) is sent right away instead of
--- becoming a draft.
function Review:sends_now(force_now, target)
  return force_now
    or not self.started
    or self.drafts_supported == false
    or (target ~= nil and not self.forge:can_draft(target))
end

---@param target { kind: "reply"|"line"|"general", thread?: table, position?: table }
function Review:send(target, text, now, cb)
  local forge, iid = self.forge, self.iid
  local function done(err)
    if err then
      util.err(("%s rejected the comment: %s"):format(forge.name, err.msg))
    else
      util.notify(now and "Comment sent." or "Draft saved.")
    end
    cb(err)
  end
  if now then
    if target.kind == "reply" then
      forge:reply(iid, target.thread, text, done)
    else
      forge:create_discussion(iid, text, target.position, done)
    end
    return
  end
  forge:create_draft(iid, {
    body = text,
    thread = target.kind == "reply" and target.thread or nil,
    position = target.position,
  }, done)
end

--- Opens the editor for `target`. `flow` chains the steps of "reply to all".
function Review:compose_for(target, force_now, flow)
  local now = self:sends_now(force_now, target)
  local what, context, context_hls
  if target.kind == "reply" then
    local notes = target.thread.notes
    what = "Reply to @" .. notes[#notes].author.username
    context, context_hls = self:thread_lines(target.thread)
  elseif target.kind == "line" then
    what = "Comment · " .. target.label
  else
    what = "General comment"
  end
  if flow then
    what = ("%s · %s"):format(flow.label, what)
  end
  self:compose({
    title = (" %s → %s "):format(what, now and "sent right away" or "draft"),
    position = target.position or (target.thread and target.thread.position),
    context = context,
    context_hls = context_hls,
    skip = flow ~= nil,
    on_submit = function(text)
      self:send(target, text, now, function(err)
        if flow then
          return flow.next(err)
        end
        if not err then
          self:reload()
        end
      end)
    end,
    on_skip = flow and function()
      flow.next()
    end,
    on_cancel = flow and flow.cancel,
  })
end

--- Diff position (GitLab's shape) for lines p1..p2 (side + number) of entry `e`; nil + the
--- reason when there is none.
function Review:position(e, p1, p2)
  if self.range then
    -- a comment always goes on the diff of the whole MR: its new side is the
    -- same head, its old side is not
    if p1.side == "old" or p2.side == "old" then
      return nil,
        ("Lines gone since %s are not in the %s diff: comment on the new side, or go back to all the changes (%s)."):format(
          self.range.label,
          self.forge.noun,
          hint("view", "all_changes")
        )
    end
    local full = self:full_entry(e.path)
    if not full then
      return nil,
        ("This file has no changes in the %s as a whole: there is nothing to comment on."):format(self.forge.noun)
    end
    if self.range.head then
      -- a part ending before the head: the lines are carried onto the head
      local hunks = self:carry(self.range.head, self.head_sha, e.path, full.path)
      local function onto(p)
        local line = hunks and diff.old_to_new(hunks, p.line)
        return line and { side = "new", line = line } or nil
      end
      p1, p2 = onto(p1), onto(p2)
      if not (p1 and p2) then
        return nil,
          ("These lines changed after %s and are no longer in the %s: comment from a later point, or on all the changes (%s)."):format(
            self.range.end_label,
            self.forge.noun,
            hint("view", "all_changes")
          )
      end
    end
    e = full
  end
  local hunks = self.view:hunks(e)
  local flags = { new_file = e.status == "A", deleted_file = e.status == "D" }
  local last = diff.classify(hunks, p2.side, p2.line, flags)
  local position = {
    position_type = "text",
    base_sha = self.base_sha,
    start_sha = self.start_sha,
    head_sha = self.head_sha,
    old_path = e.old_path or e.path,
    new_path = e.path,
    old_line = last.old_line,
    new_line = last.new_line,
  }
  if p1.side ~= p2.side or p1.line ~= p2.line then
    local first = diff.classify(hunks, p1.side, p1.line, flags)
    local sha = util.sha1(e.path)
    local function endpoint(c)
      return {
        line_code = ("%s_%d_%d"):format(sha, c.code_old, c.code_new),
        -- like the web UI: no type for context lines
        type = c.type ~= "context" and c.type or nil,
        old_line = c.old_line,
        new_line = c.new_line,
      }
    end
    position.line_range = { start = endpoint(first), ["end"] = endpoint(last) }
  end
  return position
end

--- New comment: on the line/selection in the diff, general from the panel.
function Review:comment(force_now, visual)
  if api.nvim_get_current_win() == self.panel_win then
    return self:compose_for({ kind = "general" }, force_now)
  end
  local view = self.view
  local e = view:entry()
  if not e or e.binary then
    return util.warn("Nothing to comment on here.")
  end
  if view:live_dirty(e) then
    return util.warn(
      ("This file was edited after it was opened here, so its lines no longer match the %s.\nRefresh (%s) before commenting."):format(
        self.forge.noun,
        hint("view", "refresh")
      )
    )
  end
  local l1 = api.nvim_win_get_cursor(0)[1]
  local l2 = l1
  if visual then
    l1, l2 = vim.fn.line("v"), vim.fn.line(".")
    if l1 > l2 then
      l1, l2 = l2, l1
    end
    api.nvim_feedkeys(vim.keycode("<Esc>"), "nx", false)
  end
  local p1, p2 = view:cursor_pos(l1), view:cursor_pos(l2)
  if not p1 or not p2 then
    return util.warn("Nothing to comment on here.")
  end
  local function line_label(p)
    return (p.side == "old" and "−" or "") .. p.line
  end
  local label = ("%s:%s"):format(e.path, line_label(p2))
  if l1 ~= l2 then
    label = ("%s:%s…%s"):format(e.path, line_label(p1), line_label(p2))
  end
  local position, why = self:position(e, p1, p2)
  if not position then
    return util.warn(why)
  end
  self:compose_for({ kind = "line", position = position, label = label }, force_now)
end

function Review:reply_to(t, force_now)
  if t.draft_only then
    -- an unpublished draft has no replies yet: it gets edited instead
    return self:edit({ draft = t.drafts[1] })
  end
  self:compose_for({ kind = "reply", thread = t }, force_now)
end

function Review:reply(force_now)
  self:with_thread(function(t)
    self:reply_to(t, force_now)
  end)
end

function Review:toggle_resolved()
  self:with_thread(function(t)
    if not t.resolvable or t.draft_only then
      return util.warn("This discussion cannot be resolved.")
    end
    self.forge:resolve(self.iid, t, not t.resolved, function(err)
      if err then
        return util.err("Failed: " .. err.msg)
      end
      self:reload()
    end)
  end)
end

function Review:toggle_fold()
  local item = self:item()
  local t = item and item.thread
  if not t then
    return
  end
  self.expanded[t.id] = not self:is_expanded(t)
  self:render()
end

function Review:browse()
  local threads = self:threads_at_cursor()
  local note = threads[1] and threads[1].notes[1]
  local url = self.forge:note_url(self.mr, threads[1], note)
  if url then
    vim.ui.open(url)
  end
end

--- Hard-wraps the prose of a markdown text at `width` columns, so the window
--- can do without 'wrap' (markview cannot draw tables in a wrapped window).
--- Tables, headings and code blocks are left alone; the continuation lines of
--- a list item or a quote line up after its marker.
local function reflow(lines, width)
  local out, fence = {}, nil
  for _, line in ipairs(lines) do
    local f = line:match("^%s*(```+)") or line:match("^%s*(~~~+)")
    local is_list = line:match("^[%s>]*[-*+]%s") or line:match("^[%s>]*%d+[.)]%s")
    if fence then
      out[#out + 1] = line
      if f and f:sub(1, 1) == fence:sub(1, 1) and #f >= #fence then
        fence = nil
      end
    elseif f then
      fence = f
      out[#out + 1] = line
    elseif
      vim.fn.strdisplaywidth(line) <= width
      or line:match("^%s*|")
      or line:match("^%s*#")
      or (line:match("^    ") or line:match("^\t")) and not is_list
    then
      out[#out + 1] = line
    else
      local lead = line:match("^[%s>]*[-*+]%s+") or line:match("^[%s>]*%d+[.)]%s+") or line:match("^[%s>]*")
      local indent = lead:gsub("[-*+%d.)]", " ")
      local cur = lead
      for word in line:sub(#lead + 1):gmatch("%S+") do
        if cur ~= lead and cur ~= indent and vim.fn.strdisplaywidth(cur .. " " .. word) > width then
          out[#out + 1] = cur
          cur = indent .. word
        elseif cur == lead or cur == indent then
          cur = cur .. word
        else
          cur = cur .. " " .. word
        end
      end
      -- two trailing spaces are a hard line break
      out[#out + 1] = cur .. (line:match("  $") and "  " or "")
    end
  end
  return out
end

--- Markdown text of the description buffer: title, who/where, then the body,
--- wrapped at `width` when given.
function Review:description_lines(width)
  local mr = self.mr
  local lines = {
    ("# %s %s"):format(self:ref(), mr.title or ""),
    "",
    ("`%s` → `%s` · @%s"):format(mr.source_branch, mr.target_branch, mr.author and mr.author.username or "?"),
    "",
  }
  local body = body_lines(mr.description)
  if #body == 0 then
    body = { "_No description._" }
  end
  lines = vim.list_extend(lines, body)
  return width and reflow(lines, width) or lines
end

--- The MR description as a read-only markdown buffer in a centered float, two
--- thirds of the screen wide; calling it again (or `q`) closes it.
function Review:toggle_description()
  if valid_win(self.description_win) then
    pcall(api.nvim_win_close, self.description_win, true)
    self.description_win = nil
    return
  end
  local width = math.max(math.floor(vim.o.columns * 2 / 3), 30)
  local height = math.max(math.floor(vim.o.lines * 0.8), 1)
  -- a column of margin on each side
  local lines = self:description_lines(width - 2)
  local buf = api.nvim_create_buf(false, true)
  -- a leftover buffer may still hold the name: the float works without it
  pcall(api.nvim_buf_set_name, buf, ("diffpeek://mr/%d/description.md"):format(self.iid))
  api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  -- "nowrite" rather than the scratch "nofile": markdown renderers such as
  -- markview skip nofile buffers
  vim.bo[buf].buftype = "nowrite"
  vim.bo[buf].bufhidden = "wipe"
  vim.bo[buf].swapfile = false
  vim.bo[buf].modifiable = false
  vim.bo[buf].readonly = true
  vim.bo[buf].filetype = "markdown"
  local win = api.nvim_open_win(buf, true, {
    relative = "editor",
    width = width,
    height = height,
    row = math.max(math.floor((vim.o.lines - height) / 2) - 1, 0),
    col = math.max(math.floor((vim.o.columns - width) / 2), 0),
    border = "rounded",
    zindex = 60,
    title = (" %s description "):format(self:ref()),
    title_pos = "center",
    footer = " q close ",
    footer_pos = "right",
  })
  self.description_win = win
  -- the text is already wrapped (see reflow); the markup stays hidden on the
  -- cursor line too, since there is nothing to edit
  vim.wo[win].wrap = false
  vim.wo[win].conceallevel = 3
  vim.wo[win].concealcursor = "nc"
  vim.wo[win].number = false
  vim.wo[win].relativenumber = false
  vim.wo[win].signcolumn = "no"
  local function close()
    pcall(api.nvim_win_close, win, true)
  end
  for _, lhs in ipairs(vim.list_extend({ "q", "<Esc>" }, config.lhs("view", "description"))) do
    vim.keymap.set("n", lhs, close, { buffer = buf, nowait = true })
  end
end

---------------------------------------------------------------------------
-- editing what you wrote
---------------------------------------------------------------------------

--- Reworks your draft or your already published comment under the cursor.
function Review:edit(own)
  own = own or self:own_item()
  if not own then
    return util.warn("Nothing of yours to edit under the cursor.")
  end
  local forge, iid = self.forge, self.iid
  local function done(err)
    if err then
      return util.err("Edit failed: " .. err.msg)
    end
    self:reload()
  end
  if own.draft then
    -- a reply draft has no position of its own: its discussion has
    local position = own.draft.position
    for _, t in ipairs(self.threads) do
      if not position and vim.list_contains(t.drafts, own.draft) then
        position = t.position
      end
    end
    return self:compose({
      title = " Edit draft ",
      position = position,
      initial = own.draft.note,
      on_submit = function(text)
        forge:update_draft(iid, own.draft, text, done)
      end,
    })
  end
  self:compose({
    title = " Edit published comment → updated right away ",
    position = own.thread and own.thread.position,
    initial = own.note.body,
    on_submit = function(text)
      forge:update_note(iid, own.thread, own.note, text, done)
    end,
  })
end

function Review:delete()
  local own = self:own_item()
  if not own then
    return util.warn("Nothing of yours to delete under the cursor.")
  end
  local question = own.draft and "Delete this draft?" or "Delete this published comment?"
  if vim.fn.confirm(question, "&Yes\n&No", 2) ~= 1 then
    return
  end
  local forge, iid = self.forge, self.iid
  local function done(err)
    if err then
      return util.err("Delete failed: " .. err.msg)
    end
    self:reload()
  end
  if own.draft then
    forge:delete_draft(iid, own.draft, done)
  else
    forge:delete_note(iid, own.thread, own.note, done)
  end
end

function Review:publish_draft()
  local own = self:own_item()
  if not own or not own.draft then
    return util.warn("No draft under the cursor.")
  end
  self.forge:publish_draft(self.iid, own.draft, function(err)
    if err then
      return util.err("Publish failed: " .. err.msg)
    end
    util.notify("Draft published.")
    self:reload()
  end)
end

---------------------------------------------------------------------------
-- the review as a whole
---------------------------------------------------------------------------

--- Publishes every draft, then gives the verdict, if any: "approve" or
--- "request_changes" (the same choices as submitting a review on the web).
--- `body` is the summary of the review (GitHub).
---@param verdict? "approve"|"request_changes"
---@param body? string
function Review:publish_all(verdict, body)
  local count, noun = #self.drafts, self.forge.noun
  local function finish()
    self.started = false
    self:reload()
  end
  local function verdict_given()
    if verdict == "approve" then
      util.notify(("%s %s approved."):format(noun:gsub("^%l", string.upper), self:ref()))
    elseif verdict == "request_changes" then
      util.notify(("Changes requested on %s %s."):format(noun, self:ref()))
    end
  end
  self.forge:submit(self.iid, { drafts = count, verdict = verdict, body = body }, function(err)
    if err and not err.published then
      if count > 0 then
        util.err("Could not submit the review: " .. err.msg)
      elseif verdict == "approve" then
        util.err("Approval failed: " .. err.msg)
      else
        util.err("Could not request changes: " .. err.msg)
      end
      return finish()
    end
    if count > 0 then
      util.notify(("Review submitted: %s published."):format(util.plural(count, "comment")))
    end
    if err then
      util.err((verdict == "approve" and "Approval failed: " or "Could not request changes: ") .. err.msg)
    else
      verdict_given()
    end
    finish()
  end)
end

--- Asks for the summary of the review when the forge needs one, then submits.
function Review:conclude(verdict)
  local opts = { drafts = #self.drafts, verdict = verdict }
  if not self.forge:needs_summary(opts) then
    return self:publish_all(verdict)
  end
  vim.ui.input({ prompt = "Summary of the review: " }, function(body)
    if not body or vim.trim(body) == "" then
      return util.warn(("%s needs a summary to request changes without comments."):format(self.forge.name))
    end
    self:publish_all(verdict, body)
  end)
end

--- Starts the review or, when there are drafts, offers to submit it.
function Review:submit()
  if self.drafts_supported == false then
    return util.warn(("This %s does not support drafts: comments are sent right away."):format(self.forge.name))
  end
  local count = #self.drafts
  if count == 0 and not self.started then
    self.started = true
    self:render()
    return util.notify(
      ("Review started: comments are kept as drafts.\n%s submits it."):format(hint("action", "submit"))
    )
  end
  local choices
  if count > 0 then
    choices = {
      { ("Submit the review (%s)"):format(util.plural(count, "draft")), "send" },
      { "Submit the review and approve", "send_approve" },
      { "Submit the review and request changes", "send_request_changes" },
      { "Keep reviewing", "cancel" },
    }
  else
    choices = {
      { "Approve the " .. self.forge.noun, "approve" },
      { "Request changes", "request_changes" },
      { "End the review (no drafts)", "stop" },
      { "Keep reviewing", "cancel" },
    }
  end
  vim.ui.select(choices, {
    prompt = "Review " .. self:ref(),
    format_item = function(choice)
      return choice[1]
    end,
  }, function(choice)
    local action = choice and choice[2]
    if action == "send" then
      self:publish_all()
    elseif action == "send_approve" or action == "approve" then
      self:conclude("approve")
    elseif action == "send_request_changes" or action == "request_changes" then
      self:conclude("request_changes")
    elseif action == "stop" then
      self.started = false
      self:render()
    end
  end)
end

--- Walks through the open discussions waiting for an answer and, at the end,
--- offers to submit the review.
function Review:reply_all()
  local todo = {}
  self:organize()
  for _, group in ipairs(self.groups) do
    for _, t in ipairs(group.threads) do
      local last = t.notes[#t.notes]
      if t.resolvable and not t.resolved and #t.drafts == 0 and last and last.author.username ~= self.me then
        todo[#todo + 1] = t
      end
    end
  end
  if #todo == 0 then
    return util.notify("No open discussion is waiting for your answer.")
  end
  if self.drafts_supported ~= false then
    self.started = true
    self:render()
  end

  local i = 0
  local flow = {}
  function flow.next(err)
    i = i + 1
    local t = todo[i]
    if err or not t then
      return self:reload(function()
        if not err and #self.drafts > 0 then
          self:submit()
        end
      end)
    end
    flow.label = ("%d/%d"):format(i, #todo)
    self:reveal(t)
    self:jump_to_thread(t, false)
    self:compose_for({ kind = "reply", thread = t }, false, flow)
  end
  function flow.cancel()
    self:reload()
  end
  flow.next()
end

---------------------------------------------------------------------------
-- keymaps
---------------------------------------------------------------------------

function Review:attach(view, buf, opts)
  local panel = opts and opts.panel
  local function map(mode, kind, name, fn, desc)
    view:map(buf, mode, config.lhs(kind, name), fn, desc)
  end
  map("n", "next", "thread", function()
    self:jump_thread(1)
  end, "Next discussion")
  map("n", "prev", "thread", function()
    self:jump_thread(-1)
  end, "Previous discussion")
  map("n", "view", "comments", function()
    self:toggle_panel()
  end, "Toggle comments")
  map("n", "view", "description", function()
    self:toggle_description()
  end, "Merge request description")
  map("n", "view", "browse", function()
    self:browse()
  end, "Open in the browser")
  map("n", "view", "timeline", function()
    self.timeline:toggle()
  end, "Toggle the timeline")
  map("n", "view", "all_changes", function()
    if not self.range then
      return util.notify("All the changes are already on screen.")
    end
    self:set_range(nil)
  end, "All the changes of the " .. self.forge.noun)
  map("n", "action", "submit", function()
    self:submit()
  end, "Start / submit the review")
  map("n", "action", "reply_all", function()
    self:reply_all()
  end, "Reply to every open discussion")
  map("n", "action", "viewed", function()
    self:toggle_viewed()
  end, "Mark file as viewed")
  map("n", "action", "toggle_viewed", function()
    self:toggle_hide_viewed()
  end, "Show / hide viewed files")
  if panel == "files" or panel == "timeline" then
    return
  end

  map("n", "action", "comment", function()
    self:comment(false)
  end, "Comment")
  map("n", "action", "comment_now", function()
    self:comment(true)
  end, "Comment, send right away")
  map("n", "action", "reply", function()
    self:reply(false)
  end, "Reply")
  map("n", "action", "reply_now", function()
    self:reply(true)
  end, "Reply, send right away")
  map("n", "action", "thread", function()
    self:show_threads(self:threads_at_cursor())
  end, "Show the discussion")
  map("n", "action", "resolve", function()
    self:toggle_resolved()
  end, "Resolve / reopen")
  map("n", "action", "edit", function()
    self:edit()
  end, "Edit my comment or draft")
  map("n", "action", "delete", function()
    self:delete()
  end, "Delete my comment or draft")
  map("n", "action", "publish_draft", function()
    self:publish_draft()
  end, "Publish this draft")

  if panel == "comments" then
    view:map_panel(buf, "open", function()
      self:jump_to_item(self:item())
    end, "Jump to the comment in the code")
    view:map_panel(buf, "fold", function()
      self:toggle_fold()
    end, "Expand / collapse")
    return
  end

  map("x", "action", "comment", function()
    self:comment(false, true)
  end, "Comment on the selection")
  map("x", "action", "comment_now", function()
    self:comment(true, true)
  end, "Comment on the selection, send right away")
end

return M
