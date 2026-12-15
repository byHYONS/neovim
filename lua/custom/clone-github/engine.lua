-- ============================================================================
-- GitHub Clone | Engine
-- ============================================================================
-- Author: Samuele Paratore (byHYONS)
-- Description: Git clone execution, progress tracking, process management,
--              cancellation, error handling and persistent logging.
-- ============================================================================

local M = {}
local uv = vim.uv
local active = {}
local serial = 0

local function notify(message, level)
  local function emit()
    vim.notify(message, level or vim.log.levels.INFO, { title = "Git Clone" })
  end
  if vim.in_fast_event() then
    vim.schedule(emit)
  else
    emit()
  end
end

M.notify = notify

function M.validate_url(url)
  if type(url) ~= "string" or #url > 512 or url:find("[%c]") then
    return nil, "Invalid GitHub repository. Use HTTPS, SSH, owner/repo or gh repo clone owner/repo."
  end
  -- Recognize the copied CLI form as data only; never execute pasted commands.
  url = url:match("^gh +repo +clone +([^ ]+)$") or url
  if url:match("^[%w%-]+/[%w_.%-]+/?$") then
    url = "https://github.com/" .. url
  end
  if url:find("%s") then
    return nil, "Invalid GitHub repository. Additional arguments and whitespace are not supported."
  end
  local path = url:match("^https://github%.com/(.+)$")
    or url:match("^git@github%.com:(.+)$")
    or url:match("^ssh://git@github%.com/(.+)$")
  if not path then
    return nil, "Only HTTPS and SSH GitHub repository URLs are supported."
  end
  path = path:gsub("/$", ""):gsub("%.git$", "")
  local owner, name = path:match("^([%w%-]+)/([%w_.%-]+)$")
  if not owner or #owner > 39 or owner:match("^%-") or owner:match("%-$") or owner:find("%-%-") then
    return nil, "Invalid GitHub repository owner."
  end
  if #name > 100 or name == "." or name == ".." or name:lower() == ".git" or name:match("^%-") or name:match("%.$") then
    return nil, "Invalid repository name."
  end
  return { name = name, full_name = owner .. "/" .. name, url = url:gsub("/$", "") }
end

-- Persist only allowlisted diagnostics: arbitrary remote output can contain secrets.
local function diagnostic(line)
  local s = line:lower()
  if
    s:find("authentication", 1, true)
    or s:find("permission denied", 1, true)
    or s:find("could not read username", 1, true)
    or s:find("terminal prompts disabled", 1, true)
  then
    return "Authentication failed. Check Git credentials or SSH authentication."
  elseif s:find("repository not found", 1, true) then
    return "Repository unavailable. Check its name and your access permissions."
  elseif
    s:find("could not resolve", 1, true)
    or s:find("unable to access", 1, true)
    or s:find("connection", 1, true)
    or s:find("timed out", 1, true)
    or s:find("rpc failed", 1, true)
    or s:find("early eof", 1, true)
  then
    return "Network or transport error. Check connectivity and Git authentication."
  elseif s:find("no space left", 1, true) then
    return "Insufficient disk space."
  elseif s:find("checkout failed", 1, true) then
    return "Checkout failed; Git may have retained a partial working tree."
  elseif s:match("^fatal:") or s:match("^error:") then
    return "Git reported an error. Verify repository access, destination permissions and disk space."
  end
end

local phases = {
  ["Enumerating objects"] = "Enumerating objects",
  ["Counting objects"] = "Counting objects",
  ["Compressing objects"] = "Compressing objects",
  ["Receiving objects"] = "Receiving objects",
  ["Resolving deltas"] = "Resolving deltas",
  ["Updating files"] = "Checking out files",
  ["Checking out files"] = "Checking out files",
}

