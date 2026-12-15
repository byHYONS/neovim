-- ============================================================================
-- GitHub Clone | Entry Point
-- ============================================================================
-- Author: Samuele Paratore (byHYONS)
-- Description: Repository selection, URL input, destination browsing
--              and coordination of the cloning workflow.
-- ============================================================================

local engine = require("custom.clone-github.engine")
local M = {}
local listing = false

function M.select_directory(callback)
  local extension = require("telescope").extensions.file_browser
  local initial_path = vim.uv.cwd()
  local picker
  extension.file_browser({
    prompt_title = "Clone destination · Enter ./ to confirm",
    results_title = initial_path,
    preview_title = initial_path,
    cwd = initial_path,
    path = initial_path,
    respect_gitignore = false,
    hidden = true,
    grouped = true,
    git_status = false,
    collapse_dirs = false,
    create_from_prompt = false,
    layout_config = { height = 40 },
    browse_files = function(opts)
      -- Finder refreshes track navigation, independently of selection and Neovim's cwd.
      if picker then
        for _, panel in ipairs({ "results", "preview" }) do
          picker[panel .. "_title"] = opts.path
          local border = picker[panel .. "_border"]
          if border then
            border:change_title(opts.path)
          end
        end
      end
      local finder = extension.finder.browse_files(opts)
      local results = {}
      local current = opts.entry_maker({ cwd = opts.path, git_file_status = {} })(opts.path)
      -- Cached entries can reappear as children after going up a directory.
      for _, entry in ipairs(finder.results) do
        entry.clone_current_directory = nil
        if entry.is_dir and entry.path ~= opts.path then
          results[#results + 1] = entry
        end
      end
      current.clone_current_directory = true
      current.ordinal = "."
      table.insert(results, 1, current)
      for i, entry in ipairs(results) do
        entry.index = i
      end
      -- async_static_finder closes over this table: replace its contents, not its reference.
      for i = #finder.results, 1, -1 do
        finder.results[i] = nil
      end
      vim.list_extend(finder.results, results)
      return finder
    end,
    attach_mappings = function(prompt_bufnr, map)
      local actions = require("telescope.actions")
      local action_state = require("telescope.actions.state")
      picker = action_state.get_current_picker(prompt_bufnr)
      -- The extension attaches its own editing mappings before this callback.
      -- Remove all of them locally, then install a navigation-only allowlist.
      local defaults = require("telescope._extensions.file_browser.config").values.mappings
      for mode, mappings in pairs(defaults) do
        for key in pairs(mappings) do
          map(mode, key, function() end)
        end
      end
      local function confirm_or_navigate()
        local entry = action_state.get_selected_entry()
        local picker = action_state.get_current_picker(prompt_bufnr)
        if not entry or not entry.is_dir then
          return
        end
        if entry.clone_current_directory and entry.path == picker.finder.path then
          local directory = entry.path
          actions.close(prompt_bufnr)
          vim.schedule(function()
            callback(directory)
          end)
        else
          local stat = vim.uv.fs_stat(entry.path)
          if not stat or stat.type ~= "directory" or not vim.uv.fs_access(entry.path, "RX") then
            engine.notify("Cannot access the selected directory.", vim.log.levels.ERROR)
            return
          end
          extension.actions.open_dir(prompt_bufnr, nil, entry.path)
        end
      end
      for _, mode in ipairs({ "i", "n" }) do
        map(mode, "<CR>", confirm_or_navigate)
        map(mode, "<C-c>", actions.close)
        map(mode, "<C-j>", actions.move_selection_next)
        map(mode, "<C-k>", actions.move_selection_previous)
        map(mode, "<Down>", actions.move_selection_next)
        map(mode, "<Up>", actions.move_selection_previous)
      end
      map("i", "<Esc>", actions.close)
      map("n", "<Esc>", actions.close)
      map("n", "q", actions.close)
      map("n", "j", actions.move_selection_next)
      map("n", "k", actions.move_selection_previous)
      map("i", "<C-g>", extension.actions.goto_parent_dir)
      map("n", "g", extension.actions.goto_parent_dir)
      map("i", "<C-e>", extension.actions.goto_home_dir)
      map("n", "e", extension.actions.goto_home_dir)
      map("i", "<C-w>", extension.actions.goto_cwd)
      map("n", "w", extension.actions.goto_cwd)
      map("i", "<C-p>", require("telescope.actions.layout").toggle_preview)
      return false
    end,
  })
end

local function choose_destination(repo)
  M.select_directory(function(directory)
    local view = require("custom.clone-github.view")
    local state, err = engine.start(repo, directory, view.close)
    if not state then
      engine.notify(err, vim.log.levels.ERROR)
      return
    end
    if not state.finished then
      view.open(state, engine.cancel)
    end
  end)
end

function M.CloneRepoFromLink()
  vim.ui.input({ prompt = "GitHub repository: " }, function(link)
    if link == nil then
      return
    end
    local repo, err = engine.validate_url(link)
    if not repo then
      engine.notify(err, vim.log.levels.ERROR)
      return
    end
    choose_destination(repo)
  end)
end

-- Same scope/order as gh repo list without an owner: viewer-owned repositories.
local query = [[query($endCursor: String) {
  viewer { repositories(first: 100, after: $endCursor, ownerAffiliations: OWNER,
    orderBy: {field: PUSHED_AT, direction: DESC}) {
    nodes { nameWithOwner }
    pageInfo { hasNextPage endCursor }
  } }
}]]

function M.CloneRepoFromList()
  if listing then
    engine.notify("Repository list is already loading.")
    return
  end
  listing = true
  local names, seen, cursors = {}, {}, {}
  local function fail(message)
    listing = false
    engine.notify(message, vim.log.levels.ERROR)
  end
  local page
  page = function(cursor)
    local args = { "gh", "api", "graphql", "--hostname", "github.com", "-f", "query=" .. query }
    if cursor then
      vim.list_extend(args, { "-f", "endCursor=" .. cursor })
    end
    local ok = pcall(vim.system, args, { text = true, timeout = 30000 }, function(result)
      vim.schedule(function()
        if result.code ~= 0 or result.signal ~= 0 then
          fail("Cannot retrieve GitHub repositories. Check gh authentication and connectivity.")
          return
        end
        local decoded, response = pcall(vim.json.decode, result.stdout or "")
        local connection = decoded
          and type(response) == "table"
          and not response.errors
          and vim.tbl_get(response, "data", "viewer", "repositories")
        if type(connection) ~= "table" or type(connection.nodes) ~= "table" or type(connection.pageInfo) ~= "table" then
          fail("Invalid repository list response.")
          return
        end
        for _, item in ipairs(connection.nodes) do
          local name = type(item) == "table" and item.nameWithOwner
          local repo = type(name) == "string" and engine.validate_url("https://github.com/" .. name)
          if type(name) ~= "string" or not repo then
            fail("Invalid repository entry received from GitHub.")
            return
          end
          if not seen[name] then
            names[#names + 1], seen[name] = name, true
          end
        end
        if connection.pageInfo.hasNextPage then
          local next_cursor = connection.pageInfo.endCursor
          if type(next_cursor) ~= "string" or next_cursor == "" or cursors[next_cursor] then
            fail("Invalid GitHub pagination cursor.")
            return
          end
          cursors[next_cursor] = true
          page(next_cursor)
          return
        end
        listing = false
        if #names == 0 then
          engine.notify("No owned GitHub repositories found.")
          return
        end
        vim.ui.select(names, { prompt = "Select a repository to clone:" }, function(choice)
          if not choice then
            return
          end
          local repo = engine.validate_url("https://github.com/" .. choice)
          if repo then
            choose_destination(repo)
          end
        end)
      end)
    end)
    if not ok then
      fail("Cannot start gh. Check GitHub CLI availability and authentication.")
    end
  end
  page()
end

return M
