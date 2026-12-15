-- ============================================================================
-- GitHub Clone | User Interface
-- ============================================================================
-- Author: Samuele Paratore (byHYONS)
-- Description: Modal progress window, real-time statistics, visual feedback,
--              input management and cancellation confirmation.
-- ============================================================================

local M = {}
local uv = vim.uv
local views = {}
local ns = vim.api.nvim_create_namespace("clone-github-view")
local frames = { "⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏" }
local modal, original_win, confirmation
local order = {}
local key_ns = vim.api.nvim_create_namespace("clone-github-modal-input")
local cursor_group = "CloneGithubHiddenCursor"
local hidden_cursor = "a:block-" .. cursor_group
local saved_cursor, saved_cursor_highlight
local event_key, ignore_key = vim.keycode("<Event>"), vim.keycode("<Ignore>")

local function show_cursor()
  if saved_cursor and vim.o.guicursor == hidden_cursor then
    vim.o.guicursor = saved_cursor
  end
end

local function hide_cursor()
  if not saved_cursor then
    saved_cursor = vim.o.guicursor
    saved_cursor_highlight = vim.fn.hlexists(cursor_group) == 1
        and vim.api.nvim_get_hl(0, { name = cursor_group, link = true })
      or {}
  end
  local background = vim.api.nvim_get_hl(0, { name = "NormalFloat", link = false }).bg
  vim.api.nvim_set_hl(0, cursor_group, { fg = background, bg = background, blend = 100, nocombine = true })
  vim.o.guicursor = hidden_cursor
end

local function focus_modal()
  if modal and not confirmation and vim.api.nvim_win_is_valid(modal.win) then
    vim.api.nvim_set_current_win(modal.win)
    vim.cmd.stopinsert()
    hide_cursor()
  end
end

local function resume_input()
  vim.schedule(focus_modal)
end

local function capture_input()
  -- The buffer shadows inherited mappings, so no command payload needs execution.
  -- Dispatch c here and discard other editor commands without blocking the event loop.
  vim.on_key(function(key, typed)
    -- Internal events must reach Neovim's event loop (timers, RPC and picker teardown).
    if key == event_key or key == ignore_key or (typed == "" and key == vim.keycode("<Esc>")) then
      return
    end
    if modal and not confirmation then
      local current = modal
      if key == "c" and typed ~= "" then
        vim.schedule(function()
          if modal == current then
            current.confirm()
          end
        end)
      end
      return ""
    end
  end, key_ns)
end

local function duration(seconds)
  if not seconds or seconds < 0 or seconds == math.huge then
    return "—"
  end
  seconds = math.floor(seconds)
  if seconds >= 3600 then
    return ("%02d:%02d:%02d"):format(seconds / 3600, seconds / 60 % 60, seconds % 60)
  end
  return ("%02d:%02d"):format(seconds / 60, seconds % 60)
end

local function fit(text, width)
  text = tostring(text):gsub("[%c]", " ")
  if vim.fn.strdisplaywidth(text) <= width then
    return text
  end
  local result = ""
  for character in text:gmatch("[%z\1-\127\194-\244][\128-\191]*") do
    if vim.fn.strdisplaywidth(result .. character) > width - 1 then
      break
    end
    result = result .. character
  end
  return width > 0 and result .. "~" or ""
end

local function highlight(preferred, fallback)
  return vim.fn.hlexists(preferred) == 1 and preferred or fallback
end

function M.close(state)
  local view = views[state.id]
  if not view then
    return
  end
  views[state.id] = nil
  for i, current in ipairs(order) do
    if current == view then
      table.remove(order, i)
      break
    end
  end
  if modal == view then
    modal = order[1]
    if view.confirming then
      -- Dismiss our native confirmation if Git finishes while it is open.
      vim.api.nvim_feedkeys(vim.keycode("<Esc>"), "in", false)
    end
  end
  if view.timer then
    view.timer:stop()
    view.timer:close()
    view.timer = nil
  end
  if view.group then
    vim.api.nvim_del_augroup_by_id(view.group)
    view.group = nil
  end
  if vim.api.nvim_win_is_valid(view.win) then
    pcall(vim.api.nvim_win_close, view.win, true)
  end
  if vim.api.nvim_buf_is_valid(view.buf) then
    pcall(vim.api.nvim_buf_delete, view.buf, { force = true })
  end
  if modal then
    if vim.api.nvim_win_is_valid(modal.win) then
      vim.api.nvim_win_set_config(modal.win, { zindex = 60 })
    end
    resume_input()
  else
    vim.on_key(nil, key_ns)
    show_cursor()
    if saved_cursor_highlight then
      vim.api.nvim_set_hl(0, cursor_group, saved_cursor_highlight)
    end
    saved_cursor, saved_cursor_highlight = nil, nil
    if original_win and vim.api.nvim_win_is_valid(original_win) then
      pcall(vim.api.nvim_set_current_win, original_win)
    end
    original_win = nil
  end
