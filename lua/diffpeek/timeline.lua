--- diffpeek.timeline: what happened on a merge request, oldest first, under
--- the file list of a review: the pushes (GitLab "versions"; on GitHub, which
--- has none, the commits) with their
--- commits, the comments and the rest of the activity (description edits,
--- approvals…). From any entry, <CR> shows the changes made after it: the
--- replies to a comment, the commits of a push and the ones that followed.
--- On a selection (V), only the changes made in that part: one push, one
--- commit, what happened between two comments.
---
--- Every row knows where the changes after it start (`from`) and what was on
--- the remote once it happened (`to`; nil: the head of the MR).

local config = require("diffpeek.config")
local git = require("diffpeek.git")
local util = require("diffpeek.util")
local view_mod = require("diffpeek.view")

local api = vim.api

local M = {}

local Timeline = {}
Timeline.__index = Timeline

local ns = api.nvim_create_namespace("diffpeek_timeline")

local ICON = {
  opened = "◇",
  push = "↑",
  rebase = "↻",
  commit = "·",
  comment = "●",
  reply = "↳",
  activity = "•",
  draft = "✎",
}

-- for the key guide
M.ICON = ICON

-- Drafts are not sent yet: they come after everything else.
local PENDING = math.huge

-- System notes about pushes: the versions tell the same story, with commits.
local PUSH_NOTES = { "^added %d+ new commits?", "^added %d+ commits?", "^force%-pushed", "^changed this line in" }

-- Commits listed at most under one push.
local MAX_COMMITS = 50

local function valid_win(win)
  return win ~= nil and api.nvim_win_is_valid(win)
end

local function valid_buf(buf)
  return buf ~= nil and api.nvim_buf_is_valid(buf)
end

-- First line of a note, without markup.
local function clean(text)
  local line = (text or ""):match("^[^\r\n]*") or ""
  line = line:gsub("<[^>]->", ""):gsub("%*%*", ""):gsub("`", "")
  return vim.trim(line)
end

-- " a.txt:22" for a discussion on the diff.
local function where(t)
  if not (t and t.path) then
    return ""
  end
  return " " .. vim.fs.basename(t.path) .. (t.line and (":" .. t.line) or "")
end

local function is_push_note(body)
  for _, pat in ipairs(PUSH_NOTES) do
    if body:match(pat) then
      return true
    end
  end
  return false
end

function M.new(review)
  return setmetatable({ review = review, rows = {}, loading = true, version_cache = {} }, Timeline)
end

---------------------------------------------------------------------------
-- data
---------------------------------------------------------------------------

