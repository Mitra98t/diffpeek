--- diffpeek.util: processes, notifications and small text helpers.

local M = {}

local bit = require("bit")

function M.notify(msg, level)
  vim.notify(msg, level or vim.log.levels.INFO, { title = "diffpeek" })
end

function M.warn(msg)
  M.notify(msg, vim.log.levels.WARN)
end

function M.err(msg)
  M.notify(msg, vim.log.levels.ERROR)
end

---------------------------------------------------------------------------
-- processes
---------------------------------------------------------------------------

--- Runs `cmd` synchronously (only for fast, local git commands).
--- Returns stdout, or nil + stderr.
---@param cmd string[]
---@param opts? { cwd?: string, raw?: boolean, timeout?: integer }
function M.run(cmd, opts)
  opts = opts or {}
  local ok, proc = pcall(vim.system, cmd, { cwd = opts.cwd, text = not opts.raw })
  if not ok then
    return nil, tostring(proc)
  end
  local res = proc:wait(opts.timeout or 20000)
  if res.code ~= 0 then
    return nil, vim.trim(res.stderr or "")
  end
  return res.stdout or ""
end

--- Runs `cmd` asynchronously; `cb(res)` runs on the main loop.
---@param cmd string[]
---@param opts? { cwd?: string, stdin?: string, env?: table<string, string> }
---@param cb fun(res: { code: integer, stdout: string, stderr: string })
function M.run_async(cmd, opts, cb)
  opts = opts or {}
  local sys_opts = { cwd = opts.cwd, text = true, stdin = opts.stdin, env = opts.env }
  local ok, err = pcall(vim.system, cmd, sys_opts, function(res)
    vim.schedule(function()
      cb({ code = res.code, stdout = res.stdout or "", stderr = res.stderr or "" })
    end)
  end)
  if not ok then
    vim.schedule(function()
      cb({ code = 127, stdout = "", stderr = tostring(err) })
    end)
  end
end

---------------------------------------------------------------------------
-- text
---------------------------------------------------------------------------

--- Splits file content into lines. Also returns `true` when the file uses
--- CRLF line endings (stripped from the lines).
function M.split_lines(s)
  if s == nil or s == "" then
    return {}, false
  end
  local lines = vim.split(s, "\n", { plain = true })
  if lines[#lines] == "" then
    lines[#lines] = nil
  end
  local crlf = #lines > 0
  for _, l in ipairs(lines) do
    if l:sub(-1) ~= "\r" then
      crlf = false
      break
    end
  end
  if crlf then
    for i, l in ipairs(lines) do
      lines[i] = l:sub(1, -2)
    end
  end
  return lines, crlf
end

--- Truncates `s` to `max` display cells, appending "…".
function M.truncate(s, max)
  if vim.fn.strdisplaywidth(s) <= max then
    return s
  end
  return vim.fn.strcharpart(s, 0, math.max(max - 1, 0)) .. "…"
end

--- Escapes text for winbar/statusline.
function M.stl_escape(s)
  return (s:gsub("%%", "%%%%"))
end

--- "1 file", "3 files". `many` defaults to `one .. "s"`.
function M.plural(n, one, many)
  return ("%d %s"):format(n, n == 1 and one or (many or one .. "s"))
end

--- Unix timestamp -> "now", "5m", "3h", "4d" or the date.
function M.ago(time)
  if not time then
    return ""
  end
  local diff = math.max(os.time() - time, 0)
  if diff < 60 then
    return "now"
  elseif diff < 3600 then
    return math.floor(diff / 60) .. "m"
  elseif diff < 86400 then
    return math.floor(diff / 3600) .. "h"
  elseif diff < 86400 * 30 then
    return math.floor(diff / 86400) .. "d"
  end
  return os.date("%Y-%m-%d", time)
end

--- "2026-11-27T15:47:30.064Z" -> Unix timestamp (nil when it is not a date).
function M.iso_time(iso)
  if type(iso) ~= "string" then
    return nil
  end
  local y, mo, d, h, mi, s = iso:match("^(%d+)-(%d+)-(%d+)T(%d+):(%d+):(%d+)")
  if not y then
    return nil
  end
  local now = os.time()
  -- os.time() reads the table as local time: correct it with the UTC offset.
  local offset = os.time(os.date("*t", now)) - os.time(os.date("!*t", now))
  return os.time({ year = y, month = mo, day = d, hour = h, min = mi, sec = s }) + offset
end

--- "2026-11-27T15:47:30.064Z" -> "4d", "3h", "now"…
function M.time_ago(iso)
  local time = M.iso_time(iso)
  return time and M.ago(time) or ""
end

---------------------------------------------------------------------------
-- sha1 (needed for GitLab's `line_code` in multi-line comments)
---------------------------------------------------------------------------

function M.sha1(msg)
  local band, bor, bxor, bnot = bit.band, bit.bor, bit.bxor, bit.bnot
  local lshift, rshift, rol, tobit = bit.lshift, bit.rshift, bit.rol, bit.tobit
  local h0, h1, h2, h3, h4 = 0x67452301, 0xEFCDAB89, 0x98BADCFE, 0x10325476, 0xC3D2E1F0
  local bits = #msg * 8
  msg = msg
    .. "\128"
    .. string.rep("\0", (55 - #msg) % 64)
    .. string.char(0, 0, 0, 0, band(rshift(bits, 24), 255), band(rshift(bits, 16), 255), band(rshift(bits, 8), 255), band(bits, 255))
  local w = {}
  for chunk = 1, #msg, 64 do
    for i = 0, 15 do
      local a, b, c, d = msg:byte(chunk + i * 4, chunk + i * 4 + 3)
      w[i] = bor(lshift(a, 24), lshift(b, 16), lshift(c, 8), d)
    end
    for i = 16, 79 do
      w[i] = rol(bxor(w[i - 3], w[i - 8], w[i - 14], w[i - 16]), 1)
    end
    local a, b, c, d, e = h0, h1, h2, h3, h4
    for i = 0, 79 do
      local f, k
      if i < 20 then
        f, k = bor(band(b, c), band(bnot(b), d)), 0x5A827999
      elseif i < 40 then
        f, k = bxor(b, c, d), 0x6ED9EBA1
      elseif i < 60 then
        f, k = bor(band(b, c), band(b, d), band(c, d)), 0x8F1BBCDC
      else
        f, k = bxor(b, c, d), 0xCA62C1D6
      end
      local temp = tobit(rol(a, 5) + f + e + k + w[i])
      e, d, c, b, a = d, c, rol(b, 30), a, temp
    end
    h0, h1, h2, h3, h4 = tobit(h0 + a), tobit(h1 + b), tobit(h2 + c), tobit(h3 + d), tobit(h4 + e)
  end
  return bit.tohex(h0) .. bit.tohex(h1) .. bit.tohex(h2) .. bit.tohex(h3) .. bit.tohex(h4)
end

return M
