-- Licensed under the GNU General Public License v2 (GPLv2); see LICENSE.
-- Copyright (C) 2024-2025 Javier Reyes and contributors (original Bookmarks plugin)
-- Copyright (C) 2026 Ding Zheng Yuan (zenity port and later changes)
-- Modified by Ding Zheng Yuan in 2026; see README.md and the git history.
--
-- Platform helpers: OS detection, argument quoting and running external tools.
--
-- Security note: bookmark names come from the .xopp document, so every string
-- that reaches a command line must be treated as untrusted. Never build command
-- lines by hand; always pass an argv list to M.run / M.run_zenity / M.execute.
local M = {}

-- "\\" = Windows, "/" = Linux/macOS
M.IS_WINDOWS = (package.config:sub(1, 1) == "\\")

local function file_exists(path)
  local f = io.open(path, "rb")
  if f then f:close() return true end
  return false
end

-- Running inside the Flatpak sandbox (e.g. Xournal++ from Flathub)?
M.IS_FLATPAK = not M.IS_WINDOWS and (os.getenv("FLATPAK_ID") ~= nil or file_exists("/.flatpak-info"))

-- Flatpak: may the sandbox run host commands through `flatpak-spawn --host`?
-- Requires access to org.freedesktop.Flatpak on the session bus, which
-- Xournal++'s Flathub package does not grant by default.
function M.flatpak_host_allowed()
  local f = io.open("/.flatpak-info", "r")
  if not f then return false end
  local info = f:read("*a")
  f:close()
  local policy = info:match("%[Session Bus Policy%]([^%[]*)") or ""
  return policy:match("org%.freedesktop%.Flatpak=talk") ~= nil
    or policy:match("org%.freedesktop%.Flatpak=own") ~= nil
end

local is_mac_cache
-- macOS is a POSIX system; tell it apart from Linux with uname.
function M.is_mac()
  if M.IS_WINDOWS then return false end
  if is_mac_cache == nil then
    local out = M.exec("uname -s 2>/dev/null")
    is_mac_cache = (out or ""):match("^Darwin") ~= nil
  end
  return is_mac_cache
end

-- Longest command line we generate. cmd.exe rejects lines over 8191 characters
-- (after expansion). On Linux io.popen passes the entire command as one
-- argument to sh, typically limited to 128 KiB. Leave room for tool paths.
M.MAX_COMMAND_LENGTH = M.IS_WINDOWS and 7000 or 100000

--------------------------------------------------------------------------------
-- Quoting
--------------------------------------------------------------------------------

-- Lossy, display-only cleanup of characters that cannot be passed safely.
-- POSIX: only control characters. Windows: also double quotes, which cmd.exe
-- treats as quote toggles no matter how they are escaped.
function M.sanitize_arg(str)
  str = tostring(str or ""):gsub("[%z\1-\31]", " ")
  if M.IS_WINDOWS then
    str = str:gsub('"', "''")
  end
  return str
end

-- POSIX shell: single quotes; escape inner single quotes.
function M.quote_posix(str)
  str = M.sanitize_arg(str)
  return "'" .. str:gsub("'", "'\\''") .. "'"
end

-- Windows, for a line inside a .cmd batch file that cmd.exe will run:
--  * double quotes are replaced (sanitize_arg), so the argument is one quoted
--    region in which & | < > ^ are literal;
--  * % is doubled, which is how a batch file spells a literal percent sign
--    (delayed expansion is disabled, so ! is literal);
--  * trailing backslashes are doubled so they do not escape the closing quote
--    (MSVCRT / Go CommandLineToArgv rules).
function M.quote_windows(str)
  str = M.sanitize_arg(str):gsub("%%", "%%%%")
  local body, slashes = str:match("^(.-)(\\*)$")
  return '"' .. body .. slashes .. slashes .. '"'
end

function M.quote(str)
  if M.IS_WINDOWS then return M.quote_windows(str) end
  return M.quote_posix(str)
end

-- Build a command line from an argv list.
function M.command_line(argv)
  local parts = {}
  for i, a in ipairs(argv) do parts[i] = M.quote(a) end
  return table.concat(parts, " ")
end

--------------------------------------------------------------------------------
-- Temporary files
--------------------------------------------------------------------------------

