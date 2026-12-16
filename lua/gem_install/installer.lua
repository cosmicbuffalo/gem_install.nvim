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

--- The Ruby version the project asks for, and the file that says so: `.ruby-version` (rvm, rbenv,
--- chruby, mise) or `.tool-versions` (asdf, mise) in `cwd` or a parent. A version like "3.4" or
--- "3.4.13"; nil when there's no such file or it doesn't name a plain version (e.g. "jruby-9.4").
local function project_ruby(cwd)
  local file = vim.fn.findfile(".ruby-version", cwd .. ";")
  if file ~= "" then
    local line = vim.fn.readfile(file, "", 1)[1] or ""
    return line:gsub("^%s*ruby%-", ""):match("^%s*(%d+%.%d+%.?%d*)"), vim.fn.fnamemodify(file, ":p")
  end
  file = vim.fn.findfile(".tool-versions", cwd .. ";")
  if file ~= "" then
    for _, line in ipairs(vim.fn.readfile(file)) do
      local version = line:match("^%s*ruby%s+(%d+%.%d+%.?%d*)")
      if version then
        return version, vim.fn.fnamemodify(file, ":p")
      end
    end
  end
end

--- Calls `done(problem)` with nil when `cmd` ("gem" or "bundle") runs the Ruby the project asks for,
--- or when that can't be told, and otherwise with a line explaining the mismatch. Installing with
--- another Ruby puts gems built for it into the project's gem directory: e.g. when a version manager
--- points GEM_HOME and PATH at a Ruby that isn't installed yet, `gem` is the system one.
local function check_ruby(cmd, cwd, done)
  local wanted, file = project_ruby(cwd)
  if not wanted then
    done(nil)
    return
  end
  local actual
  start_job({ cmd, "env" }, {
    cwd = cwd,
    stdout_buffered = true,
    on_stdout = function(_, data)
      for _, line in ipairs(data) do
        -- `gem env`: "  - RUBY VERSION: 3.4.13 (...)"; `bundle env`: "Ruby   3.4.13p195 (...)"
        actual = actual or line:match("RUBY VERSION: (%d+%.%d+%.?%d*)") or line:match("^Ruby%s+(%d+%.%d+%.?%d*)")
      end
    end,
    on_exit = function()
      local parts = vim.split(actual or "", ".", { plain = true })
      for i, part in ipairs(vim.split(wanted, ".", { plain = true })) do
        if actual and parts[i] ~= part then
          done(
            string.format("`%s` (%s) runs Ruby %s, but %s asks for %s", cmd, vim.fn.exepath(cmd), actual, file, wanted)
          )
          return
        end
      end
      done(nil)
    end,
  }, function(err)
    debug_log(err)
    done(nil)
  end)
end

--- Runs `gem install gem_name` in `cwd` and calls `done(ok, output, reason)`. `reason` is
--- "wrong_ruby" when it didn't run because `gem` uses a Ruby other than the project's.
local function gem_install(gem_name, cwd, handle, done)
  check_ruby("gem", cwd, function(problem)
    if problem then
      done(false, { problem }, "wrong_ruby")
      return
    end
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
  end)
end