--- Fetches the versions of the MR and the commits of older pushes not
--- available locally (a rebase leaves them out of every branch), then builds
--- the list.
function Timeline:load(cb)
  local rv = self.review
  rv.forge:versions(rv.iid, function(err, versions)
    -- GitHub, a GitLab too old, or no permission: the commits alone tell the story
    if not err and type(versions) == "table" and #versions > 0 then
      table.sort(versions, function(a, b)
        return (tonumber(a.id) or 0) < (tonumber(b.id) or 0)
      end)
      self.versions = versions
    end
    local wanted = {}
    for _, v in ipairs(self.versions or {}) do
      wanted[#wanted + 1] = v.head_commit_sha
      wanted[#wanted + 1] = v.base_commit_sha
    end
    rv:fetch_commits(wanted, function()
      self.loading = false
      self:refresh()
      local first = not self.shown
      self.shown = true
      if first and valid_win(self.win) then
        -- the latest events in sight
        pcall(api.nvim_win_set_cursor, self.win, { math.max(#self.rows, 1), 0 })
      end
      if cb then
        cb()
      end
    end)
  end)
end

--- What version `k` did (computed once): the commits it pushed, newest first
--- (nil when its head is not available locally) and how ("rebased",
--- "force-pushed" or nil for a plain push).
function Timeline:version_info(k)
  local root, v, prev = self.review.root, self.versions[k], self.versions[k - 1]
  local info = self.version_cache[v.id]
  if info then
    return info
  end
  info = {}
  local have_prev = prev and git.rev_parse(root, prev.head_commit_sha) ~= nil
  if git.rev_parse(root, v.head_commit_sha) then
    local exclude = { v.base_commit_sha }
    if have_prev then
      exclude[2] = prev.head_commit_sha
    end
    info.commits = git.commits(root, v.head_commit_sha, exclude, MAX_COMMITS)
  end
  if prev and prev.base_commit_sha ~= v.base_commit_sha then
    info.what = "rebased"
  elseif have_prev and info.commits and not git.is_ancestor(root, prev.head_commit_sha, v.head_commit_sha) then
    info.what = "force-pushed"
  end
  self.version_cache[v.id] = info
  return info
end

local function commit_row(c)
  return {
    key = "c:" .. c.sha,
    child = true,
    sha = c.sha,
    icon = ICON.commit,
    hl = "DiffPeekDim",
    chunks = { { c.short, "DiffPeekHash" }, { " " .. c.subject } },
    from = c.parent and { sha = c.parent, label = c.short .. "^", title = ("changes from %s on"):format(c.short) } or nil,
    to = { sha = c.sha, label = c.short },
  }
end

--- Events of the MR as rows, oldest first.
function Timeline:build()
  local rv = self.review
  local mr = rv.mr
  local events = {}
  local function add(ev)
    ev.seq = #events + 1
    events[#events + 1] = ev
  end

  add({
    key = "opened",
    time = util.iso_time(mr.created_at) or 0,
    icon = ICON.opened,
    hl = "DiffPeekDim",
    chunks = { { "@" .. (mr.author and mr.author.username or "?"), "DiffPeekAuthor" }, { " opened", "DiffPeekDim" } },
    from = { all = true },
    to = { base = true },
  })

  -- the heads the diff can start from, oldest first: { sha, time, label }
  local points = {}
  if self.versions then
    for k, v in ipairs(self.versions) do
      local prev = self.versions[k - 1]
      local info = self:version_info(k)
      local commits, what = info.commits, info.what
      local icon = what and ICON.rebase or ICON.push
      local label = "v" .. k
      local time = util.iso_time(v.created_at)
      local ev = {
        key = label,
        time = time,
        sha = v.head_commit_sha,
        icon = icon,
        hl = "DiffPeekHash",
        chunks = {
          { label, "DiffPeekHash" },
          { what and (" " .. what) or "", "DiffPeekWarn" },
          { commits and (" · " .. util.plural(#commits, "commit")) or " · commits not available", "DiffPeekDim" },
        },
        from = k == 1 and { all = true } or {
          sha = prev.head_commit_sha,
          label = "v" .. (k - 1),
          title = ("changes since v%d"):format(k - 1),
        },
        to = { sha = v.head_commit_sha, label = label },
        children = {},
      }
      for i = #(commits or {}), 1, -1 do
        ev.children[#ev.children + 1] = commit_row(commits[i])
      end
      add(ev)
      points[#points + 1] = { sha = v.head_commit_sha, time = time or 0, label = label }
    end
  else
    -- no versions: every commit of the MR stands on its own
    local commits = git.commits(rv.root, rv.head_sha, { rv.base_sha }, MAX_COMMITS * 4)
    for i = #commits, 1, -1 do
      local c = commits[i]
      local ev = commit_row(c)
      ev.child, ev.time, ev.icon, ev.hl = nil, c.time, ICON.push, "DiffPeekHash"
      add(ev)
      points[#points + 1] = { sha = c.sha, time = c.time or 0, label = c.short }
    end
  end

  -- what was on the remote at `time`
  local function at(time)
    local found
    for _, p in ipairs(points) do
      if p.time <= time then
        found = p
      end
    end
    return found
  end
  -- the changes after `time` start there
  local function after(time)
    local found = at(time)
    if not found then
      return { all = true }
    end
    if found.sha == rv.head_sha then
      return nil
    end
    return { sha = found.sha, label = found.label, title = "changes since " .. found.label }
  end
  -- the changes up to `time` end there
  local function upto(time)
    local found = at(time)
    return found and { sha = found.sha, label = found.label } or { base = true }
  end

  local threads = {}
  for _, t in ipairs(rv.threads or {}) do
    threads[t.id] = t
  end
  for _, d in ipairs(rv.discussions or {}) do
    local first = true
    for _, note in ipairs(d.notes or {}) do
      local time = util.iso_time(note.created_at) or 0
      local who = { "@" .. (note.author and note.author.username or "?"), "DiffPeekAuthor" }
      local body = clean(note.body)
      if note.system then
        if not (self.versions and is_push_note(body)) then
          add({
            key = "n:" .. tostring(note.id),
            time = time,
            icon = ICON.activity,
            hl = "DiffPeekDim",
            chunks = { who, { " " .. body, "DiffPeekDim" } },
            from = after(time),
            to = upto(time),
          })
        end
      else
        local t = threads[d.id]
        add({
          key = "n:" .. tostring(note.id),
          time = time,
          icon = first and ICON.comment or ICON.reply,
          hl = first and "DiffPeekThreadOpen" or "DiffPeekDim",
          chunks = { who, { where(t), "DiffPeekLine" }, { " " .. body } },
          thread = t,
          from = after(time),
          to = upto(time),
        })
        first = false
      end
    end
  end

  -- your drafts, waiting for the review to be submitted
  for _, t in ipairs(rv.threads or {}) do
    for _, draft in ipairs(t.drafts) do
      add({
        key = "d:" .. tostring(draft.id),
        time = PENDING,
        icon = ICON.draft,
        hl = "DiffPeekDraft",
        chunks = { { "draft", "DiffPeekDraft" }, { where(t), "DiffPeekLine" }, { " " .. clean(draft.note), "DiffPeekDraftText" } },
        thread = t,
      })
    end
  end

  table.sort(events, function(a, b)
    if (a.time or 0) ~= (b.time or 0) then
      return (a.time or 0) < (b.time or 0)
    end
    return a.seq < b.seq
  end)
  local rows = {}
  for _, ev in ipairs(events) do
    rows[#rows + 1] = ev
    vim.list_extend(rows, ev.children or {})
  end
  self.rows = rows
  self.pushes = #points
end

---------------------------------------------------------------------------
-- panel
---------------------------------------------------------------------------

function Timeline:win_valid()
  return valid_win(self.win)
end

function Timeline:open()
  local view = self.review.view
  local buf, fresh = view:scratch("timeline", "timeline")
  self.buf = buf
  -- under the file list, in the same column
  local placement = { split = "left", win = -1, width = config.options.files.width }
  if valid_win(view.files_win) then
    placement = {
      split = "below",
      win = view.files_win,
      height = math.floor(api.nvim_win_get_height(view.files_win) / 2),
    }
  end
  self.win = api.nvim_open_win(buf, false, placement)
  view_mod.panel_winopts(self.win, false)
  if fresh then
    vim.bo[buf].filetype = "diffpeek-timeline"
    view:attach(buf, { panel = "timeline" })
    view:map_panel(buf, "open", function()
      self:select(self:item())
    end, "Show the changes from here on")
    -- plain letters keep their meaning in visual mode (o: the other end)
    local keys = vim.tbl_filter(function(lhs)
      return lhs:sub(1, 1) == "<"
    end, config.keys(config.options.keymaps.panel.open))
    view:map(buf, "x", keys, function()
      local l1, l2 = vim.fn.line("v"), vim.fn.line(".")
      if l1 > l2 then
        l1, l2 = l2, l1
      end
      api.nvim_feedkeys(vim.keycode("<Esc>"), "nx", false)
      local first, last
      for r = l1, l2 do
        if self.map and self.map[r] then
          first, last = first or self.map[r], self.map[r]
        end
      end
      if first then
        self:select_span(first, last)
      end
    end, "Show the changes in the selected part")
    view:map_panel(buf, "yank", function()
      local row = self:item()
      if not (row and row.sha) then
        return util.warn("No commit on this line.")
      end
      vim.fn.setreg(vim.v.register, row.sha)
      util.notify("Copied " .. row.sha)
    end, "Copy the commit SHA")
  end
  self:render()
end

function Timeline:toggle()
  if valid_win(self.win) then
    api.nvim_win_close(self.win, true)
    self.win = nil
    return
  end
  self:open()
end

--- Row under the cursor.
function Timeline:item()
  if not valid_win(self.win) or not self.map then
    return nil
  end
  return self.map[api.nvim_win_get_cursor(self.win)[1]]
end

--- Shows the changes made after `row` (a comment: also goes to it).
function Timeline:select(row)
  if not row then
    return
  end
  local rv = self.review
  local function after()
    -- the threads are rebuilt on every refresh: take the current one
    for _, t in ipairs(row.thread and rv.threads or {}) do
      if t.id == row.thread.id then
        rv:reveal(t)
        rv:jump_to_thread(t, false)
      end
    end
  end
  if not row.from then
    if row.time ~= PENDING then
      util.notify("Nothing changed after this point.")
    end
    return after()
  end
  local range = nil
  if not row.from.all then
    range = { sha = row.from.sha, label = row.from.label, title = row.from.title }
  end
  rv:set_range(range, { key = row.key, after = after })
end

--- Shows only the changes made from row `first` to row `last` (the same row:
--- just that push or that commit).
function Timeline:select_span(first, last)
  local rv = self.review
  local from, to = first.from, last.to
  local start = from and (from.all and rv.base_sha or from.sha)
  local stop = to and (to.base and rv.base_sha or to.sha) or rv.head_sha
  if not start or start == stop then
    return util.notify("Nothing changed in this part of the timeline.")
  end
  if stop == rv.head_sha then
    -- up to the head: the same as <CR> on the first row
    return self:select(first)
  end
  local start_label = from.all and "base" or from.label
  local title = ("changes %s → %s"):format(start_label, to.label)
  if first == last and first.key:match("^c:") then
    title = "commit " .. to.label
  end
  rv:set_range(
    { sha = start, head = stop, label = start_label, end_label = to.label, title = title },
    { key = first.key, to_key = last.key }
  )
end

--- Rebuilds the rows (the comments changed) and redraws.
function Timeline:refresh()
  if not self.loading then
    self:build()
  end
  self:render()
end

function Timeline:render()
  local buf = self.buf
  if not valid_buf(buf) then
    return
  end
  local width = valid_win(self.win) and api.nvim_win_get_width(self.win) or config.options.files.width
  local lines, hls, times, map = {}, {}, {}, {}
  local selected = self.selected or "opened"
  -- the part on screen: from sel_row to end_row (nil: up to the head)
  local sel_row, end_row
  if self.loading then
    lines[1] = " Loading…"
    hls[1] = { 0, 0, #lines[1], "DiffPeekDim" }
  end
  for _, row in ipairs(self.loading and {} or self.rows) do
    local time = (row.time and row.time ~= PENDING and not row.child) and util.ago(row.time) or ""
    local room = math.max(width - vim.fn.strdisplaywidth(time) - 2, 8)
    local text, spans = "", {}
    local function put(s, hl)
      if hl and s ~= "" then
        spans[#spans + 1] = { #text, #text + #s, hl }
      end
      text = text .. s
    end
    put(row.child and "   " or " ")
    put(row.icon .. " ", row.hl)
    for _, chunk in ipairs(row.chunks) do
      put(chunk[1], chunk[2])
    end
    if vim.fn.strdisplaywidth(text) > room then
      text = util.truncate(text, room)
    end
    lines[#lines + 1] = text
    map[#lines] = row
    times[#lines] = time
    if row.key == selected then
      sel_row = #lines
    end
    if row.key == self.selected_to then
      end_row = #lines
    end
    for _, sp in ipairs(spans) do
      if sp[1] < #text then
        hls[#hls + 1] = { #lines - 1, sp[1], math.min(sp[2], #text), sp[3] }
      end
    end
  end
  if not self.loading and #lines == 0 then
    lines[1] = " Nothing yet."
  end

  local keep = valid_win(self.win) and api.nvim_win_get_cursor(self.win)[1] or 1
  vim.bo[buf].modifiable = true
  api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  self.map = map

  api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  -- what is not part of the changes on screen is dimmed
  local function outside(row)
    return (sel_row and row < sel_row) or (end_row and row > end_row)
  end
  for _, h in ipairs(hls) do
    if not outside(h[1] + 1) then
      api.nvim_buf_set_extmark(buf, ns, h[1], h[2], { end_col = h[3], hl_group = h[4] })
    end
  end
  for row, text in ipairs(lines) do
    if outside(row) then
      api.nvim_buf_set_extmark(buf, ns, row - 1, 0, { end_col = #text, hl_group = "DiffPeekDim" })
    end
    api.nvim_buf_set_extmark(buf, ns, row - 1, 0, {
      virt_text = times[row] and times[row] ~= "" and { { times[row] .. " ", "DiffPeekDim" } } or nil,
      virt_text_pos = "right_align",
      line_hl_group = (row == sel_row or row == end_row) and "DiffPeekCurrent" or nil,
    })
  end

  if valid_win(self.win) then
    pcall(api.nvim_win_set_cursor, self.win, { math.min(keep, #lines), 0 })
    local range = self.review.range
    local what = range and range.title or "all the changes"
    if self.pushes and self.pushes > 0 and not range then
      what = util.plural(self.pushes, self.versions and "push" or "commit", self.versions and "pushes" or nil)
    end
    vim.wo[self.win].winbar = ("%%#DiffPeekTitle# Timeline%%#DiffPeekDim# · %s%%*"):format(util.stl_escape(what))
  end
end

return M
