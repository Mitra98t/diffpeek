--- diffpeek.diff: hunk computation, line maps and the inline view model.
---
--- A hunk is always { a_start, a_count, b_start, b_count } following unified
--- diff headers: when a count is 0, the start is the line *before* the change.

local M = {}

local text_diff = (vim.text and vim.text.diff) or vim.diff

--- Hunks between two lists of lines.
function M.compute(a_lines, b_lines)
  local a = #a_lines > 0 and (table.concat(a_lines, "\n") .. "\n") or ""
  local b = #b_lines > 0 and (table.concat(b_lines, "\n") .. "\n") or ""
  local opts = { result_type = "indices", indent_heuristic = true }
  local algo = vim.o.diffopt:match("algorithm:(%w+)")
  if algo then
    opts.algorithm = algo
  end
  return text_diff(a, b, opts) or {}
end

--- First line of the hunk on each side (where the cursor should land).
function M.hunk_target(h, side, line_count)
  local start, count = h[3], h[4]
  if side == "old" then
    start, count = h[1], h[2]
  end
  local line = count > 0 and start or start + 1
  return math.max(1, math.min(line, math.max(line_count or line, 1)))
end

--- New line -> old line; nil (+ hunk) when the line was added.
function M.new_to_old(hunks, n)
  local delta = 0
  for _, h in ipairs(hunks) do
    local ac, bs, bc = h[2], h[3], h[4]
    local first = bc > 0 and bs or bs + 1
    if n < first then
      break
    end
    if bc > 0 and n < bs + bc then
      return nil, h
    end
    delta = delta + bc - ac
  end
  return n - delta
end

--- Old line -> new line; nil (+ hunk) when the line was removed.
function M.old_to_new(hunks, o)
  local delta = 0
  for _, h in ipairs(hunks) do
    local as, ac, bc = h[1], h[2], h[4]
    local first = ac > 0 and as or as + 1
    if o < first then
      break
    end
    if ac > 0 and o < as + ac then
      return nil, h
    end
    delta = delta + bc - ac
  end
  return o + delta
end

--- Matching line on the other side (the closest one when there is none).
function M.counterpart(hunks, side, line)
  if side == "new" then
    local o, h = M.new_to_old(hunks, line)
    return math.max(o or (h[2] > 0 and h[1] or h[1] + 1), 1)
  end
  local n, h = M.old_to_new(hunks, line)
  return math.max(n or (h[4] > 0 and h[3] or h[3] + 1), 1)
end

--- Classifies a line for the GitLab API.
--- Returns { type = "new"|"old"|"context", old_line?, new_line?, code_old, code_new }
--- where code_old/code_new are the counters GitLab uses in its `line_code`.
---@param flags? { new_file?: boolean, deleted_file?: boolean }
function M.classify(hunks, side, line, flags)
  flags = flags or {}
  if side == "new" then
    local old, h = M.new_to_old(hunks, line)
    if old then
      return { type = "context", old_line = old, new_line = line, code_old = old, code_new = line }
    end
    local code_old = h[2] > 0 and h[1] + h[2] or h[1] + 1
    if flags.new_file then
      code_old = 0
    end
    return { type = "new", new_line = line, code_old = code_old, code_new = line }
  end
  local new, h = M.old_to_new(hunks, line)
  if new then
    return { type = "context", old_line = line, new_line = new, code_old = line, code_new = new }
  end
  local code_new = h[4] > 0 and h[3] or h[3] + 1
  if flags.deleted_file then
    code_new = 0
  end
  return { type = "old", old_line = line, code_old = line, code_new = code_new }
end

---------------------------------------------------------------------------
-- inline (unified) view
---------------------------------------------------------------------------

-- Common prefix/suffix of two lines, without splitting UTF-8 characters.
local function changed_span(a, b)
  local la, lb = #a, #b
  local p = 0
  local max = math.min(la, lb)
  while p < max and a:byte(p + 1) == b:byte(p + 1) do
    p = p + 1
  end
  local s = 0
  while s < max - p and a:byte(la - s) == b:byte(lb - s) do
    s = s + 1
  end
  local function is_cont(str, i)
    local c = str:byte(i)
    return c ~= nil and c >= 0x80 and c < 0xC0
  end
  while p > 0 and (is_cont(a, p + 1) or is_cont(b, p + 1)) do
    p = p - 1
  end
  while s > 0 and (is_cont(a, la - s + 1) or is_cont(b, lb - s + 1)) do
    s = s - 1
  end
  return p, s
end

--- Interleaves old and new lines.
--- Returns:
---   rows      { { kind = " "|"+"|"-", old?, new?, text, span? }, ... }
---   hunk_rows { { first, last }, ... }   buffer rows covered by each hunk
---   old_row / new_row                    line number -> buffer row maps
function M.unified(a_lines, b_lines, hunks)
  local rows, hunk_rows, old_row, new_row = {}, {}, {}, {}
  local ai, bi = 1, 1

  local function context_until(b_stop)
    while bi <= b_stop do
      rows[#rows + 1] = { kind = " ", old = ai, new = bi, text = b_lines[bi] }
      old_row[ai], new_row[bi] = #rows, #rows
      ai, bi = ai + 1, bi + 1
    end
  end

  for _, h in ipairs(hunks) do
    local as, ac, bs, bc = h[1], h[2], h[3], h[4]
    context_until(bc > 0 and bs - 1 or bs)
    local first = #rows + 1
    for k = 0, ac - 1 do
      rows[#rows + 1] = { kind = "-", old = as + k, text = a_lines[as + k] or "" }
      old_row[as + k] = #rows
    end
    for k = 0, bc - 1 do
      rows[#rows + 1] = { kind = "+", new = bs + k, text = b_lines[bs + k] or "" }
      new_row[bs + k] = #rows
    end
    -- highlight the changed part when removed and added lines pair up 1:1
    if ac > 0 and ac == bc then
      for k = 0, ac - 1 do
        local del, add = rows[first + k], rows[first + ac + k]
        local p, s = changed_span(del.text, add.text)
        local common = p + s
        if common > 0 and common >= math.max(#del.text, #add.text) * 0.3 then
          del.span = { p, #del.text - s }
          add.span = { p, #add.text - s }
        end
      end
    end
    hunk_rows[#hunk_rows + 1] = { first, #rows }
    ai, bi = ai + ac, bi + bc
  end
  context_until(#b_lines)
  return rows, hunk_rows, old_row, new_row
end

return M
