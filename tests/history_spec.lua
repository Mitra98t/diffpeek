local S = vim.env.S
vim.opt.rtp:append(vim.fn.fnamemodify(debug.getinfo(1, "S").source:sub(2), ":p:h:h"))
vim.o.columns, vim.o.lines = 200, 50
vim.cmd("cd " .. S .. "/t/work")
local api = vim.api
local fails = 0
local function check(name, cond, extra)
  if not cond then fails = fails + 1 end
  print((cond and "ok   " or "FAIL ") .. name .. ((extra ~= nil and not cond) and ("  -> " .. (type(extra) == "string" and extra or vim.inspect(extra))) or ""))
end
local notes = {}
vim.notify = function(msg) notes[#notes + 1] = msg end
local function noted(pat)
  for _, n in ipairs(notes) do if n:find(pat) then return true end end
  return false
end
local function sh(cmd) return vim.trim(vim.fn.system(cmd)) end

local ok, err = xpcall(function()
  local dp = require("diffpeek")
  dp.setup()
  local V = require("diffpeek.view")
  local function opened(what)
    local done = vim.wait(8000, function() return V.current() ~= nil and V.current().history ~= nil and V.current().history.win ~= nil end, 20)
    check("opened: " .. what, done)
    return V.current(), V.current() and V.current().history
  end

  -- history: init (main) -> feature -> a third commit touching only a.txt line 5
  sh("git checkout -q feature")
  local lines = vim.fn.readfile("a.txt"); lines[5] = "line 5 of a CHANGED twice"; vim.fn.writefile(lines, "a.txt")
  sh("git commit -qam third")
  local third, feature, init = sh("git rev-parse HEAD"), sh("git rev-parse HEAD~1"), sh("git rev-parse HEAD~2")

  ---------------------------------------------------------------- repo
  dp.history()
  local view, h = opened("repo history")
  check("3 commits", #h.commits == 3 and h.commits[1].sha == third and h.commits[3].sha == init, #h.commits)
  check("panel at bottom, focused", api.nvim_get_current_win() == h.win and api.nvim_win_get_position(h.win)[1] > 10)
  local text = api.nvim_buf_get_lines(h.buf, 0, -1, false)
  check("panel lines", #text == 3 and text[1]:find("third", 1, true) and text[2]:find("feature", 1, true) and text[1]:find(third:sub(1, 7), 1, true), text)
  check("winbar", vim.wo[h.win].winbar:find("repo", 1, true) and vim.wo[h.win].winbar:find("3 commits", 1, true), vim.wo[h.win].winbar)
  check("newest commit shown", #view.files == 1 and view:entry().path == "a.txt" and view.labels.b == third:sub(1, 7), view.labels)
  check("title + subtitle", view.title:find("third", 1, true) and view.subtitle:find(" · ", 1, true), { view.title, view.subtitle })
  -- the cursor moves in the list: the diff follows without stealing focus
  api.nvim_win_set_cursor(h.win, { 2, 0 })
  vim.cmd("doautocmd CursorMoved")
  check("follow -> feature commit", h.idx == 2 and #view.files == 6 and view.labels.a == feature:sub(1, 7) .. "^" and api.nvim_get_current_win() == h.win, { h.idx, #view.files })
  check("diff content is parent..commit", vim.deep_equal(view:hunks(view:entry()), { { 5, 1, 5, 1 }, { 20, 0, 21, 2 }, { 33, 1, 34, 0 } }), view:hunks(view:entry()))
  local nbufs = #api.nvim_list_bufs()
  api.nvim_win_set_cursor(h.win, { 3, 0 })
  vim.cmd("doautocmd CursorMoved")
  check("root commit vs empty tree", h.idx == 3 and view.labels.a == "∅" and #view.files == 5 and view:entry().status == "A", { view.labels, #view.files })
  check("old revision buffers are dropped", #api.nvim_list_bufs() <= nbufs, { nbufs, #api.nvim_list_bufs() })
  -- <CR> enters the diff; next/prev commit work from there too
  api.nvim_win_set_cursor(h.win, { 2, 0 })
  h:select(2, { focus = true })
  check("open focuses diff", api.nvim_get_current_win() == view.win_b and h.idx == 2)
  h:step(-1)
  check("[h -> newer", h.idx == 1 and api.nvim_win_get_cursor(h.win)[1] == 1 and api.nvim_get_current_win() == view.win_b)
  notes = {}
  h:step(-1)
  check("prev at newest", h.idx == 1 and noted("Most recent commit"))
  h:step(1); h:step(1)
  check("]h -> oldest", h.idx == 3)
  view:set_layout("inline")
  h:step(-1)
  check("inline layout survives commit change", view.layout == "inline" and view:inline() ~= nil and h.idx == 2)
  h:toggle_panel()
  check("panel hidden", h.win == nil)
  check("grouped history keys", vim.fn.maparg("]Cc", "n", false, true).buffer == 1 and vim.fn.maparg("[Cc", "n", false, true).buffer == 1 and vim.fn.maparg("gCh", "n", false, true).buffer == 1)
  local guide = table.concat(view:help_lines(), "\n")
  check("guide has the history section", guide:find("]Cc  [Cc", 1, true) and guide:find("Commit list", 1, true), guide)
  h:step(-1)
  check("stepping works without panel", h.idx == 1)
  h:toggle_panel()
  check("panel back on current commit", h.win ~= nil and api.nvim_win_get_cursor(h.win)[1] == 1)
  view:close()
  check("closed", #api.nvim_list_tabpages() == 1)

  ---------------------------------------------------------------- file (with a rename)
  vim.cmd("edit sub/ren_new.txt")
  dp.history({ path = "%" })
  view, h = opened("file history")
  check("file: 2 commits, rename followed", #h.commits == 2 and h.commits[1].status == "R" and h.commits[1].old_path == "sub/ren_old.txt" and h.commits[2].path == "sub/ren_old.txt", h.commits)
  check("file: only that file", #view.files == 1 and view:entry().path == "sub/ren_new.txt" and view:entry().old_path == "sub/ren_old.txt", view.files)
  check("file: status column", api.nvim_buf_get_lines(h.buf, 0, 1, false)[1]:match("^ R ") ~= nil, api.nvim_buf_get_lines(h.buf, 0, 1, false))
  h:step(1)
  check("file: older commit uses the old name", #view.files == 1 and view:entry().path == "sub/ren_old.txt" and view:entry().status == "A", view.files)
  view:close()

  ---------------------------------------------------------------- lines
  vim.cmd("edit a.txt")
  -- an uncommitted line on top shifts everything by one: the range must be mapped onto HEAD
  api.nvim_buf_set_lines(0, 0, 0, false, { "uncommitted" })
  vim.cmd("6,6DiffPeekHistory")
  view, h = opened("range history")
  check("range mapped to HEAD lines", h.what == "a.txt:5–5", h.what)
  check("range: commits touching line 5", #h.commits == 3 and h.commits[1].sha == third and h.commits[1].line == 5, vim.tbl_map(function(c) return { c.subject, c.line } end, h.commits))
  check("range: cursor on the range", api.nvim_win_get_cursor(view.win_b)[1] == 5, api.nvim_win_get_cursor(view.win_b))
  view:close()
  vim.cmd("bwipeout!")
  vim.cmd("edit a.txt")
  vim.cmd("30,31DiffPeekHistory")
  view, h = opened("range history 2")
  check("range: only commits touching it", #h.commits == 1 and h.commits[1].sha == init, vim.tbl_map(function(c) return c.subject end, h.commits))
  view:close()

  ---------------------------------------------------------------- errors
  vim.fn.writefile({ "x" }, "untracked2.txt")
  notes = {}
  dp.history({ path = "untracked2.txt" })
  vim.wait(3000, function() return noted("No commits") end, 20)
  check("untracked file: no commits", noted("No commits for untracked2.txt"), notes)
  vim.fn.delete("untracked2.txt")
  check("no stray tabs", #api.nvim_list_tabpages() == 1)
  sh("git reset -q --hard HEAD~1 && git checkout -q main")
end, debug.traceback)
if not ok then print("ERROR " .. tostring(err)); fails = fails + 1 end
print(fails == 0 and "ALL OK" or (fails .. " FAILED"))
vim.cmd("qall!")
