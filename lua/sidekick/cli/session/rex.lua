local Config = require("sidekick.config")
local Util = require("sidekick.util")

---@class sidekick.cli.muxer.Rex: sidekick.cli.Session
---@field rex_block string
local M = {}
M.__index = M
M.priority = 5 -- below tmux, for tools that run in tmux inside a rex block
-- Rex clients are apps, so a session can't be shown in a Neovim terminal.
-- Sessions always run in their own rex block instead.
M.external = true

-- Inside WSL, the Windows `rex.exe` is used through interop
M.bin = (vim.fn.executable("rex") == 0 and vim.fn.executable("rex.exe") == 1) and "rex.exe" or "rex"
M.wsl = M.bin == "rex.exe" and vim.fn.has("wsl") == 1

local CACHE_TTL = 1000 -- ms

-- Lists every terminal block with its processes in a single rex call
local LIST = [[
local ret = {}
for _, s in ipairs(rex.call("session.list").sessions or {}) do
  local blocks = rex.call("session.list_blocks", { session_id = s.session_id }).blocks or {}
  for _, b in ipairs(blocks) do
    local ok, process = pcall(rex.call, "block.method", {
      session_id = s.session_id,
      block_id = b.block_id,
      method = "process",
    })
    if ok then
      ret[#ret + 1] = { id = b.block_id, label = b.label, session = s.label or s.session_id, process = process }
    end
  end
end
return ret
]]

---@class sidekick.rex.Proc
---@field pid number
---@field name? string
---@field path? string
---@field cwd? string

---@class sidekick.rex.Block
---@field id string
---@field label string
---@field session string
---@field process {child?:sidekick.rex.Proc, foreground?:sidekick.rex.Proc}

---@param args string[]
---@param opts? {stdin?:string, notify?:boolean}
---@return string[]? lines, string? stdout
function M.exec(args, opts)
  return Util.exec(vim.list_extend({ M.bin }, args), opts)
end

---@param args string[]
---@param opts? {stdin?:string, notify?:boolean}
---@return any?
function M.json(args, opts)
  local _, out = M.exec(args, opts)
  local ok, ret = pcall(vim.json.decode, out or "", { luanil = { object = true, array = true } })
  return ok and ret or nil
end

--- Running terminal blocks by block id.
--- Cached for a short time, since `is_running()` is polled.
---@param refresh? boolean
---@return table<string, sidekick.rex.Block>
function M.blocks(refresh)
  local now = vim.uv.now()
  if refresh or not M._blocks or now - M._time > CACHE_TTL then
    -- never start a rex server just to list its blocks
    local blocks = M.json({ "--autostart=false", "do", "-", "--json" }, { stdin = LIST, notify = false })
    M._blocks, M._time = {}, now
    for _, block in ipairs(type(blocks) == "table" and blocks or {}) do
      if block.id and block.process and block.process.child then
        M._blocks[block.id] = block
      end
    end
  end
  return M._blocks
end

---@param path? string
function M.path(path)
  if path and M.wsl then
    -- `\\wsl.localhost\<distro>\home\user` => `/home/user`
    path = path:gsub("^\\\\wsl[^\\]*\\[^\\]+", "")
    path = path:gsub("\\", "/")
  end
  return path and path ~= "" and vim.fs.normalize(path) or nil
end

--- `wsl.exe` hands the raw Windows command line to the login shell,
--- so arguments need to be escaped for that shell.
---@param arg string
function M.wsl_escape(arg)
  if arg == "" or arg:find('[%s"]') then
    -- Windows wraps these in double quotes and escapes any `"` itself
    return (arg:gsub("[\\$`]", "\\%0"))
  elseif arg:find("[^%w_@%%+=:,./-]") then
    return "'" .. arg:gsub("'", "'\\''") .. "'"
  end
  return arg
end

--- Appends the options and command needed to run the tool
---@param ret string[]
function M:add_cmd(ret)
  ret[#ret + 1] = "--json"
  local env = {} ---@type string[]
  for key, value in pairs(self.tool.env or {}) do
    if value == false then
      vim.list_extend(env, { "-u", key })
    else
      env[#env + 1] = ("%s=%s"):format(key, tostring(value))
    end
  end
  if M.wsl then
    -- the Windows rex server can only run the tool through `wsl.exe`
    local cmd = #env > 0 and vim.list_extend({ "env" }, env) or {}
    vim.list_extend(cmd, self.tool.cmd)
    vim.list_extend(ret, { "--shell=none", "--", "wsl.exe" })
    if vim.env.WSL_DISTRO_NAME then
      vim.list_extend(ret, { "-d", vim.env.WSL_DISTRO_NAME })
    end
    vim.list_extend(ret, { "--cd", self.cwd, "--" })
    vim.list_extend(ret, vim.tbl_map(M.wsl_escape, cmd))
  else
    for _, value in ipairs(env) do
      if value:find("=") then -- rex can't unset variables
        vim.list_extend(ret, { "--env", value })
      end
    end
    vim.list_extend(ret, { "-c", self.cwd, "--" })
    vim.list_extend(ret, self.tool.cmd)
  end
end

---@return sidekick.cli.terminal.Cmd?
function M:start()
  local name = self.tool.name
  local create = Config.cli.mux.create
  if not vim.env.REX_BLOCK then
    if self:spawn({ "new", name }) then
      M.exec({ "block", "rename", self.rex_block, name })
      Util.info(("Started **%s** in a new rex session"):format(name))
    end
  elseif create == "window" then
    if self:spawn({ "run", "--focus=false", "--label", name }) then
      Util.info(("Started **%s** in a new rex window"):format(name))
    end
  else
    if create == "terminal" then
      Util.warn({
        ("Rex does not support `opts.cli.mux.create = %q`."):format(create),
        ("Falling back to `%q`."):format("split"),
        "Please update your config.",
      })
    end
    local split = Config.cli.mux.split
    local ratio = split.size <= 1 and math.floor(split.size * 100 + 0.5) or 50
    local cmd = { "split", "-b", vim.env.REX_BLOCK, "--focus=false", "--label", name }
    cmd[#cmd + 1] = "--split=" .. (split.vertical and "right" or "below")
    vim.list_extend(cmd, { "--ratio", tostring(math.max(1, math.min(99, ratio))) })
    if self:spawn(cmd) then
      Util.info(("Started **%s** in a new rex split"):format(name))
    end
  end
end

--- Execute the given rex command and update the session info,
--- based on the first block returned.
---@param cmd string[]
function M:spawn(cmd)
  self:add_cmd(cmd)
  local ret = M.json(cmd) or {}
  local id = (ret.block_ids or vim.tbl_get(ret, "initial_windows", 1, "block_ids") or {})[1]
  if id then
    self.id = "rex " .. id
    self.rex_block = id
    self.started = true
    M._blocks = nil
    return true
  end
end

function M:is_running()
  return self.rex_block ~= nil and M.blocks()[self.rex_block] ~= nil
end

---@param tools table<string, sidekick.cli.Tool>
---@param proc? sidekick.cli.Proc|sidekick.rex.Proc
---@return sidekick.cli.Tool?
function M.find(tools, proc)
  if proc then
    proc = proc.cmd and proc or { pid = proc.pid, ppid = 0, cmd = proc.path or proc.name or "", cwd = proc.cwd }
    for _, tool in pairs(tools) do
      if tool:is_proc(proc) then
        return tool
      end
    end
  end
end

--- Processes of the current user
---@return sidekick.cli.Proc[]
function M.procs()
  return require("sidekick.cli.procs").new():list()
end

function M.sessions()
  local ret = {} ---@type sidekick.cli.session.State[]
  local blocks = M.blocks(true)
  if next(blocks) == nil then
    return ret
  end

  local tools = Config.tools()

  -- Every process in a block inherits `REX_BLOCK`, so look for tool processes
  -- with a live block. The pids that rex reports can't be used for this,
  -- since those are Windows pids with WSL interop.
  local found = {} ---@type table<string, {tool:sidekick.cli.Tool, cwd?:string, pids:integer[]}>
  local procs = M.procs()
  local children = {} ---@type table<integer, integer[]>
  table.sort(procs, function(a, b)
    return a.pid < b.pid
  end)
  for _, proc in ipairs(procs) do
    children[proc.ppid] = children[proc.ppid] or {}
    table.insert(children[proc.ppid], proc.pid)
  end
  for _, proc in ipairs(procs) do
    local tool = M.find(tools, proc)
    local id = tool and (proc.env or {}).REX_BLOCK
    if tool and id and blocks[id] and not found[id] then
      local pids = { proc.pid } -- the tool with all its descendants
      for _, pid in ipairs(pids) do
        vim.list_extend(pids, children[pid] or {})
      end
      found[id] = { tool = tool, cwd = proc.cwd or nil, pids = pids }
    end
  end

  for id, block in pairs(blocks) do
    local child = assert(block.process.child)
    -- fall back to the processes reported by rex, and to the block label,
    -- which is the tool name for sessions started by sidekick
    local tool = found[id] and found[id].tool
      or M.find(tools, block.process.foreground)
      or M.find(tools, child)
      or tools[block.label]

    if tool then
      ret[#ret + 1] = {
        id = "rex " .. id,
        cwd = found[id] and found[id].cwd or M.path(child.cwd) or "",
        tool = tool,
        rex_block = id,
        mux_session = block.session,
        pids = found[id] and found[id].pids or {},
      }
    end
  end

  return ret
end

---Focus the rex block, and make its window the active one
function M:focus()
  -- the block id also names its session, for blocks in another session
  M.exec({ "focus", "-s", self.rex_block, self.rex_block })
end

---Send text to a rex block
function M:send(text)
  local function send()
    M.exec({ "send", "-b", self.rex_block }, { stdin = text })
  end

  if self.tool.mux_focus then
    -- Send focus-in event first (some TUI apps like qwen ignore input when unfocused)
    M.exec({ "send", "-b", self.rex_block }, { stdin = "\27[I" })
    vim.defer_fn(send, 50) -- slight delay to ensure focus event is processed first
  else
    send()
  end
end

---Submit the current input of a rex block
function M:submit()
  M.exec({ "send-key", "-b", self.rex_block, "enter" })
end

return M