local function add_to_path(dir)
  vim.env.PATH = vim.env.PATH .. ":" .. dir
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
--- Ruby only answers when the gem resolves on its `Gem.path`: an executable left by an install in
--- another environment (e.g. before GEM_HOME/GEM_PATH were set) can't load its gem.
local function find_executable(gem_name, cwd, done)
  if vim.fn.executable(gem_name) == 1 then
    done(true)
    return
  end
  local dirs = {}
  local script = "puts Gem.bindir, Gem.bindir(Gem.user_dir) if Gem::Specification.find_all_by_name(ARGV[0]).any?"
  start_job({ "ruby", "-e", script, gem_name }, {
    cwd = cwd,
    stdout_buffered = true,
    on_stdout = function(_, data)
      dirs = data
    end,
    on_exit = function()
      for _, dir in ipairs(dirs) do
        if vim.fn.executable(dir .. "/" .. gem_name) == 1 then
          debug_log(string.format("%s found in %s, outside PATH", gem_name, dir))
          add_to_path(dir)
          done(true)
          return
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
--- Progress shows on the first caller's `handle` only, so gems sharing a run show one display.
local function ensure_bundle(cwd, gem_name, handle, done)
  local existing = bundle_runs[cwd]
  if existing then
    table.insert(existing.callbacks, done)
    table.insert(existing.gems, gem_name)
    return
  end
  local run = { callbacks = { done }, gems = { gem_name }, notified = false }
  bundle_runs[cwd] = run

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

  local function install()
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
  end

  local function check_and_install()
    start_job("bundle check", {
      cwd = cwd,
      on_exit = function(_, check_exit_code)
        if check_exit_code == 0 then
          debug_log("bundle check passed in " .. cwd)
          finish(true, nil, {})
          return
        end
        check_ruby("bundle", cwd, function(problem)
          if problem then
            finish(false, "wrong_ruby", { problem })
          else
            install()
          end
        end)
      end,
    }, spawn_failed)
  end

  if vim.fn.executable("bundle") == 1 then
    check_and_install()
    return
  end
  -- A Gemfile but no bundler (e.g. a new Ruby or gemset): install it so the bundle can be installed
  gem_install("bundler", cwd, handle, function(ok, output, reason)
    if reason == "wrong_ruby" then
      finish(false, reason, output)
    elseif ok and vim.fn.executable("bundle") == 1 then
      debug_log("Installed bundler in " .. cwd)
      check_and_install()
    else
      finish(false, "no_bundler", output)
    end
  end)
end

local failure_text = {
  timeout = "bundle install timed out",
  bundle_install_failed = "bundle install failed",
  gem_install_failed = "gem install failed",
  spawn_failed = "couldn't start bundler",
  wrong_ruby = "installs would use the wrong Ruby",
}

function M.install(gem_name, callback)
  local function invoke_callback(installed, err, source)
    if callback then
      callback(installed, gem_name, err, source)
    end
  end

  local gemfile = vim.fn.findfile("Gemfile", ".;")

  -- Step 1: An executable on PATH is all a project without a Gemfile needs. With a Gemfile, the
  -- gem usually loads the project's bundle (ruby-lsp, rubocop plugins), so make sure it's installed.
  local on_path = vim.fn.executable(gem_name) == 1
  if on_path and gemfile == "" then
    debug_log(string.format("%s executable found, skipping installation", gem_name))
    invoke_callback(true, nil, "path")
    return
  end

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
      if now - cached_at < ttl_seconds and on_path then
        -- Its failure was already reported; the gem on PATH still starts, as it did before
        debug_log(string.format("%s found on PATH, skipping the bundle check that failed before", gem_name))
        invoke_callback(true, nil, "path")
        return
      elseif now - cached_at < ttl_seconds then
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
          local fix = key == cwd and "bundle install" or ("gem install " .. gem_name)
          notify(
            string.format(
              "Not installing %s in %s: %s there %s, so %s won't start. Fix it (try `%s` in a terminal), then run :GemInstallCacheClear and reopen the file. Details: :GemInstallLog",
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

  -- The progress display appears on the first message, so a gem that only waits on another gem's
  -- bundle run (or finds the bundle installed) doesn't show one
  local progress
  local handle = setmetatable({
    finish = function()
      if progress then
        progress:finish()
      end
    end,
    cancel = function(_, message)
      if progress then
        progress.message = message
        progress:cancel()
      end
    end,
  }, {
    __newindex = function(_, key, value)
      progress = progress
        or require("fidget.progress").handle.create({ title = gem_name, lsp_client = { name = gem_name } })
      progress[key] = value
    end,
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
    if vim.v.exiting ~= vim.NIL then
      -- Neovim stopped the install as it quit: that isn't a broken bundle, so don't cache it
      debug_log(string.format("Install for %s stopped because Neovim is quitting", gem_name))
      return
    end
    handle:cancel(failure_text[reason])
    local key = reason == "gem_install_failed" and gem_key(cwd, gem_name) or cwd
    -- A process that couldn't start, or the wrong Ruby, is a local problem, not a broken bundle,
    -- so it isn't cached; the next file open retries.
    if reason ~= "spawn_failed" and reason ~= "wrong_ruby" then
      local data = cache.load()
      data[key] = { failed = true, reason = reason, gem = gem_name, timestamp = os.time() }
      cache.save(data)
      -- This notification covers the failure, so a later cached-failure skip needn't repeat it
      skip_notified[key] = true
    end

    -- A gem on PATH still starts, as it did before bundle checks; it just may not work fully
    local consequence = on_path and "may not work" or "won't start"
    local function give_up(err)
      if on_path then
        invoke_callback(true, nil, "path")
      else
        invoke_callback(false, err)
      end
    end

    local message = string.format("%s in %s, so %s %s.", failure_text[reason], cwd, gem_name, consequence)
    debug_log(message .. (#output > 0 and ("\n" .. table.concat(output, "\n")) or ""))
    if run and run.notified then
      give_up(message)
      return
    end
    if run then
      -- One notification for a shared bundle failure, naming every gem that waited on it
      run.notified = true
      message = string.format("%s in %s, so %s %s.", failure_text[reason], cwd, join_names(run.gems), consequence)
    end
    local hint = "Install the project's Ruby or switch to it, then restart Neovim from a shell that uses it."
      .. " If it already does, the executable below was installed by another Ruby: reinstall its gems."
    if reason ~= "wrong_ruby" then
      hint = (reason == "gem_install_failed" and ("Try `gem install " .. gem_name .. "`") or "Try `bundle install`")
        .. " in a terminal to see why, then run :GemInstallCacheClear and reopen the file."
    end
    local last_lines = #output > 0 and ("\n\n" .. tail(output, 5)) or ""
    notify(string.format("%s %s Full output: :GemInstallLog%s", message, hint, last_lines), vim.log.levels.ERROR)
    give_up(message .. last_lines)
  end

  local function install_with_gem(with_bundle)
    -- An earlier `gem install` may have put the executable outside PATH; use it rather than reinstall
    find_executable(gem_name, cwd, function(already_installed)
      if already_installed then
        succeed("path", with_bundle)
        return
      end
      gem_install(gem_name, cwd, handle, function(ok, output, reason)
        if not ok then
          fail(reason or "gem_install_failed", output)
          return
        end
        debug_log(string.format("gem install %s succeeded:\n%s", gem_name, table.concat(output, "\n")))
        -- A successful install can still leave the executable off PATH (e.g. RubyGems' user install)
        find_executable(gem_name, cwd, function(found)
          if found then
            succeed("gem", with_bundle)
          else
            table.insert(
              output,
              gem_name .. " installed, but its executable isn't on PATH or where Ruby puts gem executables"
            )
            fail("gem_install_failed", output)
          end
        end)
      end)
    end)
  end

  -- Step 2: With a Gemfile, make sure the project's bundle is installed
  if gemfile ~= "" then
    ensure_bundle(cwd, gem_name, handle, function(ok, reason, output, run)
      if reason == "no_bundler" then
        debug_log("bundler unavailable in " .. cwd .. ", falling back to gem install:\n" .. table.concat(output, "\n"))
        install_with_gem()
      elseif not ok then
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
    -- Step 3: No Gemfile, so install the gem by itself
    debug_log("no Gemfile, falling back to gem install")
    install_with_gem()
  end
end

return M
