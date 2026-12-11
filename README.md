# diffpeek

**Diffs, history and code review for Neovim, in a tab of their own.**

diffpeek shows the diff between any two revisions, branches or files in columns
or inline, walks the history of a repo, a file or a few lines, and lets you
review **GitLab merge requests** (through `glab`) and **GitHub pull requests**
(through `gh`) without leaving the editor: comment, reply, resolve, keep drafts,
approve or request changes, and see what changed since your last look.

```
┌ files ──────┬──── main ─────────┬─ feature (remote) ─┬ comments ─────────┐
│ M a.txt ●2  │  20 line 20       │  20 line 20        │ #16 PR title      │
│ M b.lua     │     ------------- │  21 inserted A     │ feature → main    │
│ A new.txt   │     ------------- │● 22 inserted B  @… │ ✓ local in sync   │
├ timeline ───┤  21 line 21       │  23 line 21        │ a.txt             │
│ ↑ v1 · 2 c… │                   │                    │  ● line 22 · @ma… │
│ ● @mario a… │                   │                    │                   │
│ ↑ v2 · 1 c… │                   │                    │                   │
└─────────────┴───────────────────┴────────────────────┴───────────────────┘
```

## Features

- **Diff anything**: working tree, commits, ranges (`a..b`, `a...b`),
  branches picked from a list, two arbitrary files, optionally limited to some
  paths.
- **Split or inline**: toggle between two columns and a unified view at any
  time.
- **Real buffers**: when a side of the diff matches the file on disk, it *is*
  the file, with your LSP, keymaps and edits working inside the diff.
- **History**: commits of the repo, of a file (following renames) or of a
  selection of lines (`git log -L`), with the diff following the cursor.
- **Reviews on GitLab and GitHub**: the remote diff of a merge request / pull
  request, comments in a side column and as signs on the lines, drafts,
  replies, resolve / reopen, edit and delete your own comments, approve or
  request changes.
- **Timeline**: pushes, commits, comments and activity of the review, oldest
  first. Pick any point to see only what changed after it, or select a part to
  see only that push or commit.
- **Comments follow the code**: a comment written on an older commit is carried
  to where its line is now.
- **Viewed files**: mark files as viewed. They stay hidden until they change.
- **Symbol completion** while writing a comment, from the language servers of
  the file being commented on.
- **Always fresh**: polls the server, announces new comments and moves the diff
  on when new commits are pushed, keeping your place.

## Requirements