end

local function geometry(content_height)
  local width = math.max(1, math.min(88, vim.o.columns - 4))
  local height = math.max(1, math.min(content_height or 1, vim.o.lines - vim.o.cmdheight - 4))
  return {
    relative = "editor",
    width = width,
    height = height,
    row = math.max(0, math.floor((vim.o.lines - height - 2) / 2)),
    col = math.max(0, math.floor((vim.o.columns - width - 2) / 2)),
  }
end

local function render(state, view)
  if not vim.api.nvim_win_is_valid(view.win) or not vim.api.nvim_buf_is_valid(view.buf) then
    M.close(state)
    return
  end
  local width = geometry().width
  local inner = math.max(1, width - 4)
  local unicode = vim.g.clone_github_ascii ~= true and vim.fn.strdisplaywidth("━") == 1
  local neutral = unicode and "—" or "-"
  local rows, marks = {}, {}
  local function add(text, hl)
    if not unicode and text then
      text = text:gsub("—", "-"):gsub("…", "..."):gsub("·", "|")
    end
    rows[#rows + 1] = "  " .. fit(text or "", inner)
    if hl then
      marks[#marks + 1] = { #rows - 1, 2, hl }
    end
  end
  local function separator()
    add(string.rep(unicode and "─" or "-", inner), "FloatBorder")
  end
  local function pair(left, right, hl)
    if width >= 64 then
      local half = math.floor(inner / 2)
      left = fit(left, half - 2)
      add(left .. string.rep(" ", half - vim.fn.strdisplaywidth(left)) .. right, hl)
    else
      add(left, hl)
      add(right, hl)
    end
  end
  local now = uv.hrtime() / 1e9
  local stale = state.updated_at and now - state.updated_at > 3
  local percent = state.percent
  add("", nil)
  local icon = unicode and (vim.g.have_nerd_font == true and " " or "⑂ ") or ""
  separator()
  add(state.repo.full_name, "NormalFloat")
  local destination = state.target
  local home = uv.os_homedir()
  if home and destination:sub(1, #home + 1) == home .. "/" then
    destination = "~" .. destination:sub(#home + 1)
  end
  add(destination, "Comment")
  add("")
  add(
    state.status == "cancelling" and "Interruption requested…" or state.phase .. "…",
    highlight("DiagnosticInfo", "Title")
  )
  local label = percent and (tostring(percent) .. "% phase") or neutral
  local bar_width = math.max(1, inner - #label - 2)
  local filled = percent and math.floor(bar_width * percent / 100) or 0
  local bar = string.rep(unicode and "█" or "#", filled) .. string.rep(unicode and "░" or "-", bar_width - filled)
  add(bar .. "  " .. label, "Comment")
  marks[#marks + 1] = { #rows - 1, 2, highlight("Function", "Title"), 2 + filled * (unicode and 3 or 1) }
  local objects = state.current and tostring(state.current) or neutral
  add(
    objects
      .. " / "
      .. (state.total and tostring(state.total) or neutral)
      .. (
        state.phase == "Checking out files" and " files"
        or state.phase == "Resolving deltas" and " deltas"
        or " objects"
      ),
    "NormalFloat"
  )
  separator()
  pair("Transferred", "Speed", "Comment")
  pair(state.bytes or neutral, not stale and state.speed or neutral, highlight("DiagnosticOk", "String"))
  pair("Elapsed", "Estimated remaining · phase", "Comment")
  pair(
    duration(now - state.started_at),
    not stale and duration(state.eta) or neutral,
    highlight("DiagnosticWarn", "NormalFloat")
  )
  separator()
  view.frame = view.frame % #frames + 1
  local spinner = unicode and frames[view.frame] or ({ "|", "/", "-", "\\" })[view.frame % 4 + 1]
  add(
    spinner
      .. (
        state.status == "cancelling" and " Waiting for process termination"
        or percent == nil and " Process active · waiting for progress"
        or " Clone in progress"
      ),
    "Comment"
  )
  add("[c] Interrupt clone (confirmation required)")
  local config = geometry(#rows)
  config.title = " " .. icon .. "Git Clone "
  vim.api.nvim_win_set_config(view.win, config)
  local height = config.height
  if height < #rows then
    -- Keep the action discoverable even when the terminal is unusually short.
    local footer = rows[#rows]
    while #rows > height do
      table.remove(rows)
    end
    rows[height] = footer
  end
  -- Re-anchor footer highlights after clipping on short terminals.
  for i = #marks, 1, -1 do
    if marks[i][1] >= height - 1 then
      table.remove(marks, i)
    end
  end
  marks[#marks + 1] = { #rows - 1, 2, "NormalFloat" }
  marks[#marks + 1] = { #rows - 1, 2, highlight("MoreMsg", "WarningMsg"), 5 }
  vim.bo[view.buf].modifiable = true
  vim.api.nvim_buf_set_lines(view.buf, 0, -1, false, rows)
  vim.api.nvim_buf_clear_namespace(view.buf, ns, 0, -1)
  for _, mark in ipairs(marks) do
    if mark[1] < #rows then
      local line = rows[mark[1] + 1]
      local start = math.min(mark[2], #line)
      vim.api.nvim_buf_set_extmark(view.buf, ns, mark[1], start, {
        end_col = math.min(mark[4] or #line, #line),
        hl_group = mark[3],
        priority = mark[4] and 110 or 100,
      })
    end
  end
  vim.bo[view.buf].modifiable = false
end

function M.open(state, cancel)
  if state.finished then
    return
  end
  local previous_win = vim.api.nvim_get_current_win()
  local buf = vim.api.nvim_create_buf(false, true)
  vim.bo[buf].buftype, vim.bo[buf].bufhidden = "nofile", "wipe"
  vim.bo[buf].swapfile, vim.bo[buf].undofile = false, false
  vim.bo[buf].filetype = "gitclone"
  local config = vim.tbl_extend("force", geometry(), {
    style = "minimal",
    border = vim.g.clone_github_ascii == true and "single" or "rounded",
    title = " Git Clone ",
    title_pos = "left",
    zindex = modal and 59 or 60,
  })
  local ok, win = pcall(vim.api.nvim_open_win, buf, modal == nil, config)
  if not ok then
    vim.api.nvim_buf_delete(buf, { force = true })
    require("custom.clone-github.engine").notify(
      "Cannot open clone progress window; cloning continues.",
      vim.log.levels.WARN
    )
    return
  end
  local view = { buf = buf, win = win, frame = 0 }
  views[state.id] = view
  order[#order + 1] = view
  if not modal then
    original_win = previous_win
    modal = view
    capture_input()
  end
  vim.wo[win].winhighlight = "Normal:NormalFloat,FloatBorder:FloatBorder,FloatTitle:Title"
  vim.wo[win].wrap, vim.wo[win].cursorline = false, false
  vim.wo[win].winblend = vim.o.winblend
  for _, mapping in ipairs(vim.list_extend(vim.api.nvim_get_keymap("n"), vim.api.nvim_buf_get_keymap(buf, "n"))) do
    vim.keymap.set("n", mapping.lhs, "<Nop>", { buffer = buf, silent = true, nowait = true })
  end
  view.confirm = function()
    if state.finished or state.cancel_requested or view.confirming or modal ~= view then
      return
    end
    focus_modal()
    view.confirming = true
    confirmation = view
    show_cursor()
    local ok, choice = pcall(
      vim.fn.confirm,
      "Interrupt " .. state.repo.full_name .. "?\nPartial data will not be removed by this module.",
      "&Keep cloning\n&Interrupt clone",
      1,
      "Question"
    )
    view.confirming = false
    confirmation = nil
    if not ok then
      require("custom.clone-github.engine").notify("Cannot open clone interruption confirmation.", vim.log.levels.ERROR)
    elseif choice == 2 and not state.finished then
      cancel(state)
    end
    resume_input()
  end
  -- A non-recursive literal mapping avoids expanding c to an editor/Lua command.
  vim.keymap.set("n", "c", "c", { buffer = buf, silent = true, nowait = true, desc = "Interrupt clone (confirm)" })
  view.group = vim.api.nvim_create_augroup("CloneGithubView" .. buf, { clear = true })
  vim.api.nvim_create_autocmd({ "WinEnter", "TabEnter", "InsertEnter" }, {
    group = view.group,
    callback = function()
      if modal == view and not view.confirming then
        resume_input()
      end
    end,
  })
  vim.api.nvim_create_autocmd({ "VimResized", "ColorScheme" }, {
    group = view.group,
    callback = function()
      if not state.finished then
        render(state, view)
        if modal == view and not confirmation then
          hide_cursor()
        end
      end
    end,
  })
  vim.api.nvim_create_autocmd("WinClosed", {
    group = view.group,
    pattern = tostring(win),
    once = true,
    callback = function()
      vim.schedule(function()
        M.close(state)
      end)
    end,
  })
  render(state, view)
  view.timer = assert(uv.new_timer())
  view.timer:start(
    150,
    150,
    vim.schedule_wrap(function()
      if views[state.id] == view and not state.finished then
        render(state, view)
      end
    end)
  )
  resume_input()
end

return M
