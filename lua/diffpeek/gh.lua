--- diffpeek.gh: GitHub access through the `gh` CLI.
---
--- Every call goes through `gh api`, which reuses the host and credentials
--- already configured (`gh auth login`). Callbacks receive `(err, data)` with
--- `err = { status = <HTTP code>?, msg = <text> }`.

local config = require("diffpeek.config")
local util = require("diffpeek.util")

local M = {}

local function cmd()
  return config.options.review.gh
end

function M.installed()
  return vim.fn.executable(cmd()) == 1
end

local function decode(text)
  local ok, data = pcall(vim.json.decode, text, { luanil = { object = true, array = true } })
  if ok then
    return data
  end
end

local function parse_error(res)
  local status = tonumber(res.stderr:match("HTTP (%d+)") or res.stdout:match("HTTP (%d+)"))
  local msg
  local body = decode(res.stdout)
  if type(body) == "table" then
    if type(body.errors) == "table" and type(body.errors[1]) == "table" then
      msg = body.errors[1].message
    end
    msg = msg or body.message
  end
  msg = msg or vim.trim((res.stderr ~= "" and res.stderr or res.stdout):gsub("^gh: ", ""))
  return { status = status, msg = msg ~= "" and msg or ("gh exited with code " .. res.code) }
end

-- `--hostname` for a GitHub Enterprise host; github.com is the default.
local function host_args(host)
  if host and host ~= "" and host ~= "github.com" then
    return { "--hostname", host }
  end
  return {}
end

--- REST call. `body` (a table) is sent as JSON. `{owner}` and `{repo}` in the
--- endpoint are filled in by gh from the repo in `root`.
---@param root string
---@param host? string
---@param method string
---@param endpoint string
---@param body? table
---@param cb fun(err?: { status?: integer, msg: string }, data?: any)
function M.api(root, host, method, endpoint, body, cb)
  local args = { cmd(), "api", "--method", method, endpoint }
  vim.list_extend(args, host_args(host))
  local stdin
  if body ~= nil then
    vim.list_extend(args, { "--input", "-", "-H", "Content-Type: application/json" })
    stdin = vim.json.encode(body)
  end
  util.run_async(args, { cwd = root, stdin = stdin }, function(res)
    if res.code ~= 0 then
      return cb(parse_error(res))
    end
    if vim.trim(res.stdout) == "" then
      return cb(nil, nil)
    end
    local data = decode(res.stdout)
    if data == nil then
      return cb({ msg = "non-JSON response from gh: " .. res.stdout:sub(1, 200) })
    end
    cb(nil, data)
  end)
end

--- GraphQL call; `cb(err, data)` gets the `data` field of the answer.
function M.graphql(root, host, query, variables, cb)
  M.api(root, host, "POST", "graphql", { query = query, variables = variables }, function(err, res)
    if err then
      return cb(err)
    end
    if type(res) ~= "table" then
      return cb({ msg = "empty GraphQL response" })
    end
    if type(res.errors) == "table" and #res.errors > 0 then
      return cb({ msg = res.errors[1].message or vim.inspect(res.errors) })
    end
    cb(nil, res.data)
  end)
end

--- Every node of a connection, one page of 100 at a time. `query` takes an
--- `$after: String` variable; `get(data)` returns the connection.
function M.connection(root, host, query, variables, get, cb)
  local out, pages = {}, 0
  local function step(after)
    local vars = vim.tbl_extend("force", variables, { after = after })
    M.graphql(root, host, query, vars, function(err, data)
      if err then
        return cb(err)
      end
      local conn = get(data)
      if type(conn) ~= "table" then
        return cb({ msg = "pull request not found" })
      end
      vim.list_extend(out, conn.nodes or {})
      pages = pages + 1
      local info = conn.pageInfo or {}
      if info.hasNextPage and info.endCursor and pages < 20 then
        return step(info.endCursor)
      end
      cb(nil, out, data)
    end)
  end
  step(nil)
end

--- The repo gh works on in `root` (its default repo when there are several
--- remotes). Fails when no remote points to a host gh knows.
function M.repo(root, cb)
  util.run_async({ cmd(), "repo", "view", "--json", "nameWithOwner,url" }, { cwd = root }, function(res)
    if res.code ~= 0 then
      return cb(parse_error(res))
    end
    local data = decode(res.stdout)
    if type(data) ~= "table" or not data.nameWithOwner then
      return cb({ msg = "no GitHub repository here" })
    end
    cb(nil, data)
  end)
end

return M
