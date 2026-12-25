-- Program Resume Protocol (OSC 7577) for Neovim, written by cmux next to its
-- shell integration and found through XDG_DATA_DIRS (docs/program-resume.md,
-- "Neovim"). It works in any terminal that sets OSC7577_TOKEN.
--
-- Neovim saves a session file in its own state directory and tells the
-- terminal to resume it with `nvim -S <file>`; it reports again whenever its
-- windows, buffers or directory change, and sends `clear` when the person
-- quits. Opt out with `vim.g.cmux_program_resume = false` in init.lua.
if vim.g.loaded_cmux_program_resume then
  return
end
vim.g.loaded_cmux_program_resume = true

local token = vim.env.OSC7577_TOKEN
-- A program that reports removes the token from what it starts (spec,
-- "Security"): a :terminal or a job would otherwise report in its place.
vim.env.OSC7577_TOKEN = nil
if token == nil or not token:match("^[A-Za-z0-9_-]+$") or #token < 22 or #token > 64 then
  return
end
-- stdpath("state"), vim.fs and the autocommand API: Neovim 0.9 or later.
if vim.fn.has("nvim-0.9") == 0 or vim.fn.exists("*sha256") == 0 then
  return
end

-- Standard base64 with padding (vim.base64 is Neovim 0.10 and later).
local base64 = vim.base64 and vim.base64.encode
  or function(text)
    local alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
    local out = {}
    for i = 1, #text, 3 do
      local a, b, c = text:byte(i, i + 2)
      local n = a * 65536 + (b or 0) * 256 + (c or 0)
      local function at(shift)
        local index = math.floor(n / 2 ^ shift) % 64 + 1
        return alphabet:sub(index, index)
      end
      table.insert(out, at(18) .. at(12) .. (b and at(6) or "=") .. (c and at(0) or "="))
    end
    return table.concat(out)
  end

local uv = vim.uv or vim.loop
local dir = vim.fn.stdpath("state") .. "/cmux-resume"
local MAX_AGE_SECS = 30 * 24 * 60 * 60

local function enabled()
  return vim.g.cmux_program_resume ~= false
end

-- The session file of this instance: the one it was resumed with (`-S` of a
-- file in `dir`), else a new one.
local function own_session_file()
  local argv = vim.v.argv or {}
  for i = 1, #argv - 1 do
    if argv[i] == "-S" and vim.startswith(argv[i + 1], dir .. "/") then
      return argv[i + 1]
    end
  end
  local id = vim.fn.sha256(tostring(uv.hrtime()) .. ":" .. vim.fn.getpid() .. ":" .. tostring(math.random()))
  return dir .. "/" .. id:sub(1, 16) .. ".vim"
end

local session = own_session_file()

-- Old files by age (spec, "State files"): counted from the last save or load.
local function prune()
  for name, kind in vim.fs.dir(dir) do
    local path = dir .. "/" .. name
    local stat = uv.fs_stat(path)
    if kind == "file" and path ~= session and name:match("%.vim$") and stat and os.time() - stat.mtime.sec > MAX_AGE_SECS then
      os.remove(path)
    end
  end
end

-- A terminal UI is attached: not `--headless`, not a GUI's `--embed`
-- (those inherit the token but are not this terminal's program), and not
-- a UI already gone because the terminal ended.
local function on_terminal()
  for _, ui in ipairs(vim.api.nvim_list_uis()) do
    if ui.stdout_tty then
      return true
    end
  end
  return false
end

local function send(body)
  local mac = vim.fn.sha256(body .. ":" .. token)
  local report = "\027]7577;" .. body .. ":mac=" .. mac .. "\027\\"
  -- Through the UI when Neovim can (whole, between the TUI's own writes),
  -- else on the server's stderr, which the TUI hands the terminal. Not
  -- /dev/tty: the TUI's server (0.10 and later) has no controlling terminal,
  -- so opening it fails with ENXIO.
  if vim.api.nvim_ui_send ~= nil then
    pcall(vim.api.nvim_ui_send, report)
    return
  end
  if (uv.guess_handle and uv.guess_handle(2) == "tty")
    and pcall(vim.api.nvim_chan_send, vim.v.stderr, report)
  then
    return
  end
  local tty = io.open("/dev/tty", "w")
  if tty then
    tty:write(report)
    tty:close()
  end
end

-- The program to resume: the bare name when PATH finds this same Neovim (an
-- update moves the executable), else its absolute path.
local function program()
  local found = vim.fn.exepath("nvim")
  local own = vim.v.progpath
  if found ~= "" and (own == "" or uv.fs_realpath(found) == uv.fs_realpath(own)) then
    return "nvim"
  end
  return own ~= "" and own or "nvim"
end

local function save_session()
  vim.fn.mkdir(dir, "p", 448) -- 0700
  local this_session = vim.v.this_session
  local options = vim.o.sessionoptions
  -- A :terminal would run its command again at resume; leave it out.
  vim.o.sessionoptions = options:gsub(",?terminal", ""):gsub("^,", "")
  local ok = pcall(vim.cmd, "noautocmd mksession! " .. vim.fn.fnameescape(session))
  vim.o.sessionoptions = options
  vim.v.this_session = this_session
  if ok then
    pcall(uv.fs_chmod, session, 384) -- 0600
  end
  return ok
end

local function report()
  if not enabled() or vim.v.exiting ~= vim.NIL and vim.v.exiting ~= nil or not on_terminal() then
    return
  end
  if not save_session() then
    return
  end
  local argv = {}
  for _, arg in ipairs({ program(), "-S", session }) do
    table.insert(argv, base64(arg))
  end
  local body = ("pid=%d:time=%d:argv=%s"):format(vim.fn.getpid(), os.time(), table.concat(argv, ","))
  local cwd = vim.fn.getcwd(-1, -1)
  if vim.startswith(cwd, "/") and not cwd:find("[%c]") then
    body = body .. ":cwd=" .. base64(cwd)
  end
  send(body)
end

local timer = uv.new_timer()
local function soon()
  timer:stop()
  timer:start(300, 0, vim.schedule_wrap(report))
end

local group = vim.api.nvim_create_augroup("cmux_program_resume", { clear = true })
vim.api.nvim_create_autocmd({ "VimEnter", "UIEnter" }, {
  group = group,
  callback = function()
    pcall(prune)
    report()
  end,
})
vim.api.nvim_create_autocmd({
  "BufReadPost",
  "BufNewFile",
  "BufDelete",
  "BufWritePost",
  "WinNew",
  "WinClosed",
  "TabNewEntered",
  "TabClosed",
  "DirChanged",
  "BufEnter",
}, { group = group, callback = soon })
-- Back in the foreground (after ^Z, or a child that had the terminal): a
-- last-write-wins terminal may hold another program's record now. After
-- the redraw, not inside it.
vim.api.nvim_create_autocmd({ "VimResume", "FocusGained" }, { group = group, callback = soon })
vim.api.nvim_create_autocmd("VimLeavePre", {
  group = group,
  callback = function()
    timer:stop()
    -- SIGHUP, SIGTERM or a lost terminal set v:dying: the record is needed
    -- then (spec, "When to report"). Only a quit the person asked for clears.
    -- With no terminal UI left the terminal ended (the UI exits with it and
    -- Neovim follows with v:dying 0): keep the record and the file.
    if vim.v.dying ~= 0 or not enabled() or not on_terminal() then
      return
    end
    send(("pid=%d:time=%d:clear=1"):format(vim.fn.getpid(), os.time()))
    os.remove(session)
  end,
})