function M.temp_dir()
  if M.IS_WINDOWS then
    return os.getenv("TEMP") or os.getenv("TMP") or "C:\\Windows\\Temp"
  end
  if M.IS_FLATPAK then
    -- The sandbox's /tmp is private, but host tools (pdftk) must read and
    -- write our temp files. ~/.var/app/<id>/cache has the same path on the host.
    local cache = os.getenv("XDG_CACHE_HOME")
    if cache and cache ~= "" then return cache end
    if app and app.getFolder then
      local ok, dir = pcall(app.getFolder, "state")
      if ok and dir then return dir end
    end
    return os.getenv("HOME") or "/tmp"
  end
  return os.getenv("TMPDIR") or "/tmp"
end

local counter = 0
local temp_dirs = {}

-- Reserve the directory atomically. The name alone cannot protect against
-- another plugin instance or an existing symlink in the system temp folder.
function M.temp_path(suffix, parent)
  local sep = M.IS_WINDOWS and "\\" or "/"
  local dir = (parent or M.temp_dir()):gsub(M.IS_WINDOWS and "[/\\]+$" or "/+$", "")
  if dir:find("[%z\1-\31]") or (M.IS_WINDOWS and dir:find('[%%!"]')) then return nil end
  if dir:sub(1, 1) == "-" then dir = "." .. sep .. dir end
  for _ = 1, 8 do
    counter = counter + 1
    local name = string.format("xopp_bookmarks_%d_%d_%d", os.time(), math.random(100000, 999999), counter)
    local folder = dir .. sep .. name
    local command = M.IS_WINDOWS and ("mkdir " .. M.quote(folder) .. " 2>NUL")
      or ("mkdir -m 700 " .. M.quote(folder) .. " 2>/dev/null")
    if os.execute(command) then
      local path = folder .. sep .. "data" .. (suffix or "")
      temp_dirs[path] = folder
      return path
    end
  end
  return nil
end

function M.remove_temp(path)
  if not path then return end
  os.remove(path)
  local dir = temp_dirs[path]
  if dir then
    temp_dirs[path] = nil
    if M.IS_WINDOWS then
      os.execute("rmdir " .. M.quote(dir) .. " 2>NUL")
    else
      os.remove(dir)
    end
  end
end

local function strip_extension(path)
  return path:match("^(.*)%.[^./\\]*$") or path
end

-- Suggested file name for the export: next to the .xopp file, else next to
-- the annotated PDF, else in the home folder.
function M.default_export_path(xopp, pdf)
  if xopp and xopp ~= "" then return strip_extension(xopp) .. "_export.pdf" end
  if pdf and pdf ~= "" then return strip_extension(pdf) .. "_annotated.pdf" end
  local home = M.IS_WINDOWS and os.getenv("USERPROFILE") or os.getenv("HOME")
  if home and home ~= "" then
    return home:gsub("[/\\]+$", "") .. (M.IS_WINDOWS and "\\" or "/") .. "bookmarks_export.pdf"
  end
  return "bookmarks_export.pdf"
end

function M.file_size(path)
  local f = io.open(path, "rb")
  if not f then return nil end
  local size = f:seek("end")
  f:close()
  return size
end

function M.read_file(path)
  local f = io.open(path, "rb")
  if not f then return nil end
  local s = f:read("*a")
  f:close()
  return s
end

function M.write_file(path, data)
  local f = io.open(path, "wb")
  if not f then return false end
  local ok = f:write(data)
  local closed = f:close()
  return (ok ~= nil) and (closed == true or closed == 0)
end

function M.copy_file(from, to)
  local i = io.open(from, "rb")
  if not i then return false end
  local o = io.open(to, "wb")
  if not o then i:close() return false end
  local complete = false
  while true do
    local chunk, err = i:read(65536)
    if not chunk then
      complete = err == nil
      break
    end
    if not o:write(chunk) then break end
  end
  local read_closed = i:close()
  local written = o:close()
  return complete and read_closed and written and true or false
end

local function rename_file(from, to)
  if app and app.glib_rename then
    local ok, res = pcall(app.glib_rename, from, to)
    if ok and res then return true end
  end
  return os.rename(from, to)
end

-- When a rename crosses filesystems, finish the copy beside the chosen
-- destination before replacing it. A failed copy must leave the old PDF intact.
function M.move_file(from, to)
  if rename_file(from, to) then return true end
  local parent = to:match(M.IS_WINDOWS and "^(.*[/\\])" or "^(.*/)") or "."
  local staged = M.temp_path(".pdf", parent)
  if staged then
    local moved = M.copy_file(from, staged) and rename_file(staged, to)
    M.remove_temp(staged)
    if moved then
      os.remove(from)
      return true
    end
  end
  return false, "Could not write the exported PDF to:\n" .. tostring(to)
end

--------------------------------------------------------------------------------
-- Locating external tools
--------------------------------------------------------------------------------

