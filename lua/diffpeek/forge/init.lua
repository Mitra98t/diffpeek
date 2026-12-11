--- diffpeek.forge: where reviews come from — GitLab merge requests (`glab`)
--- or GitHub pull requests (`gh`).
---
--- Both speak to the review in GitLab's shapes:
---   project     { id, path, web_url }
---   mr          { iid, title, description, draft, web_url, created_at,
---                 source_branch, target_branch, author = { username },
---                 sha, target_sha?, diff_refs = { head_sha, base_sha?, start_sha? } }
---   discussion  { id, kind?, notes = { note… } }
---   note        { id, kind?, body, author = { username }, created_at, system,
---                 resolvable, resolved, position?, web_url? }
---   draft       { id, note, discussion_id?, position? }
---   version     { id, head_commit_sha, base_commit_sha, created_at }
---   position    { head_sha, base_sha?, start_sha?, old_path, new_path,
---                 old_line?, new_line?, line_range? }
--- A forge is bound to one repo; its methods take the number of the merge
--- request and call back with `(err, data)`, `err = { status?, msg }`.

local config = require("diffpeek.config")
local git = require("diffpeek.git")

local M = {}

M.kinds = {
  gitlab = "diffpeek.forge.gitlab",
  github = "diffpeek.forge.github",
}

--- The forges enabled in the configuration, in the configured order.
function M.enabled()
  local wanted = config.options.review.forges
  if type(wanted) == "string" then
    wanted = { wanted }
  end
  local out = {}
  for _, kind in ipairs(wanted or {}) do
    if M.kinds[kind] then
      out[#out + 1] = require(M.kinds[kind])
    end
  end
  return out
end

--- The enabled forges, those whose name shows in a remote of the repo first.
local function candidates(root)
  local urls = {}
  for _, remote in ipairs(git.remotes(root)) do
    urls[#urls + 1] = remote.url:lower()
  end
  local all = table.concat(urls, " ")
  local first, rest = {}, {}
  for _, forge in ipairs(M.enabled()) do
    table.insert(all:find(forge.kind, 1, true) and first or rest, forge)
  end
  return vim.list_extend(first, rest)
end

--- The forge of the repo in `root`: the first enabled one whose CLI is
--- installed and can read the repo. Fails with every reason when none can.
---@param cb fun(err?: string, forge?: table)
function M.detect(root, cb)
  local list = candidates(root)
  if #list == 0 then
    return cb("no forge enabled: set review.forges to \"gitlab\", \"github\" or both")
  end
  local reasons = {}
  local function try(i)
    local forge = list[i]
    if not forge then
      return cb(table.concat(reasons, "\n"))
    end
    if not forge.installed() then
      reasons[#reasons + 1] = ("`%s` is not installed"):format(forge.cli())
      return try(i + 1)
    end
    forge.probe(root, function(err, bound)
      if bound then
        return cb(nil, bound)
      end
      reasons[#reasons + 1] = ("`%s` cannot read this repo: %s"):format(forge.cli(), err and err.msg or "?")
      try(i + 1)
    end)
  end
  try(1)
end

return M