- Neovim 0.10 or later
- `git`
- For reviews, one or both of:
  - [`glab`](https://gitlab.com/gitlab-org/cli), logged in (`glab auth login`),
    for GitLab merge requests
  - [`gh`](https://cli.github.com), logged in (`gh auth login`), for GitHub pull
    requests

`:checkhealth diffpeek` tells what is missing in the current repo.

## Installation

With [lazy.nvim](https://github.com/folke/lazy.nvim):

```lua
{
  "Mitra98t/diffpeek",
  cmd = { "DiffPeek", "DiffPeekFiles", "DiffPeekBranches", "DiffPeekHistory", "DiffPeekReview", "DiffPeekLayout" },
  keys = {
    { "<leader>Cf", "<cmd>DiffPeek HEAD -- %<cr>", desc = "Diff: file vs HEAD" },
    { "<leader>CF", "<cmd>DiffPeek HEAD<cr>", desc = "Diff: repo vs HEAD" },
    { "<leader>Cb", "<cmd>DiffPeekBranches<cr>", desc = "Diff: pick two branches" },
    { "<leader>Cd", ":DiffPeek ", desc = "Diff: any revision…" },
    { "<leader>Ch", "<cmd>DiffPeekHistory %<cr>", desc = "History: file" },
    { "<leader>CH", "<cmd>DiffPeekHistory<cr>", desc = "History: repo" },
    { "<leader>Cm", "<cmd>DiffPeekReview<cr>", desc = "Review: merge / pull request" },
  },
  opts = {},
}
```

diffpeek defines no global keys of its own: the ones above are a suggestion.
Inside its views it maps keys on its own buffers only (see [Keys](#keys)).

Calling `require("diffpeek").setup(opts)` is all it needs with other plugin
managers.

## Usage

### Diff

| Command | Compares |
|---|---|
| `:DiffPeek` | working tree ↔ `HEAD` (untracked files included) |
| `:DiffPeek main` | working tree ↔ `main` |
| `:DiffPeek main..feature` / `:DiffPeek main feature` | the two commits |
| `:DiffPeek main...feature` | `feature` ↔ its common ancestor with `main`, like a merge request |
| `:DiffPeek … -- path…` | only those paths (`%` is the current file) |
| `:DiffPeekFiles [a] b` | any two files, even outside git |
| `:DiffPeekBranches` | two branches picked from a list: the base first, then the branch to compare |
| `:DiffPeekLayout [split\|inline]` | switches layout |

- **Real buffers.** When one side of the diff equals the file in your working
  tree, that side is the file itself (the winbar says `= working tree`): the
  LSP attaches, and hover, go-to-definition and edits work. Sides that only
  exist in git history are read-only copies with syntax highlighting.
  `live_buffers = false` turns this off.
- **Removed lines are red.** In columns, Vim's diff mode paints the lines that
  exist only on the old side green, as if they were added. diffpeek paints
  them with the background of `DiffDelete` instead (`DiffPeekRemoved`, which
  you can override), keeping their syntax colors.
- **New files** are shown as plain files in one column, without a wall of
  green. `plain_new_files = false` shows a regular diff instead.
- **Tree or list.** `gCF` switches the file list between a directory tree and
  a flat list. `files.tree = true` starts with the tree.

### History

| Command | Commits listed |
|---|---|
| `:DiffPeekHistory` | the whole repo |
| `:DiffPeekHistory %` | those touching the file (renames are followed) |
| `:'<,'>DiffPeekHistory` | those touching the selected lines |

The commit list sits at the bottom and the diff of the selected commit against
its parent above it. Moving the cursor makes the diff follow.

### Review

`:DiffPeekReview [number]` opens a merge request or pull request (`!12`, `#12`
and `12` all work). Without a number it lists the open ones, starting with the
one for the current branch.

diffpeek finds the forge on its own. It tries the enabled ones (`review.forges`,
both by default) starting with the one whose name appears in the repo's remote
URLs, and uses the first whose CLI can read the repo. Self-hosted GitLab and
GitHub Enterprise are reached through whatever host `glab` / `gh` are logged
in to.

- **The remote diff.** The diff is `base → head` of the merge request, exactly
  what the server shows, so comment positions match. The head is fetched into
  `refs/diffpeek/mr/<number>` and your local branches are never touched. When
  your local branch is ahead, behind or dirty, the panel and the winbar say so.
- **Comments column.** Discussions are collapsed to one line saying where they
  are and how they start. `<Tab>` expands one, `<CR>` jumps to it in the code,
  and moving the cursor makes the diff follow.
- **Writing.** The editor opens in the lower third of the screen: `<C-s>` or
  `:w` sends, `q` cancels. Until you start a review (`<leader>Cs`) comments
  are sent right away. After that they are **drafts**, kept on the server
  until `<leader>Cs` submits them all at once, optionally approving or
  requesting changes.
- **Completion.** While you write, the editor completes the symbols of the file
  you are commenting on and, as you type, those of the whole repo. A small
  in-process language server provides them, so blink.cmp, nvim-cmp or the
  built-in completion pick them up with no setup. `review.complete = false`
  turns it off.
- **Timeline.** Under the file list, oldest first: the pushes and their
  commits, comments and replies, and the rest of the activity (title edits,
  approvals, force-pushes…). `<CR>` on an entry shows only the changes made
  after it. Select a few rows with `V` and press `<CR>` to see only that part,
  e.g. one push or one commit. `gCa` goes back to all the changes.
- **Comments follow the code.** A comment is carried from the commit it was
  written on to the one on screen. It is flagged *outdated* only when its own
  line changed.
- **Viewed files.** `<leader>Cv` marks the file as viewed and moves on. Viewed
  files leave the list until they change, and then come back flagged `↻`. The
  marks are stored locally, per merge request
  (`stdpath("state")/diffpeek/viewed.json`).
- **Up to date.** Every action refreshes the comments and the timeline. Every
  2 minutes (`review.poll`) and on `gCr` everything is fetched again: new
  comments are announced, and new commits move the diff on to the new head
  without losing your place.

#### GitLab and GitHub

The review works the same way on both, within what each server allows:

| | GitLab (`glab`) | GitHub (`gh`) |
|---|---|---|
| Drafts | draft notes | your pending review |
| General comments while reviewing | drafts | sent right away (a pending review only holds line comments) |
| Replies | threads everywhere | threads on line comments; an answer to a PR comment is a new comment quoting it |
| Publishing a single draft | native | the draft is sent on its own, then removed from the pending review |
| Request changes | needs GitLab 17+ (GraphQL) | without comments, asks for a summary |
| Timeline pushes | GitLab's diff versions (`v1`, `v2`…) | the commits (GitHub keeps no versions); force-pushes show as activity |
| Resolving | discussions | review threads |

## Keys

Every key lives in one of three groups named after a single letter, `C` by
default (`keymaps.letter`). Inside a view, **`gC?` opens a guide** built from
your actual configuration, with pages for keys, panels, symbols and commands.

| Prefix | Group |
|---|---|
| `<leader>C…` | act on the review: comment, reply, resolve… |
| `gC…` | the view itself: layout, panels, refresh, close |
| `]C…` / `[C…` | next / previous hunk, file, discussion, commit |

### Move

| Key | Target |
|---|---|
| `]Ch` `[Ch` (also `]c` `[c`) | hunk; at the end of a file it runs on into the next one |
| `]Cf` `[Cf` | file |
| `]Ct` `[Ct` | discussion (review) |
| `]Cc` `[Cc` | commit: older / newer (history) |

### View

| Key | Action |
|---|---|
| `gCl` | split ↔ inline |
| `gCf` | show / hide the file list |
| `gCF` | file list as a directory tree ↔ flat list |
| `gCc` | show / hide the comments (review) |
| `gCt` | show / hide the timeline (review) |
| `gCa` | back to all the changes after picking a point of the timeline (review) |
| `gCh` | show / hide the commit list (history) |
| `gCo` | open the working tree file at the cursor line |
| `gCd` | show / hide the description of the merge request (review) |
| `gCb` | open the merge request or the discussion in the browser (review) |
| `gCr` | refresh |
| `gCq` (also `q`) | close |
| `gC?` | the guide |

### Review

| Key | Action |
|---|---|
| `<leader>Cc` | comment on the line or selection (from the comments panel: a general comment) |
| `<leader>Cr` | reply to the discussion |
| `<leader>CC` `<leader>CR` | same, but always sent right away |
| `<leader>Ct` | show the discussion on the cursor line |
| `<leader>Ce` | edit your draft or your published comment |
| `<leader>CD` | delete your draft or your published comment |
| `<leader>Cp` | publish this draft only |
| `<leader>Cx` | resolve / reopen the discussion |
| `<leader>Cs` | start the review, then submit it (optionally approving or requesting changes) |
| `<leader>Ca` | answer every open discussion, one after the other |
| `<leader>Cv` | mark the file as viewed and go to the next one |
| `<leader>CV` | show / hide the viewed files |

### Inside the panels

| Key | Where | Action |
|---|---|---|
| `<CR>` `o` double click | file list, commit list | open (on a directory: expand / collapse) |
| `<Tab>` `za` | file list (tree), comments | expand / collapse |
| `<CR>` `o` double click | comments | jump to the comment in the code |
| `<CR>` `o` double click | timeline | show the changes from that point on |
| `V`… `<CR>` | timeline | only the changes of the selected part |
| `y` | commit list, timeline | copy the commit SHA |

Every key can be changed or turned off in `keymaps`.

## Configuration

These are the defaults. Pass only what you want to change.

```lua
require("diffpeek").setup({
  -- "split" (two columns) or "inline" (unified).
  layout = "split",
  -- Context lines left unfolded around hunks in the inline layout.
  context = 4,
  -- A brand new file is shown as a plain file instead of all green.
  plain_new_files = true,
  -- Show the real file (LSP and all) when it equals a side of the diff.
  live_buffers = true,
  files = {
    width = 36,
    -- Directory tree instead of a flat list (gCF toggles it).
    tree = false,
  },
  history = {
    height = 12,
    max_commits = 256,
    -- Moving the cursor over the commits makes the diff follow.
    follow = true,
  },
  review = {
    -- Where reviews come from: "gitlab" (glab) and "github" (gh). With both,
    -- the one named in the repo's remote URLs is tried first. A single name
    -- uses only that one.
    forges = { "gitlab", "github" },
    -- CLI executables.
    glab = "glab",
    gh = "gh",
    -- Width of the comments column.
    width = 48,
    -- Moving the cursor over the comments makes the diff follow.
    follow = true,
    -- Lines shown at most for each comment in the panel.
    max_body_lines = 16,
    -- Viewed files disappear from the list until they change.
    hide_viewed = true,
    -- Symbol completion in the comment editor.
    complete = true,
    -- Timeline under the file list (gCt toggles it).
    timeline = true,
    -- Seconds between two refreshes from the server; false never.
    poll = 120,
  },
  keymaps = {
    -- The letter of every key group: ]C… [C… gC… <leader>C…
    letter = "C",
    -- Suffixes typed after the group prefix; false disables an entry, a
    -- list gives it several keys. See lua/diffpeek/config.lua for all of them.
    nav = { hunk = "h", file = "f", thread = "t", commit = "c" },
    view = { layout = "l", files = "f", tree = "F", comments = "c", --[[ … ]] },
    action = { comment = "c", reply = "r", submit = "s", --[[ … ]] },
  },
})
```

The full list of keys, with a comment for each one, is in
[`lua/diffpeek/config.lua`](lua/diffpeek/config.lua).

## Tests

```sh
./tests/run.sh
```

The tests build a throwaway repo with a local remote and fake `glab` and `gh`
executables, then run the suites in headless Neovim. They make no network
calls.
