---@module 'luassert'

local Config = require("sidekick.config")
local Rex = require("sidekick.cli.session.rex")
local Session = require("sidekick.cli.session")
local Util = require("sidekick.util")

describe("rex session backend", function()
  local orig = { exec = Util.exec, info = Util.info, warn = Util.warn, bin = Rex.bin, wsl = Rex.wsl, procs = Rex.procs }
  local env = { REX_BLOCK = vim.env.REX_BLOCK, WSL_DISTRO_NAME = vim.env.WSL_DISTRO_NAME }
  local mux = vim.deepcopy(Config.cli.mux)
  local calls ---@type {cmd:string[], stdin?:string}[]
  local stdout ---@type string

  before_each(function()
    calls, stdout = {}, "{}"
    Util.exec = function(cmd, opts)
      calls[#calls + 1] = { cmd = cmd, stdin = opts and opts.stdin }
      return vim.split(stdout, "\n"), stdout
    end
    Util.info = function() end
    Util.warn = function() end
    Rex.bin, Rex.wsl, Rex._blocks = "rex", false, nil
    Session.register("rex", Rex)
  end)

  after_each(function()
    Util.exec, Util.info, Util.warn = orig.exec, orig.info, orig.warn
    Rex.bin, Rex.wsl, Rex._blocks, Rex.procs = orig.bin, orig.wsl, nil, orig.procs
    vim.env.REX_BLOCK, vim.env.WSL_DISTRO_NAME = env.REX_BLOCK, env.WSL_DISTRO_NAME
    Config.cli.mux.create, Config.cli.mux.split = mux.create, vim.deepcopy(mux.split)
  end)

  describe("wsl_escape", function()
    local cases = {
      { "claude", "claude" },
      { "--mode=a,b", "--mode=a,b" },
      { "/usr/bin/claude", "/usr/bin/claude" },
      { "$HOME", "'$HOME'" },
      { "a;b", "'a;b'" },
      { "it's", "'it'\\''s'" },
      { "", "" },
      { "a b", "a b" },
      { "a $b", "a \\$b" },
      { 'say "hi"', 'say "hi"' },
    }
    for _, case in ipairs(cases) do
      it(("%q => %q"):format(case[1], case[2]), function()
        assert.are.same(case[2], Rex.wsl_escape(case[1]))
      end)
    end
  end)

  describe("path", function()
    local cases = {
      { false, "/home/user/project", "/home/user/project" },
      { true, "\\\\wsl.localhost\\NixOS\\home\\user\\project", "/home/user/project" },
      { true, "\\\\wsl$\\Ubuntu-24.04\\home\\user", "/home/user" },
      { true, "/home/user", "/home/user" },
      { false, nil, nil },
    }
    for _, case in ipairs(cases) do
      it(("wsl=%s %s"):format(case[1], case[2]), function()
        Rex.wsl = case[1]
        assert.are.same(case[3], Rex.path(case[2]))
      end)
    end
  end)

  describe("start", function()
    local created = '{"window_id":"window:1","block_ids":["block:new"]}'
    local cases = {
      {
        name = "split",
        create = "split",
        cmd = "rex split -b block:me --focus=false --label claude --split=right --ratio 50 --json -c /tmp --"
          .. " claude",
      },
      {
        name = "horizontal split",
        create = "split",
        split = { vertical = false, size = 0.3 },
        cmd = "rex split -b block:me --focus=false --label claude --split=below --ratio 30 --json -c /tmp --"
          .. " claude",
      },
      {
        name = "terminal falls back to split",
        create = "terminal",
        cmd = "rex split -b block:me --focus=false --label claude --split=right --ratio 50 --json -c /tmp --"
          .. " claude",
      },
      {
        name = "window",
        create = "window",
        cmd = "rex run --focus=false --label claude --json -c /tmp -- claude",
      },
      {
        name = "env",
        create = "window",
        tool = { env = { FOO = "bar" } },
        cmd = "rex run --focus=false --label claude --json --env FOO=bar -c /tmp -- claude",
      },
      {
        name = "wsl interop",
        create = "window",
        wsl = true,
        tool = { cmd = { "claude", "--name", "a b" }, env = { FOO = "bar" } },
        cmd = "rex.exe run --focus=false --label claude --json --shell=none -- wsl.exe -d NixOS --cd /tmp --"
          .. " env FOO=bar claude --name a b",
      },
      {
        name = "outside rex",
        create = "split",
        outside = true,
        stdout = '{"session_id":"session:1","initial_windows":[{"block_ids":["block:new"]}]}',
        cmd = "rex new claude --json -c /tmp -- claude",
        rename = "rex block rename block:new claude",
      },
    }

    for _, case in ipairs(cases) do
      it(case.name, function()
        vim.env.REX_BLOCK = not case.outside and "block:me" or nil
        vim.env.WSL_DISTRO_NAME = "NixOS"
        Config.cli.mux.create = case.create
        Config.cli.mux.split = vim.tbl_extend("force", vim.deepcopy(mux.split), case.split or {})
        Rex.wsl, Rex.bin = case.wsl or false, case.wsl and "rex.exe" or "rex"
        stdout = case.stdout or created

        local tool = Config.get_tool("claude"):clone(case.tool or {})
        local session = Session.new({ tool = tool, cwd = "/tmp", backend = "rex" })
        assert.is_true(session.external)
        assert.is_nil(session:start())

        assert.are.same(case.cmd, table.concat(calls[1].cmd, " "))
        assert.are.same(case.rename, calls[2] and table.concat(calls[2].cmd, " "))
        assert.are.same("rex block:new", session.id)
        assert.are.same("block:new", session.rex_block)
        assert.is_true(session.started)
      end)
    end

    it("keeps the session unstarted when rex fails", function()
      vim.env.REX_BLOCK = "block:me"
      stdout = ""
      local session = Session.new({ tool = "claude", cwd = "/tmp", backend = "rex" })
      session:start()
      assert.is_nil(session.rex_block)
      assert.is_false(session:is_running())
    end)
  end)

  describe("sessions", function()
    local blocks = {
      -- started by sidekick, so the label is the tool name
      {
        id = "block:label",
        label = "claude",
        session = "work",
        process = { child = { pid = 1, name = "wsl.exe", cwd = "\\\\wsl.localhost\\NixOS\\home\\user\\project" } },
      },
      -- detected from the foreground process
      {
        id = "block:proc",
        label = "shell",
        session = "work",
        process = {
          child = { pid = 2, name = "fish", path = "/usr/bin/fish", cwd = "/home/user" },
          foreground = { pid = 3, name = "codex", path = "/usr/bin/codex", cwd = "/home/user/other" },
        },
      },
      -- a plain shell
      { id = "block:shell", label = "shell", session = "work", process = { child = { pid = 4, name = "fish" } } },
      -- exited, but kept open
      { id = "block:exited", label = "claude", session = "work", process = { last_exit = { exit_code = 0 } } },
    }

    it("lists the blocks that run a tool", function()
      Rex.wsl = true
      Rex.procs = function()
        return {}
      end
      stdout = vim.json.encode(blocks)

      local sessions = Rex.sessions()
      table.sort(sessions, function(a, b)
        return a.id < b.id
      end)

      assert.are.same({ "rex", "--autostart=false", "do", "-", "--json" }, calls[1].cmd)
      assert.is_truthy(calls[1].stdin:find("session.list", 1, true))
      assert.are.same(2, #sessions)

      assert.are.same("rex block:label", sessions[1].id)
      assert.are.same("claude", sessions[1].tool.name)
      assert.are.same("/home/user/project", sessions[1].cwd)
      assert.are.same("block:label", sessions[1].rex_block)
      assert.are.same("work", sessions[1].mux_session)

      assert.are.same("rex block:proc", sessions[2].id)
      assert.are.same("codex", sessions[2].tool.name)
    end)

    it("finds tools by the REX_BLOCK of their process", function()
      Rex.procs = function()
        return {
          -- child of the tool, which matches as well
          {
            pid = 999999902,
            ppid = 999999901,
            cmd = "claude --child",
            cwd = "/wrong",
            env = { REX_BLOCK = "block:shell" },
          },
          { pid = 999999901, ppid = 1, cmd = "claude", cwd = "/home/user/app", env = { REX_BLOCK = "block:shell" } },
          -- unrelated process in a block
          { pid = 999999903, ppid = 1, cmd = "nvim", cwd = "/tmp", env = { REX_BLOCK = "block:shell" } },
          -- tool in a block that is gone
          { pid = 999999904, ppid = 1, cmd = "codex", cwd = "/tmp", env = { REX_BLOCK = "block:gone" } },
          -- tool outside of rex
          { pid = 999999905, ppid = 1, cmd = "codex", cwd = "/tmp", env = {} },
          { pid = 999999906, ppid = 1, cmd = "codex", cwd = "/tmp", env = false },
        }
      end
      stdout = vim.json.encode({ blocks[3] })

      local sessions = Rex.sessions()
      assert.are.same(1, #sessions)
      assert.are.same("rex block:shell", sessions[1].id)
      assert.are.same("claude", sessions[1].tool.name)
      assert.are.same("/home/user/app", sessions[1].cwd)
      assert.are.same({ 999999901, 999999902 }, sessions[1].pids)
    end)

    it("checks whether a block is still running", function()
      stdout = vim.json.encode(blocks)
      local session = Session.new({ tool = "claude", backend = "rex", started = true, rex_block = "block:label" })
      assert.is_true(session:is_running())
      session.rex_block = "block:exited"
      assert.is_false(session:is_running())
      assert.are.same(1, #calls) -- cached
    end)

    it("handles a missing rex server", function()
      stdout = ""
      assert.are.same({}, Rex.sessions())
    end)
  end)

  describe("focus", function()
    local cases = {
      { opts = { show = true }, focus = true },
      { opts = { show = true, focus = true }, focus = true },
      { opts = { show = true, focus = false }, focus = false },
      { opts = {}, focus = false },
    }
    for _, case in ipairs(cases) do
      it(("%s => %s"):format(vim.inspect(case.opts, { newline = "", indent = "" }), case.focus), function()
        local State = require("sidekick.cli.state")
        local session = Session.new({ tool = "claude", backend = "rex", started = true, rex_block = "block:1" })
        State.attach(State.get_state(session), case.opts)
        Session._attached = {}
        local focused = vim.tbl_filter(function(call)
          return call.cmd[2] == "focus"
        end, calls)
        local expect = case.focus and { { cmd = { "rex", "focus", "-s", "block:1", "block:1" } } } or {}
        assert.are.same(expect, focused)
      end)
    end
  end)

  describe("send", function()
    it("sends text and submits", function()
      local session = Session.new({ tool = "claude", backend = "rex", started = true, rex_block = "block:1" })
      session:send("hello\nworld")
      session:submit()
      assert.are.same({
        { cmd = { "rex", "send", "-b", "block:1" }, stdin = "hello\nworld" },
        { cmd = { "rex", "send-key", "-b", "block:1", "enter" } },
      }, calls)
    end)
  end)
end)
