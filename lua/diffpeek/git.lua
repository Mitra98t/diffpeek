--- diffpeek.git: wrappers around the git commands the view needs.

local util = require("diffpeek.util")

local M = {}

local function git(root, args, opts)
  local cmd = { "git" }
  if root then
    vim.list_extend(cmd, { "-C", root })
  end
  vim.list_extend(cmd, args)
  return util.run(cmd, opts)
end

M.exec = git

--- Root of the repo containing `path` (default: current file or cwd).
function M.root(path)
  local dir
  if path and path ~= "" then
    dir = vim.fn.isdirectory(path) == 1 and path or vim.fs.dirname(path)
  else
    local name = vim.api.nvim_buf_get_name(0)
    if name ~= "" and vim.bo.buftype == "" and vim.uv.fs_stat(name) then
      dir = vim.fs.dirname(name)
    else
      dir = vim.fn.getcwd()
    end
  end
  local out = git(dir, { "rev-parse", "--show-toplevel" })
  if out then
    return vim.trim(out)
  end
  -- the current file may live outside the cwd's repo
  out = git(vim.fn.getcwd(), { "rev-parse", "--show-toplevel" })
  return out and vim.trim(out) or nil
end

--- Full SHA of the commit `rev` points to, or nil.
function M.rev_parse(root, rev)
  local out = git(root, { "rev-parse", "--verify", "--quiet", rev .. "^{commit}" })
  out = out and vim.trim(out) or ""
  return out ~= "" and out or nil
end

function M.short(sha)
  return sha and sha:sub(1, 8) or "?"
end

function M.merge_base(root, a, b)
  local out = git(root, { "merge-base", a, b })
  out = out and vim.trim(out) or ""
  return out ~= "" and out or nil
end

function M.current_branch(root)
  local out = git(root, { "branch", "--show-current" })
  out = out and vim.trim(out) or ""
  return out ~= "" and out or nil
end

