--- diffpeek.forge.gitlab: merge requests through `glab`.
---
--- GitLab's own shapes are the review's model (see diffpeek.forge), so this is
--- a thin layer over diffpeek.glab.

local config = require("diffpeek.config")
local glab = require("diffpeek.glab")

local Forge = {}
Forge.__index = Forge

local M = {}

M.kind = "gitlab"
M.cli = function()
  return config.options.review.glab
end
M.installed = glab.installed

--- The forge of the repo in `root`, or an error when glab cannot read it.
function M.probe(root, cb)
  glab.project(root, function(err, project)
    if err then
      return cb(err)
    end
    project.path = project.path_with_namespace
    cb(nil, setmetatable({ root = root, project = project }, Forge))
  end)
end

Forge.kind = "gitlab"
Forge.name = "GitLab"
Forge.noun = "merge request"
Forge.abbr = "MR"
Forge.sigil = "!"

function Forge:head_ref(iid)
  return ("refs/merge-requests/%d/head"):format(iid)
end

function Forge:note_url(mr, _, note)
  return mr.web_url and note and ("%s#note_%s"):format(mr.web_url, note.id) or mr.web_url
end

--- Every comment can be a draft, when the server has drafts at all.
function Forge:can_draft()
  return true
end

function Forge:user(cb)
  glab.user(self.root, cb)
end

function Forge:list(cb)
  glab.list_mrs(self.root, self.project.id, cb)
end

function Forge:mr(iid, cb)
  glab.mr(self.root, self.project.id, iid, cb)
end

--- Discussions and drafts; `res.drafts_supported = false` on a GitLab without
--- draft notes (or without the permission to read them).
function Forge:comments(iid, cb)
  local res, pending, first_err = {}, 2, nil
  local function done(err)
    first_err = first_err or err
    pending = pending - 1
    if pending == 0 then
      cb(first_err, res)
    end
  end
  glab.discussions(self.root, self.project.id, iid, function(err, data)
    res.discussions = data
    done(err)
  end)
  glab.drafts(self.root, self.project.id, iid, function(err, data)
    if err and (err.status == 404 or err.status == 403) then
      res.drafts, res.drafts_supported = {}, false
      return done()
    end
    res.drafts = data
    done(err)
  end)
end

function Forge:versions(iid, cb)
  glab.versions(self.root, self.project.id, iid, cb)
end

function Forge:create_discussion(iid, body, position, cb)
  glab.create_discussion(self.root, self.project.id, iid, body, position, cb)
end

function Forge:reply(iid, thread, body, cb)
  glab.reply(self.root, self.project.id, iid, thread.id, body, cb)
end

function Forge:update_note(iid, thread, note, body, cb)
  glab.update_note(self.root, self.project.id, iid, thread.id, note.id, body, cb)
end

function Forge:delete_note(iid, thread, note, cb)
  glab.delete_note(self.root, self.project.id, iid, thread.id, note.id, cb)
end

function Forge:resolve(iid, thread, resolved, cb)
  glab.resolve(self.root, self.project.id, iid, thread.id, resolved, cb)
end

---@param draft { body: string, thread?: table, position?: table }
function Forge:create_draft(iid, draft, cb)
  glab.create_draft(self.root, self.project.id, iid, {
    note = draft.body,
    in_reply_to_discussion_id = draft.thread and draft.thread.id or nil,
    position = draft.position,
  }, cb)
end

function Forge:update_draft(iid, draft, body, cb)
  glab.update_draft(self.root, self.project.id, iid, draft.id, body, cb)
end

function Forge:delete_draft(iid, draft, cb)
  glab.delete_draft(self.root, self.project.id, iid, draft.id, cb)
end

function Forge:publish_draft(iid, draft, cb)
  glab.publish_draft(self.root, self.project.id, iid, draft.id, cb)
end

--- GitLab never needs a summary to give a verdict.
function Forge:needs_summary()
  return false
end

--- Publishes the drafts (`opts.drafts` of them), then gives the verdict, if
--- any. When the drafts went out but the verdict failed, `err.published` is
--- true.
---@param opts { drafts: integer, verdict?: "approve"|"request_changes", body?: string }
function Forge:submit(iid, opts, cb)
  local root, project = self.root, self.project
  local function verdict(published)
    local function done(err)
      if err then
        err.published = published
      end
      cb(err)
    end
    if opts.verdict == "approve" then
      glab.approve(root, project.id, iid, done)
    elseif opts.verdict == "request_changes" then
      glab.request_changes(root, project.path_with_namespace, iid, done)
    else
      cb()
    end
  end
  if opts.drafts == 0 then
    return verdict(false)
  end
  glab.publish_all(root, project.id, iid, function(err)
    if err then
      return cb(err)
    end
    verdict(true)
  end)
end

return M
