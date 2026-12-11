--- diffpeek: diffs between branches, commits and files, commit history, and
--- GitLab merge request (`glab`) and GitHub pull request (`gh`) reviews.
---
---   :DiffPeek [rev | a..b | a...b | a b] [-- path…]   diff inside the repo
---   :DiffPeekFiles [a] b                              any two files
---   :DiffPeekBranches                                 pick the branches from a list
---   :[range]DiffPeekHistory [file]                    history (repo, file, lines)
---   :DiffPeekReview [iid]                             review a merge request
---   :DiffPeekLayout [split|inline]                    columns or inline

local config = require("diffpeek.config")
local git = require("diffpeek.git")
local util = require("diffpeek.util")

local M = {}

local HIGHLIGHTS = {
  DiffPeekAdd = "DiffAdd",
  DiffPeekDelete = "DiffDelete",
  DiffPeekAddText = "DiffText",
  DiffPeekDeleteText = "DiffText",
  DiffPeekAddSign = "Added",
  DiffPeekDeleteSign = "Removed",
  DiffPeekTitle = "Title",
  DiffPeekDim = "Comment",
  DiffPeekPath = "Directory",
  DiffPeekFile = "Directory",
  DiffPeekCurrent = "Visual",
  DiffPeekStatusM = "Changed",
  DiffPeekStatusA = "Added",
  DiffPeekStatusD = "Removed",
  DiffPeekStatusR = "Changed",
  DiffPeekLine = "Number",
  DiffPeekAuthor = "Function",
  DiffPeekHash = "Identifier",
  DiffPeekThreadOpen = "DiagnosticWarn",
  DiffPeekThreadResolved = "DiagnosticOk",
  DiffPeekDraft = "DiagnosticInfo",
  DiffPeekDraftText = "DiagnosticInfo",
  DiffPeekWarn = "WarningMsg",
  DiffPeekVirt = "Comment",
  DiffPeekTab = "TabLine",
  DiffPeekTabSel = "TabLineSel",
  DiffPeekTabFill = "TabLineFill",
}

local function set_highlights()
  for name, target in pairs(HIGHLIGHTS) do
    vim.api.nvim_set_hl(0, name, { link = target, default = true })
  end
  -- Lines only on the old side of a split diff: Vim's diff mode paints them as
  -- DiffAdd (green); they are removed lines. Only the background of DiffDelete,
  -- so the code keeps its syntax colors (DiffDelete often has a red foreground).
  local del = vim.api.nvim_get_hl(0, { name = "DiffDelete", link = false })
  vim.api.nvim_set_hl(0, "DiffPeekRemoved", { bg = del.bg, ctermbg = del.ctermbg, default = true })
end

---------------------------------------------------------------------------
-- diff inside the repo
---------------------------------------------------------------------------

