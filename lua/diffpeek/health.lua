--- :checkhealth diffpeek

local M = {}

local INSTALL = { gitlab = "brew install glab", github = "brew install gh" }
local LOGIN = { gitlab = "glab auth login --hostname <host>", github = "gh auth login --hostname <host>" }

function M.check()
  local health = vim.health
  local forge_mod = require("diffpeek.forge")
  local git = require("diffpeek.git")

  health.start("diffpeek")
  if vim.fn.executable("git") == 1 then
    health.ok("git found")
  else
    health.error("git not found in PATH")
  end

  health.start("diffpeek: reviews")
  local forges = forge_mod.enabled()
  if #forges == 0 then
    health.warn("No forge enabled: reviews are off", { 'review.forges = { "gitlab", "github" }' })
    return
  end
  local root = git.root()
  local found = false
  for _, forge in ipairs(forges) do
    local cli = forge.cli()
    if forge.installed() then
      health.ok(("`%s` found (%s)"):format(cli, forge.kind))
      if root then
        local res, done = nil, false
        forge.probe(root, function(err, bound)
          res, done = { err = err, bound = bound }, true
        end)
        vim.wait(15000, function()
          return done
        end, 50)
        if res and res.bound then
          found = true
          health.ok(("%s can read this repo: %s"):format(cli, res.bound.project.path))
        else
          health.info(
            ("%s cannot read this repo: %s"):format(cli, res and res.err and res.err.msg or "timed out"),
            { "Check that the remote points to that host", cli .. " auth status", LOGIN[forge.kind] }
          )
        end
      end
    else
      health.warn(("`%s` not found: no %s reviews"):format(cli, forge.kind), { INSTALL[forge.kind] })
    end
  end
  if not root then
    health.info("The current directory is not a git repo: no project checked")
  elseif not found then
    health.warn("No enabled forge can read this repo: :DiffPeekReview will not work here")
  end
end

return M
