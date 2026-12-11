local S = vim.env.S
vim.opt.rtp:append(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h"))
vim.o.columns, vim.o.lines = 200, 50
vim.cmd("cd " .. S .. "/t/work")
local fails = 0
local function check(name, cond, extra)
  if not cond then fails = fails + 1 end
  print((cond and "ok   " or "FAIL ") .. name .. (extra and ("  -> " .. tostring(extra)) or ""))
end
local ok, err = xpcall(function()
  local dp = require("diffpeek")
  dp.setup()
  local V = require("diffpeek.view")
  local api = vim.api

  -- 1. rev vs rev, split
  local view = dp.open({ "main", "feature" })
  check("view opened", view ~= nil and #api.nvim_list_tabpages() == 2)
  check("6 files", #view.files == 6, vim.inspect(vim.tbl_map(function(e) return e.status .. " " .. e.path end, view.files)))
  check("3 windows (files, a, b)", #api.nvim_tabpage_list_wins(view.tab) == 3)
  check("first file a.txt", view:entry().path == "a.txt")
  -- the repo is on `main`: the left revision is the working tree file, shown live
  local abuf = api.nvim_win_get_buf(view.win_a)
  check("left side is the real file (identical to main)", vim.bo[abuf].buftype == "" and api.nvim_buf_get_name(abuf):find("a.txt$") ~= nil and vim.wo[view.win_a].winbar:find("= working tree", 1, true) ~= nil, vim.wo[view.win_a].winbar)
  check("right side is a read-only copy", vim.bo[api.nvim_win_get_buf(view.win_b)].buftype == "nofile")
  check("diff mode on both", vim.wo[view.win_a].diff and vim.wo[view.win_b].diff)
  check("removed lines not green on the old side", vim.wo[view.win_a].winhighlight == "DiffAdd:DiffPeekRemoved" and vim.wo[view.win_b].winhighlight == "", vim.wo[view.win_a].winhighlight)
  local removed, delete = api.nvim_get_hl(0, { name = "DiffPeekRemoved" }), api.nvim_get_hl(0, { name = "DiffDelete", link = false })
  check("DiffPeekRemoved: DiffDelete's background only", removed.bg == delete.bg and removed.fg == nil, removed)
  check("hunks a.txt", vim.deep_equal(view:hunks(view:entry()), { {5,1,5,1}, {20,0,21,2}, {33,1,34,0} }), vim.inspect(view:hunks(view:entry())))
  check("cursor on first hunk", api.nvim_win_get_cursor(view.win_b)[1] == 5, api.nvim_win_get_cursor(view.win_b)[1])
  check("focus in win_b", api.nvim_get_current_win() == view.win_b)
  view:jump_hunk(1)
  check("next hunk -> 21", api.nvim_win_get_cursor(view.win_b)[1] == 21, api.nvim_win_get_cursor(view.win_b)[1])
  check("left follows -> 21 (counterpart)", api.nvim_win_get_cursor(view.win_a)[1] == 21, api.nvim_win_get_cursor(view.win_a)[1])
  view:jump_hunk(1)
  check("next hunk -> 35 (after deletion)", api.nvim_win_get_cursor(view.win_b)[1] == 35, api.nvim_win_get_cursor(view.win_b)[1])
  view:jump_hunk(1)
  check("next hunk crosses to b.lua", view:entry().path == "b.lua", view:entry().path)
  view:jump_hunk(-1)
  check("prev hunk goes back to a.txt last hunk", view:entry().path == "a.txt" and api.nvim_win_get_cursor(view.win_b)[1] == 35, api.nvim_win_get_cursor(view.win_b)[1])
  check("winbar set", vim.wo[view.win_b].winbar:find("feature", 1, true) ~= nil, vim.wo[view.win_b].winbar)

  -- 2. inline
  view:set_layout("inline")
  check("inline: 2 windows", #api.nvim_tabpage_list_wins(view.tab) == 2)
  local st = view:inline()
  check("inline state", st ~= nil and #st.rows == 43, st and #st.rows)
  check("inline keeps position (new 35)", st.rows[api.nvim_win_get_cursor(view.win_b)[1]].new == 35, api.nvim_win_get_cursor(view.win_b)[1])
  local kinds = {}
  for i, r in ipairs(st.rows) do if r.kind ~= " " then kinds[#kinds + 1] = i .. r.kind end end
  check("inline rows", table.concat(kinds, " ") == "5- 6+ 22+ 23+ 36-", table.concat(kinds, " "))
  check("word-level span", st.rows[5].span ~= nil and st.rows[6].span ~= nil, vim.inspect(st.rows[6].span))
  vim.g.statusline_winid = view.win_b
  vim.v.lnum = 6
  check("statuscolumn", V.statuscolumn():find("DiffPeekAddSign") ~= nil, V.statuscolumn())
  local folded = api.nvim_win_call(view.win_b, function() return vim.fn.foldclosed(12) end)
  check("unchanged region folded", folded == 11, folded)
  view:jump_hunk(-1)
  check("inline prev hunk -> row 36 (deletion)", api.nvim_win_get_cursor(view.win_b)[1] == 36, api.nvim_win_get_cursor(view.win_b)[1])
  check("cursor_pos inline", vim.deep_equal(view:cursor_pos(), { side = "old", line = 33 }), vim.inspect(view:cursor_pos()))
  check("cursor_pos deleted row", vim.deep_equal(view:cursor_pos(36), { side = "old", line = 33 }), vim.inspect(view:cursor_pos(36)))

  -- 3. other files
  view:show(view:find("bin.dat"))
  check("binary placeholder", api.nvim_buf_get_lines(api.nvim_win_get_buf(view.win_b), 0, -1, false)[2]:find("Binary file") ~= nil)
  view:show(view:find("sub/ren_new.txt"))
  check("rename entry", view:entry().old_path == "sub/ren_old.txt" and #view:inline().hunk_rows == 1)
  view:show(view:find("new.txt"))
  check("added file inline", #view:inline().rows == 3 and view:inline().rows[1].kind == "+")
  -- a brand new file is shown as a plain file: no wall of green, no +/- column
  local dp_ns = api.nvim_get_namespaces().diffpeek
  check("new file inline: no add highlight", view:inline().plain == true and #api.nvim_buf_get_extmarks(api.nvim_win_get_buf(view.win_b), dp_ns, 0, -1, {}) == 0)
  vim.g.statusline_winid = view.win_b
  vim.v.lnum = 2
  check("new file inline: plain number column", V.statuscolumn():find("DiffPeekAddSign") == nil and V.statuscolumn():find(" 2 ") ~= nil, V.statuscolumn())
  view:show(view:find("del.txt"))
  check("deleted file inline", #view:inline().rows == 1 and view:inline().rows[1].kind == "-")
  view:set_layout("split")
  check("split again: 3 windows", #api.nvim_tabpage_list_wins(view.tab) == 3)
  check("deleted: right side empty", api.nvim_buf_line_count(api.nvim_win_get_buf(view.win_b)) == 1 and api.nvim_buf_get_lines(api.nvim_win_get_buf(view.win_a), 0, -1, false)[1] == "to be deleted")
  view:jump_file(1)
  check("jump_file", view:entry().path == "new.txt", view:entry().path)
  check("new file in split: one plain column", #api.nvim_tabpage_list_wins(view.tab) == 2 and vim.wo[view.win_b].diff == false and vim.wo[view.win_b].winbar:find("new file", 1, true) ~= nil, vim.wo[view.win_b].winbar)
  check("new file: full content, cursor at top", api.nvim_buf_line_count(api.nvim_win_get_buf(view.win_b)) == 3 and api.nvim_win_get_cursor(view.win_b)[1] == 1)
  view:jump_hunk(1)
  check("hunk nav leaves the new file", view:entry().path == "sub/ren_new.txt", view:entry().path)
  view:show(view:find("a.txt"))
  check("back to two columns", #api.nvim_tabpage_list_wins(view.tab) == 3 and vim.wo[view.win_a].diff and vim.wo[view.win_b].diff)
  -- grouped keys + guide
  local function has(lhs) return vim.fn.maparg(lhs, "n", false, true).buffer == 1 end
  check("grouped keys", has("]Ch") and has("[Ch") and has("]Cf") and has("gCl") and has("gCf") and has("gCr") and has("gCq") and has("gC?") and has("gCo"), vim.tbl_map(has, { "]Ch", "[Ch", "]Cf", "gCl", "gCf", "gCr", "gCq", "gC?", "gCo" }))
  check("direct aliases", has("q") and has("]c") and has("[c"))
  check("old scattered keys are gone", not has("gs") and not has("gb") and not has("gR") and not has("<Tab>") and not has("]f"))
  local guide = table.concat(view:help_lines(), "\n")
  check("guide lists the keys in use", guide:find("]Ch  [Ch", 1, true) and guide:find("gCl", 1, true) and guide:find(":DiffPeekHistory", 1, true) and not guide:find("Comments panel", 1, true), guide)
  view:help()
  check("help float", api.nvim_win_get_config(0).relative == "editor")
  vim.cmd("close")
  view:toggle_files_panel()
  check("files panel hidden", #api.nvim_tabpage_list_wins(view.tab) == 2)
  view:toggle_files_panel()
  check("files panel back", #api.nvim_tabpage_list_wins(view.tab) == 3)
  local nbufs = #api.nvim_list_bufs()
  view:close()
  check("closed", #api.nvim_list_tabpages() == 1 and #api.nvim_list_bufs() < nbufs, #api.nvim_list_bufs())

  -- 4. working tree
  vim.fn.writefile({ "untracked" }, "untracked.txt")
  local lines = vim.fn.readfile("a.txt"); lines[2] = "LOCAL EDIT"; vim.fn.writefile(lines, "a.txt")
  view = dp.open({})
  check("worktree: 2 files", #view.files == 2, vim.inspect(vim.tbl_map(function(e) return e.status .. " " .. e.path end, view.files)))
  local bbuf = api.nvim_win_get_buf(view.win_b)
  check("right side is the real file", vim.bo[bbuf].buftype == "" and api.nvim_buf_get_name(bbuf):find("a.txt$") ~= nil, api.nvim_buf_get_name(bbuf))
  check("buffer-local map on real buffer", vim.fn.maparg("q", "n", false, true).buffer == 1)
  api.nvim_buf_set_lines(bbuf, 9, 10, false, { "UNSAVED EDIT" })
  check("hunks follow unsaved edits", #view:hunks(view:entry()) == 2, vim.inspect(view:hunks(view:entry())))
  view:set_layout("inline")
  check("inline sees unsaved edits", #view:inline().hunk_rows == 2)
  view:show(2)
  check("untracked file", view:entry().status == "?" and view:inline().rows[1].kind == "+")
  view:set_layout("split")
  view:show(1)
  vim.cmd("tabclose")  -- closed the rough way
  check("cleanup on :tabclose", view.closed == true)
  check("map removed from real buffer", api.nvim_buf_is_valid(bbuf) == false or api.nvim_buf_call(bbuf, function() return vim.fn.maparg("q", "n", false, true).buffer end) ~= 1)
  vim.cmd("silent! bwipeout! " .. bbuf)
  vim.cmd("edit a.txt")
  check("file reopens without diff mode", vim.wo.diff == false and vim.wo.scrollbind == false)
  vim.cmd("bwipeout!")
  vim.fn.system({ "git", "checkout", "--", "a.txt" }); vim.fn.delete("untracked.txt")

  -- 4b. file list as a directory tree
  view = dp.open({ "main", "feature" })
  local function files_text() return table.concat(api.nvim_buf_get_lines(view.files_buf, 0, -1, false), "\n") end
  local function paths(order) return vim.tbl_map(function(i) return view.files[i].path end, order) end
  check("flat list by default", not view.tree and files_text():find("R ren_new.txt sub/ ← ren_old.txt", 1, true) ~= nil, files_text())
  view:toggle_tree()
  check("tree: directory row, file indented under it", files_text():find("   ▾ sub/\n R   ren_new.txt ← ren_old.txt", 1, true) ~= nil, files_text())
  check("tree: directories first", vim.deep_equal(paths(view:order()), { "sub/ren_new.txt", "a.txt", "b.lua", "bin.dat", "del.txt", "new.txt" }), vim.inspect(paths(view:order())))
  view:show(view:find("new.txt"))
  view:jump_file(1)
  check("tree: navigation follows the tree", view:entry().path == "sub/ren_new.txt", view:entry().path)
  view:jump_file(1)
  check("tree: ...then the top-level files", view:entry().path == "a.txt", view:entry().path)
  local function dir_row(dir) for row, d in pairs(view.dir_rows) do if d == dir then return row end end end
  api.nvim_set_current_win(view.files_win)
  api.nvim_win_set_cursor(view.files_win, { dir_row("sub"), 0 })
  api.nvim_feedkeys(vim.keycode("<Tab>"), "mx", false)
  check("tree: directory collapsed", files_text():find("   ▸ sub/", 1, true) ~= nil and files_text():find("ren_new.txt", 1, true) == nil, files_text())
  api.nvim_win_set_cursor(view.files_win, { dir_row("sub"), 0 })
  api.nvim_feedkeys(vim.keycode("<CR>"), "mx", false)
  check("tree: <CR> on a directory expands it", files_text():find("ren_new.txt", 1, true) ~= nil and view:entry().path == "a.txt", files_text())
  view:toggle_dir("sub")
  view:show(view:find("sub/ren_new.txt"))
  check("tree: showing a file opens its directory", files_text():find("ren_new.txt", 1, true) ~= nil, files_text())
  api.nvim_feedkeys(vim.keycode("gCF"), "mx", false)
  check("gCF back to the flat list", not view.tree and files_text():find("sub/ ← ren_old.txt", 1, true) ~= nil, files_text())
  view:close()

  -- 5. merge-base, paths, file-vs-file, errors
  view = dp.open({ "main...feature", "--", "a.txt" })
  check("a...b -- path", #view.files == 1 and view.labels.a == "main (base)")
  view:close()
  view = dp.files({ "a.txt", "b.lua" })
  check("files view", #view.files == 1 and #view:hunks(view:entry()) > 0)
  view:close()
  -- open file, refresh, commands
  view = dp.open({ "main", "feature" })
  view:show(view:find("b.lua"))
  api.nvim_win_set_cursor(view.win_b, { 8, 0 })
  view:open_file()
  check("open_file opens the working tree file at the line", api.nvim_buf_get_name(0):find("b.lua$") ~= nil and api.nvim_win_get_cursor(0)[1] == 8 and api.nvim_get_current_tabpage() ~= view.tab, api.nvim_buf_get_name(0))
  api.nvim_set_current_tabpage(view.tab)
  vim.cmd("DiffPeekLayout inline")
  check(":DiffPeekLayout", view.layout == "inline")
  view:refresh()
  check("refresh keeps file + layout", view:entry().path == "b.lua" and view:inline() ~= nil)
  view:close()
  vim.cmd("silent! %bwipeout!")
  view = dp.open({})
  check("clean tree: empty view", #view.files == 0 and api.nvim_buf_get_lines(0, 0, -1, false)[2]:find("No differences") ~= nil)
  vim.fn.writefile({ "x" }, "fresh.txt")
  view:refresh()
  check("refresh picks up new changes", #view.files == 1 and view:entry().path == "fresh.txt", #view.files)
  view:close()
  vim.fn.delete("fresh.txt")
  local picks = { "main", "feature" }
  vim.ui.select = function(items, _, cb) cb(table.remove(picks, 1)) end
  dp.branches()
  view = V.current()
  check(":DiffPeekBranches", view ~= nil and view.labels.a == "main (base)" and view.labels.b == "feature" and #view.files == 6)
  view:close()
  local comp = vim.fn.getcompletion("DiffPeek main..fe", "cmdline")
  check("completion a..b", vim.tbl_contains(comp, "main..feature"), comp)
  -- :checkhealth without a UI quits nvim: call the check and collect its messages
  local report = {}
  for _, kind in ipairs({ "start", "ok", "warn", "error", "info" }) do
    vim.health[kind] = function(msg) report[#report + 1] = kind .. ": " .. msg end
  end
  require("diffpeek.config").options.review.glab = "no-such-glab" -- no network in tests
  require("diffpeek.health").check()
  check("checkhealth", vim.tbl_contains(report, "ok: git found"), report)
  vim.cmd("silent! tabonly | silent! %bwipeout!")
  check("bad rev", dp.open({ "nonexistent" }) == nil)
  check("tabs back to 1", #api.nvim_list_tabpages() == 1)
end, debug.traceback)
if not ok then print("ERROR " .. tostring(err)); fails = fails + 1 end
print(fails == 0 and "ALL OK" or (fails .. " FAILED"))
vim.cmd("qall!")