-- Directories searched in addition to PATH. Apps started from the macOS
-- Finder/Dock get a minimal PATH (/usr/bin:/bin:/usr/sbin:/sbin) that does
-- not include Homebrew or MacPorts.
function M.search_dirs()
  local dirs, seen = {}, {}
  local function add(d)
    if d and d ~= "" and not seen[d] then seen[d] = true dirs[#dirs + 1] = d end
  end
  local sep = M.IS_WINDOWS and ";" or ":"
  for d in (os.getenv("PATH") or ""):gmatch("[^" .. sep .. "]+") do add(d) end
  if M.IS_WINDOWS then
    local home = os.getenv("USERPROFILE")
    if home then add(home .. "\\scoop\\shims") end
    local scoop = os.getenv("SCOOP")
    if scoop then add(scoop .. "\\shims") end
  else
    local home = os.getenv("HOME")
    for _, d in ipairs({"/opt/homebrew/bin", "/usr/local/bin", "/opt/local/bin", "/usr/bin", "/bin", "/snap/bin"}) do
      add(d)
    end
    if home then add(home .. "/.local/bin") end
  end
  return dirs
end

local tool_cache = {}

-- Look for `name` in this environment's directories (no host lookup).
local function find_local(name)
  local exts = M.IS_WINDOWS and {".exe", ".cmd", ".bat", ""} or {""}
  local sep = M.IS_WINDOWS and "\\" or "/"
  for _, d in ipairs(M.search_dirs()) do
    for _, ext in ipairs(exts) do
      local candidate = d:gsub("[/\\]+$", "") .. sep .. name .. ext
      if file_exists(candidate) then return candidate end
    end
  end
  return nil
end

-- Flatpak: path of `name` on the host, using the host's own PATH.
local function find_host(name)
  if not M.flatpak_host_allowed() then return nil end
  local out, ok = M.exec(M.command_line({"flatpak-spawn", "--host", "sh", "-c", 'command -v "$1"', "sh", name})
    .. " 2>/dev/null")
  local path = ok and out and out:match("^(/[^\r\n]+)")
  return path
end

-- Where to run `name` from: {path = ..., host = bool}, or nil if not found.
-- In Flatpak, tools inside the sandbox are preferred (the GNOME runtime
-- ships zenity); others (pdftk) run on the host via flatpak-spawn.
function M.locate(name)
  if tool_cache[name] then return tool_cache[name] end
  local t
  local path = find_local(name)
  if path then
    t = {path = path, host = false}
  elseif M.IS_FLATPAK and name ~= "flatpak-spawn" then
    path = find_host(name)
    if path then t = {path = path, host = true} end
  end
  tool_cache[name] = t
  return t
end

-- Full path of an external program, or nil when it cannot be found.
function M.find_tool(name)
  local t = M.locate(name)
  return t and t.path
end

-- Should `path` be copied to an ASCII / host-visible temp file before passing
-- it to `tool`? Needed only for non-ASCII paths on Windows or host tools in Flatpak.
function M.needs_temp_copy(path, tool)
  if M.IS_WINDOWS and tostring(path or ""):find("[\128-\255]") ~= nil then
    return true
  end
  if M.IS_FLATPAK then
    local t = M.locate(tool)
    if t and t.host then return true end
  end
  return false
end

-- How to install a missing tool on this platform.
function M.install_hint(name)
  local hints
  if M.IS_WINDOWS then
    hints = {
      zenity = "scoop install https://ncruces.github.io/scoop/zenity.json",
      pdftk = "scoop install pdftk",
    }
  elseif M.is_mac() then
    hints = {
      zenity = "brew install zenity",
      pdftk = "brew install pdftk-java   (or without Xcode: brew install --cask temurin + pdftk-all.jar; see README)",
    }
  else
    hints = {
      zenity = "e.g. sudo dnf install zenity / sudo apt install zenity / sudo pacman -S zenity",
      pdftk = "e.g. sudo dnf install pdftk-java / sudo apt install pdftk-java / sudo pacman -S pdftk",
    }
  end
  local msg = string.format("'%s' was not found.\n\nInstall it with:\n  %s", name, hints[name] or name)
  if M.IS_FLATPAK then
    msg = string.format("'%s' was not found inside the Flatpak sandbox.\n\n", name) ..
      "Install it on your system:\n  " .. (hints[name] or name) .. "\n\n"
    if not M.flatpak_host_allowed() then
      msg = msg .. "Then allow Xournal++ to run it (this lets Xournal++ start programs outside its sandbox):\n" ..
        "  flatpak override --user --talk-name=org.freedesktop.Flatpak " ..
        (os.getenv("FLATPAK_ID") or "com.github.xournalpp.xournalpp") .. "\n\nand restart Xournal++."
    end
  end
  return msg
end

local flavor_cache
-- "gnome" for GNOME zenity, "ncruces" for the Go port (Windows, optional on
-- macOS). The port supports a single list column and no --hide-column.
function M.zenity_flavor()
  if flavor_cache then return flavor_cache end
  if M.IS_WINDOWS then
    flavor_cache = "ncruces"
  else
    local out = M.run({"zenity", "--version"}) or ""
    -- ncruces prints "zenity v0.10.14 darwin/arm64", GNOME prints "4.2.2"
    flavor_cache = out:match("^zenity ") and "ncruces" or "gnome"
  end
  return flavor_cache
end

--------------------------------------------------------------------------------
-- Running commands
--------------------------------------------------------------------------------

-- Low-level runner (overridable in tests): returns output, success.
function M.exec(cmd)
  local handle = io.popen(cmd)
  if not handle then return nil, false end
  local out = handle:read("*a")
  local ok = handle:close()
  return out, ok == true or ok == 0
end

-- Windows: write the command into a UTF-8 batch file and run that.
--  * `chcp 65001` makes cmd.exe decode the following lines as UTF-8, so
--    non-ASCII bookmark names reach the program intact (io.popen alone would
--    re-encode the command with the ANSI code page);
--  * the original code page is restored afterwards and the program's exit
--    code is passed through.
function M.windows_script(command)
  return table.concat({
    "@echo off",
    "setlocal DisableDelayedExpansion",
    "for /f \"tokens=2 delims=:.\" %%c in ('chcp') do set /a BM_CP=%%c >NUL 2>&1",
    "chcp 65001 >NUL",
    command,
    "set BM_RC=%ERRORLEVEL%",
    "if defined BM_CP chcp %BM_CP% >NUL",
    "exit /b %BM_RC%",
    "",
  }, "\r\n")
end

-- Run argv and capture stdout. stderr is discarded.
-- Returns output (string, possibly empty), success (exit code 0).
function M.run(argv)
  local resolved = {}
  local t = M.locate(argv[1])
  if t and t.host then
    resolved = {M.find_tool("flatpak-spawn") or "flatpak-spawn", "--host"}
  end
  for _, a in ipairs(argv) do resolved[#resolved + 1] = a end
  if t then resolved[#resolved - #argv + 1] = t.path end
  local command = M.command_line(resolved)
  if not M.IS_WINDOWS then
    -- Java uses the native locale for filenames even with dump_data_utf8.
    -- Only override an ASCII locale for the affected pdftk subprocess.
    if argv[1] == "pdftk" and command:find("[\128-\255]") and not (t and t.host) then
      local locale = os.getenv("LC_ALL") or os.getenv("LC_CTYPE") or os.getenv("LANG") or "C"
      if locale == "C" or locale == "POSIX" then
        command = (M.is_mac() and "LC_ALL=en_US.UTF-8 " or "LC_ALL=C.UTF-8 ") .. command
      end
    end
    return M.exec(command .. " 2>/dev/null")
  end
  local script = M.temp_path(".cmd")
  if not script then return nil, false end
  if not M.write_file(script, M.windows_script(command .. " 2>NUL")) then
    M.remove_temp(script)
    return nil, false
  end
  -- io.popen runs `cmd.exe /c <command>`. With more than two quotes cmd.exe
  -- always strips just the outermost pair, so ""<path>"" keeps the path
  -- quoted even when it contains spaces, ( ) or &.
  local out, ok = M.exec('""' .. script .. '""')
  M.remove_temp(script)
  return out, ok
end

-- Run a zenity dialog. Returns the output without line breaks, or nil when
-- the dialog was cancelled or failed.
-- On macOS, ncruces/zenity defaults to --modal=true and attaches JXA dialogs
-- to Xournal++'s PID while Xournal++ is blocked in io.popen (deadlock).
function M.run_zenity(argv)
  local call = argv
  if argv[1] == "zenity" and M.is_mac() and M.zenity_flavor() == "ncruces" then
    call = {"zenity", "--modal=false"}
    for i = 2, #argv do call[#call + 1] = argv[i] end
  end
  local result, success = M.run(call)
  if not result or not success then return nil end
  -- Strip both \r and \n so Windows CRLF does not break string equality comparisons
  return (result:gsub("[\r\n]", ""))
end

-- Run a command for its exit status only.
function M.execute(argv)
  local _, ok = M.run(argv)
  return ok
end

return M
