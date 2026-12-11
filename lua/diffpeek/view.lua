--- diffpeek.view: the diff tab.
---
---   ┌ files ┬───── old ──────┬───── new ──────┬ comments ┐
---   │       │                │                │ (review) │
---   └───────┴────────────────┴────────────────┴──────────┘
---
--- In the "split" layout the two columns are windows in native diff mode; in
--- the "inline" layout a single generated buffer interleaves removed and added
--- lines. Every entry of the file list has two sources (`a` old, `b` new):
---   { kind = "rev", rev, path } | { kind = "file", path } | { kind = "empty" }

local config = require("diffpeek.config")
local diff = require("diffpeek.diff")
local git = require("diffpeek.git")
local util = require("diffpeek.util")

local api = vim.api

local M = {}

local View = {}
View.__index = View

local views = {} -- [tabpage] = View
local inline_state = {} -- [bufnr] = { rows, hunk_rows, old_row, new_row, numw, plain }
local ns = api.nvim_create_namespace("diffpeek")
local next_id = 0

local STATUS_HL = {
  M = "DiffPeekStatusM",
  A = "DiffPeekStatusA",
  D = "DiffPeekStatusD",
  R = "DiffPeekStatusR",
  C = "DiffPeekStatusR",
  ["?"] = "DiffPeekStatusA",
}

local MARK = { viewed = "✓", changed = "↻" }

---------------------------------------------------------------------------
-- helpers
---------------------------------------------------------------------------

local function valid_win(win)
  return win ~= nil and api.nvim_win_is_valid(win)
end

local function valid_buf(buf)
  return buf ~= nil and api.nvim_buf_is_valid(buf)
end

local function set_wo(win, opts)
  for name, value in pairs(opts) do
    api.nvim_set_option_value(name, value, { win = win, scope = "local" })
  end
end

local function win_cmd(win, cmd)
  pcall(api.nvim_win_call, win, function()
    vim.cmd(cmd)
  end)
end

local function set_cursor(win, line)
  local count = api.nvim_buf_line_count(api.nvim_win_get_buf(win))
  line = math.max(1, math.min(line, count))
  api.nvim_win_call(win, function()
    api.nvim_win_set_cursor(win, { line, 0 })
    vim.cmd("normal! zvzz")
  end)
end

