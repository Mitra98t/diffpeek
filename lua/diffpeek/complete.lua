--- diffpeek.complete: completion in the comment editor from the language
--- servers of the file being commented on.
---
--- A tiny in-process language server is attached to the editor buffer, so any
--- completion plugin with an LSP source (blink.cmp, nvim-cmp, the built-in
--- one) picks it up with no setup. It answers `textDocument/completion` with
--- the symbols of the file (`textDocument/documentSymbol`, asked once) and, as
--- you type, the symbols of the repo matching the word (`workspace/symbol`).

local api = vim.api

local M = {}

local NAME = "diffpeek"

-- LSP SymbolKind -> CompletionItemKind
local KIND = {
  [1] = 17, -- File
  [2] = 9, -- Module
  [3] = 9, -- Namespace
  [4] = 9, -- Package
  [5] = 7, -- Class
  [6] = 2, -- Method
  [7] = 10, -- Property
  [8] = 5, -- Field
  [9] = 4, -- Constructor
  [10] = 13, -- Enum
  [11] = 8, -- Interface
  [12] = 3, -- Function
  [13] = 6, -- Variable
  [14] = 21, -- Constant
  [22] = 20, -- EnumMember
  [23] = 22, -- Struct
  [24] = 23, -- Event
  [25] = 24, -- Operator
  [26] = 25, -- TypeParameter
}
local VALUE = 12

-- Project symbols listed at most for one word.
local MAX_PROJECT = 200

local function valid_buf(buf)
  return buf ~= nil and api.nvim_buf_is_valid(buf)
end

local function path_inside(path, dir)
  return path == dir or vim.startswith(path, dir .. "/")
end

