--- diffpeek.glab: GitLab access through the `glab` CLI.
---
--- Every call goes through `glab api`, which reuses the host and credentials
--- already configured (`glab auth login`). Callbacks receive `(err, data)` with
--- `err = { status = <HTTP code>?, msg = <text> }`.

local config = require("diffpeek.config")
local util = require("diffpeek.util")

local M = {}

local function cmd()
  return config.options.review.glab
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
    msg = body.message or body.error
    if type(msg) == "table" then
      msg = vim.inspect(msg)
    end
  end
  msg = msg or vim.trim(res.stderr ~= "" and res.stderr or res.stdout)
  return { status = status, msg = msg ~= "" and msg or ("glab exited with code " .. res.code) }
end

--- REST call. `body` (a table) is sent as JSON.
---@param root string
---@param method string
---@param endpoint string
---@param body? table
---@param cb fun(err?: { status?: integer, msg: string }, data?: any)
function M.api(root, method, endpoint, body, cb)
  local args = { cmd(), "api", "--method", method, endpoint }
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
      return cb({ msg = "non-JSON response from glab: " .. res.stdout:sub(1, 200) })
    end
    cb(nil, data)
  end)
end

--- GET of a collection, one page at a time.
function M.get_all(root, endpoint, cb)
  local out, page = {}, 1
  local sep = endpoint:find("?", 1, true) and "&" or "?"
  local function step()
    M.api(root, "GET", ("%s%sper_page=100&page=%d"):format(endpoint, sep, page), nil, function(err, data)
      if err then
        return cb(err)
      end
      if type(data) ~= "table" then
        return cb(nil, out)
      end
      vim.list_extend(out, data)
      if #data < 100 or page >= 50 then
        return cb(nil, out)
      end
      page = page + 1
      step()
    end)
  end
  step()
end

--- GitLab project of the current repo. Fails when the remote is not a host glab
--- knows or when you are not logged in: this is the "is glab usable here?" check.
function M.project(root, cb)
  M.api(root, "GET", "projects/:id", nil, function(err, data)
    if not err and type(data) == "table" and data.id then
      return cb(nil, data)
    end
    -- recent glab versions also expose :fullpath
    M.api(root, "GET", "projects/:fullpath", nil, function(err2, data2)
      if not err2 and type(data2) == "table" and data2.id then
        return cb(nil, data2)
      end
      cb(err or err2 or { msg = "project not found" })
    end)
  end)
end

local function mr_path(project_id, iid, rest)
  return ("projects/%s/merge_requests/%s%s"):format(project_id, iid, rest or "")
end

function M.user(root, cb)
  M.api(root, "GET", "user", nil, cb)
end

function M.list_mrs(root, project_id, cb)
  M.get_all(root, ("projects/%s/merge_requests?state=opened&order_by=updated_at"):format(project_id), cb)
end

function M.mr(root, project_id, iid, cb)
  M.api(root, "GET", mr_path(project_id, iid), nil, cb)
end

function M.discussions(root, project_id, iid, cb)
  M.get_all(root, mr_path(project_id, iid, "/discussions"), cb)
end

--- Versions of the MR diff, one per push, newest first.
function M.versions(root, project_id, iid, cb)
  M.get_all(root, mr_path(project_id, iid, "/versions"), cb)
end

function M.drafts(root, project_id, iid, cb)
  M.get_all(root, mr_path(project_id, iid, "/draft_notes"), cb)
end

--- New discussion (with `position` it is a comment on the diff).
function M.create_discussion(root, project_id, iid, body, position, cb)
  M.api(root, "POST", mr_path(project_id, iid, "/discussions"), { body = body, position = position }, cb)
end

function M.reply(root, project_id, iid, discussion_id, body, cb)
  M.api(root, "POST", mr_path(project_id, iid, "/discussions/" .. discussion_id .. "/notes"), { body = body }, cb)
end

--- Edits the text of a published note (only the author can).
function M.update_note(root, project_id, iid, discussion_id, note_id, body, cb)
  local path = ("/discussions/%s/notes/%s"):format(discussion_id, note_id)
  M.api(root, "PUT", mr_path(project_id, iid, path), { body = body }, cb)
end

function M.delete_note(root, project_id, iid, discussion_id, note_id, cb)
  local path = ("/discussions/%s/notes/%s"):format(discussion_id, note_id)
  M.api(root, "DELETE", mr_path(project_id, iid, path), nil, cb)
end

function M.resolve(root, project_id, iid, discussion_id, resolved, cb)
  M.api(root, "PUT", mr_path(project_id, iid, "/discussions/" .. discussion_id), { resolved = resolved }, cb)
end

---@param draft { note: string, in_reply_to_discussion_id?: string, position?: table }
function M.create_draft(root, project_id, iid, draft, cb)
  M.api(root, "POST", mr_path(project_id, iid, "/draft_notes"), draft, cb)
end

function M.update_draft(root, project_id, iid, draft_id, note, cb)
  M.api(root, "PUT", mr_path(project_id, iid, "/draft_notes/" .. draft_id), { note = note }, cb)
end

function M.delete_draft(root, project_id, iid, draft_id, cb)
  M.api(root, "DELETE", mr_path(project_id, iid, "/draft_notes/" .. draft_id), nil, cb)
end

function M.publish_draft(root, project_id, iid, draft_id, cb)
  M.api(root, "PUT", mr_path(project_id, iid, "/draft_notes/" .. draft_id .. "/publish"), nil, cb)
end

function M.publish_all(root, project_id, iid, cb)
  M.api(root, "POST", mr_path(project_id, iid, "/draft_notes/bulk_publish"), nil, cb)
end

function M.approve(root, project_id, iid, cb)
  M.api(root, "POST", mr_path(project_id, iid, "/approve"), nil, cb)
end

--- GraphQL call; `cb(err, data)` gets the `data` field of the answer.
function M.graphql(root, query, variables, cb)
  M.api(root, "POST", "graphql", { query = query, variables = variables }, function(err, res)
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

local REQUEST_CHANGES = [[
mutation($projectPath: ID!, $iid: String!) {
  mergeRequestRequestChanges(input: { projectPath: $projectPath, iid: $iid }) { errors }
}]]

--- Sets your review of the MR to "changes requested". REST has no way to do it
--- (gitlab-org/gitlab#451995): only GraphQL, on GitLab 17 and later.
function M.request_changes(root, project_path, iid, cb)
  M.graphql(root, REQUEST_CHANGES, { projectPath = project_path, iid = tostring(iid) }, function(err, data)
    if err then
      return cb(err)
    end
    local payload = type(data) == "table" and data.mergeRequestRequestChanges
    if type(payload) ~= "table" then
      return cb({ msg = "this GitLab cannot request changes (it needs GitLab 17 or later)" })
    end
    if type(payload.errors) == "table" and #payload.errors > 0 then
      return cb({ msg = table.concat(payload.errors, "; ") })
    end
    cb(nil, payload)
  end)
end

return M