-- 'fillchars' with one item replaced.
local function fillchars_with(item, value)
  local chars = vim.tbl_filter(function(entry)
    return entry ~= "" and not vim.startswith(entry, item .. ":")
  end, vim.split(vim.go.fillchars, ",", { plain = true }))
  chars[#chars + 1] = item .. ":" .. value
  return table.concat(chars, ",")
end

local function panel_winopts(win, wrap)
  set_wo(win, {
    fillchars = fillchars_with("eob", " "),
    number = false,
    relativenumber = false,
    signcolumn = "no",
    statuscolumn = "",
    foldcolumn = "0",
    foldenable = false,
    wrap = wrap,
    linebreak = wrap,
    breakindent = wrap,
    cursorline = true,
    winfixwidth = true,
    winfixbuf = true,
    list = false,
    spell = false,
    colorcolumn = "",
    winbar = "",
  })
end

M.panel_winopts = panel_winopts

local function start_syntax(buf, path)
  local ok, ft = pcall(vim.filetype.match, { filename = path, buf = buf })
  if not ok or not ft then
    return
  end
  local lang = vim.treesitter.language.get_lang(ft) or ft
  if not pcall(vim.treesitter.start, buf, lang) then
    vim.bo[buf].syntax = ft
  end
end

local function is_binary_file(path)
  local fd = io.open(path, "rb")
  if not fd then
    return false
  end
  local chunk = fd:read(8000) or ""
  fd:close()
  return chunk:find("\0", 1, true) ~= nil
end

-- Runs the global mapping of `lhs` (or the bare key) when a real buffer of the
-- view is also shown in another tab.
local function passthrough(mode, lhs)
  local raw = vim.keycode(lhs)
  for _, map in ipairs(api.nvim_get_keymap(mode)) do
    if map.lhsraw == raw then
      if map.callback then
        map.callback()
      else
        api.nvim_feedkeys(vim.keycode(map.rhs or ""), map.noremap == 1 and "n" or "m", false)
      end
      return
    end
  end
  api.nvim_feedkeys(raw, "n", false)
end

-- Names the key groups for which-key, when it is installed.
local function name_groups(buf)
  local ok, wk = pcall(require, "which-key")
  if not ok then
    return
  end
  pcall(wk.add, {
    { config.group("next"), group = "diffpeek: next", buffer = buf },
    { config.group("prev"), group = "diffpeek: previous", buffer = buf },
    { config.group("view"), group = "diffpeek: view", buffer = buf },
    { config.group("action"), group = "diffpeek", buffer = buf, mode = { "n", "x" } },
  })
end

---------------------------------------------------------------------------
-- statuscolumn and foldtext of the inline layout
---------------------------------------------------------------------------

function M.statuscolumn()
  local st = inline_state[api.nvim_win_get_buf(vim.g.statusline_winid)]
  if not st then
    return ""
  end
  local w = st.numw
  local fmt = "%" .. w .. "s"
  if st.plain then
    -- entirely new file: one column of numbers, no +/- signs
    if vim.v.virtnum ~= 0 then
      return "%s" .. string.rep(" ", w + 1)
    end
    local row = st.rows[vim.v.lnum]
    return "%s%#LineNr#" .. fmt:format(row and row.new or "") .. " "
  end
  if vim.v.virtnum ~= 0 then
    return "%s" .. string.rep(" ", w * 2 + 4)
  end
  local row = st.rows[vim.v.lnum]
  if not row then
    return ""
  end
  local sign, hl = " ", "LineNr"
  if row.kind == "+" then
    sign, hl = "+", "DiffPeekAddSign"
  elseif row.kind == "-" then
    sign, hl = "-", "DiffPeekDeleteSign"
  end
  return "%s%#LineNr#"
    .. fmt:format(row.old or "")
    .. " "
    .. fmt:format(row.new or "")
    .. " %#"
    .. hl
    .. "#"
    .. sign
    .. " "
end

function M.foldtext()
  local count = vim.v.foldend - vim.v.foldstart + 1
  return ("      ⋯ %s ⋯"):format(util.plural(count, "unchanged line"))
end

---------------------------------------------------------------------------
-- construction
---------------------------------------------------------------------------

---@class diffpeek.ViewSpec
---@field root? string             repo root (nil for loose files)
---@field title string             heading of the file list
---@field subtitle? string         second heading line
---@field labels { a: string, b: string }
---@field files table[]
---@field reload? fun(): table[]?  recomputes the file list
---@field layout? string
---@field review? table            attached review session
---@field history? table           attached commit history

---@param spec diffpeek.ViewSpec
function M.open(spec)
  next_id = next_id + 1
  local self = setmetatable({
    id = next_id,
    root = spec.root,
    title = spec.title,
    subtitle = spec.subtitle,
    labels = spec.labels,
    files = spec.files,
    reload = spec.reload,
    layout = spec.layout or config.options.layout,
    review = spec.review,
    history = spec.history,
    idx = 0,
    bufs = {}, -- generated buffers (revisions, inline, placeholders)
    attached = {}, -- buffers carrying the view keymaps
    saved_maps = {}, -- [buf] = pre-existing buffer-local maps to restore
    created = {}, -- real file buffers loaded by the view
    file_rows = {}, -- file list: row -> entry index
    idx_rows = {}, -- file list: entry index -> row
    dir_rows = {}, -- file list (tree): row -> directory path
    tree = config.options.files.tree,
    collapsed = {}, -- file list (tree): [directory path] = true
    prev_tab = api.nvim_get_current_tabpage(),
  }, View)

  vim.cmd("tabnew")
  self.tab = api.nvim_get_current_tabpage()
  self.win_b = api.nvim_get_current_win()
  vim.bo[api.nvim_get_current_buf()].bufhidden = "wipe"
  views[self.tab] = self

  self.augroup = api.nvim_create_augroup("diffpeek_view_" .. self.id, { clear = true })
  api.nvim_create_autocmd("TabClosed", {
    group = self.augroup,
    callback = function()
      if not api.nvim_tabpage_is_valid(self.tab) then
        self:cleanup()
      end
    end,
  })
  -- nvim remembers window options per buffer: leave diff mode before the
  -- window goes away, or the file would reopen elsewhere still in diff mode.
  api.nvim_create_autocmd("WinClosed", {
    group = self.augroup,
    callback = function(ev)
      local win = tonumber(ev.match)
      if win == self.win_a or win == self.win_b then
        self:reset_main_win(win)
      end
    end,
  })

  self:open_files_panel()
  if spec.review then
    spec.review:attach_view(self)
  end
  if spec.history then
    spec.history.view = self
  end
  self:show(self:first_visible())
  return self
end

--- View entries for the diff `left` → `right` (right = nil: working tree).
function M.entries(root, left, right, paths)
  local files, err = git.changed_files(root, left, right, paths)
  if not files then
    return nil, err
  end
  for _, f in ipairs(files) do
    if f.status == "A" or f.status == "?" then
      f.a = { kind = "empty" }
    else
      f.a = { kind = "rev", rev = left, path = f.old_path or f.path }
    end
    if f.status == "D" then
      f.b = { kind = "empty" }
    elseif right then
      f.b = { kind = "rev", rev = right, path = f.path }
    else
      f.b = { kind = "file", path = root .. "/" .. f.path }
    end
  end
  return files
end

function M.current()
  return views[api.nvim_get_current_tabpage()]
end

function View:is_current()
  return api.nvim_tabpage_is_valid(self.tab) and api.nvim_get_current_tabpage() == self.tab
end

function View:entry()
  return self.files[self.idx]
end

---------------------------------------------------------------------------
-- keymaps
---------------------------------------------------------------------------

--- Buffer-local mapping that only acts inside the view's tab.
---@param keys string|string[]|false  full lhs
function View:map(buf, mode, keys, fn, desc)
  for _, lhs in ipairs(config.keys(keys)) do
    if vim.bo[buf].buftype == "" then
      local prev = api.nvim_buf_call(buf, function()
        return vim.fn.maparg(lhs, mode, false, true)
      end)
      self.saved_maps[buf] = self.saved_maps[buf] or {}
      table.insert(self.saved_maps[buf], { mode = mode, lhs = lhs, prev = prev.buffer == 1 and prev or nil })
    end
    vim.keymap.set(mode, lhs, function()
      if not self:is_current() then
        return passthrough(mode, lhs)
      end
      fn()
    end, { buffer = buf, nowait = true, silent = true, desc = desc })
  end
end

--- Single key valid only inside one of the plugin's panels.
function View:map_panel(buf, name, fn, desc)
  self:map(buf, "n", config.options.keymaps.panel[name], fn, desc)
end

--- Keymaps shared by every buffer of the view.
function View:attach(buf, opts)
  if self.attached[buf] then
    return
  end
  self.attached[buf] = true
  local function map(kind, name, fn, desc)
    self:map(buf, "n", config.lhs(kind, name), fn, desc)
  end
  local function close()
    self:close()
  end
  local function next_hunk()
    self:jump_hunk(1)
  end
  local function prev_hunk()
    self:jump_hunk(-1)
  end
  map("next", "hunk", next_hunk, "Next hunk")
  map("prev", "hunk", prev_hunk, "Previous hunk")
  map("next", "file", function()
    self:jump_file(1)
  end, "Next file")
  map("prev", "file", function()
    self:jump_file(-1)
  end, "Previous file")
  map("view", "layout", function()
    self:set_layout(self.layout == "split" and "inline" or "split")
  end, "Split / inline")
  map("view", "files", function()
    self:toggle_files_panel()
  end, "Toggle file list")
  map("view", "tree", function()
    self:toggle_tree()
  end, "File list: tree / flat")
  map("view", "refresh", function()
    self:refresh()
  end, "Refresh")
  map("view", "close", close, "Close")
  map("view", "help", function()
    self:help()
  end, "Help")
  if not (opts and opts.panel) then
    map("view", "open_file", function()
      self:open_file()
    end, "Open the working tree file")
  end

  local direct = config.options.keymaps.direct
  self:map(buf, "n", direct.close, close, "diffpeek: close")
  self:map(buf, "n", direct.next_hunk, next_hunk, "diffpeek: next hunk")
  self:map(buf, "n", direct.prev_hunk, prev_hunk, "diffpeek: previous hunk")

  if self.review then
    self.review:attach(self, buf, opts)
  end
  if self.history then
    self.history:attach(self, buf, opts)
  end
  name_groups(buf)
end

function View:detach_real_buffers()
  for buf, maps in pairs(self.saved_maps) do
    if valid_buf(buf) then
      for _, m in ipairs(maps) do
        pcall(vim.keymap.del, m.mode, m.lhs, { buffer = buf })
        if m.prev then
          pcall(api.nvim_buf_call, buf, function()
            vim.fn.mapset(m.mode, false, m.prev)
          end)
        end
      end
    end
  end
  self.saved_maps = {}
end

---------------------------------------------------------------------------
-- sources
---------------------------------------------------------------------------

local function loaded_buf(path)
  for _, buf in ipairs(api.nvim_list_bufs()) do
    if api.nvim_buf_is_loaded(buf) and api.nvim_buf_get_name(buf) == path then
      return buf
    end
  end
end

--- Loads the real buffer of `path`, remembering whether the view created it.
function View:file_buf(path)
  local known = vim.fn.bufexists(path) == 1
  local buf = vim.fn.bufadd(path)
  if not api.nvim_buf_is_loaded(buf) then
    vim.fn.bufload(buf)
  end
  if not known then
    self.created[buf] = true
  end
  return buf
end

--- Lines of one side of the entry.
function View:lines_for(e, side)
  local src = e[side]
  if src.kind == "empty" then
    return {}
  end
  if src.kind == "rev" then
    e.lines = e.lines or {}
    if not e.lines[side] then
      local lines, crlf = git.show(self.root, src.rev, src.path)
      e.lines[side] = lines or {}
      e.crlf = e.crlf or crlf
    end
    return e.lines[side]
  end
  local buf = loaded_buf(src.path)
  if buf then
    return api.nvim_buf_get_lines(buf, 0, -1, false)
  end
  local ok, lines = pcall(vim.fn.readfile, src.path)
  return ok and lines or {}
end

function View:scratch(key, name)
  local buf = self.bufs[key]
  if valid_buf(buf) then
    return buf, false
  end
  buf = api.nvim_create_buf(false, true)
  self.bufs[key] = buf
  pcall(api.nvim_buf_set_name, buf, ("diffpeek://%d/%s"):format(self.id, name))
  return buf, true
end

local function fill(buf, lines)
  vim.bo[buf].modifiable = true
  api.nvim_buf_set_lines(buf, 0, -1, false, lines)
  vim.bo[buf].modifiable = false
  vim.bo[buf].modified = false
end

--- When the working tree file is identical to the revision shown on `side`,
--- returns its real buffer ({ buf, tick }): a revision copy is a nameless
--- scratch buffer no LSP server can work with, the real file is not.
function View:live(e, side)
  local src = e[side]
  if not (config.options.live_buffers and self.root and src.kind == "rev") then
    return nil
  end
  e.live = e.live or {}
  if e.live[side] == nil then
    local live = false
    local path = self.root .. "/" .. src.path
    if vim.uv.fs_stat(path) then
      local blob = (side == "a" and e.old_blob or e.new_blob) or git.blob(self.root, src.rev, src.path)
      if blob and blob == git.hash_object(self.root, path) then
        local buf = self:file_buf(path)
        if not vim.bo[buf].modified then
          live = { buf = buf, tick = api.nvim_buf_get_changedtick(buf) }
        end
      end
    end
    e.live[side] = live
  end
  return e.live[side] or nil
end

--- true when a live buffer of the entry was edited after it was shown: its
--- line numbers no longer match the revision it stands for.
function View:live_dirty(e)
  for _, live in pairs(e and e.live or {}) do
    if live and valid_buf(live.buf) and api.nvim_buf_get_changedtick(live.buf) ~= live.tick then
      return true
    end
  end
  return false
end

--- Buffer to show for one side of the entry (split layout).
function View:source_buf(e, side)
  local src = e[side]
  if src.kind == "file" then
    return self:file_buf(src.path)
  end
  local live = self:live(e, side)
  if live then
    return live.buf
  end
  local label = side == "a" and self.labels.a or self.labels.b
  local key = ("%s:%s:%s"):format(side, src.rev or "", e.path)
  local buf, fresh = self:scratch(key, ("%s/%s/%s"):format(label, git.short(src.rev or "empty"), src.path or e.path))
  if fresh then
    fill(buf, self:lines_for(e, side))
    if src.kind == "rev" then
      start_syntax(buf, src.path)
    end
  end
  return buf
end

--- Hunks of the entry. Between two commits git computes them (they are the
--- hunks GitLab uses for comment positions), otherwise nvim's own diff does.
function View:hunks(e)
  if e.binary then
    return {}
  end
  if e.a.kind == "rev" and e.b.kind == "rev" then
    e.hunks = e.hunks or git.hunks(self.root, e.a.rev, e.b.rev, e.a.path, e.b.path)
    return e.hunks
  end
  local tick = 0
  for _, side in ipairs({ "a", "b" }) do
    local buf = e[side].kind == "file" and loaded_buf(e[side].path)
    if buf then
      tick = tick + api.nvim_buf_get_changedtick(buf)
    end
  end
  if not e.hunk_cache or e.hunk_cache.tick ~= tick then
    e.hunk_cache = { tick = tick, hunks = diff.compute(self:lines_for(e, "a"), self:lines_for(e, "b")) }
  end
  return e.hunk_cache.hunks
end

--- An entirely new file, to be shown as a plain file rather than as a diff.
function View:is_plain(e)
  return config.options.plain_new_files and e.a.kind == "empty" and not e.binary
end

---------------------------------------------------------------------------
-- windows
---------------------------------------------------------------------------

function View:reset_main_win(win)
  if not valid_win(win) then
    return
  end
  win_cmd(win, "diffoff")
  pcall(set_wo, win, {
    winbar = "",
    statuscolumn = vim.go.statuscolumn,
    number = vim.go.number,
    relativenumber = vim.go.relativenumber,
    signcolumn = vim.go.signcolumn,
    foldmethod = vim.go.foldmethod,
    foldtext = vim.go.foldtext,
    wrap = vim.go.wrap,
  })
end

--- Makes sure the windows the layout needs exist (`columns` = 1 or 2).
function View:ensure_windows(columns)
  if not valid_win(self.win_b) then
    local anchor
    if valid_win(self.win_a) then
      anchor = { split = "right", win = self.win_a }
    elseif valid_win(self.files_win) then
      anchor = { split = "right", win = self.files_win }
    else
      anchor = { split = "left", win = -1 }
    end
    self.win_b = api.nvim_open_win(self:scratch("blank", "blank"), false, anchor)
    if valid_win(self.files_win) then
      api.nvim_win_set_width(self.files_win, config.options.files.width)
    end
  end
  if columns == 2 then
    if not valid_win(self.win_a) then
      self.win_a = api.nvim_open_win(self:scratch("blank", "blank"), false, { split = "left", win = self.win_b })
    end
    local total = api.nvim_win_get_width(self.win_a) + api.nvim_win_get_width(self.win_b)
    api.nvim_win_set_width(self.win_a, math.floor(total / 2))
  elseif valid_win(self.win_a) then
    self:reset_main_win(self.win_a)
    pcall(api.nvim_win_close, self.win_a, true)
    self.win_a = nil
  end
end

function View:winbar(e, side)
  local esc = util.stl_escape
  local function tag(text)
    return "  %#DiffPeekDim#" .. text .. "%*"
  end
  local function live(s)
    return (e.live and e.live[s]) and tag("= working tree") or ""
  end
  local note = self.review and self.review:winbar_note(e) or ""
  local new_file = self:is_plain(e) and tag("new file") or ""
  if side == "a" then
    return ("%%#DiffPeekDim# %s  %%#DiffPeekPath#%s%%*%s"):format(
      esc(self.labels.a),
      esc(e.old_path or e.path),
      live("a")
    )
  elseif side == "b" then
    return ("%%#DiffPeekDim# %s  %%#DiffPeekPath#%s%%*%s%s%s"):format(
      esc(self.labels.b),
      esc(e.path),
      new_file,
      live("b"),
      note
    )
  end
  return ("%%#DiffPeekDim# %s → %s  %%#DiffPeekPath#%s%%*%s%s"):format(
    esc(self.labels.a),
    esc(self.labels.b),
    esc(e.path),
    new_file,
    note
  )
end

---------------------------------------------------------------------------
-- split layout
---------------------------------------------------------------------------

-- `side` "a" is the old side: its lines missing on the new side are removed
-- lines, not added ones (see DiffPeekRemoved).
local function normal_winopts(winbar, side)
  return {
    winhighlight = side == "a" and "DiffAdd:DiffPeekRemoved" or "",
    statuscolumn = vim.go.statuscolumn,
    number = true,
    relativenumber = false,
    signcolumn = vim.go.signcolumn,
    foldcolumn = "0",
    foldtext = vim.go.foldtext,
    winbar = winbar,
  }
end

function View:show_split(e)
  self:ensure_windows(2)
  local a, b = self:source_buf(e, "a"), self:source_buf(e, "b")
  win_cmd(self.win_a, "diffoff")
  win_cmd(self.win_b, "diffoff")
  api.nvim_win_set_buf(self.win_a, a)
  api.nvim_win_set_buf(self.win_b, b)
  for side, win in pairs({ a = self.win_a, b = self.win_b }) do
    win_cmd(win, "diffthis")
    set_wo(win, normal_winopts(self:winbar(e, side), side))
  end
  self:attach(a)
  self:attach(b)
end

--- Entirely new file in the split layout: just the file, in one column.
function View:show_plain(e)
  self:ensure_windows(1)
  local buf = self:source_buf(e, "b")
  win_cmd(self.win_b, "diffoff")
  api.nvim_win_set_buf(self.win_b, buf)
  local opts = normal_winopts(self:winbar(e, "b"))
  opts.scrollbind, opts.cursorbind = false, false
  opts.foldmethod, opts.wrap = vim.go.foldmethod, vim.go.wrap
  set_wo(self.win_b, opts)
  self:attach(buf)
end

---------------------------------------------------------------------------
-- inline layout
---------------------------------------------------------------------------

function View:show_inline(e)
  self:ensure_windows(1)
  local a_lines, b_lines = self:lines_for(e, "a"), self:lines_for(e, "b")
  local rows, hunk_rows, old_row, new_row = diff.unified(a_lines, b_lines, self:hunks(e))
  local plain = self:is_plain(e)

  local buf, fresh = self:scratch("u:" .. e.path, "inline/" .. e.path)
  local texts = {}
  for i, row in ipairs(rows) do
    texts[i] = row.text
  end
  fill(buf, texts)
  if fresh then
    start_syntax(buf, e.path)
  end
  inline_state[buf] = {
    rows = rows,
    hunk_rows = hunk_rows,
    old_row = old_row,
    new_row = new_row,
    numw = math.max(#tostring(math.max(#a_lines, #b_lines)), 2),
    plain = plain,
  }

  api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  for i, row in ipairs(plain and {} or rows) do
    if row.kind ~= " " then
      local add = row.kind == "+"
      api.nvim_buf_set_extmark(buf, ns, i - 1, 0, {
        line_hl_group = add and "DiffPeekAdd" or "DiffPeekDelete",
        priority = 90,
      })
      if row.span and row.span[2] > row.span[1] then
        api.nvim_buf_set_extmark(buf, ns, i - 1, row.span[1], {
          end_col = row.span[2],
          hl_group = add and "DiffPeekAddText" or "DiffPeekDeleteText",
          priority = 190,
        })
      end
    end
  end

  win_cmd(self.win_b, "diffoff")
  api.nvim_win_set_buf(self.win_b, buf)
  set_wo(self.win_b, {
    statuscolumn = "%!v:lua.require'diffpeek.view'.statuscolumn()",
    number = false,
    relativenumber = false,
    signcolumn = self.review and "yes:1" or "no",
    foldmethod = "manual",
    foldenable = true,
    foldcolumn = "0",
    foldtext = "v:lua.require'diffpeek.view'.foldtext()",
    fillchars = fillchars_with("fold", " "),
    wrap = false,
    scrollbind = false,
    cursorbind = false,
    winbar = self:winbar(e),
  })

  -- fold the unchanged regions far from any hunk
  local ctx = config.options.context
  api.nvim_win_call(self.win_b, function()
    vim.cmd("silent! normal! zE")
    if #hunk_rows == 0 or plain then
      return
    end
    local prev_end = 0
    local function fold(first, last)
      if last - first >= 3 then
        vim.cmd(("%d,%dfold"):format(first, last))
      end
    end
    for _, hr in ipairs(hunk_rows) do
      fold(prev_end == 0 and 1 or prev_end + ctx + 1, hr[1] - ctx - 1)
      prev_end = hr[2]
    end
    fold(prev_end + ctx + 1, #rows)
  end)
  self:attach(buf)
end

--- A message in place of the diff (binary files, empty list).
function View:show_message(key, text, winbar)
  self:ensure_windows(1)
  local buf = self:scratch("msg:" .. key, "msg/" .. key)
  fill(buf, { "", "  " .. text })
  inline_state[buf] = nil
  win_cmd(self.win_b, "diffoff")
  api.nvim_win_set_buf(self.win_b, buf)
  set_wo(self.win_b, {
    statuscolumn = "",
    number = false,
    relativenumber = false,
    signcolumn = "no",
    scrollbind = false,
    cursorbind = false,
    winbar = winbar or "",
  })
  self:attach(buf)
end

---------------------------------------------------------------------------
-- navigation
---------------------------------------------------------------------------

--- Shows entry `idx`.
---@param opts? { side?: string, line?: integer, hunk?: string, focus?: boolean }
function View:show(idx, opts)
  opts = opts or {}
  if #self.files == 0 then
    self.idx = 0
    self:show_message("empty", "No differences.")
    self:render_files()
    api.nvim_set_current_win(self.win_b)
    return
  end
  idx = math.max(1, math.min(idx, #self.files))
  local e = self.files[idx]
  self.idx = idx
  -- the file shown is never inside a collapsed directory
  for dir in pairs(self.collapsed) do
    if vim.startswith(e.path, dir .. "/") then
      self.collapsed[dir] = nil
    end
  end
  if e.binary == nil and e.b.kind == "file" and e.status == "?" then
    e.binary = is_binary_file(e.b.path)
  end

  -- the current window may disappear when the layout changes
  local was_main = api.nvim_get_current_win() == self.win_a or api.nvim_get_current_win() == self.win_b
  if e.binary then
    self:show_message("bin:" .. e.path, "Binary file: no preview.", self:winbar(e))
  elseif self.layout ~= "split" then
    self:show_inline(e)
  elseif self:is_plain(e) then
    self:show_plain(e)
  else
    self:show_split(e)
  end
  self:render_files()
  if self.review then
    self.review:decorate(self, e)
  end

  local target
  if opts.line then
    target = self:goto_line(opts.side or "new", opts.line)
  else
    target = self:goto_hunk(opts.hunk or "first")
  end
  if opts.focus ~= false or was_main then
    api.nvim_set_current_win(valid_win(target) and target or self.win_b)
  end
end

function View:inline()
  if self.layout ~= "inline" or not valid_win(self.win_b) then
    return nil
  end
  return inline_state[api.nvim_win_get_buf(self.win_b)]
end

--- Cursor position as side + line number of the file.
function View:cursor_pos(lnum)
  local e = self:entry()
  if not e or e.binary or not valid_win(self.win_b) then
    return nil
  end
  local win = api.nvim_get_current_win()
  if win ~= self.win_a and win ~= self.win_b then
    win = self.win_b
  end
  lnum = lnum or api.nvim_win_get_cursor(win)[1]
  if self.layout == "inline" then
    local st = self:inline()
    local row = st and st.rows[lnum]
    if not row then
      return nil
    end
    return row.kind == "-" and { side = "old", line = row.old } or { side = "new", line = row.new }
  end
  return { side = win == self.win_a and "old" or "new", line = lnum }
end

--- Moves the cursor to a line of the file; returns the window involved.
function View:goto_line(side, line)
  local e = self:entry()
  if not e or e.binary or not valid_win(self.win_b) then
    return self.win_b
  end
  if self.layout == "inline" then
    local st = self:inline()
    if st then
      local row = (side == "old" and st.old_row[line]) or st.new_row[line] or st.old_row[line] or 1
      set_cursor(self.win_b, row)
    end
    return self.win_b
  end
  if not valid_win(self.win_a) then
    -- single column (new file shown as a plain file)
    if side ~= "old" then
      set_cursor(self.win_b, line)
    end
    return self.win_b
  end
  local other = diff.counterpart(self:hunks(e), side, line)
  if side == "old" then
    set_cursor(self.win_b, other)
    set_cursor(self.win_a, line)
    return self.win_a
  end
  set_cursor(self.win_a, other)
  set_cursor(self.win_b, line)
  return self.win_b
end

-- Lines the hunks land on in window `win` + the current line.
function View:hunk_targets(win)
  local e = self:entry()
  if not e or e.binary then
    return {}, 1
  end
  local cur = api.nvim_win_get_cursor(win)[1]
  local targets = {}
  if self.layout == "inline" then
    local st = self:inline()
    for _, hr in ipairs(st and st.hunk_rows or {}) do
      targets[#targets + 1] = hr[1]
    end
    return targets, cur
  end
  local side = win == self.win_a and "old" or "new"
  local count = api.nvim_buf_line_count(api.nvim_win_get_buf(win))
  for _, h in ipairs(self:hunks(e)) do
    targets[#targets + 1] = diff.hunk_target(h, side, count)
  end
  return targets, cur
end

function View:main_win()
  local win = api.nvim_get_current_win()
  if win == self.win_a and valid_win(self.win_a) then
    return win
  end
  return self.win_b
end

function View:land(win, line)
  if self.layout == "inline" then
    set_cursor(win, line)
  else
    self:goto_line(win == self.win_a and "old" or "new", line)
  end
end

--- Goes to the first/last hunk of the current file.
function View:goto_hunk(which)
  local win = self:main_win()
  if not valid_win(win) then
    return nil
  end
  local targets = self:hunk_targets(win)
  local line = which == "last" and targets[#targets] or targets[1]
  if line then
    self:land(win, line)
  end
  return win
end

-- Tree order: at each level directories come before files, then by name.
local function tree_less(pa, pb)
  local a, b = vim.split(pa, "/", { plain = true }), vim.split(pb, "/", { plain = true })
  for i = 1, math.min(#a, #b) do
    local dir_a, dir_b = i < #a, i < #b
    if dir_a ~= dir_b then
      return dir_a
    end
    if a[i] ~= b[i] then
      return a[i] < b[i]
    end
  end
  return #a < #b
end

--- Entry indexes in the order of the file list (and of navigation).
function View:order()
  local order = {}
  for i = 1, #self.files do
    order[i] = i
  end
  if self.tree then
    table.sort(order, function(i, j)
      return tree_less(self.files[i].path, self.files[j].path)
    end)
  end
  return order
end

--- First entry that is not hidden.
function View:first_visible()
  local order = self:order()
  for _, i in ipairs(order) do
    if not self.files[i].hidden then
      return i
    end
  end
  return order[1] or 1
end

--- Next entry from `from` in direction `dir` accepted by `skip` (default:
--- not hidden), in the order of the file list. nil when there is no other one.
function View:step_index(from, dir, skip)
  local order = self:order()
  local n, at = #order, 1
  for k, idx in ipairs(order) do
    if idx == from then
      at = k
      break
    end
  end
  for k = 1, n - 1 do
    local idx = order[(at - 1 + dir * k) % n + 1]
    local e = self.files[idx]
    if not (skip and skip(e) or (not skip and e.hidden)) then
      return idx
    end
  end
end

--- Next/previous hunk; at the end of a file it runs on into the next one.
function View:jump_hunk(dir)
  if #self.files == 0 then
    return
  end
  local win = self:main_win()
  local targets, cur = self:hunk_targets(win)
  local line
  if dir > 0 then
    for _, t in ipairs(targets) do
      if t > cur then
        line = t
        break
      end
    end
  else
    for i = #targets, 1, -1 do
      if targets[i] < cur then
        line = targets[i]
        break
      end
    end
  end
  if line then
    api.nvim_set_current_win(win)
    return self:land(win, line)
  end
  local idx = self:step_index(self.idx, dir)
  if not idx then
    return util.notify(dir > 0 and "Last hunk" or "First hunk")
  end
  self:show(idx, { hunk = dir > 0 and "first" or "last" })
end

function View:jump_file(dir)
  local idx = self:step_index(self.idx, dir)
  if idx then
    self:show(idx)
  end
end

function View:set_layout(layout)
  if layout ~= "split" and layout ~= "inline" then
    return util.err("Unknown layout: " .. tostring(layout))
  end
  local pos = self:cursor_pos()
  self.layout = layout
  if self.idx > 0 then
    self:show(self.idx, pos and { side = pos.side, line = pos.line } or nil)
  end
end

--- Replaces the file list (the history does it for every commit).
--- Returns the revision buffers no longer needed, to delete after `show`.
function View:set_content(content)
  local stale = {}
  for key, buf in pairs(self.bufs) do
    if key:match("^[ab]:") then
      stale[#stale + 1] = buf
      self.bufs[key] = nil
    end
  end
  self.files, self.labels = content.files, content.labels
  self.title, self.subtitle = content.title, content.subtitle
  self.idx = 0
  return stale
end

--- Index of the entry matching a path (new or old).
function View:find(path, old_path)
  for i, e in ipairs(self.files) do
    if e.path == path then
      return i
    end
  end
  for i, e in ipairs(self.files) do
    if e.old_path and (e.old_path == path or e.old_path == old_path) then
      return i
    end
    if old_path and e.path == old_path then
      return i
    end
  end
end

function View:refresh()
  local pos = self:cursor_pos()
  local current = self:entry()
  if self.reload then
    local files, err = self.reload()
    if not files then
      return util.err("Refresh failed: " .. tostring(err))
    end
    self.files = files
  end
  for _, e in ipairs(self.files) do
    e.lines, e.hunks, e.hunk_cache, e.live = nil, nil, nil, nil
  end
  local idx = current and self:find(current.path) or self.idx
  self:show(math.max(idx or 1, 1), pos and { side = pos.side, line = pos.line } or nil)
  if self.review then
    self.review:reload()
  end
end

--- Opens the working tree file at the cursor line.
function View:open_file()
  local e = self:entry()
  if not e then
    return
  end
  local path = e.b.kind == "file" and e.b.path or (self.root and self.root .. "/" .. e.path)
  if not path or not vim.uv.fs_stat(path) then
    return util.warn("The file does not exist in the working tree: " .. e.path)
  end
  local pos = self:cursor_pos()
  local line = 1
  if pos then
    line = pos.side == "new" and pos.line or diff.counterpart(self:hunks(e), "old", pos.line)
  end
  if api.nvim_tabpage_is_valid(self.prev_tab) then
    api.nvim_set_current_tabpage(self.prev_tab)
  else
    vim.cmd("tabnew")
  end
  vim.cmd("edit " .. vim.fn.fnameescape(path))
  pcall(api.nvim_win_set_cursor, 0, { line, 0 })
  vim.cmd("normal! zvzz")
end

---------------------------------------------------------------------------
-- file list
---------------------------------------------------------------------------

function View:open_files_panel()
  local buf, fresh = self:scratch("files", "files")
  self.files_buf = buf
  -- the review keeps its timeline under the list, in the same column
  local below = self.review and self.review:timeline_win()
  local placement = { split = "left", win = -1, width = config.options.files.width }
  if valid_win(below) then
    placement = { split = "above", win = below, height = math.floor(api.nvim_win_get_height(below) / 2) }
  end
  self.files_win = api.nvim_open_win(buf, false, placement)
  panel_winopts(self.files_win, false)
  if fresh then
    vim.bo[buf].filetype = "diffpeek-files"
    self:attach(buf, { panel = "files" })
    self:map_panel(buf, "open", function()
      local row = api.nvim_win_get_cursor(0)[1]
      if self.dir_rows[row] then
        return self:toggle_dir(self.dir_rows[row])
      end
      local idx = self.file_rows[row]
      if idx then
        self:show(idx)
      end
    end, "Open the file / expand the directory")
    self:map_panel(buf, "fold", function()
      local row = api.nvim_win_get_cursor(0)[1]
      local dir = self.dir_rows[row]
      if not dir and self.file_rows[row] then
        -- on a file: its directory
        dir = vim.fs.dirname(self.files[self.file_rows[row]].path)
      end
      if dir and dir ~= "." then
        self:toggle_dir(dir)
      end
    end, "Expand / collapse the directory")
  end
end

function View:toggle_files_panel()
  if valid_win(self.files_win) then
    api.nvim_win_close(self.files_win, true)
    self.files_win = nil
    return
  end
  self:open_files_panel()
  self:render_files()
end

--- File list as a directory tree or as a flat list.
function View:toggle_tree()
  self.tree = not self.tree
  self:render_files()
end

--- Collapses / expands a directory of the tree (`dir` may also be a file's
--- directory inside a merged row such as "lua/diffpeek": the row is the key).
function View:toggle_dir(dir)
  if not self.tree then
    return
  end
  local key
  for _, d in pairs(self.dir_rows) do
    if d == dir or vim.startswith(dir, d .. "/") then
      -- the innermost row holding it
      if not key or #d > #key then
        key = d
      end
    end
  end
  key = key or dir
  self.collapsed[key] = not self.collapsed[key] or nil
  self:render_files()
  for row, d in pairs(self.dir_rows) do
    if d == key and valid_win(self.files_win) then
      pcall(api.nvim_win_set_cursor, self.files_win, { row, 0 })
    end
  end
end

-- Directory tree of the entries `idxs` (in tree order): { name, path, dirs, files }.
local function build_tree(files, idxs)
  local root = { path = "", dirs = {}, files = {}, by_name = {} }
  for _, idx in ipairs(idxs) do
    local parts = vim.split(files[idx].path, "/", { plain = true })
    local node = root
    for i = 1, #parts - 1 do
      local child = node.by_name[parts[i]]
      if not child then
        child = {
          name = parts[i],
          path = node.path == "" and parts[i] or (node.path .. "/" .. parts[i]),
          dirs = {},
          files = {},
          by_name = {},
        }
        node.by_name[parts[i]] = child
        node.dirs[#node.dirs + 1] = child
      end
      node = child
    end
    node.files[#node.files + 1] = idx
  end
  return root
end

local function count_files(node)
  local n = #node.files
  for _, d in ipairs(node.dirs) do
    n = n + count_files(d)
  end
  return n
end

function View:render_files()
  local buf = self.files_buf
  if not valid_buf(buf) then
    return
  end
  local added, deleted, viewed = 0, 0, 0
  for _, e in ipairs(self.files) do
    added, deleted = added + (e.added or 0), deleted + (e.deleted or 0)
    viewed = viewed + (e.viewed and 1 or 0)
  end
  local lines = { " " .. self.title }
  if self.subtitle then
    lines[#lines + 1] = " " .. self.subtitle
  end
  local summary_row = #lines
  local summary = (" %s  +%d −%d"):format(util.plural(#self.files, "file"), added, deleted)
  if viewed > 0 then
    summary = summary .. ("  %s%d"):format(MARK.viewed, viewed)
  end
  lines[#lines + 1] = summary
  lines[#lines + 1] = ""

  -- viewed files are left out, except the one on screen
  local shown, hidden = {}, 0
  for _, i in ipairs(self:order()) do
    if self.files[i].hidden and i ~= self.idx then
      hidden = hidden + 1
    else
      shown[#shown + 1] = i
    end
  end

  local marks, dirs = {}, {}
  self.file_rows, self.idx_rows, self.dir_rows = {}, {}, {}
  local function add_file(i, indent)
    local e = self.files[i]
    local mark = e.viewed and MARK.viewed or (e.changed_since_viewed and MARK.changed or " ")
    local name = vim.fs.basename(e.path)
    local dir = vim.fs.dirname(e.path)
    dir = (dir == "." or dir == nil) and "" or dir .. "/"
    -- flat list: the directory follows the name
    local rest = indent and "" or dir
    if e.old_path and e.old_path ~= e.path then
      local moved = vim.fs.dirname(e.old_path) ~= vim.fs.dirname(e.path)
      local old = (indent and moved) and e.old_path or vim.fs.basename(e.old_path)
      rest = (rest ~= "" and (rest .. " ") or "") .. "← " .. old
    end
    indent = indent or ""
    lines[#lines + 1] = ("%s%s %s%s %s"):format(mark, e.status, indent, name, rest):gsub("%s+$", "")
    self.file_rows[#lines], self.idx_rows[i] = i, #lines
    marks[#marks + 1] = { row = #lines - 1, idx = i, e = e, mark = #mark, name_end = #mark + 2 + #indent + #name }
  end

  if self.tree then
    local function walk(node, depth)
      local indent = string.rep("  ", depth)
      for _, d in ipairs(node.dirs) do
        -- a chain of directories holding nothing else is a single row
        local name, cur = d.name, d
        while #cur.files == 0 and #cur.dirs == 1 do
          cur = cur.dirs[1]
          name = name .. "/" .. cur.name
        end
        local folded = self.collapsed[cur.path]
        local head = ("   %s%s "):format(indent, folded and "▸" or "▾")
        lines[#lines + 1] = head .. name .. "/"
        self.dir_rows[#lines] = cur.path
        dirs[#dirs + 1] = { row = #lines - 1, icon = #head, count = folded and count_files(cur) or nil }
        if not folded then
          walk(cur, depth + 1)
        end
      end
      for _, i in ipairs(node.files) do
        add_file(i, indent)
      end
    end
    walk(build_tree(self.files, shown), 0)
  else
    for _, i in ipairs(shown) do
      add_file(i)
    end
  end

  local footer_row
  if hidden > 0 then
    lines[#lines + 1] = ""
    lines[#lines + 1] = (" %s %s hidden  %s"):format(
      MARK.viewed,
      util.plural(hidden, "viewed file"),
      config.lhs("action", "toggle_viewed")[1] or ""
    )
    footer_row = #lines - 1
  end
  fill(buf, lines)

  api.nvim_buf_clear_namespace(buf, ns, 0, -1)
  api.nvim_buf_set_extmark(buf, ns, 0, 0, { end_col = #lines[1], hl_group = "DiffPeekTitle" })
  for row = 1, summary_row do
    api.nvim_buf_set_extmark(buf, ns, row, 0, { end_col = #lines[row + 1], hl_group = "DiffPeekDim" })
  end
  if footer_row then
    api.nvim_buf_set_extmark(buf, ns, footer_row, 0, { end_col = #lines[footer_row + 1], hl_group = "DiffPeekDim" })
  end
  for _, d in ipairs(dirs) do
    api.nvim_buf_set_extmark(buf, ns, d.row, 0, { end_col = d.icon, hl_group = "DiffPeekDim" })
    api.nvim_buf_set_extmark(buf, ns, d.row, d.icon, {
      end_col = #lines[d.row + 1],
      hl_group = "DiffPeekPath",
      virt_text = d.count and { { (" %d"):format(d.count), "DiffPeekDim" }, { " ", "Normal" } } or nil,
      virt_text_pos = "right_align",
    })
  end
  for _, m in ipairs(marks) do
    local e = m.e
    local virt = {}
    if self.review then
      vim.list_extend(virt, self.review:file_badge(m.idx))
    end
    if e.binary then
      virt[#virt + 1] = { " bin", "DiffPeekDim" }
    else
      if (e.added or 0) > 0 then
        virt[#virt + 1] = { " +" .. e.added, "DiffPeekAddSign" }
      end
      if (e.deleted or 0) > 0 then
        virt[#virt + 1] = { " −" .. e.deleted, "DiffPeekDeleteSign" }
      end
    end
    virt[#virt + 1] = { " ", "Normal" }
    api.nvim_buf_set_extmark(buf, ns, m.row, 0, {
      end_col = m.mark,
      hl_group = e.viewed and "DiffPeekThreadResolved" or "DiffPeekWarn",
    })
    api.nvim_buf_set_extmark(buf, ns, m.row, m.mark, {
      end_col = m.mark + 1,
      hl_group = STATUS_HL[e.status] or "DiffPeekStatusM",
      virt_text = virt,
      virt_text_pos = "right_align",
      line_hl_group = m.idx == self.idx and "DiffPeekCurrent" or nil,
    })
    -- a viewed file is dimmed as a whole, otherwise only what follows the name
    local dim_from = e.viewed and m.mark + 1 or m.name_end
    if dim_from < #lines[m.row + 1] then
      api.nvim_buf_set_extmark(buf, ns, m.row, dim_from, {
        end_col = #lines[m.row + 1],
        hl_group = "DiffPeekDim",
      })
    end
  end
  if valid_win(self.files_win) and self.idx_rows[self.idx] then
    pcall(api.nvim_win_set_cursor, self.files_win, { self.idx_rows[self.idx], 0 })
  end
end

---------------------------------------------------------------------------
-- help
---------------------------------------------------------------------------

-- Pages of the key guide, in the order of its tabs.
local HELP_PAGES = { "Keys", "Panels", "Symbols", "Commands" }
M.help_pages = HELP_PAGES

-- The guide on screen (one at a time): { view, win, buf, page }.
local help_state

--- The key guide, built from the keys actually in use: the configured groups
--- plus the global mappings that run a :DiffPeek command. Returns the lines of
--- page `page` (nil: every page, one after the other), the title rows and the
--- colored symbols.
---@param page? string
function View:help_lines(page)
  local keymaps = config.options.keymaps
  local entries = {} -- { title = string } | { keys, desc }
  local current -- page the entries being added belong to
  local function start(name)
    current = name
  end
  -- `sub` (the group prefix, a note) follows the name, dimmed
  local function title(text, sub)
    entries[#entries + 1] = { title = text, sub = sub, page = current }
  end
  local function row(keys, desc)
    keys = vim.trim(keys)
    if keys ~= "" then
      entries[#entries + 1] = { keys, desc, page = current }
    end
  end
  local function key(kind, name)
    return table.concat(config.lhs(kind, name), " ")
  end
  local function pair(name)
    return key("next", name) .. "  " .. key("prev", name)
  end
  local function direct(name)
    return table.concat(config.keys(keymaps.direct[name]), " ")
  end
  local function panel(name)
    return table.concat(config.keys(keymaps.panel[name]), " ")
  end

  -- nvim_get_keymap has the leader already expanded: show it as <leader>
  local leader = vim.g.mapleader or "\\"
  local function show(lhs)
    if leader ~= "" and vim.startswith(lhs, leader) then
      return "<leader>" .. vim.fn.keytrans(lhs:sub(#leader + 1))
    end
    return vim.fn.keytrans(lhs)
  end
  local globals = {}
  for _, map in ipairs(api.nvim_get_keymap("n")) do
    if type(map.rhs) == "string" and map.rhs:find("DiffPeek", 1, true) then
      globals[#globals + 1] = { show(map.lhs), map.desc or map.rhs }
    end
  end
  start("Keys")
  if #globals > 0 then
    table.sort(globals, function(a, b)
      return a[1]:lower() .. a[1] < b[1]:lower() .. b[1]
    end)
    title("Open", "anywhere")
    for _, g in ipairs(globals) do
      row(g[1], g[2])
    end
  end

  title("Move", ("%s… next · %s… previous"):format(config.group("next"), config.group("prev")))
  row(pair("hunk"), "hunk (runs on into the next file)")
  row(direct("next_hunk") .. "  " .. direct("prev_hunk"), "hunk, same thing")
  row(pair("file"), "file")
  if self.review then
    row(pair("thread"), "discussion")
  end
  if self.history then
    row(pair("commit"), "commit: older / newer")
  end

  title("View", config.group("view") .. "…")
  row(key("view", "layout"), "split ↔ inline")
  row(key("view", "files"), "show / hide the file list")
  row(key("view", "tree"), "file list: directory tree ↔ flat list")
  if self.review then
    row(key("view", "comments"), "show / hide the comments")
    row(key("view", "timeline"), "show / hide the timeline (under the file list)")
    row(key("view", "all_changes"), "back to all the changes, after picking a point of the timeline")
  end
  if self.history then
    row(key("view", "history"), "show / hide the commit list")
  end
  row(key("view", "open_file"), "open the working tree file at this line")
  if self.review then
    row(key("view", "description"), ("show / hide the %s description"):format(self.review.forge.noun))
    row(key("view", "browse"), ("open the %s / discussion in the browser"):format(self.review.forge.noun))
  end
  row(key("view", "refresh"), "refresh")
  row(key("view", "close") .. "  " .. direct("close"), "close")
  row(key("view", "help"), "this guide")

  if self.review then
    title("Review", config.group("action") .. "…")
    row(key("action", "comment"), "comment on the line / selection (general comment from the panel)")
    row(key("action", "reply"), "reply to the discussion")
    row(key("action", "comment_now") .. "  " .. key("action", "reply_now"), "same, but send right away")
    row(key("action", "thread"), "show the discussion on this line")
    row(key("action", "edit"), "edit your draft or published comment")
    row(key("action", "delete"), "delete your draft or published comment")
    row(key("action", "publish_draft"), "publish this draft only")
    row(key("action", "resolve"), "resolve / reopen the discussion")
    row(key("action", "submit"), "start the review / submit every draft")
    row(key("action", "reply_all"), "answer every open discussion, one after the other")
    row(key("action", "viewed"), "mark the file as viewed and go to the next one")
    row(key("action", "toggle_viewed"), "show / hide the viewed files")
  end

  start("Panels")
  if self.review then
    title("Comments panel")
    row(panel("fold"), "expand / collapse the discussion")
    row(panel("open"), "jump to the comment in the code")

    title("Timeline")
    row(panel("open"), "show the changes from this point on")
    row("V… <CR>", "only the changes of the selected part (one row: that push or commit alone)")
    row(panel("yank"), "copy the commit SHA")
  end
  title("File list")
  row(panel("open"), "open the file / expand the directory")
  row(panel("fold"), "expand / collapse the directory (tree)")
  if self.history then
    title("Commit list")
    row(panel("open"), "open the commit")
    row(panel("yank"), "copy the commit SHA")
  end

  start("Commands")
  title("Commands")
  row(":DiffPeek", "[rev | a..b | a...b | a b] [-- path…]")
  row(":DiffPeekFiles", "[a] b")
  row(":DiffPeekBranches", "")
  row(":DiffPeekHistory", "[file]   (with a range: only those lines)")
  row(":DiffPeekReview", "[merge request / pull request number]")

  -- what the symbols on screen mean, drawn in their own colors
  local function sym(symbol, desc, hl)
    entries[#entries + 1] = { symbol, desc, hl = hl, page = current }
  end
  start("Symbols")
  title("File list")
  sym("M A D R", "modified · added · deleted · renamed  (C copied, ? untracked)")
  sym("← name", "renamed from that file")
  sym("+3 −1", "lines added / removed")
  sym("bin", "binary file", "DiffPeekDim")
  sym("▾ ▸", "directory open / closed, with how many files it holds (tree)", "DiffPeekPath")
  if self.review then
    local icon = require("diffpeek.review").ICON
    sym(MARK.viewed, "viewed by you (hidden from the list until it changes)", "DiffPeekThreadResolved")
    sym(MARK.changed, "viewed, but changed since", "DiffPeekWarn")
    sym(icon.open .. "2", "open discussions in the file", "DiffPeekThreadOpen")
    sym(icon.draft .. "1", "your drafts in the file", "DiffPeekDraft")

    title("Comments", "also the signs on the commented lines")
    sym(icon.open, "open discussion", "DiffPeekThreadOpen")
    sym(icon.resolved, "resolved discussion", "DiffPeekThreadResolved")
    sym(icon.note, "comment that cannot be resolved", "DiffPeekDim")
    sym(icon.draft, "your draft, not sent until the review is submitted", "DiffPeekDraft")
    sym("(3)", "notes in a collapsed discussion")
    sym("outdated", "its line changed after the comment", "DiffPeekWarn")
    sym("changed", "the changes on screen come close to its line (from a point of the timeline)", "DiffPeekStatusM")
    sym("▶", "only the changes since a point of the timeline are on screen", "DiffPeekDraft")
    sym("⚠", "the local branch differs from the remote, or new commits could not be fetched", "DiffPeekWarn")

    local tl = require("diffpeek.timeline").ICON
    title("Timeline")
    sym(tl.opened, ("the %s was opened"):format(self.review.forge.noun))
    if self.review.forge.kind == "gitlab" then
      sym(tl.push, "a push: v1, v2… are GitLab's versions of the diff", "DiffPeekHash")
    else
      sym(tl.push, "a commit (GitHub keeps no versions of the diff)", "DiffPeekHash")
    end
    sym(tl.rebase, "a push that rebased or force-pushed", "DiffPeekHash")
    sym(tl.commit, "a commit of the push above", "DiffPeekHash")
    sym(tl.comment, "a new discussion", "DiffPeekThreadOpen")
    sym(tl.reply, "a reply")
    sym(tl.activity, "other activity: description or title edits, approvals…", "DiffPeekDim")
    sym(tl.draft, "your draft, not sent yet", "DiffPeekDraft")
    sym("dimmed", "outside the changes on screen", "DiffPeekDim")
    sym("highlighted", "where they start (and end, for a selected part)", "DiffPeekCurrent")
  end
  title("Diff")
  sym("= working tree", "this side is your real file: language servers and editing work", "DiffPeekDim")
  sym("new file", "a file that is entirely new, shown alone instead of as a diff", "DiffPeekDim")
  sym("+ −", "added / removed line (inline layout)")
  sym("⋯", "unchanged lines folded away (inline layout)")

  -- one key column for every page, as wide as the longest key: pages
  -- switched in place do not jump around
  local width = 0
  for _, entry in ipairs(entries) do
    if not entry.title then
      width = math.max(width, vim.fn.strdisplaywidth(entry[1]))
    end
  end
  if page then
    entries = vim.tbl_filter(function(entry)
      return entry.page == page
    end, entries)
  end
  local lines, titles, colors = {}, {}, {}
  for _, entry in ipairs(entries) do
    if entry.title then
      if #lines > 0 then
        lines[#lines + 1] = ""
      end
      lines[#lines + 1] = entry.title .. (entry.sub and ("  " .. entry.sub) or "")
      titles[#lines] = #entry.title
    else
      local pad = string.rep(" ", width - vim.fn.strdisplaywidth(entry[1]))
      lines[#lines + 1] = (("    %s%s   %s"):format(entry[1], pad, entry[2]):gsub("%s+$", ""))
      if entry.hl then
        colors[#lines] = { 4, 4 + #entry[1], entry.hl }
      end
    end
  end
  return lines, titles, colors
end

-- Tab bar of the guide: every page, the current one highlighted; a click
-- on a tab opens it.
local function help_tabs(current)
  local parts = {}
  for i, name in ipairs(HELP_PAGES) do
    local hl = name == current and "DiffPeekTabSel" or "DiffPeekTab"
    parts[#parts + 1] = ("%%%d@v:lua.require'diffpeek.view'.help_click@%%#%s# %d %s %%X"):format(i, hl, i, name)
  end
  return table.concat(parts, "%#DiffPeekTabFill# ") .. "%#DiffPeekTabFill#"
end

--- Shows page `page` of the guide on screen.
function M.help_page(page)
  local st = help_state
  if not (st and valid_win(st.win) and valid_buf(st.buf)) then
    return
  end
  st.page, st.view.help_page = page, page
  local lines, titles, colors = st.view:help_lines(page)
  vim.bo[st.buf].modifiable = true
  api.nvim_buf_set_lines(st.buf, 0, -1, false, lines)
  vim.bo[st.buf].modifiable = false
  api.nvim_buf_clear_namespace(st.buf, ns, 0, -1)
  for row, name_end in pairs(titles) do
    api.nvim_buf_set_extmark(st.buf, ns, row - 1, 0, { end_col = name_end, hl_group = "DiffPeekTitle" })
    if name_end < #lines[row] then
      api.nvim_buf_set_extmark(st.buf, ns, row - 1, name_end, { end_col = #lines[row], hl_group = "DiffPeekDim" })
    end
  end
  for row, c in pairs(colors) do
    api.nvim_buf_set_extmark(st.buf, ns, row - 1, c[1], { end_col = c[2], hl_group = c[3] })
  end
  vim.wo[st.win].winbar = help_tabs(page)
  api.nvim_win_set_cursor(st.win, { 1, 0 })
end

--- Click on a tab of the guide (see 'statusline', %@).
function M.help_click(index)
  if HELP_PAGES[index] then
    M.help_page(HELP_PAGES[index])
  end
end

--- The key guide in a float, one page per tab; it opens on the page shown
--- last.
function View:help()
  -- as large as the largest page, so that switching does not resize it
  local width, height = 0, 0
  for _, name in ipairs(HELP_PAGES) do
    local lines = self:help_lines(name)
    height = math.max(height, #lines)
    for _, l in ipairs(lines) do
      width = math.max(width, vim.fn.strdisplaywidth(l))
    end
  end
  local tabs = 0
  for _, name in ipairs(HELP_PAGES) do
    tabs = tabs + #name + 5
  end
  width = math.min(math.max(width, tabs) + 2, vim.o.columns - 4)
  -- the tab bar takes a row too
  height = math.max(math.min(height + 1, vim.o.lines - 4), 2)
  local buf = api.nvim_create_buf(false, true)
  vim.bo[buf].bufhidden = "wipe"
  local win = api.nvim_open_win(buf, true, {
    relative = "editor",
    width = width,
    height = height,
    row = math.max(math.floor((vim.o.lines - height) / 2) - 1, 0),
    col = math.max(math.floor((vim.o.columns - width) / 2), 0),
    style = "minimal",
    border = "rounded",
    title = " diffpeek ",
    title_pos = "center",
    footer = " <Tab> next page · 1-4 page · q close ",
    footer_pos = "right",
  })
  help_state = { view = self, win = win, buf = buf }
  M.help_page(self.help_page or HELP_PAGES[1])

  local function map(lhs, fn)
    vim.keymap.set("n", lhs, fn, { buffer = buf, nowait = true })
  end
  local function step(dir)
    local at = 1
    for i, name in ipairs(HELP_PAGES) do
      if name == help_state.page then
        at = i
      end
    end
    M.help_page(HELP_PAGES[(at - 1 + dir) % #HELP_PAGES + 1])
  end
  map("<Tab>", function()
    step(1)
  end)
  map("<S-Tab>", function()
    step(-1)
  end)
  for i, name in ipairs(HELP_PAGES) do
    map(tostring(i), function()
      M.help_page(name)
    end)
  end
  for _, lhs in ipairs(vim.list_extend({ "q", "<Esc>" }, config.lhs("view", "help"))) do
    map(lhs, function()
      pcall(api.nvim_win_close, win, true)
    end)
  end
end

---------------------------------------------------------------------------
-- closing
---------------------------------------------------------------------------

function View:close()
  if self.closed then
    return
  end
  self:reset_main_win(self.win_a)
  self:reset_main_win(self.win_b)
  if api.nvim_tabpage_is_valid(self.tab) then
    if #api.nvim_list_tabpages() == 1 then
      vim.cmd("tabnew")
    end
    pcall(vim.cmd, "tabclose " .. api.nvim_tabpage_get_number(self.tab))
  end
  self:cleanup()
  if api.nvim_tabpage_is_valid(self.prev_tab) then
    api.nvim_set_current_tabpage(self.prev_tab)
  end
end

function View:cleanup()
  if self.closed then
    return
  end
  self.closed = true
  for tab, view in pairs(views) do
    if view == self then
      views[tab] = nil
    end
  end
  pcall(api.nvim_del_augroup_by_id, self.augroup)
  if self.review then
    self.review:on_close()
  end
  self:detach_real_buffers()
  for _, buf in pairs(self.bufs) do
    inline_state[buf] = nil
    if valid_buf(buf) then
      pcall(api.nvim_buf_delete, buf, { force = true })
    end
  end
  -- files loaded only for the diff and never touched: do not leave them around
  for buf in pairs(self.created) do
    if valid_buf(buf) and not vim.bo[buf].modified and not vim.bo[buf].buflisted and #vim.fn.win_findbuf(buf) == 0 then
      pcall(api.nvim_buf_delete, buf, {})
    end
  end
end

return M