-- A parser owns one bounded remainder; delimiters may cross chunk boundaries.
function M.new_parser(state, on_phase, clock)
  local pending, overflow = "", false
  local samples = {}
  clock = clock or function()
    return uv.hrtime() / 1e9
  end
  local function line(value)
    value = value:gsub("\27%[[%d;]*[A-Za-z]", ""):gsub("^remote:%s*", "")
    local phase, rest = value:match("^([%a ]+):%s*(.*)$")
    if phases[phase] then
      phase = phases[phase]
      if state.phase ~= phase then
        state.phase, state.percent, state.current, state.total = phase, nil, nil, nil
        state.bytes, state.speed, state.eta = nil, nil, nil
        samples = {}
        on_phase(phase)
      end
      local percent, current, total = rest:match("(%d+)%%%s*%((%d+)/(%d+)%)")
      local now = clock()
      if percent then
        percent, current, total = tonumber(percent), tonumber(current), tonumber(total)
        if percent <= 100 and current <= total and total > 0 and total < math.huge then
          if state.total ~= total or (state.current and current < state.current) then
            samples = {}
          end
          state.percent, state.current, state.total = percent, current, total
          samples[#samples + 1] = { time = now, count = current }
          while #samples > 20 or (#samples > 1 and now - samples[1].time > 10) do
            table.remove(samples, 1)
          end
          local first = samples[1]
          state.eta = nil
          if #samples >= 3 and now - first.time >= 2 and current > first.count and current < total then
            state.eta = (total - current) / ((current - first.count) / (now - first.time))
          end
        end
      else
        local count = rest:match("^(%d+)")
        if count then
          state.current = tonumber(count)
        end
      end
      state.bytes = rest:match("([%d.]+%s+[KMGT]?i?B)%s*|") or state.bytes
      state.speed = rest:match("|%s*([%d.]+%s+[KMGT]?i?B/s)") or state.speed
      state.updated_at = now
    end
    local err = diagnostic(value)
    if err and (not state.error or not err:match("^Git reported")) then
      state.error = err
    end
  end
  local function feed(data, eof)
    if data then
      -- Split before appending, so even hostile huge lines have bounded retention.
      local start = 1
      for i = 1, #data do
        local c = data:byte(i)
        if c == 10 or c == 13 then
          local part = data:sub(start, i - 1)
          if not overflow and #pending + #part <= 8192 then
            line(pending .. part)
          end
          pending, overflow, start = "", false, i + 1
        end
      end
      local tail = data:sub(start)
      if not overflow and #pending + #tail <= 8192 then
        pending = pending .. tail
      else
        pending, overflow = "", true
      end
    end
    if eof then
      if not overflow and pending ~= "" then
        line(pending)
      end
      pending, overflow = "", false
    end
  end
  return feed
end

local function timestamp()
  return os.date("%Y-%m-%d %H:%M:%S %z")
end

local function log(state, event, fields)
  if not state.log_fd then
    return
  end
  fields = fields or {}
  local lines, time = {}, timestamp()
  local function add(level, message)
    -- Keep each entry on one line, including paths resolved through symlinks.
    message = message:gsub("\\", "\\\\"):gsub("[%c]", function(character)
      return ("\\x%02X"):format(character:byte())
    end)
    lines[#lines + 1] = ("[%s] [%s] %s\n"):format(time, level, message)
  end
  if event == "started" then
    add("INFO", "Clone ID: " .. state.id)
    add("INFO", "Repository: " .. fields.repository)
    add("INFO", "Destination: " .. fields.destination)
  elseif event == "phase" then
    add("INFO", fields.phase)
  elseif event == "interrupt_requested" then
    add("WARN", "Clone interruption requested")
  elseif event == "interrupt_escalated" then
    add("WARN", "Clone interruption escalated (requested signal: " .. fields.signal .. ")")
  elseif event == "interrupt_error" then
    add("ERROR", fields.error)
  elseif event == "finished" then
    if fields.error then
      add("ERROR", fields.error)
    end
    local outcomes = { completed = "Clone completed", interrupted = "Clone interrupted", failed = "Clone failed" }
    local level = fields.status == "completed" and "INFO" or fields.status == "interrupted" and "WARN" or "ERROR"
    add(
      level,
      ("%s (exit code: %s, signal: %s)"):format(
        outcomes[fields.status],
        fields.code == nil and "not observed" or tostring(fields.code),
        fields.signal == nil and "not observed" or tostring(fields.signal)
      )
    )
  end
  local encoded = table.concat(lines)
  local offset = 1
  while offset <= #encoded do
    local written = uv.fs_write(state.log_fd, encoded:sub(offset), -1)
    if not written or written == 0 then
      uv.fs_close(state.log_fd)
      state.log_fd = nil
      notify("Cannot write the clone log; cloning will continue.", vim.log.levels.WARN)
      return
    end
    offset = offset + written
  end
end

local function open_log(state)
  local directory = vim.fn.stdpath("state") .. "/clone-github-logs"
  local stat = uv.fs_lstat(directory)
  if not stat then
    -- Neovim's state root normally exists; create it with private permissions if needed.
    local ok = pcall(vim.fn.mkdir, vim.fn.stdpath("state"), "p", 448)
    if not ok then
      return
    end
    uv.fs_mkdir(directory, 448)
    stat = uv.fs_lstat(directory)
  end
  if not stat or stat.type ~= "directory" or stat.uid ~= uv.getuid() or stat.mode % 64 ~= 0 then
    return
  end
  local stem = os.date("%Y-%m-%d_%H-%M-%S%z")
    .. "_"
    .. state.repo.full_name:gsub("/", "--")
    .. "_"
    .. uv.os_getpid()
    .. "-"
    .. serial
  for attempt = 1, 100 do
    local suffix = attempt == 1 and "" or "-" .. attempt
    local fd, _, code = uv.fs_open(directory .. "/" .. stem .. suffix .. ".log", "wx", 384)
    if fd then
      state.log_fd = fd
      return
    end
    if code ~= "EEXIST" then
      return
    end
  end
end

local function stop_timer(state)
  if state.cancel_timer then
    state.cancel_timer:stop()
    state.cancel_timer:close()
    state.cancel_timer = nil
  end
end

local function finish(state, result)
  if state.finished then
    return
  end
  state.finished, state.ended_at = true, uv.hrtime() / 1e9
  state.code, state.signal = result and result.code, result and result.signal
  if not result then
    state.status = "failed"
  elseif state.group_error then
    state.status, state.error = "failed", "Cannot confirm termination of every process in the clone group."
  elseif result.code == 0 and result.signal == 0 then
    state.status = "completed"
  elseif state.cancel_requested then
    state.status = "interrupted"
  else
    state.status = "failed"
  end
  stop_timer(state)
  log(state, "finished", { status = state.status, code = state.code, signal = state.signal, error = state.error })
  if state.log_fd then
    uv.fs_close(state.log_fd)
    state.log_fd = nil
  end
  active[state.target] = nil
  state.process = nil
  vim.schedule(function()
    if state.on_finish then
      pcall(state.on_finish, state)
      state.on_finish = nil
    end
    local messages = { completed = "Clone completed: ", interrupted = "Clone interrupted: ", failed = "Clone failed: " }
    local message = messages[state.status] .. state.repo.full_name
    if state.status == "failed" then
      message = message .. "\n" .. (state.error or "Git exited unsuccessfully.")
      if state.code then
        message = message .. " (exit " .. state.code .. ", signal " .. state.signal .. ")"
      end
    end
    notify(
      message,
      state.status == "failed" and vim.log.levels.ERROR
        or state.status == "interrupted" and vim.log.levels.WARN
        or vim.log.levels.INFO
    )
  end)
end

local function group_alive(state)
  local ok, err = uv.kill(-state.pid, 0)
  if ok then
    return true
  end
  if err and err:find("ESRCH", 1, true) then
    return false
  end
  return nil
end

function M.cancel(state)
  if state.finished or state.cancel_requested or not state.pid then
    return
  end
  state.cancel_requested, state.status = true, "cancelling"
  state.cancel_at = uv.hrtime() / 1e9
  log(state, "interrupt_requested")
  -- detach=true gives this invocation its own process group on macOS/POSIX.
  -- Negative PID addresses that group only, including Git transport helpers.
  local ok, err = uv.kill(-state.pid, 15)
  if not ok and not (err and err:find("ESRCH", 1, true)) then
    state.cancel_requested, state.status = false, "running"
    log(state, "interrupt_error", { error = "Unable to signal clone process group." })
    notify("Unable to interrupt the clone process group.", vim.log.levels.ERROR)
    return
  end
  state.cancel_timer = assert(uv.new_timer())
  state.cancel_timer:start(100, 100, function()
    if state.finished then
      return
    end
    local alive = group_alive(state)
    local elapsed = uv.hrtime() / 1e9 - state.cancel_at
    if state.exit_result and alive == false then
      finish(state, state.exit_result)
    elseif elapsed >= 3 and not state.kill_sent and alive then
      state.kill_sent = true
      local sent, kill_error = uv.kill(-state.pid, 9)
      if sent or (kill_error and kill_error:find("ESRCH", 1, true)) then
        log(state, "interrupt_escalated", { signal = 9 })
      else
        log(state, "interrupt_error", { error = "Unable to stop clone process group." })
        stop_timer(state)
        state.cancel_requested, state.status = false, "running"
        notify("Cannot stop the clone process group; the process may still be active.", vim.log.levels.ERROR)
        if state.exit_result then
          state.group_error = true
          finish(state, state.exit_result)
        end
      end
    elseif elapsed >= 8 and state.exit_result then
      state.group_error = alive ~= false
      finish(state, state.exit_result)
    end
  end)
end

function M.start(repo, directory, on_finish)
  local checked, err = M.validate_url(type(repo) == "table" and repo.url or repo)
  if not checked then
    return nil, err
  end
  if uv.os_uname().sysname == "Windows_NT" then
    return nil, "This clone engine requires POSIX process groups."
  end
  if type(directory) ~= "string" or directory == "" or directory:sub(1, 1) ~= "/" or directory:find("[%c]") then
    return nil, "Confirm an absolute destination directory in Telescope."
  end
  local parent = uv.fs_realpath(directory)
  if not parent then
    return nil, "Destination directory cannot be resolved or accessed."
  end
  local stat = uv.fs_stat(parent)
  if not stat or stat.type ~= "directory" or not uv.fs_access(parent, 7) then
    return nil, "Destination directory is not readable, writable and accessible."
  end
  local target = vim.fs.joinpath(parent, checked.name)
  local existing, access_error, code = uv.fs_lstat(target)
  if existing or active[target] then
    return nil, "Destination already exists or is reserved: " .. target
  end
  if code ~= "ENOENT" then
    return nil, "Cannot inspect destination (" .. tostring(code or access_error) .. ")."
  end
  if vim.fn.executable("git") ~= 1 then
    return nil, "Git executable not found."
  end
  local reserved = uv.fs_mkdir(target, 493)
  if not reserved then
    return nil, "Cannot reserve destination; it may already exist or be inaccessible."
  end
  serial = serial + 1
  local state = {
    id = os.date("!%Y%m%dT%H%M%SZ") .. "-" .. uv.os_getpid() .. "-" .. serial,
    repo = checked,
    target = target,
    phase = "Connecting",
    status = "running",
    started_at = uv.hrtime() / 1e9,
    on_finish = on_finish,
  }
  active[target] = state
  open_log(state)
  if not state.log_fd then
    notify("Clone log unavailable; cloning will continue.", vim.log.levels.WARN)
  end
  log(state, "started", { repository = checked.full_name, destination = target })
  log(state, "phase", { phase = state.phase })
  local stderr = M.new_parser(state, function(phase)
    log(state, "phase", { phase = phase })
  end)
  -- stdout is drained separately; mixing its fragments with stderr corrupts progress records.
  local stdout = M.new_parser({}, function() end)
  -- Do not let an inherited repository context redirect writes outside the confirmed target.
  local env = vim.fn.environ()
  for _, key in ipairs({
    "GIT_DIR",
    "GIT_COMMON_DIR",
    "GIT_WORK_TREE",
    "GIT_INDEX_FILE",
    "GIT_OBJECT_DIRECTORY",
    "GIT_ALTERNATE_OBJECT_DIRECTORIES",
    "GIT_QUARANTINE_PATH",
    "GIT_SHALLOW_FILE",
    "GIT_NAMESPACE",
    "GIT_CONFIG_PARAMETERS",
    "GIT_CONFIG_COUNT",
    "NVIM_LISTEN_ADDRESS",
  }) do
    env[key] = nil
  end
  for key in pairs(env) do
    if key:match("^GIT_CONFIG_KEY_%d+$") or key:match("^GIT_CONFIG_VALUE_%d+$") then
      env[key] = nil
    end
  end
  env.LC_ALL, env.GIT_TERMINAL_PROMPT, env.GCM_INTERACTIVE = "C", "0", "never"
  local ok, process = pcall(vim.system, { "git", "clone", "--progress", "--", checked.url, target }, {
    cwd = parent,
    detach = true,
    text = false,
    clear_env = true,
    env = env,
    stdout = function(read_err, data)
      if read_err then
        state.error = "Cannot read Git stdout."
      end
      stdout(data, data == nil)
    end,
    stderr = function(read_err, data)
      if read_err then
        state.error = "Cannot read Git stderr."
      end
      stderr(data, data == nil)
    end,
  }, function(result)
    stderr(nil, true)
    stdout(nil, true)
    state.exit_result = result
    if not state.cancel_requested or group_alive(state) == false then
      finish(state, result)
    end
  end)
  if not ok then
    state.error = "Cannot start Git. Check executable availability and process permissions."
    finish(state)
    return state
  end
  state.process, state.pid = process, process.pid
  notify("Clone started: " .. checked.full_name .. "\n" .. target)
  return state
end

return M
