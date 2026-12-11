--- diffpeek.history: commit history (repo, file or line range).
---
--- The commit list sits at the bottom; above it, the usual view shows the diff
--- of the selected commit against its parent.

local config = require("diffpeek.config")
local diff = require("diffpeek.diff")
local git = require("diffpeek.git")
local util = require("diffpeek.util")
local view_mod = require("diffpeek.view")

local api = vim.api

local M = {}

local History = {}
History.__index = History

local ns = api.nvim_create_namespace("diffpeek_history")

local STATUS_HL = { M = "DiffPeekStatusM", A = "DiffPeekStatusA", D = "DiffPeekStatusD", R = "DiffPeekStatusR" }

local function valid_win(win)
  return win ~= nil and api.nvim_win_is_valid(win)
end

--- Opens the history.
---@param opts? { path?: string, range?: integer[] }  absolute path; range = buffer lines
function M.open(opts)
  opts = opts or {}
  local root = git.root(opts.path)
  if not root then
    return util.err("Not inside a git repo.")
  end
  local rel, range = nil, opts.range
  if opts.path then
    rel = git.relpath(root, opts.path)
    if not rel then
      return util.err("The file does not belong to the repo: " .. opts.path)
    end
  end
  if range then
    -- `git log -L` works on HEAD's lines: map the buffer lines onto them, since
    -- the buffer may carry uncommitted changes
    local head = git.show(root, "HEAD", rel)
    if not head then
      return util.err("The file does not exist in HEAD: " .. rel)
    end
    local buf = vim.fn.bufnr(opts.path)
    local current = buf ~= -1 and api.nvim_buf_is_loaded(buf) and api.nvim_buf_get_lines(buf, 0, -1, false)
      or vim.fn.readfile(opts.path)
    local hunks = diff.compute(head, current)
    range = {
      math.min(diff.counterpart(hunks, "new", range[1]), #head),
      math.min(diff.counterpart(hunks, "new", range[2]), #head),
    }
    if range[1] > range[2] then
      range[1], range[2] = range[2], range[1]
    end
  end

  local cmd = git.log_cmd(root, { path = rel, range = range, max = config.options.history.max_commits })
  util.run_async(cmd, {}, function(res)
    if res.code ~= 0 then
      return util.err("git log failed: " .. vim.trim(res.stderr))
    end
    local commits = git.parse_log(res.stdout)
    if #commits == 0 then
      return util.notify("No commits for " .. (rel or "this repo") .. ".")
    end
    local what = rel or "repo"
    if range then
      what = ("%s:%d–%d"):format(rel, range[1], range[2])
    end
    local self = setmetatable({
      root = root,
      commits = commits,
      path = rel,
      what = what,
      idx = 1,
    }, History)
    self.view = view_mod.open(vim.tbl_extend("force", self:content(commits[1]), { root = root, history = self }))
    self:open_panel()
    if commits[1].line then
      self.view:goto_line("new", commits[1].line)
    end
    api.nvim_set_current_win(self.win)
  end)
end

--- Files, labels and title of the view for commit `c`.
function History:content(c)
  local parent, has_parent = git.parent(self.root, c.sha)
  local paths
  if c.path then
    paths = { c.path }
    if c.old_path and c.old_path ~= c.path then
      paths[2] = c.old_path
    end
  end
  local files = parent and view_mod.entries(self.root, parent, c.sha, paths) or {}
  return {
    files = files,
    labels = { a = has_parent and (c.short .. "^") or "∅", b = c.short },
    title = ("%s %s"):format(c.short, c.subject),
    subtitle = ("%s · %s"):format(c.author, util.ago(c.time)),
  }
end

--- Shows commit `idx` in the view.
---@param opts? { focus?: boolean }
function History:select(idx, opts)
  local c = self.commits[idx]
  local view = self.view
  if not c or not view or view.closed then
    return
  end
  if idx == self.idx and view.idx > 0 then
    -- already on screen: at most move the focus onto the diff
    if opts and opts.focus and api.nvim_win_is_valid(view.win_b) then
      api.nvim_set_current_win(view.win_b)
    end
    return
  end
  self.idx = idx
  local stale = view:set_content(self:content(c))
  view:show(1, { focus = opts and opts.focus, side = "new", line = c.line })
  for _, buf in ipairs(stale) do
    pcall(api.nvim_buf_delete, buf, { force = true })
  end
  self:render()
end

--- Older commit (dir = 1) or newer one (dir = -1).
function History:step(dir)
  local idx = self.idx + dir
  if not self.commits[idx] then
    return util.notify(dir > 0 and "First commit of the history." or "Most recent commit.")
  end
  self:select(idx, { focus = api.nvim_get_current_win() ~= self.win })
  if valid_win(self.win) then
    pcall(api.nvim_win_set_cursor, self.win, { idx, 0 })
  end
end

---------------------------------------------------------------------------
-- commit list
---------------------------------------------------------------------------

function History:open_panel()
  local view = self.view
  local buf, fresh = view:scratch("history", "history")
  self.buf = buf
  self.win = api.nvim_open_win(buf, false, {
    split = "below",
    win = -1,
    height = math.min(config.options.history.height, math.max(#self.commits, 3)),
  })
  view_mod.panel_winopts(self.win, false)
  vim.wo[self.win].winfixheight = true
  vim.wo[self.win].winbar = ("%%#DiffPeekTitle# History%%#DiffPeekDim# · %s · %s%%*"):format(
    util.stl_escape(self.what),
    util.plural(#self.commits, "commit")
  )
  if fresh then
    vim.bo[buf].filetype = "diffpeek-history"
    view:attach(buf, { panel = "history" })
    api.nvim_create_autocmd("CursorMoved", {
      group = view.augroup,
      buffer = buf,
      callback = function()
        local row = api.nvim_win_get_cursor(0)[1]
        if config.options.history.follow and row ~= self.idx then
          self:select(row, { focus = false })
        end
      end,
    })
  end
  self:render()
  pcall(api.nvim_win_set_cursor, self.win, { self.idx, 0 })
end

function History:toggle_panel()
  if valid_win(self.win) then
    api.nvim_win_close(self.win, true)
    self.win = nil
    return
  end
  self:open_panel()
end

function History:render()
  local buf = self.buf
  if not buf or not api.nvim_buf_is_valid(buf) then
    return
  end
  local lines, marks = {}, {}
  for i, c in ipairs(self.commits) do
    local status = c.status and (c.status .. " ") or ""
    local age = util.ago(c.time)
    local author = util.truncate(c.author, 16)
    local pad = string.rep(" ", 16 - vim.fn.strdisplaywidth(author))
    local head = (" %s%s  %-10s  "):format(status, c.short, age)
    lines[i] = head .. author .. pad .. "  " .. c.subject
    marks[i] = {
      status = #status,
      hash = { 1 + #status, 1 + #status + #c.short },
      age = { 1 + #status + #c.short, #head },
      author = { #head, #head + #author },
    }
  end
  vim.bo[buf].modifiable = true
  api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false

  api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  for i, m in ipairs(marks) do
    local row = i - 1
    if m.status > 0 then
      api.nvim_buf_set_extmark(buf, ns, row, 1, {
        end_col = 2,
        hl_group = STATUS_HL[self.commits[i].status] or "DiffPeekStatusM",
      })
    end
    api.nvim_buf_set_extmark(buf, ns, row, m.hash[1], {
      end_col = m.hash[2],
      hl_group = "DiffPeekHash",
      line_hl_group = i == self.idx and "DiffPeekCurrent" or nil,
    })
    api.nvim_buf_set_extmark(buf, ns, row, m.age[1], { end_col = m.age[2], hl_group = "DiffPeekDim" })
    api.nvim_buf_set_extmark(buf, ns, row, m.author[1], { end_col = m.author[2], hl_group = "DiffPeekAuthor" })
  end
end

---------------------------------------------------------------------------
-- keymaps
---------------------------------------------------------------------------

function History:attach(view, buf, opts)
  local function map(kind, name, fn, desc)
    view:map(buf, "n", config.lhs(kind, name), fn, desc)
  end
  map("next", "commit", function()
    self:step(1)
  end, "Older commit")
  map("prev", "commit", function()
    self:step(-1)
  end, "Newer commit")
  map("view", "history", function()
    self:toggle_panel()
  end, "Toggle commit list")
  if not (opts and opts.panel == "history") then
    return
  end
  view:map_panel(buf, "open", function()
    self:select(api.nvim_win_get_cursor(0)[1], { focus = true })
  end, "Open the commit")
  view:map_panel(buf, "yank", function()
    local c = self.commits[api.nvim_win_get_cursor(0)[1]]
    if c then
      vim.fn.setreg(vim.v.register, c.sha)
      util.notify("Copied " .. c.sha)
    end
  end, "Copy the commit SHA")
end

return M
