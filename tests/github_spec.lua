local S = vim.env.S
vim.opt.rtp:append(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h"))
vim.o.columns, vim.o.lines = 220, 50
vim.env.PATH = S .. "/bin:" .. vim.env.PATH
vim.env.MOCK_GH_STATE = S .. "/state_gh_test.json"
vim.cmd("cd " .. S .. "/t/work")
local api = vim.api
local fails = 0
local function check(name, cond, extra)
  if not cond then fails = fails + 1 end
  print((cond and "ok   " or "FAIL ") .. name .. ((extra ~= nil and not cond) and ("  -> " .. (type(extra) == "string" and extra or vim.inspect(extra))) or ""))
end
local function reset_state(patch)
  local st = vim.json.decode(table.concat(vim.fn.readfile(S .. "/state0_gh.json"), "\n"))
  for k, v in pairs(patch or {}) do st[k] = v end
  vim.fn.writefile({ vim.json.encode(st) }, S .. "/state_gh_test.json.new")
  vim.uv.fs_rename(S .. "/state_gh_test.json.new", S .. "/state_gh_test.json")
end
local last_state
local function state()
  local ok, st = pcall(function()
    return vim.json.decode(table.concat(vim.fn.readfile(S .. "/state_gh_test.json"), "\n"), { luanil = { object = true, array = true } })
  end)
  if ok and st then last_state = st end
  return last_state
end
-- what changed something: REST posts and GraphQL mutations
local function writes()
  return vim.tbl_filter(function(l)
    if l.endpoint == "graphql" then return l.query:match("^%s*mutation") ~= nil end
    return l.method ~= "GET"
  end, state().log)
end
local function last_write() local w = writes(); return w[#w] or {} end
local function mutation(w) return w.query and w.query:match("^%s*mutation[^{]*{%s*(%w+)") end
local function wait(what, fn)
  local ok = vim.wait(8000, fn, 20)
  if not ok then check("wait: " .. what, false) end
  return ok
end
local notes = {}
vim.notify = function(msg, level) notes[#notes + 1] = { msg = msg, level = level } end
local function noted(pat)
  for _, n in ipairs(notes) do if n.msg:find(pat, 1, true) then return true end end
  return false
end
local pick
vim.ui.select = function(items, opts, cb) cb(pick and pick(items, opts) or nil) end
local input
vim.ui.input = function(opts, cb) cb(input and input(opts) or nil) end
vim.fn.confirm = function() return 1 end
local function keys(k) api.nvim_feedkeys(vim.keycode(k), "mx", false) end
local function composer_open() return api.nvim_buf_get_name(0):find("diffpeek://comment/", 1, true) ~= nil end
local function title() return composer_open() and api.nvim_win_get_config(0).title[1][1] or "" end
local function compose_submit(text)
  assert(composer_open(), "composer not open: " .. api.nvim_buf_get_name(0))
  api.nvim_buf_set_lines(0, 0, -1, false, vim.split(text, "\n"))
  keys("<Esc><C-s>")
end
local gen = 0
local function hook(rv)
  local orig = rv.refresh_ui
  rv.refresh_ui = function(...) orig(...); gen = gen + 1 end
end
local function settle(what, action)
  local before = gen
  action()
  return wait(what, function() return gen > before end)
end
local function text_of(buf) return table.concat(api.nvim_buf_get_lines(buf, 0, -1, false), "\n") end
local function panel_text(rv) return text_of(rv.panel_buf) end
local function has(text, needle) return text:find(needle, 1, true) ~= nil end
local function on_thread(rv, pred)
  api.nvim_set_current_win(rv.panel_win)
  for row, item in pairs(rv.panel_map) do
    if item.kind == "thread" and pred(item.thread) then
      return api.nvim_win_set_cursor(rv.panel_win, { row, 0 })
    end
  end
  error("thread not found in the panel")
end
local function marks(buf)
  return api.nvim_buf_get_extmarks(buf, api.nvim_get_namespaces().diffpeek_review, 0, -1, { details = true })
end
local function sh(cmd) return vim.trim(vim.fn.system(cmd)) end

local ok, err = xpcall(function()
  local dp = require("diffpeek")
  dp.setup({ review = { forges = "github", poll = false } })
  local config = require("diffpeek.config")
  local V = require("diffpeek.view")
  local base, head = sh("git merge-base main feature"), sh("git rev-parse feature")
  local function open_review(iid)
    dp.review(iid)
    wait("review view", function() return V.current() ~= nil and V.current().review ~= nil end)
    local view = V.current()
    hook(view.review)
    return view, view.review
  end

  ---------------------------------------------------------------- opening
  reset_state()
  local view, rv = open_review("#1")
  check("forge is GitHub", rv.forge.kind == "github" and rv.project.path == "o/r")
  check("refs fetched from refs/pull/1/head", sh("git rev-parse refs/diffpeek/mr/1") == head)
  check("base is the merge base of the target tip", rv.base_sha == base and rv.head_sha == head)
  check("me", rv.me == "me")
  local text = panel_text(rv)
  check("panel header", has(text, "#1 Add the feature") and has(text, "feature → main"), text)
  check("panel counts", has(text, "3 open · 1 resolved · 0 drafts"), text)
  check("threads by place", has(text, "line 22") and has(text, "line −33") and has(text, "General") and has(text, "(not in the diff)"), text)
  check("review summary and PR comment are general", has(text, "comment · @mario: LGTM apart") and has(text, "comment · @mario: General discussion"), text)
  check("outdated thread flagged", has(text, "outdated"), text)
  check("resolved thread", has(text, "line 4 · resolved"), text)
  local mb, ma = marks(api.nvim_win_get_buf(view.win_b)), marks(api.nvim_win_get_buf(view.win_a))
  check("sign on new line 22", #mb == 1 and mb[1][2] == 21, mb)
  check("sign on old line 33", #ma == 1 and ma[1][2] == 32, ma)
  check("files title", has(text_of(view.files_buf), "#1 Add the feature"))
  wait("timeline", function() return not rv.timeline.loading end)
  local tl = table.concat(api.nvim_buf_get_lines(rv.timeline.buf, 0, -1, false), "\n")
  check("timeline: commits, force-push, approval", has(tl, "force-pushed 1111111") and has(tl, "approved") and has(tl, "feature") and has(tl, "General discussion"), tl)
  local guide = table.concat(view:help_lines("Symbols"), "\n")
  check("guide speaks of pull requests", has(guide, "the pull request was opened") and has(guide, "GitHub keeps no versions"), guide)

  ---------------------------------------------------------------- comments sent right away
  api.nvim_set_current_win(view.win_b)
  api.nvim_win_set_cursor(view.win_b, { 21, 0 })
  rv:comment(false)
  check("composer: sent right away", has(title(), "sent right away"), title())
  settle("comment posted", function() compose_submit("Added line: ok?") end)
  local w = last_write()
  check("REST line comment", w.endpoint == "repos/o/r/pulls/1/comments" and w.body.line == 21 and w.body.side == "RIGHT" and w.body.commit_id == head and w.body.path == "a.txt" and w.body.start_line == nil, w)
  check("new thread shown", has(panel_text(rv), "Added line: ok?"))
  -- a removed line: LEFT
  api.nvim_set_current_win(view.win_a)
  api.nvim_win_set_cursor(view.win_a, { 5, 0 })
  rv:comment(true)
  settle("left comment", function() compose_submit("Why?") end)
  w = last_write()
  check("removed line goes LEFT", w.body.side == "LEFT" and w.body.line == 5, w.body)
  -- reply to a review thread
  api.nvim_set_current_win(view.win_a)
  api.nvim_win_set_cursor(view.win_a, { 33, 0 })
  rv:reply(false)
  settle("reply", function() compose_submit("It was dead code.") end)
  w = last_write()
  check("REST reply to the first comment", w.endpoint == "repos/o/r/pulls/1/comments/13/replies" and w.body.body == "It was dead code.", w)
  -- general comment, and an answer to a PR comment
  api.nvim_set_current_win(rv.panel_win)
  rv:comment(false)
  settle("general", function() compose_submit("Thanks!") end)
  w = last_write()
  check("general comment is a PR comment", w.endpoint == "repos/o/r/issues/1/comments" and w.body.body == "Thanks!", w)
  on_thread(rv, function(t) return t.notes[1].body == "General discussion about the PR" end)
  rv:reply(false)
  settle("quote reply", function() compose_submit("Agreed.") end)
  w = last_write()
  check("answer quotes the comment", w.endpoint == "repos/o/r/issues/1/comments" and w.body.body == "> General discussion about the PR\n\nAgreed.", w)

  ---------------------------------------------------------------- editing what you wrote
  on_thread(rv, function(t) return t.notes[1].body == "Thanks!" end)
  rv:edit()
  settle("PR comment edited", function() compose_submit("Thanks a lot!") end)
  w = last_write()
  check("updateIssueComment", mutation(w) == "updateIssueComment" and w.variables.body == "Thanks a lot!", w)
  on_thread(rv, function(t) return t.notes[1].body == "Why two lines here?" end)
  rv:edit()
  settle("review comment edited", function() compose_submit("Why two lines, really?") end)
  w = last_write()
  check("updatePullRequestReviewComment", mutation(w) == "updatePullRequestReviewComment" and w.variables.id == "PRRC_11", w)
  on_thread(rv, function(t) return t.notes[1].body == "Why?" end)
  settle("comment deleted", function() rv:delete() end)
  check("deletePullRequestReviewComment", mutation(last_write()) == "deletePullRequestReviewComment" and not has(panel_text(rv), "Why?"), last_write())

  ---------------------------------------------------------------- resolve
  on_thread(rv, function(t) return t.id == "PRRT_2" end)
  settle("resolved", function() rv:toggle_resolved() end)
  check("resolveReviewThread", mutation(last_write()) == "resolveReviewThread" and state().threads[2].isResolved == true, last_write())
  on_thread(rv, function(t) return t.id == "PRRT_2" end)
  settle("reopened", function() rv:toggle_resolved() end)
  check("unresolveReviewThread", mutation(last_write()) == "unresolveReviewThread" and state().threads[2].isResolved == false)

  ---------------------------------------------------------------- drafts: the pending review
  rv:submit()
  check("review started", rv.started == true)
  api.nvim_set_current_win(view.win_b)
  api.nvim_win_set_cursor(view.win_b, { 6, 0 })
  rv:comment(false)
  check("composer: draft", has(title(), "→ draft"), title())
  settle("draft", function() compose_submit("Draft one") end)
  local muts = vim.tbl_map(mutation, writes())
  check("pending review started, then the thread", muts[#muts - 1] == "addPullRequestReview" and muts[#muts] == "addPullRequestReviewThread", muts)
  check("draft shown", has(panel_text(rv), "1 draft") and rv.forge.pending[1] ~= nil, panel_text(rv))
  -- a range on the new side
  api.nvim_win_set_cursor(view.win_b, { 21, 0 })
  keys("Vj")
  rv:comment(false, true)
  settle("draft range", function() compose_submit("Range") end)
  w = last_write()
  check("range: startLine", mutation(w) == "addPullRequestReviewThread" and w.variables.startLine == 21 and w.variables.line == 22 and w.variables.side == "RIGHT" and w.variables.review == rv.forge.pending[1], w.variables)
  -- draft reply into an existing thread
  api.nvim_set_current_win(view.win_a)
  api.nvim_win_set_cursor(view.win_a, { 33, 0 })
  rv:reply(false)
  check("reply composer: draft", has(title(), "→ draft"), title())
  settle("draft reply", function() compose_submit("Draft reply") end)
  w = last_write()
  check("addPullRequestReviewThreadReply", mutation(w) == "addPullRequestReviewThreadReply" and w.variables.thread == "PRRT_2", w)
  check("draft reply flagged", has(panel_text(rv), "line −33 · ✎ draft reply") and has(panel_text(rv), "3 drafts"), panel_text(rv))
  -- general comments cannot be drafts on GitHub
  api.nvim_set_current_win(rv.panel_win)
  rv:comment(false)
  check("general: sent right away while reviewing", has(title(), "sent right away"), title())
  api.nvim_win_close(0, true)
  wait("composer closed", function() return not rv.composing end)
  -- edit, publish one, delete
  on_thread(rv, function(t) return t.draft_only and t.drafts[1].note == "Draft one" end)
  rv:edit()
  settle("draft edited", function() compose_submit("Draft one, reworked") end)
  check("draft edit", mutation(last_write()) == "updatePullRequestReviewComment" and last_write().variables.body == "Draft one, reworked")
  on_thread(rv, function(t) return t.draft_only and t.drafts[1].note == "Range" end)
  settle("draft deleted", function() rv:delete() end)
  check("draft delete", mutation(last_write()) == "deletePullRequestReviewComment" and has(panel_text(rv), "2 drafts"), panel_text(rv))
  api.nvim_set_current_win(view.win_a)
  api.nvim_win_set_cursor(view.win_a, { 33, 0 })
  settle("one draft published", function() rv:publish_draft() end)
  local ws = writes()
  check("published alone: sent again, then the draft deleted", ws[#ws - 1].endpoint == "repos/o/r/pulls/1/comments/13/replies" and ws[#ws - 1].body.body == "Draft reply" and mutation(ws[#ws]) == "deletePullRequestReviewComment", { ws[#ws - 1], ws[#ws] })
  check("1 draft left", has(panel_text(rv), "1 draft"), panel_text(rv))

  ---------------------------------------------------------------- submit
  pick = function(items) for _, it in ipairs(items) do if it[2] == "send_approve" then return it end end end
  settle("submitted", function() rv:submit() end)
  w = last_write()
  check("submitPullRequestReview APPROVE", mutation(w) == "submitPullRequestReview" and w.variables.event == "APPROVE" and w.variables.review ~= nil, w)
  check("no drafts left, review over", #rv.drafts == 0 and not rv.started and rv.forge.pending[1] == nil and noted("Pull request #1 approved."))
  -- request changes with no drafts: GitHub wants a summary
  pick = function(items) for _, it in ipairs(items) do if it[2] == "request_changes" then return it end end end
  rv.started = true
  input = nil
  notes = {}
  rv:submit()
  check("no summary, no request", noted("needs a summary") and mutation(last_write()) == "submitPullRequestReview")
  input = function() return "Please split this" end
  rv.started = true
  settle("changes requested", function() rv:submit() end)
  w = last_write()
  check("addPullRequestReview REQUEST_CHANGES with the summary", mutation(w) == "addPullRequestReview" and w.variables.event == "REQUEST_CHANGES" and w.variables.body == "Please split this" and w.variables.pr == "PR_1", w)
  pick, input = nil, nil

  ---------------------------------------------------------------- the rest
  on_thread(rv, function(t) return t.notes[1].body == "LGTM apart from the comments" end)
  notes = {}
  rv:delete()
  check("review summary: own only", noted("Nothing of yours to delete"))
  local opened
  vim.ui.open = function(url) opened = url end
  api.nvim_set_current_win(view.win_b)
  api.nvim_win_set_cursor(view.win_b, { 22, 0 })
  rv:browse()
  check("browse opens the comment's URL", opened == "https://github.example/o/r/pull/1#discussion_r11", opened)
  view:close()

  ---------------------------------------------------------------- picking, detection
  reset_state()
  local listed
  pick = function(items, opts) listed = opts.format_item(items[1]); return items[1] end
  view, rv = open_review()
  check("picker lists pull requests", listed and has(listed, "#1  Add the feature") and rv.iid == 1, listed)
  view:close()
  pick = nil
  -- both forges, glab missing: GitHub is found anyway
  config.options.review.forges = { "gitlab", "github" }
  config.options.review.glab = "no-such-glab"
  view, rv = open_review(1)
  check("falls back on gh", rv.forge.kind == "github")
  view:close()
  notes = {}
  config.options.review.gh = "no-such-gh"
  dp.review(1)
  wait("nothing usable", function() return noted("`no-such-glab` is not installed") and noted("`no-such-gh` is not installed") end)
  check("no stray tabs", #api.nvim_list_tabpages() == 1)
end, debug.traceback)
if not ok then print("ERROR " .. tostring(err)); fails = fails + 1 end
print(fails == 0 and "ALL OK" or (fails .. " FAILED"))
vim.cmd("qall!")
