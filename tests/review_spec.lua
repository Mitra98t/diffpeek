local S = vim.env.S
vim.opt.rtp:append(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h"))
vim.o.columns, vim.o.lines = 220, 50
vim.env.PATH = S .. "/bin:" .. vim.env.PATH
vim.env.MOCK_STATE = S .. "/state_test.json"
vim.cmd("cd " .. S .. "/t/work")
local api = vim.api
local fails = 0
local function check(name, cond, extra)
  if not cond then fails = fails + 1 end
  print((cond and "ok   " or "FAIL ") .. name .. ((extra ~= nil and not cond) and ("  -> " .. (type(extra) == "string" and extra or vim.inspect(extra))) or ""))
end
local function reset_state(patch)
  local st = vim.json.decode(table.concat(vim.fn.readfile(S .. "/state0.json"), "\n"))
  st.log = {}
  for k, v in pairs(patch or {}) do st[k] = v end
  vim.fn.writefile({ vim.json.encode(st) }, S .. "/state_test.json.new")
  vim.uv.fs_rename(S .. "/state_test.json.new", S .. "/state_test.json")
end
local last_state
local function state()
  -- the fake may be mid-write: fall back on the last good read
  local ok, st = pcall(function()
    return vim.json.decode(table.concat(vim.fn.readfile(S .. "/state_test.json"), "\n"), { luanil = { object = true, array = true } })
  end)
  if ok and st then last_state = st end
  return last_state
end
local function writes()
  return vim.tbl_filter(function(l) return l.method ~= "GET" end, state().log)
end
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
local pick -- picks among the items of vim.ui.select
vim.ui.select = function(items, opts, cb)
  cb(pick and pick(items, opts) or nil)
end
vim.fn.confirm = function() return 1 end
local function keys(k) api.nvim_feedkeys(vim.keycode(k), "mx", false) end
local function composer_open() return api.nvim_buf_get_name(0):find("diffpeek://comment/", 1, true) ~= nil end
local function title() return composer_open() and api.nvim_win_get_config(0).title[1][1] or "" end
-- types into the open composer and sends
local function compose_submit(text)
  assert(composer_open(), "composer not open: " .. api.nvim_buf_get_name(0))
  api.nvim_buf_set_lines(0, 0, -1, false, vim.split(text, "\n"))
  keys("<Esc><C-s>")
end
-- every action ends with a refresh_ui: wait for it instead of guessing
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
local function panel_row(rv, pred)
  for row, item in pairs(rv.panel_map) do if pred(item) then return row end end
end
local function on_thread(rv, pred)
  api.nvim_set_current_win(rv.panel_win)
  local row = panel_row(rv, function(i) return i.kind == "thread" and pred(i.thread) end)
  assert(row, "thread not found in the panel")
  api.nvim_win_set_cursor(rv.panel_win, { row, 0 })
end
local function marks(buf)
  return api.nvim_buf_get_extmarks(buf, api.nvim_get_namespaces().diffpeek_review, 0, -1, { details = true })
end
-- the timeline row (data) whose body contains `text`
local function trow_with(rv, text)
  for _, r in ipairs(rv.timeline.rows) do
    local body = r.chunks[3] and r.chunks[3][1] or ""
    if body:find(text, 1, true) then return r end
  end
end
local function mapped(lhs, mode) return vim.fn.maparg(lhs, mode or "n", false, true).buffer == 1 end
local function sh(cmd) return vim.trim(vim.fn.system(cmd)) end

local ok, err = xpcall(function()
  local dp = require("diffpeek")
  dp.setup()
  local V = require("diffpeek.view")
  local sha1 = require("diffpeek.util").sha1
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
  local view, rv = open_review(1)
  check("5 windows (files, timeline, old, new, comments)", #api.nvim_tabpage_list_wins(view.tab) == 5)
  check("refs fetched", sh("git rev-parse refs/diffpeek/mr/1") == head)
  check("base/head", rv.base_sha == base and rv.head_sha == head)
  check("sync: synced", rv.sync.state == "synced", rv.sync)
  check("me", rv.me == "me")
  local text = panel_text(rv)
  check("panel header", has(text, "!1 Add the feature") and has(text, "feature → main"), text)
  check("panel sync line", has(text, "local branch in sync with the remote"), text)
  check("panel counts", has(text, "5 open · 1 resolved · 0 drafts"), text)
  check("panel hint uses the grouped key", has(text, "<leader>Cs starts a review · gC? help"), text)
  check("threads listed by place", has(text, "line 22") and has(text, "line −33") and has(text, "General") and has(text, "(not in the diff)"), text)
  check("collapsed: first line + count only", has(text, "line 22 · @me: Why two lines here? (2)") and not has(text, "Second line of the comment") and not has(text, "Both are needed"), text)
  check("resolved marked", has(text, "line 4 · resolved · @mario: Old resolved"), text)
  check("system notes hidden", not has(text, "added 1 commit"))
  check("no warning when synced", not noted("remote state"))
  local mb, ma = marks(api.nvim_win_get_buf(view.win_b)), marks(api.nvim_win_get_buf(view.win_a))
  check("sign on new line 22", #mb == 1 and mb[1][2] == 21, mb)
  check("sign on old line 33", #ma == 1 and ma[1][2] == 32, ma)
  check("files title", has(text_of(view.files_buf), "!1 Add the feature"))
  check("review keys grouped under <leader>C", mapped("<leader>Cc") and mapped("<leader>Cr") and mapped("<leader>Cs") and mapped("<leader>Ce") and mapped("<leader>CD") and mapped("<leader>Cv") and mapped("]Ct") and mapped("gCc") and mapped("<leader>Cc", "x"))
  check("no bare review keys in the diff", not mapped("c") and not mapped("r") and not mapped("S") and not mapped("x") and not mapped("K"))
  local guide = table.concat(view:help_lines(), "\n")
  local symbols = table.concat(view:help_lines("Symbols"), "\n")
  check("guide explains the symbols", has(symbols, "File list") and has(symbols, "Timeline") and has(symbols, "Comments  also the signs") and has(symbols, "Diff") and has(symbols, "↻") and has(symbols, "▾ ▸") and has(symbols, "↳") and has(symbols, "outdated") and not has(symbols, "<leader>Cc"), symbols)
  local _, _, colors = view:help_lines("Symbols")
  check("guide symbols in their colors", vim.tbl_contains(vim.tbl_map(function(c) return c[3] end, vim.tbl_values(colors)), "DiffPeekThreadOpen"))
  check("guide covers the review keys", has(guide, "<leader>Cc") and has(guide, "<leader>Cv") and has(guide, "]Ct  [Ct") and has(guide, "<Tab> za") and has(guide, "<CR> o"), guide)

  ---------------------------------------------------------------- the guide, one page per tab
  api.nvim_set_current_win(view.win_b)
  keys("gC?")
  local hwin = api.nvim_get_current_win()
  local function hpage() return text_of(api.nvim_win_get_buf(hwin)) end
  check("guide: tabs at the top, Keys first", api.nvim_win_get_config(hwin).relative ~= "" and has(vim.wo[hwin].winbar, "1 Keys") and has(vim.wo[hwin].winbar, "3 Symbols") and has(hpage(), "<leader>Cc") and not has(hpage(), "outdated"), vim.wo[hwin].winbar)
  local hsize = { api.nvim_win_get_width(hwin), api.nvim_win_get_height(hwin) }
  keys("<Tab>")
  check("guide: <Tab> next page", has(hpage(), "Comments panel") and has(hpage(), "V… <CR>") and not has(hpage(), "<leader>Cc"), hpage())
  keys("3")
  check("guide: number keys", has(hpage(), "outdated") and has(vim.wo[hwin].winbar, "%#DiffPeekTabSel# 3 Symbols"), vim.wo[hwin].winbar)
  check("guide: same size on every page", vim.deep_equal(hsize, { api.nvim_win_get_width(hwin), api.nvim_win_get_height(hwin) }))
  keys("<S-Tab>")
  check("guide: <S-Tab> back", has(hpage(), "Comments panel"))
  V.help_click(4)
  check("guide: a click on a tab", has(hpage(), ":DiffPeekReview"))
  keys("q")
  keys("gC?")
  check("guide: reopens on the last page", has(text_of(0), ":DiffPeekReview"))
  keys("1")
  keys("q")
  check("guide closed", api.nvim_get_current_win() == view.win_b)

  ---------------------------------------------------------------- description
  api.nvim_set_current_win(view.win_b)
  check("description key", mapped("gCd") and has(guide, "gCd"))
  keys("gCd")
  local dbuf = api.nvim_get_current_buf()
  check("description float", api.nvim_win_get_config(0).relative ~= "" and api.nvim_buf_get_name(dbuf):find("diffpeek://mr/1/description.md", 1, true) ~= nil, api.nvim_buf_get_name(dbuf))
  check("description is read-only markdown", vim.bo[dbuf].filetype == "markdown" and not vim.bo[dbuf].modifiable and vim.bo[dbuf].readonly)
  local dtext = text_of(dbuf)
  check("description text", has(dtext, "# !1 Add the feature") and has(dtext, "`feature` → `main` · @mario") and has(dtext, "## Why") and has(dtext, "Adds **the feature**.") and not has(dtext, "\r"), dtext)
  check("description window: 2/3 wide, no wrap, markup concealed", api.nvim_win_get_width(0) == math.floor(vim.o.columns * 2 / 3) and not vim.wo.wrap and vim.wo.conceallevel == 3)
  local dlines, dwidth = api.nvim_buf_get_lines(dbuf, 0, -1, false), api.nvim_win_get_width(0) - 2
  local too_wide, item_rows = {}, 0
  for _, l in ipairs(dlines) do
    if not l:match("^|") and vim.fn.strdisplaywidth(l) > dwidth then too_wide[#too_wide + 1] = l end
    if l:match("^%- word0 ") or l:match("^  word%d") then item_rows = item_rows + 1 end
  end
  check("prose wrapped at the window, list continuation indented", #too_wide == 0 and item_rows >= 2, { too_wide = too_wide, rows = item_rows })
  check("table rows left alone", has(dtext, "| 1 | cell0 cell1") and has(dtext, "cell39 |"), dtext)
  keys("gCd")
  check("description toggles closed", api.nvim_get_current_win() == view.win_b and not api.nvim_buf_is_valid(dbuf))
  rv:toggle_description()
  keys("q")
  check("description closes with q", api.nvim_get_current_win() == view.win_b)

  ---------------------------------------------------------------- navigation
  api.nvim_set_current_win(view.win_b)
  api.nvim_win_set_cursor(view.win_b, { 22, 0 })
  local at = rv:threads_at_cursor()
  check("threads_at_cursor new 22", #at == 1 and at[1].id == "d1", #at)
  rv:show_threads(at)
  check("thread float", api.nvim_win_get_config(0).relative ~= "" and has(text_of(0), "Both are needed"), text_of(0))
  keys("q")
  check("float closed", api.nvim_get_current_win() == view.win_b)
  rv:jump_thread(1)
  check("next thread -> old 33", api.nvim_get_current_win() == view.win_a and api.nvim_win_get_cursor(view.win_a)[1] == 33, api.nvim_win_get_cursor(0))
  rv:jump_thread(1)
  check("next thread -> b.lua", view:entry().path == "b.lua" and api.nvim_win_get_cursor(view.win_b)[1] == 4, view:entry().path)
  rv:jump_thread(-1)
  check("prev thread -> back to a.txt", view:entry().path == "a.txt")
  -- moving in the panel: the diff follows, focus stays
  on_thread(rv, function(t) return t.id == "d7" end)
  rv:follow()
  check("follow -> ren_new.txt line 3", view:entry().path == "sub/ren_new.txt" and api.nvim_win_get_cursor(view.win_b)[1] == 3 and api.nvim_get_current_win() == rv.panel_win, view:entry().path)
  check("panel keys", mapped("<CR>") and mapped("<Tab>") and mapped("za") and mapped("o"))
  rv:jump_to_item(rv:item())
  check("<CR> goes to the code", api.nvim_get_current_win() == view.win_b)
  -- expand / collapse
  on_thread(rv, function(t) return t.id == "d1" end)
  rv:toggle_fold()
  text = panel_text(rv)
  check("expanded shows the whole discussion", has(text, "    Second line of the comment.") and has(text, "    Both are needed.") and has(text, "    @mario"), text)
  check("cursor stays on the thread", rv:item().thread.id == "d1")
  rv:toggle_fold()
  check("collapsed again", not has(panel_text(rv), "Second line of the comment"))

  ---------------------------------------------------------------- comment right away
  view:show(view:find("a.txt"))
  api.nvim_set_current_win(view.win_b)
  api.nvim_win_set_cursor(view.win_b, { 21, 0 })
  rv:comment(false)
  check("composer title: right away", has(title(), "a.txt:21 → sent right away"), title())
  local cfg = api.nvim_win_get_config(0)
  check("composer sits in the lower third", cfg.row >= vim.o.lines * 0.6 and cfg.row + cfg.height + 2 <= vim.o.lines - 1 and cfg.height >= 10, { row = cfg.row, height = cfg.height })

  ---------------------------------------------------------------- completion from the file's language servers
  local cbuf = api.nvim_get_current_buf()
  local abuf = vim.fn.bufnr(vim.fs.joinpath(rv.root, "a.txt"))
  local range = { start = { line = 0, character = 0 }, ["end"] = { line = 0, character = 1 } }
  local function fake_server()
    local srv, seq = {}, 0
    function srv.request(method, params, cb)
      seq = seq + 1
      local result = vim.NIL
      if method == "initialize" then
        result = { capabilities = { documentSymbolProvider = true, workspaceSymbolProvider = true } }
      elseif method == "textDocument/documentSymbol" then
        result = { { name = "Motor", kind = 5, range = range, selectionRange = range,
          children = { { name = "Move", kind = 6, range = range, selectionRange = range } } } }
      elseif method == "workspace/symbol" then
        result = { { name = params.query .. "Elsewhere", kind = 12, containerName = "util",
          location = { uri = vim.uri_from_fname(vim.fs.joinpath(rv.root, "lib/x.c")), range = range } },
          { name = params.query .. "System", kind = 12, location = { uri = "file:///usr/include/x.h", range = range } } }
      end
      vim.schedule(function() cb(nil, result) end)
      return true, seq
    end
    function srv.notify() return true end
    function srv.is_closing() return false end
    function srv.terminate() end
    return srv
  end
  check("commented file loaded", abuf > 0 and api.nvim_buf_is_loaded(abuf))
  vim.lsp.start({ name = "fake", cmd = fake_server, root_dir = rv.root }, { bufnr = abuf })
  wait("servers ready", function()
    return #vim.lsp.get_clients({ bufnr = abuf, name = "fake" }) == 1 and #vim.lsp.get_clients({ bufnr = cbuf, name = "diffpeek" }) == 1
  end)
  api.nvim_buf_set_lines(cbuf, 0, -1, false, { "see Mo" })
  local res = vim.lsp.buf_request_sync(cbuf, "textDocument/completion", { textDocument = { uri = vim.uri_from_bufnr(cbuf) }, position = { line = 0, character = 6 } }, 3000) or {}
  local got = {}
  for _, r in pairs(res) do
    for _, it in ipairs(r.result and r.result.items or {}) do
      got[it.label] = it.labelDetails and it.labelDetails.description or ""
    end
  end
  check("completion: symbols of the file", got.Motor == "" and got.Move == "Motor", got)
  check("completion: project symbols for the word, repo only", got.MoElsewhere == "util · lib/x.c" and got.MoSystem == nil, got)
  settle("comment posted", function() compose_submit("Added line: ok?") end)
  local w = writes()[1]
  check("POST discussions", w.method == "POST" and w.endpoint == "projects/7/merge_requests/1/discussions", w)
  check("position of an added line", w.body.body == "Added line: ok?" and vim.deep_equal(w.body.position, {
    position_type = "text", base_sha = base, start_sha = base, head_sha = head, old_path = "a.txt", new_path = "a.txt", new_line = 21,
  }), w.body)
  check("ui refreshed after post", has(panel_text(rv), "line 21 · @me: Added line: ok?") and #marks(api.nvim_win_get_buf(view.win_b)) == 2)
  local tr = trow_with(rv, "Added line: ok?")
  check("timeline updated after your comment", tr ~= nil and tr.icon == "●" and tr.chunks[1][1] == "@me" and tr.chunks[2][1] == " a.txt:21")

  ---------------------------------------------------------------- editing a published comment
  api.nvim_set_current_win(view.win_b)
  api.nvim_win_set_cursor(view.win_b, { 21, 0 })
  rv:edit()
  check("edit composer: published comment, prefilled", has(title(), "Edit published comment") and api.nvim_buf_get_lines(0, 0, -1, false)[1] == "Added line: ok?", title())
  settle("comment edited", function() compose_submit("Added line: is it ok?") end)
  w = writes()[#writes()]
  check("PUT note", w.method == "PUT" and w.endpoint:match("/discussions/disc%d+/notes/%d+$") and w.body.body == "Added line: is it ok?", w)
  check("edited text shown", has(panel_text(rv), "Added line: is it ok?"))
  check("timeline updated after the edit", trow_with(rv, "Added line: is it ok?") ~= nil and trow_with(rv, "Added line: ok?") == nil)
  api.nvim_set_current_win(view.win_a)
  api.nvim_win_set_cursor(view.win_a, { 33, 0 })
  notes = {}
  rv:edit()
  check("cannot edit someone else's comment", noted("Nothing of yours to edit") and not composer_open())

  ---------------------------------------------------------------- review with drafts
  rv:submit()
  check("review started", rv.started == true and has(panel_text(rv), "Review in progress · <leader>Cs to submit"))
  api.nvim_set_current_win(view.win_a)
  api.nvim_win_set_cursor(view.win_a, { 33, 0 })
  rv:reply(false)
  check("reply composer: draft", has(title(), "Reply to @mario → draft"), title())
  settle("draft reply", function() compose_submit("Yes, it was dead code.") end)
  w = writes()[#writes()]
  check("POST draft reply", w.endpoint:find("/draft_notes$") and w.body.in_reply_to_discussion_id == "d2" and w.body.note == "Yes, it was dead code." and w.body.position == nil, w)
  check("draft flagged in the panel", has(panel_text(rv), "line −33 · ✎ draft reply") and has(panel_text(rv), "1 draft"), panel_text(rv))
  tr = trow_with(rv, "Yes, it was dead code.")
  check("draft in the timeline, last", tr ~= nil and tr.icon == "✎" and rv.timeline.rows[#rv.timeline.rows] == tr and tr.thread.id == "d2")
  -- context line, from the old side
  api.nvim_set_current_win(view.win_a)
  api.nvim_win_set_cursor(view.win_a, { 25, 0 })
  rv:comment(false)
  settle("draft context", function() compose_submit("Context") end)
  w = writes()[#writes()]
  check("context line has both numbers", w.body.position.old_line == 25 and w.body.position.new_line == 27, w.body.position)
  -- multi-line selection in inline (removed + added line)
  view:set_layout("inline")
  api.nvim_set_current_win(view.win_b)
  api.nvim_win_set_cursor(view.win_b, { 5, 0 })
  keys("Vj")
  rv:comment(false, true)
  settle("draft range", function() compose_submit("Range") end)
  w = writes()[#writes()]
  check("range position", w.body.position.new_line == 5 and w.body.position.old_line == nil and vim.deep_equal(w.body.position.line_range, {
    start = { line_code = sha1("a.txt") .. "_5_5", type = "old", old_line = 5 },
    ["end"] = { line_code = sha1("a.txt") .. "_6_5", type = "new", new_line = 5 },
  }), w.body.position)
  -- 2 original threads + immediate comment (21) + context draft (27) + range draft (5)
  check("inline signs (no duplicates)", #marks(api.nvim_win_get_buf(view.win_b)) == 5, #marks(api.nvim_win_get_buf(view.win_b)))
  view:set_layout("split")

  ---------------------------------------------------------------- edit / delete / publish a draft
  on_thread(rv, function(t) return t.draft_only and t.drafts[1].note == "Context" end)
  check("draft collapsed in the panel", has(panel_text(rv), "line 27 · draft: Context"), panel_text(rv))
  rv:edit()
  check("edit composer: draft, prefilled", has(title(), "Edit draft") and api.nvim_buf_get_lines(0, 0, -1, false)[1] == "Context", title())
  settle("draft edited", function() compose_submit("Context, reworked") end)
  check("draft edited", has(panel_text(rv), "draft: Context, reworked"))
  on_thread(rv, function(t) return t.draft_only and t.drafts[1].note == "Range" end)
  settle("draft deleted", function() rv:delete() end)
  check("draft deleted", #rv.drafts == 2)
  on_thread(rv, function(t) return t.draft_only and t.drafts[1].note == "Context, reworked" end)
  settle("single draft published", function() rv:publish_draft() end)
  check("single draft published", #rv.drafts == 1 and #rv.discussions == 10)
  -- ...and a published comment of mine can be deleted too
  on_thread(rv, function(t) return t.notes[1] and t.notes[1].body == "Context, reworked" end)
  settle("published comment deleted", function() rv:delete() end)
  w = writes()[#writes()]
  check("DELETE note", w.method == "DELETE" and w.endpoint:match("/discussions/disc%d+/notes/%d+$") and #rv.discussions == 9, w)

  ---------------------------------------------------------------- reply to all + submit
  local asked
  pick = function(items, opts) asked = opts.prompt; for _, it in ipairs(items) do if type(it) == "table" and it[2] == "send_approve" then return it end end end
  rv:reply_all()
  -- waiting: d1 (mario spoke last), d7, d6, d4 — not d2 (draft pending), not the ones I wrote
  check("reply-all 1/4", has(title(), "1/4"), title())
  compose_submit("Answer one")
  wait("reply-all step 2", function() return has(title(), "2/4") end)
  check("diff followed to thread 2", view:entry().path == "sub/ren_new.txt", view:entry().path)
  vim.cmd("stopinsert")
  keys("<Tab>") -- skip
  wait("reply-all step 3", function() return has(title(), "3/4") end)
  compose_submit("Answer three")
  wait("reply-all step 4", function() return has(title(), "4/4") end)
  compose_submit("Answer four")
  wait("review sent + approved", function() return state().approved == true and rv.started == false and has(panel_text(rv), "0 drafts") end)
  check("no drafts left", #rv.drafts == 0)
  check("submit prompt shown", asked == "Review !1", asked)
  local st = state()
  local function replies(id) for _, d in ipairs(st.discussions) do if d.id == id then return #d.notes end end end
  check("replies published", replies("d1") == 3 and replies("d2") == 2 and replies("d7") == 1 and replies("d4") == 2 and replies("d6") == 2, { replies("d1"), replies("d2"), replies("d7"), replies("d4"), replies("d6") })
  local log = vim.tbl_map(function(l) return l.method .. " " .. l.endpoint:gsub("^projects/7/merge_requests/1", "") end, writes())
  check("bulk publish + approve called", vim.tbl_contains(log, "POST /draft_notes/bulk_publish") and vim.tbl_contains(log, "POST /approve"), log)
  pick = nil

  ---------------------------------------------------------------- submit + request changes
  local offered = {}
  local function choose(action)
    pick = function(items)
      offered = vim.tbl_map(function(it) return it[2] end, items)
      for _, it in ipairs(items) do if it[2] == action then return it end end
    end
  end
  rv.started = true
  view:show(view:find("a.txt"))
  api.nvim_set_current_win(view.win_b)
  api.nvim_win_set_cursor(view.win_b, { 23, 0 })
  rv:comment(false)
  settle("draft for request changes", function() compose_submit("Please split this") end)
  check("kept as draft", #rv.drafts == 1, #rv.drafts)
  choose("send_request_changes")
  settle("submitted with request changes", function() rv:submit() end)
  wait("review sent + changes requested", function() return state().changes_requested == true and rv.started == false and #rv.drafts == 0 end)
  check("submit offers request changes", vim.tbl_contains(offered, "send_request_changes"), offered)
  local gql = vim.tbl_filter(function(l) return l.endpoint == "graphql" end, writes())
  check("GraphQL mutation with the project path", #gql == 1 and gql[1].body.variables.projectPath == "group/proj" and gql[1].body.variables.iid == "1", gql)
  check("draft published before", writes()[#writes() - 1].endpoint:match("/draft_notes/bulk_publish$") ~= nil, writes()[#writes() - 1])
  check("notified", noted("Changes requested on merge request !1"))
  -- without drafts: request changes alone
  local st2 = state(); st2.changes_requested = nil
  vim.fn.writefile({ vim.json.encode(st2) }, S .. "/state_test.json")
  rv.started = true
  choose("request_changes")
  settle("changes requested alone", function() rv:submit() end)
  wait("changes requested, no drafts", function() return state().changes_requested == true and rv.started == false end)
  check("no-draft menu offers request changes", vim.tbl_contains(offered, "request_changes") and vim.tbl_contains(offered, "approve"), offered)
  pick = nil

  ---------------------------------------------------------------- resolve
  view:show(view:find("a.txt"))
  api.nvim_set_current_win(view.win_b)
  api.nvim_win_set_cursor(view.win_b, { 22, 0 })
  settle("resolved", function() rv:toggle_resolved() end)
  check("resolved", rv.threads[1].resolved == true)
  w = writes()[#writes()]
  check("PUT resolve", w.method == "PUT" and w.endpoint:find("/discussions/d1$") and w.body.resolved == true, w)

  ---------------------------------------------------------------- server error
  notes = {}
  rv:send({ kind = "reply", thread = { id = "nope" } }, "x", true, function() end)
  wait("server error surfaced", function() return noted("GitLab rejected the comment: 404 Discussion Not Found") end)

  ---------------------------------------------------------------- new file: plain, and its positions
  view:show(view:find("new.txt"))
  check("new file: one plain column", #api.nvim_tabpage_list_wins(view.tab) == 4 and vim.wo[view.win_b].diff == false and has(vim.wo[view.win_b].winbar, "new file"), vim.wo[view.win_b].winbar)
  api.nvim_set_current_win(view.win_b)
  api.nvim_win_set_cursor(view.win_b, { 1, 0 })
  keys("Vjj")
  rv:comment(true, true)
  settle("comment on new file", function() compose_submit("Whole new file") end)
  w = writes()[#writes()]
  check("new file range position", w.body.position.new_line == 3 and w.body.position.old_line == nil and w.body.position.old_path == "new.txt" and vim.deep_equal(w.body.position.line_range, {
    start = { line_code = sha1("new.txt") .. "_0_1", type = "new", new_line = 1 },
    ["end"] = { line_code = sha1("new.txt") .. "_0_3", type = "new", new_line = 3 },
  }), w.body.position)
  check("sign on the new file", #marks(api.nvim_win_get_buf(view.win_b)) == 1)

  ---------------------------------------------------------------- viewed files
  local viewed_file = vim.fn.stdpath("state") .. "/diffpeek/viewed.json"
  check("viewed store is sandboxed", vim.startswith(viewed_file, S), viewed_file)
  view:show(view:find("a.txt"))
  api.nvim_set_current_win(view.win_b)
  rv:toggle_viewed()
  check("viewed: moves on to the next file", view:entry().path == "b.lua" and view.files[1].viewed == true, view:entry().path)
  local files_text = text_of(view.files_buf)
  check("viewed: hidden from the list", not has(files_text, "a.txt") and has(files_text, "1 viewed file hidden") and has(files_text, "✓1"), files_text)
  view:jump_file(-1)
  check("viewed: skipped while navigating", view:entry().path == "sub/ren_new.txt", view:entry().path)
  rv:toggle_hide_viewed()
  check("viewed: shown on demand, with a mark", has(text_of(view.files_buf), "✓M a.txt"), text_of(view.files_buf))
  rv:toggle_hide_viewed()
  -- from the file list: the file under the cursor
  api.nvim_set_current_win(view.files_win)
  api.nvim_win_set_cursor(view.files_win, { view.idx_rows[view:find("bin.dat")], 0 })
  rv:toggle_viewed()
  check("viewed from the list", view.files[view:find("bin.dat")].viewed == true and has(text_of(view.files_buf), "2 viewed files hidden") and view:entry().path == "sub/ren_new.txt")
  -- a discussion on a viewed file is still reachable
  rv:jump_to_thread(rv.threads[1], true)
  check("thread in a viewed file still opens it", view:entry().path == "a.txt" and has(text_of(view.files_buf), "✓M a.txt"))
  view:close()
  view, rv = open_review(1)
  check("next time: viewed files stay out of the way", view:entry().path == "b.lua" and view.files[1].viewed == true and not has(text_of(view.files_buf), "a.txt"), view:entry().path)
  view:close()
  -- the file changes after it was viewed: it comes back
  local store = vim.json.decode(table.concat(vim.fn.readfile(viewed_file), "\n"))
  local key = next(store)
  store[key]["a.txt"] = "0000:1111"
  vim.fn.writefile({ vim.json.encode(store) }, viewed_file)
  view, rv = open_review(1)
  check("changed since viewed: shown again, flagged", view:entry().path == "a.txt" and view.files[1].changed_since_viewed == true and has(text_of(view.files_buf), "↻M a.txt"), text_of(view.files_buf))
  view:show(view:find("bin.dat"))
  api.nvim_set_current_win(view.win_b)
  rv:toggle_viewed()
  check("un-viewing", view.files[view:find("bin.dat")].viewed == false)
  view:close()
  check("closed", #api.nvim_list_tabpages() == 1)
  vim.fn.delete(viewed_file)

  ---------------------------------------------------------------- live buffers: the checked-out branch is the MR
  sh("git checkout -q feature")
  reset_state()
  view, rv = open_review(1)
  local bbuf = api.nvim_win_get_buf(view.win_b)
  check("right side is the real file", vim.bo[bbuf].buftype == "" and api.nvim_buf_get_name(bbuf):find("/a.txt$") ~= nil and has(vim.wo[view.win_b].winbar, "= working tree"), vim.wo[view.win_b].winbar)
  check("left side is a copy of the target", vim.bo[api.nvim_win_get_buf(view.win_a)].buftype == "nofile")
  check("sign placed on the real buffer", #marks(bbuf) == 1 and marks(bbuf)[1][2] == 21, vim.tbl_map(function(m) return { m[2], m[4].sign_text, m[4].virt_text and m[4].virt_text[1][1] } end, marks(bbuf)))
  api.nvim_set_current_win(view.win_b)
  check("grouped keys on the real buffer, nothing bare", mapped("<leader>Cc") and mapped("]Ch") and mapped("gCl") and not mapped("c") and not mapped("r"))
  api.nvim_win_set_cursor(view.win_b, { 21, 0 })
  rv:comment(true)
  settle("comment from live buffer", function() compose_submit("From the real file") end)
  w = writes()[#writes()]
  check("live buffer: same position as GitLab", w.body.position.new_line == 21 and w.body.position.head_sha == head and w.body.position.old_line == nil, w.body.position)
  -- editing the file shifts its lines: commenting is refused until a refresh
  api.nvim_set_current_win(view.win_b)
  api.nvim_buf_set_lines(bbuf, 0, 0, false, { "local edit" })
  notes = {}
  rv:comment(true)
  check("edited live buffer: comment refused", noted("was edited after it was opened here") and not composer_open(), notes)
  settle("refresh", function() view:refresh() end)
  check("after refresh: read-only copy of the remote", vim.bo[api.nvim_win_get_buf(view.win_b)].buftype == "nofile" and api.nvim_buf_line_count(api.nvim_win_get_buf(view.win_b)) == 41)
  view:close()
  check("real buffer left clean", api.nvim_buf_is_valid(bbuf) and #marks(bbuf) == 0 and not api.nvim_buf_call(bbuf, function() return mapped("<leader>Cc") end))
  vim.cmd("bwipeout! " .. bbuf)

  ---------------------------------------------------------------- local != remote
  sh("echo x >> new.txt && git commit -qam local-only")
  reset_state()
  notes = {}
  view, rv = open_review(1)
  check("sync: ahead 1", rv.sync.state == "ahead" and rv.sync.ahead == 1 and rv.sync.on_branch, rv.sync)
  check("warned about local != remote", noted("local is 1 commit ahead (not pushed)"), notes)
  check("panel warns", has(panel_text(rv), "⚠ local is 1 commit ahead"))
  check("winbar warns", has(vim.wo[view.win_b].winbar, "local is 1 commit ahead"), vim.wo[view.win_b].winbar)
  view:show(view:find("new.txt"))
  check("changed locally: the remote copy is shown", vim.bo[api.nvim_win_get_buf(view.win_b)].buftype == "nofile" and api.nvim_buf_line_count(api.nvim_win_get_buf(view.win_b)) == 3)
  view:close()
  sh("git reset -q --hard HEAD~1 && git checkout -q main")

  ---------------------------------------------------------------- no draft notes on the server
  reset_state({ no_drafts = true })
  view, rv = open_review(1)
  check("drafts unsupported detected", rv.drafts_supported == false)
  notes = {}
  rv:submit()
  check("submit warns", noted("does not support drafts"))
  check("comments go out right away", rv:sends_now(false) == true)
  view:close()

  ---------------------------------------------------------------- polling the remote
  reset_state()
  view, rv = open_review(1)
  local tl = rv.timeline
  wait("timeline loaded", function() return not tl.loading end)
  check("poll: every 2 minutes by default", rv.poll_timer ~= nil and require("diffpeek.config").options.review.poll == 120)
  check("timeline: one push", has(vim.wo[tl.win].winbar, "1 push"), vim.wo[tl.win].winbar)
  -- someone answers on GitLab: the next poll brings it in
  local st = state()
  for _, d in ipairs(st.discussions) do
    if d.id == "d2" then
      d.notes[#d.notes + 1] = { id = 90, type = "DiffNote", body = "Removed on purpose.", author = { id = 2, username = "mario" },
        created_at = "2026-11-29T10:00:00.000Z", system = false, resolvable = true, resolved = false, position = d.notes[1].position }
    end
  end
  vim.fn.writefile({ vim.json.encode(st) }, S .. "/state_test.json")
  notes = {}
  settle("poll: new comment", function() rv:poll() end)
  wait("poll done", function() return not rv.polling end)
  check("poll: new comment announced", noted("!1: 1 new comment from @mario"), notes)
  check("poll: in the timeline", trow_with(rv, "Removed on purpose.") ~= nil)
  check("poll: in the comments", vim.tbl_contains(vim.tbl_map(function(t) return #t.notes end, vim.tbl_filter(function(t) return t.id == "d2" end, rv.threads)), 2))
  notes = {}
  settle("poll: nothing new", function() rv:poll() end)
  wait("poll done", function() return not rv.polling end)
  check("poll: quiet when nothing changed", #notes == 0, notes)

  ---------------------------------------------------------------- timeline: changes from a point on
  -- v2, a second push: a line added at the top of a.txt and an edit two lines
  -- below the line of discussion d1 (written on v1, line 22)
  view:show(view:find("a.txt"))
  api.nvim_set_current_win(view.win_b)
  api.nvim_win_set_cursor(view.win_b, { 30, 0 })
  sh("git checkout -q feature")
  local lines = vim.fn.readfile("a.txt")
  lines[23] = lines[23] .. ", after review"
  table.insert(lines, 2, "inserted in v2")
  vim.fn.writefile(lines, "a.txt")
  sh("git commit -qam second && git push -q origin feature")
  local v1, v2 = head, sh("git rev-parse HEAD")
  sh("git -C " .. S .. "/t/origin.git update-ref refs/merge-requests/1/head " .. v2)
  sh("git checkout -q main")
  st = state()
  st.mr.sha, st.mr.diff_refs.head_sha = v2, v2
  st.versions = {
    { id = 2, head_commit_sha = v2, base_commit_sha = base, start_commit_sha = base, created_at = "2026-11-30T09:00:00.000Z" },
    st.versions[1],
  }
  vim.fn.writefile({ vim.json.encode(st) }, S .. "/state_test.json")
  -- the poll finds the new commits and moves the diff on, cursor included
  notes = {}
  rv:poll()
  wait("poll: new head", function() return rv.head_sha == v2 and not rv.polling and tl.map and has(text_of(tl.buf), "v2") end)
  check("poll: new commits announced", noted("!1 has new commits"), notes)
  check("poll: the diff goes up to the new head", view:entry().path == "a.txt" and vim.deep_equal(view:hunks(view:entry()), { { 5, 1, 5, 1 }, { 20, 0, 21, 2 }, { 33, 1, 34, 0 } }) == false and api.nvim_buf_get_lines(api.nvim_win_get_buf(view.win_b), 1, 2, false)[1] == "inserted in v2", view:hunks(view:entry()))
  check("poll: cursor carried onto the new head", api.nvim_win_get_cursor(view.win_b)[1] == 31 and api.nvim_get_current_win() == view.win_b, api.nvim_win_get_cursor(view.win_b))
  check("poll: no stale warning", not rv.stale and not has(panel_text(rv), "reopen the review"))
  local ttext = text_of(tl.buf)
  local function trow(pred) for row, r in pairs(tl.map) do if pred(r) then return row end end end
  local tpos, fpos = api.nvim_win_get_position(tl.win), api.nvim_win_get_position(view.files_win)
  check("timeline: under the file list, same column", tpos[2] == fpos[2] and tpos[1] > fpos[1], { tpos, fpos })
  check("timeline: pushes with their commits", has(ttext, "↑ v1 · 1 commit") and has(ttext, "↑ v2 · 1 commit") and has(ttext, "· " .. sh("git rev-parse --short " .. v2) .. " second") and has(ttext, " feature"), (ttext:gsub("\n", " | ")))
  local r_v1, r_d1, r_reply, r_v2 = trow(function(r) return r.key == "v1" end), trow(function(r) return r.thread and r.thread.id == "d1" and r.icon == "●" end), trow(function(r) return r.thread and r.thread.id == "d1" and r.icon == "↳" end), trow(function(r) return r.key == "v2" end)
  check("timeline: oldest first, comments between the pushes", r_v1 and r_d1 and r_reply and r_v2 and r_v1 < r_d1 and r_d1 < r_reply and r_reply < r_v2, ttext)
  check("timeline: comment rows", has(ttext, "● @me a.txt:22 Why two lines") and has(ttext, "↳ @mario a.txt:22 Both are"), ttext)
  check("timeline: push notes left to the versions", not has(ttext, "added 1 commit"), ttext)
  check("timeline: winbar", has(vim.wo[tl.win].winbar, "Timeline") and has(vim.wo[tl.win].winbar, "2 pushes"), vim.wo[tl.win].winbar)
  -- d1 was written on v1: it lands on its line in v2, and it is not outdated
  check("comment carried to v2", #vim.tbl_filter(function(m) return m[2] == 22 end, marks(api.nvim_win_get_buf(view.win_b))) == 1 and not has(panel_text(rv), "line 22 · outdated"), panel_text(rv))

  -- <CR> on v2: what that push changed
  api.nvim_set_current_win(tl.win)
  api.nvim_win_set_cursor(tl.win, { r_v2, 0 })
  settle("changes since v1", function() keys("<CR>") end)
  check("range: only what came after v1", rv.range and rv.range.sha == v1 and #view.files == 1 and view:entry().path == "a.txt" and view.labels.a == "v1", vim.tbl_map(function(e) return e.path end, view.files))
  check("range: hunks v1 → v2", vim.deep_equal(view:hunks(view:entry()), { { 1, 0, 2, 1 }, { 23, 1, 24, 1 } }), view:hunks(view:entry()))
  check("range: said in the file list and the comments", has(text_of(view.files_buf), "changes since v1") and has(panel_text(rv), "▶ changes since v1 · gCa all"), panel_text(rv))
  check("range: unchanged files flagged", has(panel_text(rv), "b.lua  (unchanged since v1)"), panel_text(rv))
  check("range: focus stays in the timeline, the point is marked", api.nvim_get_current_win() == tl.win and has(vim.wo[tl.win].winbar, "changes since v1") and tl.selected == "v2")
  -- clicking a comment in the right column: where it applies now
  on_thread(rv, function(t) return t.id == "d1" end)
  rv.followed = nil
  rv:follow()
  check("comment followed to its line after the changes", view:entry().path == "a.txt" and api.nvim_win_get_cursor(view.win_b)[1] == 23, api.nvim_win_get_cursor(view.win_b))
  check("comment flagged: the code next to it changed", has(panel_text(rv), "line 22 · changed"), panel_text(rv))
  -- commenting from a range: the position belongs to the whole MR diff
  api.nvim_set_current_win(view.win_b)
  api.nvim_win_set_cursor(view.win_b, { 24, 0 })
  rv:comment(true)
  settle("comment from a range", function() compose_submit("Better now") end)
  w = writes()[#writes()]
  check("range comment: position on the MR diff", w.body.position.new_line == 24 and w.body.position.old_line == nil and w.body.position.base_sha == base and w.body.position.head_sha == v2, w.body.position)
  api.nvim_set_current_win(view.win_a)
  api.nvim_win_set_cursor(view.win_a, { 23, 0 })
  notes = {}
  rv:comment(true)
  check("range: old side refused", noted("are not in the merge request diff") and not composer_open(), notes)

  -- gCa: everything again
  api.nvim_set_current_win(view.win_b)
  settle("all changes", function() keys("gCa") end)
  check("gCa: all the changes", rv.range == nil and #view.files == 6 and view.labels.a == "main" and not has(panel_text(rv), "changes since") and tl.selected == nil, #view.files)
  -- <CR> on a comment: the changes after it, with the comment in sight
  api.nvim_set_current_win(tl.win)
  api.nvim_win_set_cursor(tl.win, { trow(function(r) return r.thread and r.thread.id == "d1" and r.icon == "●" end), 0 })
  settle("from a comment", function() keys("<CR>") end)
  check("from a comment: changes since the push it saw", rv.range and rv.range.sha == v1 and api.nvim_win_get_cursor(view.win_b)[1] == 23 and rv:item() and rv:item().thread.id == "d1", rv.range)
  api.nvim_win_set_cursor(tl.win, { trow(function(r) return r.chunks[3] and has(r.chunks[3][1], "Better now") end), 0 })
  notes = {}
  keys("<CR>")
  check("after the last push: nothing to show", noted("Nothing changed after this point") and rv.range.sha == v1, notes)
  keys("y")
  check("y on a comment: no commit", noted("No commit on this line"))
  api.nvim_win_set_cursor(tl.win, { r_v2, 0 })
  keys("y")
  check("y on a push copies its head", vim.fn.getreg('"') == v2)

  -- V on a part of the timeline: only the changes made there
  local function select_rows(a, b)
    api.nvim_set_current_win(tl.win)
    api.nvim_win_set_cursor(tl.win, { a, 0 })
    keys("V" .. (b > a and ((b - a) .. "j") or "") .. "<CR>")
  end
  r_v1 = trow(function(r) return r.key == "v1" end)
  settle("part: v1 alone", function() select_rows(r_v1, r_v1) end)
  check("part: one push alone", rv.range and rv.range.sha == base and rv.range.head == v1 and view.labels.a == "base" and view.labels.b == "v1" and #view.files == 6 and rv.range.title == "changes base → v1", rv.range)
  check("part: said in the panel, both ends marked", has(panel_text(rv), "▶ changes base → v1") and tl.selected == "v1" and tl.selected_to == "v1" and has(vim.wo[tl.win].winbar, "base → v1"))
  on_thread(rv, function(t) return t.id == "d1" end)
  rv.followed = nil
  rv:follow()
  check("part: comment written on v1 at its own line", api.nvim_win_get_cursor(view.win_b)[1] == 22, api.nvim_win_get_cursor(view.win_b))
  api.nvim_set_current_win(view.win_b)
  api.nvim_win_set_cursor(view.win_b, { 22, 0 })
  rv:comment(true)
  settle("comment from a part", function() compose_submit("Still there in v2") end)
  w = writes()[#writes()]
  check("part comment: line carried onto the head", w.body.position.new_line == 23 and w.body.position.head_sha == v2, w.body.position)
  api.nvim_set_current_win(view.win_b)
  api.nvim_win_set_cursor(view.win_b, { 23, 0 })
  notes = {}
  rv:comment(true)
  check("part comment: a line changed later is refused", noted("changed after v1") and not composer_open(), notes)
  settle("part: one commit", function() select_rows(trow(function(r) return r.key == "c:" .. v1 end), trow(function(r) return r.key == "c:" .. v1 end)) end)
  check("part: one commit alone", rv.range and rv.range.head == v1 and rv.range.title == "commit " .. sh("git rev-parse --short " .. v1), rv.range)
  notes = {}
  select_rows(r_d1, r_reply)
  check("part: nothing pushed between two comments", noted("Nothing changed in this part of the timeline"), notes)
  settle("part: up to the head", function() select_rows(r_v1, r_v2) end)
  check("part reaching the head: as from its first row", rv.range == nil and #view.files == 6 and view.labels.b == "feature (remote)", rv.range)

  -- the panels of the left column
  api.nvim_set_current_win(view.win_b)
  keys("gCt")
  check("gCt hides the timeline", rv:timeline_win() == nil)
  keys("gCf")
  keys("gCt")
  check("timeline alone in the column", rv:timeline_win() ~= nil and api.nvim_win_get_height(rv:timeline_win()) > 30)
  keys("gCf")
  tpos, fpos = api.nvim_win_get_position(rv:timeline_win()), api.nvim_win_get_position(view.files_win)
  check("file list back above the timeline", tpos[2] == fpos[2] and tpos[1] > fpos[1], { tpos, fpos })
  view:close()
  sh("git -C " .. S .. "/t/origin.git update-ref refs/merge-requests/1/head " .. v1)
  sh("git branch -qf feature " .. v1 .. " && git push -qf origin feature")

  ---------------------------------------------------------------- MR list + errors
  reset_state()
  pick = function(items) return items[1] end
  view, rv = open_review()
  check("picker opened the MR", rv.iid == 1)
  view:close()
  notes = {}
  dp.review(99)
  wait("missing MR", function() return noted("!99 is not available") end)
  require("diffpeek.config").options.review.glab = "no-such-glab"
  notes = {}
  -- only GitLab: the real gh must not be asked about the test repo
  require("diffpeek.config").options.review.forges = "gitlab"
  dp.review(1)
  wait("glab missing", function() return noted("`no-such-glab` is not installed") end)
  check("no stray tabs", #api.nvim_list_tabpages() == 1)
end, debug.traceback)
if not ok then print("ERROR " .. tostring(err)); fails = fails + 1 end
print(fails == 0 and "ALL OK" or (fails .. " FAILED"))
vim.cmd("qall!")
