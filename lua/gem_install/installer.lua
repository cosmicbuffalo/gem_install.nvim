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

--- "a", "a and b", "a, b and c"
local function join_names(names)
  if #names <= 2 then
    return table.concat(names, " and ")
  end
  return table.concat(vim.list_slice(names, 1, #names - 1), ", ") .. " and " .. names[#names]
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

--- Lets the next cached failure be reported again (called by :GemInstallCacheClear).
function M.reset_notices()
  skip_notified = {}
end

--- Cache key for failures that belong to one gem rather than to the project's bundle.
local function gem_key(cwd, gem_name)
  return cwd .. "::" .. gem_name
end

--- `vim.fn.jobstart`, but `on_spawn_error` runs (and nil is returned) when the job can't start.
--- A failed start never fires `on_exit`, so callers must not wait for it.
local function start_job(cmd, opts, on_spawn_error)
  -- Installs run unattended: fail on a password or credentials prompt instead of waiting forever.
  opts.stdin = "null"
  opts.env = vim.tbl_extend("keep", opts.env or {}, { GIT_TERMINAL_PROMPT = "0" })
  local ok, job_id = pcall(vim.fn.jobstart, cmd, opts)
  if ok and type(job_id) == "number" and job_id > 0 then
    return job_id
  end
  local cmd_text = type(cmd) == "table" and table.concat(cmd, " ") or cmd
  on_spawn_error("could not start `" .. cmd_text .. "` in " .. opts.cwd .. (ok and "" or (": " .. tostring(job_id))))
  return nil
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
  start_job({ "gem", "install", gem_name }, {
    cwd = cwd,
    on_stdout = collect,
    on_stderr = collect,
    on_exit = function(_, exit_code)
      flush()
      done(exit_code == 0, output)
    end,
  }, function(err)
    done(false, { err })
  end)
end

-- Directories added to PATH this session, so each is announced once.
local added_to_path = {}

local function add_to_path(dir)
  local sep = vim.fn.has("win32") == 1 and ";" or ":"
  local path = vim.env.PATH or ""
  if added_to_path[dir] or vim.tbl_contains(vim.split(path, sep, { plain = true }), dir) then
    return
  end
  added_to_path[dir] = true
  vim.env.PATH = path == "" and dir or (path .. sep .. dir)
  debug_log("Added " .. dir .. " to PATH")
  notify(
    string.format(
      "Added %s to PATH for this Neovim session, because gems installed there weren't on it. Add it to your shell's PATH to run them in a terminal too.",
      dir
    ),
    vim.log.levels.INFO
  )
end

--- Finds `gem_name`'s executable when it isn't on PATH, and calls `done(found)`.
--- Asks Ruby in `cwd` (so a version manager picks the project's Ruby) where `gem install` puts
--- executables: `Gem.bindir`, and the user directory RubyGems installs to when `Gem.bindir` isn't
--- writable. A directory holding the executable is added to PATH, so it starts by name.
local function find_executable(gem_name, cwd, done)
  if vim.fn.executable(gem_name) == 1 then
    done(true)
    return
  end
  local dirs = {}
  start_job({ "ruby", "-e", "puts Gem.bindir, Gem.bindir(Gem.user_dir)" }, {
    cwd = cwd,
    stdout_buffered = true,
    on_stdout = function(_, data)
      for _, line in ipairs(data or {}) do
        if line ~= "" then
          table.insert(dirs, line)
        end
      end
    end,
    on_exit = function(_, exit_code)
      if exit_code == 0 then
        for _, dir in ipairs(dirs) do
          if vim.fn.executable(dir .. "/" .. gem_name) == 1 then
            debug_log(string.format("%s found in %s, outside PATH", gem_name, dir))
            add_to_path(dir)
            done(true)
            return
          end
        end
      end
      done(false)
    end,
  }, function(err)
    debug_log(err)
    done(false)
  end)
end

--- Runs `bundle check`, then `bundle install` if needed, once per project directory at a time.
--- Calls `done(ok, reason, output, run)` for every caller once the shared run finishes. `run.gems`
--- lists the gems that waited on it, and `run.notified` lets them report a failure only once.
--- `run.handles` holds every waiter's progress handle so they all show the same status.
local function ensure_bundle(cwd, gem_name, handle, done)
  local existing = bundle_runs[cwd]
  if existing then
    table.insert(existing.callbacks, done)
    table.insert(existing.gems, gem_name)
    table.insert(existing.handles, handle)
    handle.message = existing.status or "waiting for bundle..."
    return
  end
  local run = { callbacks = { done }, gems = { gem_name }, handles = { handle }, notified = false }
  bundle_runs[cwd] = run

  -- Mirrors progress onto every handle waiting on this run, not just the first caller's
  local shared_handle = setmetatable({}, {
    __newindex = function(_, key, value)
      if key == "message" then
        run.status = value
      end
      for _, h in ipairs(run.handles) do
        h[key] = value
      end
    end,
  })

  local function finish(ok, reason, output)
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

  local function spawn_failed(err)
    finish(false, "spawn_failed", { err })
  end

  start_job("bundle check", {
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
      shared_handle.message = "bundle install..."
      local output = {}
      local collect, flush = output_collector(output, shared_handle)
      local timeout_ms = get_config().bundle_install_timeout
      local timed_out = false

      local job_id = start_job("bundle install", {
        cwd = cwd,
        on_stdout = collect,
        on_stderr = collect,
        on_exit = function(_, exit_code)
          flush()
          -- Exit 0 wins: the install can finish just as the timer fires
          if exit_code ~= 0 and timed_out then
            finish(false, "timeout", output)
          elseif exit_code == 0 then
            debug_log("bundle install succeeded in " .. cwd .. ":\n" .. table.concat(output, "\n"))
            finish(true, nil, output)
          else
            finish(false, "bundle_install_failed", output)
          end
        end,
      }, spawn_failed)

      -- No limit by default: stopping bundle install halfway leaves the bundle incomplete.
      if job_id and timeout_ms and timeout_ms > 0 then
        vim.defer_fn(function()
          if bundle_runs[cwd] == run then
            timed_out = true
            pcall(vim.fn.jobstop, job_id)
          end
        end, timeout_ms)
      end
    end,
  }, spawn_failed)
end

local failure_text = {
  timeout = "bundle install timed out",
  bundle_install_failed = "bundle install failed",
  gem_install_failed = "gem install failed",
  not_found_after_install = "gem install finished but its executable wasn't found",
  spawn_failed = "couldn't start bundler",
}

--- Failures that belong to one gem, cached under `gem_key` rather than the project.
local gem_failures = { gem_install_failed = true, not_found_after_install = true }

--- What to do about a failure, as a phrase that follows "Fix it (" or starts a sentence.
local function fix_hint(reason, gem_name)
  if reason == "not_found_after_install" then
    return string.format("find it with `gem contents %s` and add its directory to PATH", gem_name)
  elseif gem_failures[reason] then
    return string.format("try `gem install %s` in a terminal to see why", gem_name)
  end
  return "try `bundle install` in a terminal to see why"
end

function M.install(gem_name, callback)
  local function invoke_callback(installed, err, source)
    if callback then
      callback(installed, gem_name, err, source)
    end
  end

  -- Step 1: Check if the executable already exists - if so, we're done
  if vim.fn.executable(gem_name) == 1 then
    debug_log(string.format("%s executable found, skipping installation", gem_name))
    invoke_callback(true, nil, "path")
    return
  end

  local gemfile = vim.fn.findfile("Gemfile", ".;")
  local cwd = gemfile ~= "" and vim.fn.fnamemodify(gemfile, ":p:h") or vim.fn.getcwd()
  -- Normalize the path (remove trailing slash)
  cwd = cwd:gsub("/$", "")

  -- A bundle failure (keyed by project) blocks every gem there; a gem failure only blocks that gem.
  local cache_data = cache.load()
  local ttl_seconds = get_config().cache_ttl_days * 24 * 60 * 60
  local now = os.time()
  local legacy = cache_data[cwd]
  if legacy and legacy.reason == "gem_install_failed" and legacy.gem then
    -- Older versions cached a gem's failure under the project key; it only belongs to that gem
    cache_data[gem_key(cwd, legacy.gem)] = legacy
    cache_data[cwd] = nil
    cache.save(cache_data)
  end
  for _, key in ipairs({ cwd, gem_key(cwd, gem_name) }) do
    local cached_entry = cache_data[key]
    if cached_entry and cached_entry.failed then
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
        if not skip_notified[key] then
          skip_notified[key] = true
          local what = key == cwd and "Ruby language server gems" or gem_name
          local fix = fix_hint(key == cwd and "bundle_install_failed" or cached_entry.reason, gem_name)
          notify(
            string.format(
              "Not installing %s in %s: %s there %s, so %s won't start. Fix it (%s), then run :GemInstallCacheClear and reopen the file. Details: :GemInstallLog",
              what,
              cwd,
              failure_text[cached_entry.reason] or "installation failed",
              days == 0 and "earlier today" or string.format("%d day(s) ago", days),
              key == cwd and "they" or "it",
              fix
            ),
            vim.log.levels.WARN
          )
        end
        invoke_callback(false, "Skipping install (previously failed)")
        return
      else
        debug_log(string.format("Cache entry for %s expired, retrying installation", gem_name))
        cache_data[key] = nil
        cache.save(cache_data)
      end
    end
  end

  local progress = require("fidget.progress")
  local handle = progress.handle.create({
    title = gem_name,
    message = "checking...",
    lsp_client = { name = gem_name },
  })

  --- `source` is where the gem came from: "path", "bundle" (in the bundle, maybe outside PATH) or "gem".
  --- `bundle_ok` is true when this run just proved the project's bundle is installed.
  local function succeed(source, bundle_ok)
    handle:finish()
    local data = cache.load()
    data[gem_key(cwd, gem_name)] = nil
    if bundle_ok or not data[cwd] then
      data[cwd] = { failed = false, timestamp = os.time() }
    end
    cache.save(data)
    invoke_callback(true, nil, source)
  end

  local function fail(reason, output, run)
    handle.message = failure_text[reason]
    handle:cancel()
    local key = gem_failures[reason] and gem_key(cwd, gem_name) or cwd
    -- A process that couldn't start is a local, usually passing problem, not a broken bundle,
    -- so it isn't cached; the next file open retries.
    if reason ~= "spawn_failed" then
      local data = cache.load()
      data[key] = { failed = true, reason = reason, gem = gem_name, timestamp = os.time() }
      cache.save(data)
      -- This notification covers the failure, so a later cached-failure skip needn't repeat it
      skip_notified[key] = true
    end

    local message = string.format("%s in %s, so %s won't start.", failure_text[reason], cwd, gem_name)
    debug_log(message .. (#output > 0 and ("\n" .. table.concat(output, "\n")) or ""))
    if run and run.notified then
      invoke_callback(false, message)
      return
    end
    if run then
      -- One notification for a shared bundle failure, naming every gem that waited on it
      run.notified = true
      message = string.format("%s in %s, so %s won't start.", failure_text[reason], cwd, join_names(run.gems))
    end
    local hint = fix_hint(reason, gem_name):gsub("^%l", string.upper)
    local last_lines = #output > 0 and ("\n\n" .. tail(output, 5)) or ""
    notify(
      string.format(
        "%s %s, then run :GemInstallCacheClear and reopen the file. Full output: :GemInstallLog%s",
        message,
        hint,
        last_lines
      ),
      vim.log.levels.ERROR
    )
    invoke_callback(false, message .. last_lines)
  end

  local function install_with_gem(with_bundle)
    gem_install(gem_name, cwd, handle, function(ok, output)
      if not ok then
        fail("gem_install_failed", output)
        return
      end
      debug_log(string.format("gem install %s succeeded:\n%s", gem_name, table.concat(output, "\n")))
      -- A successful install can still leave the executable off PATH (e.g. RubyGems' user install)
      find_executable(gem_name, cwd, function(found)
        if found then
          succeed("gem", with_bundle)
        else
          fail("not_found_after_install", output)
        end
      end)
    end)
  end

  local function install_missing()
    -- Step 2: If bundle is available, make sure the project's bundle is installed
    if vim.fn.executable("bundle") == 1 and gemfile ~= "" then
      ensure_bundle(cwd, gem_name, handle, function(ok, reason, output, run)
        if not ok then
          fail(reason, output, run)
        elseif vim.fn.executable(gem_name) == 1 then
          succeed("path", true)
        else
          -- Bundler can install executables outside PATH (e.g. under vendor/bundle).
          -- Check the project's bundle before attempting a separate global installation.
          local function not_bundled()
            debug_log(string.format("%s not provided by the bundle in %s, falling back to gem install", gem_name, cwd))
            install_with_gem(true)
          end
          start_job({ "bundle", "info", "--path", gem_name }, {
            cwd = cwd,
            on_exit = function(_, exit_code)
              if exit_code == 0 then
                debug_log(string.format("%s provided by the bundle in %s", gem_name, cwd))
                succeed("bundle", true)
              else
                not_bundled()
              end
            end,
          }, function(err)
            debug_log(err)
            not_bundled()
          end)
        end
      end)
    else
      -- Step 3: No bundle available, fall back to gem install
      debug_log("bundle not available, falling back to gem install")
      install_with_gem()
    end
  end

  -- An earlier `gem install` may have put the executable outside PATH; use it rather than reinstall
  find_executable(gem_name, cwd, function(found)
    if found then
      succeed("path")
    else
      install_missing()
    end
  end)
end

return M