--- Opens the diff described by `args` (the same arguments as :DiffPeek).
---@param args? string[]
function M.open(args)
  local revs, paths, after = {}, {}, false
  for _, arg in ipairs(args or {}) do
    if arg == "--" then
      after = true
    elseif after then
      local path = vim.fn.expand(arg)
      if path == "" then
        return util.err("No file for `" .. arg .. "`.")
      end
      paths[#paths + 1] = vim.fn.fnamemodify(path, ":p")
    else
      revs[#revs + 1] = arg
    end
  end
  if #revs > 2 then
    return util.err("Too many revisions: use `a..b`, `a...b` or `a b`.")
  end
  local root = git.root(paths[1])
  if not root then
    return util.err("Not inside a git repo.")
  end

  -- left_name → right_name; right_name = nil is the working tree
  local left_name, right_name, three = "HEAD", nil, false
  if #revs == 2 then
    left_name, right_name = revs[1], revs[2]
  elseif #revs == 1 then
    local a, dots, b = revs[1]:match("^(.-)(%.%.%.?)(.-)$")
    if dots then
      left_name, right_name = a ~= "" and a or "HEAD", b ~= "" and b or "HEAD"
      three = dots == "..."
    else
      left_name = revs[1]
    end
  end

  -- names are resolved again on every refresh: HEAD and branches move
  local function resolve()
    local right = right_name and git.rev_parse(root, right_name)
    if right_name and not right then
      return nil, "unknown revision: " .. right_name
    end
    if three then
      local base = git.merge_base(root, left_name, right_name)
      if not base then
        return nil, ("no common ancestor between %s and %s"):format(left_name, right_name)
      end
      return base, right
    end
    local left = git.rev_parse(root, left_name)
    if not left then
      return nil, "unknown revision: " .. left_name
    end
    return left, right
  end

  local view = require("diffpeek.view")
  local function load()
    local left, right = resolve()
    if not left then
      return nil, right
    end
    return view.entries(root, left, right, paths)
  end
  local files, err = load()
  if not files then
    return util.err(tostring(err))
  end
  local label_a = three and (left_name .. " (base)") or left_name
  local label_b = right_name or "working tree"
  return view.open({
    root = root,
    title = ("%s → %s"):format(label_a, label_b),
    labels = { a = label_a, b = label_b },
    files = files,
    reload = load,
  })
end

--- Compares any two files (with a single argument: the current buffer).
---@param args string[]
function M.files(args)
  local a, b = args[1], args[2]
  if not b then
    a, b = vim.api.nvim_buf_get_name(0), args[1]
    if a == "" then
      return util.err("The current buffer has no file: give two files.")
    end
  end
  a, b = vim.fn.fnamemodify(vim.fn.expand(a), ":p"), vim.fn.fnamemodify(vim.fn.expand(b), ":p")
  for _, path in ipairs({ a, b }) do
    if vim.fn.filereadable(path) ~= 1 then
      return util.err("Cannot read file: " .. path)
    end
  end
  local name_a, name_b = vim.fn.fnamemodify(a, ":~:."), vim.fn.fnamemodify(b, ":~:.")
  return require("diffpeek.view").open({
    title = "Comparing files",
    labels = { a = "A", b = "B" },
    files = {
      {
        status = "M",
        path = name_b,
        old_path = name_a,
        a = { kind = "file", path = a },
        b = { kind = "file", path = b },
      },
    },
  })
end

--- Picks the two branches from a list and opens a merge-request-style diff.
function M.branches()
  local root = git.root()
  if not root then
    return util.err("Not inside a git repo.")
  end
  local refs = git.refs(root, { "refs/heads", "refs/remotes" })
  vim.ui.select(refs, { prompt = "Base (target branch)" }, function(base)
    if not base then
      return
    end
    local worktree = "working tree"
    local current = git.current_branch(root)
    local others = { worktree }
    if current and current ~= base then
      others[#others + 1] = current
    end
    for _, ref in ipairs(refs) do
      if ref ~= base and ref ~= current then
        others[#others + 1] = ref
      end
    end
    vim.ui.select(others, { prompt = ("Compare %s with"):format(base) }, function(other)
      if not other then
        return
      end
      M.open({ other == worktree and base or (base .. "..." .. other) })
    end)
  end)
end

--- Commit history: of the whole repo, of a file (`path`) or of the lines
--- `range` of that file only.
---@param opts? { path?: string, range?: integer[] }
function M.history(opts)
  opts = opts or {}
  local path = opts.path
  if opts.range and not path then
    path = "%"
  end
  if path then
    local expanded = vim.fn.expand(path)
    if expanded == "" then
      return util.err("No file for `" .. path .. "`.")
    end
    path = vim.fn.fnamemodify(expanded, ":p")
  end
  require("diffpeek.history").open({ path = path, range = opts.range })
end

--- Review of a merge request / pull request (without `iid`: list of the open
--- ones). "!12" and "#12" work too.
function M.review(iid)
  if type(iid) == "string" then
    iid = iid:gsub("^[!#]", "")
  end
  if iid ~= nil and not tonumber(iid) then
    return util.err("Not a merge request / pull request number: " .. tostring(iid))
  end
  require("diffpeek.review").start(tonumber(iid))
end

function M.layout(layout)
  local view = require("diffpeek.view").current()
  if not view then
    return util.warn("No diff open in this tab.")
  end
  view:set_layout(layout or (view.layout == "split" and "inline" or "split"))
end

---------------------------------------------------------------------------
-- commands
---------------------------------------------------------------------------

local function complete_revs(arg_lead, cmdline)
  if cmdline:match("%s%-%-%s") then
    return vim.fn.getcompletion(arg_lead, "file")
  end
  local root = git.root()
  if not root then
    return {}
  end
  local prefix, lead = arg_lead:match("^(.-%.%.%.?)([^.]*)$")
  if not prefix then
    prefix, lead = "", arg_lead
  end
  local matches = {}
  for _, ref in ipairs(vim.list_extend({ "HEAD" }, git.refs(root))) do
    if vim.startswith(ref, lead) then
      matches[#matches + 1] = prefix .. ref
    end
  end
  return matches
end

function M.setup(opts)
  config.setup(opts)
  set_highlights()
  vim.api.nvim_create_autocmd("ColorScheme", {
    group = vim.api.nvim_create_augroup("diffpeek_highlights", { clear = true }),
    callback = set_highlights,
  })

  local command = vim.api.nvim_create_user_command
  command("DiffPeek", function(cmd)
    M.open(cmd.fargs)
  end, { nargs = "*", complete = complete_revs, desc = "Diff between revisions (default: working tree vs HEAD)" })
  command("DiffPeekFiles", function(cmd)
    M.files(cmd.fargs)
  end, { nargs = "+", complete = "file", desc = "Diff between two files" })
  command("DiffPeekBranches", function()
    M.branches()
  end, { desc = "Diff between two branches picked from a list" })
  command("DiffPeekHistory", function(cmd)
    M.history({ path = cmd.fargs[1], range = cmd.range > 0 and { cmd.line1, cmd.line2 } or nil })
  end, { nargs = "?", range = true, complete = "file", desc = "History of the repo, a file or the selected lines" })
  command("DiffPeekReview", function(cmd)
    M.review(cmd.fargs[1])
  end, { nargs = "?", desc = "Review a GitLab merge request (glab) or a GitHub pull request (gh)" })
  command("DiffPeekLayout", function(cmd)
    M.layout(cmd.fargs[1])
  end, {
    nargs = "?",
    complete = function()
      return { "split", "inline" }
    end,
    desc = "Diff layout: columns or inline",
  })
end

return M
