local M = {}

local cache = require("gem_install.cache")

local function get_config()
  return require("gem_install").config
end

local function debug_log(msg)
  local timestamp = os.date("%Y-%m-%d %H:%M:%S")
  local log_line = string.format("[%s] %s\n", timestamp, msg)

  vim.schedule(function()
    local file = io.open(get_config().log_file, "a")
    if file then
      file:write(log_line)
      file:close()
    end
  end)
end

local function notify(msg, level)
  if get_config().notify == false then
    return
  end
  vim.schedule(function()
    vim.notify(msg, level, { title = "gem_install.nvim" })
  end)
end

--- Last `n` non-empty lines of `output`, for error notifications.
local function tail(output, n)
  local first = math.max(1, #output - n + 1)
  return table.concat(vim.list_slice(output, first, #output), "\n")
end

-- Projects whose cached-failure skip was already reported this session.
local skip_notified = {}

-- In-flight `bundle check`/`bundle install` runs by project directory. Several gems (e.g. ruby-lsp
-- and rubocop) usually ask at once; they share one run instead of starting concurrent installs.
local bundle_runs = {}

function M._reset()
  skip_notified = {}
  bundle_runs = {}
end

--- Collects complete lines from both streams and returns a flush function for process exit.
local function output_collector(output, handle)
  local pending = { stdout = {}, stderr = {} }
  local function flush(stream)
    local parts = pending[stream]
    if #parts > 0 then
      local line = table.concat(parts)
      table.insert(output, line)
      handle.message = line
      pending[stream] = {}
    end
  end

  local function collect(_, data, stream)
    stream = stream or "stdout"
    for i, part in ipairs(data or {}) do
      if part ~= "" then
        table.insert(pending[stream], part)
        handle.message = part
      end
      if i < #data then
        flush(stream)
      end
    end
  end

  return collect, function()
    flush("stdout")
    flush("stderr")
  end
end

--- Runs `gem install gem_name` in `cwd` and calls `done(ok, output)`.
local function gem_install(gem_name, cwd, handle, done)
  handle.message = "gem install " .. gem_name .. "..."
  local output = {}
  local collect, flush = output_collector(output, handle)
  vim.fn.jobstart("gem install " .. gem_name, {
    cwd = cwd,
    on_stdout = collect,
    on_stderr = collect,
    on_exit = function(_, exit_code)
      flush()
      done(exit_code == 0, output)
    end,
  })
end

--- Runs `bundle check`, then `bundle install` if needed, once per project directory at a time.
--- Calls `done(ok, reason, output, run)` for every caller once the shared run finishes. `run.gems`
--- lists the gems that waited on it, and `run.notified` lets them report a failure only once.
local function ensure_bundle(cwd, gem_name, handle, done)
  if bundle_runs[cwd] then
    table.insert(bundle_runs[cwd].callbacks, done)
    table.insert(bundle_runs[cwd].gems, gem_name)
    return
  end
  bundle_runs[cwd] = { callbacks = { done }, gems = { gem_name }, notified = false }

  local function finish(ok, reason, output)
    local run = bundle_runs[cwd]
    bundle_runs[cwd] = nil
    for _, cb in ipairs(run.callbacks) do
      local called, err = xpcall(function()
        cb(ok, reason, output, run)
      end, debug.traceback)
      if not called then
        local message = "Install callback failed in " .. cwd .. ":\n" .. tostring(err)
        debug_log(message)
        notify(message, vim.log.levels.ERROR)
      end
    end
  end

  vim.fn.jobstart("bundle check", {
    cwd = cwd,
    on_exit = function(_, check_exit_code)
      if check_exit_code == 0 then
        debug_log("bundle check passed in " .. cwd)
        finish(true, nil, {})
        return
      end

      notify(
        string.format(
          "Running bundle install in %s so its Ruby language servers can start. On a new Ruby version this can take a few minutes.",
          cwd
        ),
        vim.log.levels.INFO
      )
      handle.message = "bundle install..."
      local output = {}
      local collect, flush = output_collector(output, handle)
      local timeout_ms = get_config().bundle_install_timeout
      local timed_out = false
      local job_id

      job_id = vim.fn.jobstart("bundle install", {
        cwd = cwd,
        on_stdout = collect,
        on_stderr = collect,
        on_exit = function(_, exit_code)
          flush()
          if timed_out then
            finish(false, "timeout", output)
          elseif exit_code == 0 then
            debug_log("bundle install succeeded in " .. cwd .. ":\n" .. table.concat(output, "\n"))
            finish(true, nil, output)
          else
            finish(false, "bundle_install_failed", output)
          end
        end,
      })

      -- No limit by default: stopping bundle install halfway leaves the bundle incomplete.
      if timeout_ms and timeout_ms > 0 then
        vim.defer_fn(function()
          if bundle_runs[cwd] then
            timed_out = true
            vim.fn.jobstop(job_id)
          end
        end, timeout_ms)
      end
    end,
  })
end

local failure_text = {
  timeout = "bundle install timed out",
  bundle_install_failed = "bundle install failed",
  gem_install_failed = "gem install failed",
}

function M.install(gem_name, callback)
  local function invoke_callback(installed, err)
    if callback then
      callback(installed, gem_name, err)
    end
  end

  -- Step 1: Check if the executable already exists - if so, we're done
  if vim.fn.executable(gem_name) == 1 then
    debug_log(string.format("%s executable found, skipping installation", gem_name))
    invoke_callback(true, nil)
    return
  end

  local gemfile = vim.fn.findfile("Gemfile", ".;")
  local cwd = gemfile ~= "" and vim.fn.fnamemodify(gemfile, ":p:h") or vim.fn.getcwd()
  -- Normalize the path (remove trailing slash)
  cwd = cwd:gsub("/$", "")

  local cache_data = cache.load()
  local cached_entry = cache_data[cwd]
  if cached_entry and cached_entry.failed then
    -- Check if cache entry has expired
    local ttl_seconds = get_config().cache_ttl_days * 24 * 60 * 60
    local now = os.time()
    local cached_at = cached_entry.timestamp or 0
    if now - cached_at < ttl_seconds then
      local days = math.floor((now - cached_at) / 86400)
      debug_log(
        string.format(
          "Skipping install for %s (previously failed %d days ago, TTL is %d days). Run :GemInstallCacheClear to retry now.",
          gem_name,
          days,
          get_config().cache_ttl_days
        )
      )
      if not skip_notified[cwd] then
        skip_notified[cwd] = true
        notify(
          string.format(
            "Not installing Ruby language server gems in %s: %s there %s, so they won't start. Fix it (try `bundle install` in a terminal), then run :GemInstallCacheClear and reopen the file. Details: :GemInstallLog",
            cwd,
            failure_text[cached_entry.reason] or "installation failed",
            days == 0 and "earlier today" or string.format("%d day(s) ago", days)
          ),
          vim.log.levels.WARN
        )
      end
      invoke_callback(false, "Skipping install (previously failed)")
      return
    else
      debug_log(string.format("Cache entry for %s expired, retrying installation", gem_name))
      cache_data[cwd] = nil
    end
  end

  local progress = require("fidget.progress")
  local handle = progress.handle.create({
    title = gem_name,
    message = "checking...",
    lsp_client = { name = gem_name },
  })

  local function succeed()
    handle:finish()
    local data = cache.load()
    data[cwd] = { failed = false, timestamp = os.time() }
    cache.save(data)
    invoke_callback(true, nil)
  end

  local function fail(reason, output, run)
    handle.message = failure_text[reason]
    handle:cancel()
    local data = cache.load()
    data[cwd] = { failed = true, reason = reason, gem = gem_name, timestamp = os.time() }
    cache.save(data)

    local message = string.format("%s in %s, so %s won't start.", failure_text[reason], cwd, gem_name)
    debug_log(message .. (#output > 0 and ("\n" .. table.concat(output, "\n")) or ""))
    if run and run.notified then
      invoke_callback(false, message)
      return
    end
    if run then
      -- One notification for a shared bundle failure, naming every gem that waited on it
      run.notified = true
      message =
        string.format("%s in %s, so %s won't start.", failure_text[reason], cwd, table.concat(run.gems, " and "))
    end
    local hint = reason == "gem_install_failed" and ("Try `gem install " .. gem_name .. "` in a terminal")
      or "Try `bundle install` in a terminal"
    local last_lines = #output > 0 and ("\n\n" .. tail(output, 5)) or ""
    notify(
      string.format(
        "%s %s to see why, then run :GemInstallCacheClear and reopen the file. Full output: :GemInstallLog%s",
        message,
        hint,
        last_lines
      ),
      vim.log.levels.ERROR
    )
    invoke_callback(false, message .. last_lines)
  end

  local function install_with_gem()
    gem_install(gem_name, cwd, handle, function(ok, output)
      if ok then
        debug_log(string.format("gem install %s succeeded:\n%s", gem_name, table.concat(output, "\n")))
        succeed()
      else
        fail("gem_install_failed", output)
      end
    end)
  end

  -- Step 2: If bundle is available, make sure the project's bundle is installed
  if vim.fn.executable("bundle") == 1 and gemfile ~= "" then
    ensure_bundle(cwd, gem_name, handle, function(ok, reason, output, run)
      if not ok then
        fail(reason, output, run)
      elseif vim.fn.executable(gem_name) == 1 then
        succeed()
      else
        -- Bundler can install executables outside PATH (e.g. under vendor/bundle).
        -- Check the project's bundle before attempting a separate global installation.
        vim.fn.jobstart({ "bundle", "info", "--path", gem_name }, {
          cwd = cwd,
          on_exit = function(_, exit_code)
            if exit_code == 0 then
              debug_log(string.format("%s provided by the bundle in %s", gem_name, cwd))
              succeed()
            else
              debug_log(
                string.format("%s not provided by the bundle in %s, falling back to gem install", gem_name, cwd)
              )
              install_with_gem()
            end
          end,
        })
      end
    end)
  else
    -- Step 3: No bundle available, fall back to gem install
    debug_log("bundle not available, falling back to gem install")
    install_with_gem()
  end
end

return M