--- Local branches, remote branches and tags (for completion and pickers).
function M.refs(root, patterns)
  local args = { "for-each-ref", "--format=%(refname:short)" }
  vim.list_extend(args, patterns or { "refs/heads", "refs/remotes", "refs/tags" })
  local out = git(root, args)
  local refs = {}
  for _, l in ipairs(util.split_lines(out)) do
    if not l:match("/HEAD$") then
      refs[#refs + 1] = l
    end
  end
  return refs
end

function M.is_dirty(root)
  local out = git(root, { "status", "--porcelain", "--untracked-files=no" })
  return out ~= nil and vim.trim(out) ~= ""
end

--- Parent of `sha`; for the first commit in history, the empty tree.
function M.parent(root, sha)
  local parent = M.rev_parse(root, sha .. "^")
  if parent then
    return parent, true
  end
  local out = git(root, { "hash-object", "-t", "tree", "/dev/null" })
  return out and vim.trim(out) or nil, false
end

--- Path relative to the repo root (nil when the file is outside it).
function M.relpath(root, path)
  local real = vim.uv.fs_realpath(path) or path
  return vim.fs.relpath(vim.uv.fs_realpath(root) or root, real) or vim.fs.relpath(root, path)
end

local LOG_FORMAT = "--format=%x01%H%x1f%h%x1f%an%x1f%at%x1f%s"

--- `git log` command for the history view.
---@param opts { path?: string, range?: integer[], max: integer }  path relative to the root
function M.log_cmd(root, opts)
  local cmd = { "git", "-C", root, "-c", "core.quotepath=off", "log", "-n", tostring(opts.max), LOG_FORMAT }
  if opts.range then
    -- history of a line range: git attaches the patch of that range
    cmd[#cmd + 1] = ("-L%d,%d:%s"):format(opts.range[1], opts.range[2], opts.path)
  elseif opts.path then
    vim.list_extend(cmd, { "--follow", "--name-status", "--", opts.path })
  end
  return cmd
end

--- Parses the output of `log_cmd`.
--- Returns { { sha, short, author, time, subject, status?, path?, old_path?, line? }, ... }
function M.parse_log(out)
  local commits = {}
  for record in (out or ""):gmatch("\1([^\1]*)") do
    local header, rest = record:match("^([^\n]*)\n?(.*)$")
    local f = vim.split(header, "\31", { plain = true })
    local c = { sha = f[1], short = f[2], author = f[3] or "", time = tonumber(f[4]), subject = f[5] or "" }
    if rest:find("diff --git", 1, true) then
      -- log -L: path and position of the range in this commit
      c.path = rest:match("\n%+%+%+ b/([^\n]+)")
      c.old_path = rest:match("\n%-%-%- a/([^\n]+)")
      c.line = tonumber(rest:match("\n@@ %-%d+,?%d* %+(%d+)"))
      c.status = c.old_path and "M" or "A"
      if not c.path then
        c.path, c.status = c.old_path, "D"
      end
    else
      for _, line in ipairs(vim.split(rest, "\n", { plain = true })) do
        local status, a, b = line:match("^([A-Z])%d*\t([^\t]+)\t?(.*)$")
        if status then
          c.status = status
          if b ~= "" then
            c.old_path, c.path = a, b
          else
            c.path = a
          end
          break
        end
      end
    end
    if c.sha and c.sha ~= "" then
      commits[#commits + 1] = c
    end
  end
  return commits
end

--- true when commit `a` is an ancestor of (or the same as) commit `b`.
function M.is_ancestor(root, a, b)
  return git(root, { "merge-base", "--is-ancestor", a, b }) ~= nil
end

--- Commits reachable from `head` but from none of `exclude`, newest first:
--- { { sha, short, parent, author, time, subject }, ... }
function M.commits(root, head, exclude, max)
  local args = { "log", "-n", tostring(max or 100), "--format=%H%x1f%h%x1f%P%x1f%an%x1f%ct%x1f%s", head }
  for _, sha in ipairs(exclude or {}) do
    args[#args + 1] = "^" .. sha
  end
  args[#args + 1] = "--"
  local commits = {}
  for _, line in ipairs(util.split_lines(git(root, args))) do
    local f = vim.split(line, "\31", { plain = true })
    if f[1] and f[1] ~= "" then
      commits[#commits + 1] = {
        sha = f[1],
        short = f[2],
        parent = (f[3] or ""):match("^%x+"),
        author = f[4] or "",
        time = tonumber(f[5]),
        subject = f[6] or "",
      }
    end
  end
  return commits
end

--- Commits only in `a` and only in `b`.
function M.ahead_behind(root, a, b)
  local out = git(root, { "rev-list", "--left-right", "--count", a .. "..." .. b })
  if not out then
    return nil
  end
  local ahead, behind = out:match("(%d+)%s+(%d+)")
  return tonumber(ahead), tonumber(behind)
end

--- { { name, url }, ... }
function M.remotes(root)
  local out = git(root, { "remote" })
  local list = {}
  for _, name in ipairs(util.split_lines(out)) do
    local url = git(root, { "remote", "get-url", name })
    list[#list + 1] = { name = name, url = url and vim.trim(url) or "" }
  end
  return list
end

---------------------------------------------------------------------------
-- changed files
---------------------------------------------------------------------------

--- Files that differ between `left` and `right` (right = nil: working tree).
--- Returns { { path, old_path, status, added, deleted, binary, old_blob, new_blob }, ... }.
function M.changed_files(root, left, right, paths)
  local base = { "diff", "-z", "-M", "--no-ext-diff", left }
  if right then
    base[#base + 1] = right
  end
  local function with(...)
    local args = vim.list_extend({}, base)
    for i, flag in ipairs({ ... }) do
      table.insert(args, 1 + i, flag)
    end
    args[#args + 1] = "--"
    vim.list_extend(args, paths or {})
    return args
  end

  local raw_out, err = git(root, with("--raw", "--no-abbrev"), { raw = true })
  if not raw_out then
    return nil, err
  end
  local files, by_path = {}, {}
  local tok = vim.split(raw_out, "\0", { plain = true })
  local i = 1
  while i <= #tok and tok[i] ~= "" do
    -- ":100644 100644 <old blob> <new blob> M", then the path(s)
    local old_blob, new_blob, status = tok[i]:match("^:%d+ %d+ (%x+) (%x+) (%a)")
    if not status then
      break
    end
    local entry = { status = status, old_blob = old_blob, new_blob = new_blob }
    if status == "R" or status == "C" then
      entry.old_path, entry.path = tok[i + 1], tok[i + 2]
      i = i + 3
    else
      entry.path = tok[i + 1]
      i = i + 2
    end
    files[#files + 1] = entry
    by_path[entry.path] = entry
  end

  local num_out = git(root, with("--numstat"), { raw = true }) or ""
  tok = vim.split(num_out, "\0", { plain = true })
  i = 1
  while i <= #tok and tok[i] ~= "" do
    local added, deleted, path = tok[i]:match("^(%S+)\t(%S+)\t(.*)$")
    if not added then
      break
    end
    if path == "" then
      -- rename: the two paths follow as separate tokens
      path = tok[i + 2]
      i = i + 3
    else
      i = i + 1
    end
    local entry = by_path[path]
    if entry then
      if added == "-" then
        entry.binary = true
      else
        entry.added, entry.deleted = tonumber(added), tonumber(deleted)
      end
    end
  end

  if not right then
    local args = { "ls-files", "-z", "--others", "--exclude-standard", "--" }
    vim.list_extend(args, paths or {})
    local out = git(root, args, { raw = true }) or ""
    for _, path in ipairs(vim.split(out, "\0", { plain = true })) do
      if path ~= "" and not by_path[path] then
        files[#files + 1] = { status = "?", path = path }
      end
    end
  end
  return files
end

--- Blob id git would store for the working tree file `path` (nil if unreadable).
function M.hash_object(root, path)
  local out = git(root, { "hash-object", "--", path })
  out = out and vim.trim(out) or ""
  return out ~= "" and out or nil
end

--- Blob id of `path` at revision `rev`, or nil.
function M.blob(root, rev, path)
  local out = git(root, { "rev-parse", "--verify", "--quiet", rev .. ":" .. path })
  out = out and vim.trim(out) or ""
  return out ~= "" and out or nil
end

--- Content of `path` at revision `rev`. Returns lines + CRLF flag, or nil.
function M.show(root, rev, path)
  local out = git(root, { "show", rev .. ":" .. path }, { raw = true })
  if not out then
    return nil
  end
  return util.split_lines(out)
end

--- Hunks between two commits computed by git itself (the same hunks GitLab sees).
--- Each hunk is { a_start, a_count, b_start, b_count } as in `@@` headers.
function M.hunks(root, left, right, old_path, new_path)
  local args = { "diff", "-U0", "--no-color", "--no-ext-diff", "-M", left, right, "--", new_path }
  if old_path and old_path ~= new_path then
    args[#args + 1] = old_path
  end
  local out = git(root, args, { raw = true })
  if not out then
    return {}
  end
  local hunks = {}
  for a, ac, b, bc in out:gmatch("\n@@ %-(%d+),?(%d*) %+(%d+),?(%d*) @@") do
    hunks[#hunks + 1] = {
      tonumber(a),
      ac == "" and 1 or tonumber(ac),
      tonumber(b),
      bc == "" and 1 or tonumber(bc),
    }
  end
  return hunks
end

return M
