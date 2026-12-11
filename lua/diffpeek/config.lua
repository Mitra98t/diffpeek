--- diffpeek.config: default options.

local M = {}

M.defaults = {
  -- Initial layout: "split" (two columns) or "inline" (unified).
  layout = "split",
  -- Context lines left unfolded around hunks in the inline layout.
  context = 4,
  -- A file that is entirely new is shown as a plain file: one column and no
  -- wall of green. false = regular diff against an empty side.
  plain_new_files = true,
  -- When a revision of a file is identical to the file in the working tree,
  -- show the real buffer instead of a read-only copy, so the LSP client and the
  -- rest of your setup work inside the diff.
  live_buffers = true,
  files = {
    -- Width of the file list (left).
    width = 36,
    -- Show the files as a directory tree instead of a flat list (toggled
    -- inside the view).
    tree = false,
  },
  history = {
    -- Height of the commit list (bottom).
    height = 12,
    -- Commits loaded at most.
    max_commits = 256,
    -- Moving the cursor over the commits makes the diff follow.
    follow = true,
  },
  review = {
    -- Where reviews come from: "gitlab" (merge requests, through `glab`) and
    -- "github" (pull requests, through `gh`). With both, the one named in the
    -- repo's remote URLs is tried first, then the other. A single name (or a
    -- list of one) uses only that one.
    forges = { "gitlab", "github" },
    -- GitLab CLI executable.
    glab = "glab",
    -- GitHub CLI executable.
    gh = "gh",
    -- Width of the comments column (right).
    width = 48,
    -- Moving the cursor over the comments makes the diff follow.
    follow = true,
    -- Lines shown at most for each comment in the panel.
    max_body_lines = 16,
    -- Files marked as viewed are hidden from the file list (and skipped while
    -- navigating) until they change.
    hide_viewed = true,
    -- Completion in the comment editor from the language servers of the file
    -- being commented on (its symbols, then the project's as you type),
    -- served as an LSP source any completion plugin picks up.
    complete = true,
    -- Timeline of the merge request (pushes or commits, comments, activity)
    -- under the file list: from any point of it you can look at the changes since.
    timeline = true,
    -- Seconds between two refreshes from the remote (comments, timeline, new
    -- commits) while the review is open; false never.
    poll = 120,
  },
  -- Buffer-local keys, valid only inside the view. Everything lives in a group
  -- named after `letter`:
  --
  --   ]<letter>…  [<letter>…   next / previous        (nav)
  --   g<letter>…               the view itself        (view)
  --   <leader><letter>…        review actions         (action)
  --
  -- Each entry is the suffix typed after the group prefix. `false` disables an
  -- entry, a list gives it several suffixes.
  keymaps = {
    letter = "C",
    nav = {
      hunk = "h",
      file = "f",
      thread = "t",
      commit = "c",
    },
    view = {
      layout = "l",
      files = "f",
      -- File list: directory tree <-> flat list.
      tree = "F",
      comments = "c",
      history = "h",
      refresh = "r",
      -- Opens the working tree file at the cursor line (in the previous tab).
      open_file = "o",
      browse = "b",
      -- Shows the merge request description (read-only markdown).
      description = "d",
      -- Shows / hides the timeline of the merge request.
      timeline = "t",
      -- Back to all the changes of the merge request, after picking a point
      -- of the timeline.
      all_changes = "a",
      close = "q",
      help = "?",
    },
    action = {
      -- Once a review is started these become drafts, before that they are
      -- sent right away. The `_now` variants always send right away.
      comment = "c",
      comment_now = "C",
      reply = "r",
      reply_now = "R",
      -- Shows the discussion on the cursor line.
      thread = "t",
      -- Starts the review / submits every draft.
      submit = "s",
      -- Walks through every open discussion waiting for your answer.
      reply_all = "a",
      resolve = "x",
      -- Marks the file as viewed and moves to the next one.
      viewed = "v",
      -- Shows / hides the files already viewed.
      toggle_viewed = "V",
      -- Edit / delete your own draft or published comment under the cursor.
      edit = "e",
      delete = "D",
      publish_draft = "p",
    },
    -- Full keys outside the groups (these are complete lhs, not suffixes).
    direct = {
      close = "q",
      next_hunk = "]c",
      prev_hunk = "[c",
    },
    -- Single keys that only exist inside the plugin's own panels.
    panel = {
      open = { "<CR>", "o", "<2-LeftMouse>" },
      fold = { "<Tab>", "za" },
      yank = "y",
    },
  },
}

M.options = vim.deepcopy(M.defaults)

function M.setup(opts)
  M.options = vim.tbl_deep_extend("force", vim.deepcopy(M.defaults), opts or {})
end

--- Normalizes a keymap entry into a list.
function M.keys(value)
  if not value or value == "" then
    return {}
  end
  return type(value) == "table" and value or { value }
end

local PREFIX = { next = "]", prev = "[", view = "g", action = "<leader>" }

--- Prefix of a key group, e.g. group("view") -> "gC".
---@param kind "next"|"prev"|"view"|"action"
function M.group(kind)
  return PREFIX[kind] .. M.options.keymaps.letter
end

--- Every full lhs of one entry of a group, e.g. lhs("next", "hunk") -> { "]Ch" }.
---@param kind "next"|"prev"|"view"|"action"
---@param name string
function M.lhs(kind, name)
  local keymaps = M.options.keymaps
  local entries = (kind == "next" or kind == "prev") and keymaps.nav or keymaps[kind]
  local out = {}
  for _, suffix in ipairs(M.keys(entries[name])) do
    out[#out + 1] = M.group(kind) .. suffix
  end
  return out
end

return M