--- Language servers to ask: those of the file, or, without a file (general
--- comments, files gone from the working tree), those working on the repo.
function M.sources(ctx, method)
  local out = {}
  local clients = valid_buf(ctx.file_buf) and vim.lsp.get_clients({ bufnr = ctx.file_buf }) or {}
  if #clients == 0 and method == "workspace/symbol" then
    clients = vim.tbl_filter(function(c)
      local dir = c.root_dir and vim.fs.normalize(c.root_dir)
      return dir ~= nil and (path_inside(dir, ctx.root) or path_inside(ctx.root, dir))
    end, vim.lsp.get_clients())
  end
  for _, c in ipairs(clients) do
    if c.name ~= NAME and not c:is_stopped() and c:supports_method(method, ctx.file_buf) then
      out[#out + 1] = c
    end
  end
  return out
end

--- Sends `method` to every client and calls `cb(results)` once all answered.
local function gather(clients, method, params, bufnr, cb)
  local results, left = {}, #clients
  if left == 0 then
    return cb(results)
  end
  local function done(result)
    if type(result) == "table" then
      results[#results + 1] = result
    end
    left = left - 1
    if left == 0 then
      cb(results)
    end
  end
  for _, c in ipairs(clients) do
    local ok, sent = pcall(c.request, c, method, params, function(err, result)
      done(not err and result or nil)
    end, bufnr)
    if not ok or not sent then
      done(nil)
    end
  end
end

local function item(sym, where, rank)
  return {
    label = sym.name,
    kind = KIND[sym.kind] or VALUE,
    labelDetails = where and where ~= "" and { description = where } or nil,
    detail = sym.detail,
    sortText = rank .. sym.name,
    insertText = sym.name,
  }
end

--- Symbols of the file, flattened; fetched once, unless no server is ready.
local function file_symbols(ctx, cb)
  if ctx.symbols then
    return cb(ctx.symbols)
  end
  local clients = valid_buf(ctx.file_buf) and M.sources(ctx, "textDocument/documentSymbol") or {}
  if #clients == 0 then
    return cb({})
  end
  local params = { textDocument = { uri = vim.uri_from_bufnr(ctx.file_buf) } }
  gather(clients, "textDocument/documentSymbol", params, ctx.file_buf, function(results)
    local items = {}
    local function walk(symbols, container)
      for _, sym in ipairs(symbols) do
        if type(sym.name) == "string" then
          items[#items + 1] = item(sym, container or sym.containerName, "0")
          if sym.children then
            walk(sym.children, sym.name)
          end
        end
      end
    end
    for _, result in ipairs(results) do
      walk(result)
    end
    ctx.symbols = items
    cb(items)
  end)
end

--- Project symbols matching `word`.
local function project_symbols(ctx, word, cb)
  local clients = M.sources(ctx, "workspace/symbol")
  gather(clients, "workspace/symbol", { query = word }, ctx.file_buf, function(results)
    local items = {}
    for _, result in ipairs(results) do
      for _, sym in ipairs(result) do
        if #items >= MAX_PROJECT then
          break
        end
        local uri = sym.location and sym.location.uri
        local path = uri and vim.fs.normalize(vim.uri_to_fname(uri))
        -- only the repo's own code: system and library headers are noise here
        if path and path_inside(path, ctx.root) then
          local where = sym.containerName and sym.containerName ~= "" and sym.containerName or nil
          local rel = path:sub(#ctx.root + 2)
          items[#items + 1] = item(sym, where and (where .. " · " .. rel) or rel, "1")
        end
      end
    end
    cb(items)
  end)
end

--- Word typed right before the cursor of the completion request.
local function word_at(buf, position)
  local line = api.nvim_buf_get_lines(buf, position.line, position.line + 1, false)[1] or ""
  local ok, col = pcall(vim.str_byteindex, line, "utf-16", position.character, false)
  return line:sub(1, ok and col or #line):match("[%w_]*$")
end

local function complete(ctx, params, cb)
  local word = valid_buf(ctx.buf) and word_at(ctx.buf, params.position) or ""
  file_symbols(ctx, function(file_items)
    if #word < ctx.min_chars then
      return cb({ isIncomplete = true, items = file_items })
    end
    project_symbols(ctx, word, function(project_items)
      local seen, items = {}, {}
      for _, list in ipairs({ file_items, project_items }) do
        for _, it in ipairs(list) do
          local key = it.label .. "\0" .. it.kind .. "\0" .. (it.labelDetails and it.labelDetails.description or "")
          if not seen[key] then
            seen[key] = true
            items[#items + 1] = it
          end
        end
      end
      -- the word changes the project list: ask again on every key
      cb({ isIncomplete = true, items = items })
    end)
  end)
end

--- The in-process server (see `cmd` in |vim.lsp.ClientConfig|).
local function server(ctx)
  return function(dispatchers)
    local closing, seq = false, 0
    local srv = {}
    function srv.request(method, params, callback, notify_reply)
      seq = seq + 1
      local id = seq
      local function reply(err, result)
        vim.schedule(function()
          if notify_reply then
            notify_reply(id)
          end
          callback(err, result)
        end)
      end
      if method == "initialize" then
        reply(nil, { capabilities = { completionProvider = {} }, serverInfo = { name = NAME } })
      elseif method == "textDocument/completion" then
        complete(ctx, params, function(result)
          reply(nil, result)
        end)
      elseif method == "shutdown" then
        reply(nil, vim.NIL)
      else
        reply({ code = -32601, message = "diffpeek: " .. method .. " not supported" })
      end
      return true, id
    end
    function srv.notify(method)
      if method == "exit" and not closing then
        closing = true
        dispatchers.on_exit(0, 0)
      end
      return true
    end
    function srv.is_closing()
      return closing
    end
    function srv.terminate()
      closing = true
    end
    return srv
  end
end

--- Completion for the editor `buf` from the language servers of `file_buf`
--- (nil: those of the repo, project symbols only). Stops with the buffer.
---@param buf integer
---@param opts { root: string, file_buf?: integer, min_chars?: integer }
function M.attach(buf, opts)
  local ctx = {
    buf = buf,
    root = vim.fs.normalize(opts.root),
    file_buf = opts.file_buf,
    min_chars = opts.min_chars or 2,
  }
  local id = vim.lsp.start({
    name = NAME,
    cmd = server(ctx),
    root_dir = ctx.root,
    reuse_client = function()
      return false
    end,
  }, { bufnr = buf, silent = true })
  if not id then
    return
  end
  api.nvim_create_autocmd("BufWipeout", {
    buffer = buf,
    once = true,
    callback = function()
      local client = vim.lsp.get_client_by_id(id)
      if client then
        client:stop()
      end
    end,
  })
  return id
end


return M
