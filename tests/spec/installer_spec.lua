describe("installer module", function()
  local installer
  local cache
  local test_dir
  local original_cwd

  before_each(function()
    -- Reset module cache to get fresh state
    package.loaded["gem_install"] = nil
    package.loaded["gem_install.cache"] = nil
    package.loaded["gem_install.installer"] = nil

    test_dir = _G.test_helpers.create_temp_dir()
    original_cwd = vim.fn.getcwd()

    -- Set up gem_install with test cache file
    local gem_install = require("gem_install")
    gem_install.config.cache_file = test_dir .. "/test_cache.json"
    gem_install.config.log_file = test_dir .. "/test_log.txt"
    gem_install.config.bundle_install_timeout = 5000
    -- Tests that check notifications turn them back on
    gem_install.config.notify = false

    cache = require("gem_install.cache")
    installer = require("gem_install.installer")
  end)

  after_each(function()
    vim.cmd("cd " .. vim.fn.fnameescape(original_cwd))
    _G.test_helpers.cleanup_temp_dir(test_dir)
  end)

  describe("install", function()
    describe("when executable already exists", function()
      it("should succeed immediately without installation", function()
        -- "ls" is a common executable that should exist
        local callback_called = false
        local callback_result = nil

        installer.install("ls", function(installed, gem_name, err)
          callback_called = true
          callback_result = { installed = installed, gem_name = gem_name, err = err }
        end)

        assert.is_true(callback_called)
        assert.is_true(callback_result.installed)
        assert.equals("ls", callback_result.gem_name)
        assert.is_nil(callback_result.err)
      end)
    end)

    describe("when cache indicates previous failure", function()
      it("should skip installation and return error when cache is fresh", function()
        -- Create a project directory with Gemfile
        local project_dir = test_dir .. "/project"
        vim.fn.mkdir(project_dir, "p")
        _G.test_helpers.create_gemfile(project_dir)

        -- Mark as failed in cache using the absolute path with recent timestamp
        local abs_project_dir = vim.fn.fnamemodify(project_dir, ":p"):gsub("/$", "")
        cache.save({
          [abs_project_dir] = { failed = true, reason = "bundle_install_failed", timestamp = os.time() },
        })

        -- Change to project directory so Gemfile is found
        vim.cmd("cd " .. vim.fn.fnameescape(project_dir))

        local callback_called = false
        local callback_result = nil

        -- Use a gem name that won't be found as executable
        installer.install("nonexistent-gem-12345", function(installed, gem_name, err)
          callback_called = true
          callback_result = { installed = installed, gem_name = gem_name, err = err }
        end)

        -- The callback is synchronous when cache indicates failure
        assert.is_true(callback_called)
        assert.is_false(callback_result.installed)
        assert.is_not_nil(callback_result.err)
        assert.is_true(callback_result.err:match("previously failed") ~= nil)
      end)

      it("should retry installation when cache entry has expired", function()
        -- Create a project directory with Gemfile
        local project_dir = test_dir .. "/project_expired"
        vim.fn.mkdir(project_dir, "p")
        _G.test_helpers.create_gemfile(project_dir)

        -- Mark as failed in cache with an old timestamp (8 days ago)
        local abs_project_dir = vim.fn.fnamemodify(project_dir, ":p"):gsub("/$", "")
        local eight_days_ago = os.time() - (8 * 24 * 60 * 60)
        cache.save({
          [abs_project_dir] = { failed = true, reason = "bundle_install_failed", timestamp = eight_days_ago },
        })

        vim.cmd("cd " .. vim.fn.fnameescape(project_dir))

        -- Mock executable and jobstart to track if installation is attempted
        local original_executable = vim.fn.executable
        local original_jobstart = vim.fn.jobstart
        local installation_attempted = false

        vim.fn.executable = function(name)
          if name == "bundle" or name == "expired-gem-test" then
            return 0
          end
          return original_executable(name)
        end

        vim.fn.jobstart = function(cmd, opts)
          local text = type(cmd) == "table" and table.concat(cmd, " ") or cmd
          if text:match("^gem install") then
            installation_attempted = true
            vim.schedule(function()
              if opts and opts.on_exit then
                opts.on_exit(nil, 0) -- Simulate success
              end
            end)
            return 1
          end
          return original_jobstart(cmd, opts)
        end

        local callback_called = false

        installer.install("expired-gem-test", function(_installed, _gem_name, _err)
          callback_called = true
        end)

        _G.test_helpers.wait_for(function()
          return callback_called
        end, 5000)

        vim.fn.executable = original_executable
        vim.fn.jobstart = original_jobstart

        -- The key assertion: installation was retried because cache expired
        assert.is_true(installation_attempted, "Expected installation to be attempted after cache expiry")
      end)
    end)

    describe("when bundle is not available", function()
      it("should fall back to gem install path", function()
        -- Create a directory without Gemfile
        local project_dir = test_dir .. "/no_gemfile"
        vim.fn.mkdir(project_dir, "p")
        vim.cmd("cd " .. vim.fn.fnameescape(project_dir))

        -- Mock executable check to ensure bundle is not found but gem is
        local original_executable = vim.fn.executable
        local original_jobstart = vim.fn.jobstart
        local gem_install_called = false

        vim.fn.executable = function(name)
          if name == "bundle" or name == "test-gem-xyz" then
            return 0
          end
          return original_executable(name)
        end

        -- Mock jobstart to capture what command is run
        vim.fn.jobstart = function(cmd, opts)
          local text = type(cmd) == "table" and table.concat(cmd, " ") or cmd
          if text:match("^gem install") then
            gem_install_called = true
            -- Simulate immediate failure
            vim.schedule(function()
              if opts and opts.on_exit then
                opts.on_exit(nil, 1)
              end
            end)
            return 1
          end
          return original_jobstart(cmd, opts)
        end

        local callback_called = false

        installer.install("test-gem-xyz", function(_installed, _gem_name, _err)
          callback_called = true
        end)

        -- Wait for async operations
        _G.test_helpers.wait_for(function()
          return callback_called
        end, 5000)

        vim.fn.executable = original_executable
        vim.fn.jobstart = original_jobstart

        -- The key assertion: gem install path was taken since bundle wasn't available
        assert.is_true(gem_install_called, "Expected gem install to be called when bundle is unavailable")
      end)
    end)

    describe("with a Gemfile and bundle available", function()
      local original_executable
      local original_jobstart
      local original_jobstop
      local project_dir
      local jobs
      local job_opts
      local notifications
      local original_path

      -- Mocks `bundle` and job results. `results` maps a command prefix to its exit code, or
      -- "hang" for a job that only ends when stopped. `provides` maps a command prefix to the
      -- executables that exist after that command succeeds. Returns the set of available
      -- executables (`bundle` and `fake-*`) for tests to change.
      local function mock(results, provides, chunks)
        local available = { bundle = true }
        local hanging = {}
        vim.fn.executable = function(name)
          if name == "bundle" or name:match("^fake%-") then
            return available[name] and 1 or 0
          end
          return original_executable(name)
        end
        vim.fn.jobstart = function(cmd, opts)
          cmd = type(cmd) == "table" and table.concat(cmd, " ") or cmd
          table.insert(jobs, cmd)
          job_opts[cmd] = opts
          local id = #jobs
          local code, matched = 0, ""
          for prefix, result in pairs(results) do
            if cmd:sub(1, #prefix) == prefix and #prefix > #matched then
              code, matched = result, prefix
            end
          end
          if code == "spawn_fail" then
            return -1
          end
          if code == "hang" then
            hanging[id] = opts
            return id
          end
          vim.schedule(function()
            if code == 0 then
              for prefix, names in pairs(provides or {}) do
                if cmd:sub(1, #prefix) == prefix then
                  for _, name in ipairs(names) do
                    available[name] = true
                  end
                end
              end
            end
            if chunks and chunks[cmd] then
              for _, chunk in ipairs(chunks[cmd]) do
                opts["on_" .. chunk.stream](nil, chunk.data, chunk.stream)
              end
            elseif opts.on_stdout then
              opts.on_stdout(nil, { "output of " .. cmd })
            end
            opts.on_exit(nil, code)
          end)
          return id
        end
        vim.fn.jobstop = function(id)
          local opts = hanging[id]
          hanging[id] = nil
          if opts then
            vim.schedule(function()
              opts.on_exit(nil, 143)
            end)
          end
        end
        return available
      end

      local function count(prefix)
        return #vim.tbl_filter(function(cmd)
          return cmd:sub(1, #prefix) == prefix
        end, jobs)
      end

      before_each(function()
        original_executable = vim.fn.executable
        original_jobstart = vim.fn.jobstart
        original_jobstop = vim.fn.jobstop
        original_path = vim.env.PATH
        project_dir = test_dir .. "/bundled"
        vim.fn.mkdir(project_dir, "p")
        _G.test_helpers.create_gemfile(project_dir)
        vim.cmd("cd " .. vim.fn.fnameescape(project_dir))
        jobs = {}
        job_opts = {}
        notifications = _G.test_helpers.capture_notifications()
        require("gem_install").config.bundle_install_timeout = nil
        require("gem_install").config.notify = true
      end)

      after_each(function()
        vim.fn.executable = original_executable
        vim.fn.jobstart = original_jobstart
        vim.fn.jobstop = original_jobstop
        vim.env.PATH = original_path
        notifications.restore()
      end)

      local function notified(level, pattern)
        vim.wait(200, function()
          return false
        end)
        return #vim.tbl_filter(function(n)
          return n.level == level and n.msg:match(pattern) ~= nil
        end, notifications.notifications)
      end

      it("shares one bundle install between gems asking at the same time", function()
        mock({ ["bundle check"] = 1, ["bundle install"] = 0 }, { ["bundle install"] = { "fake-lsp", "fake-cop" } })
        local results = {}
        installer.install("fake-lsp", function(ok)
          results.lsp = ok
        end)
        installer.install("fake-cop", function(ok)
          results.cop = ok
        end)

        assert.is_true(_G.test_helpers.wait_for(function()
          return results.lsp ~= nil and results.cop ~= nil
        end))
        assert.is_true(results.lsp)
        assert.is_true(results.cop)
        assert.equals(1, count("bundle check"))
        assert.equals(1, count("bundle install"))
        assert.equals(1, notified(vim.log.levels.INFO, "Running bundle install"))
      end)

      it("shows a shared bundle install's progress once, under the gem that started it", function()
        local progress = package.loaded["fidget.progress"]
        local original_create = progress.handle.create
        local displays = {}
        progress.handle.create = function(opts)
          table.insert(displays, opts.title)
          return original_create(opts)
        end
        mock({ ["bundle check"] = 1, ["bundle install"] = 0 }, { ["bundle install"] = { "fake-lsp", "fake-cop" } })
        local done = 0
        installer.install("fake-lsp", function()
          done = done + 1
        end)
        installer.install("fake-cop", function()
          done = done + 1
        end)

        local finished = _G.test_helpers.wait_for(function()
          return done == 2
        end)
        progress.handle.create = original_create
        assert.is_true(finished)
        assert.same({ "fake-lsp" }, displays)
      end)

      it("notifies with a fix when bundle install fails, and caches the failure", function()
        mock({ ["bundle check"] = 1, ["bundle install"] = 1 })
        local result
        installer.install("fake-lsp", function(ok, _, err)
          result = { ok = ok, err = err }
        end)

        assert.is_true(_G.test_helpers.wait_for(function()
          return result ~= nil
        end))
        assert.is_false(result.ok)
        assert.equals(1, notified(vim.log.levels.ERROR, "bundle install failed.*GemInstallCacheClear"))
      end)

      it("doesn't cache an install Neovim stopped as it quit", function()
        -- v:exiting can't be set from a test, so a child Neovim quits during a real bundle install
        local cache_file = test_dir .. "/quit_cache.json"
        local script = test_dir .. "/quit.lua"
        vim.fn.writefile({
          "package.loaded['fidget.progress'] = { handle = { create = function() return {} end } }",
          "local config = require('gem_install').config",
          "config.cache_file = " .. vim.inspect(cache_file),
          "config.log_file = " .. vim.inspect(test_dir .. "/quit_log.txt"),
          "config.notify = false",
          "local executable, jobstart = vim.fn.executable, vim.fn.jobstart",
          "vim.fn.executable = function(name) return name == 'bundle' and 1 or executable(name) end",
          "vim.fn.jobstart = function(cmd, opts)",
          "  if cmd == 'bundle check' then cmd = 'false' end",
          "  if cmd == 'bundle install' then",
          "    cmd = 'sleep 30'",
          "    vim.schedule(function() vim.cmd('qa!') end)",
          "  end",
          "  return jobstart(cmd, opts)",
          "end",
          "require('gem_install.installer').install('fake-lsp', function() end)",
        }, script)
        local nvim = vim.v.progpath
        local result = vim
          .system({ nvim, "--headless", "--clean", "--cmd", "set rtp^=" .. original_cwd, "-l", script }, {
            cwd = project_dir,
          })
          :wait(10000)

        assert.equals(0, result.code)
        assert.is_truthy(vim.fn.readfile(test_dir .. "/quit_log.txt")[1]:match("stopped because Neovim is quitting"))
        assert.equals(0, vim.fn.filereadable(cache_file))
      end)

      it("reports a shared bundle failure once, naming every gem", function()
        mock({ ["bundle check"] = 1, ["bundle install"] = 1 })
        local done = 0
        installer.install("fake-lsp", function()
          done = done + 1
        end)
        installer.install("fake-cop", function()
          done = done + 1
        end)

        assert.is_true(_G.test_helpers.wait_for(function()
          return done == 2
        end))
        assert.equals(1, notified(vim.log.levels.ERROR, "bundle install failed"))
        assert.equals(1, notified(vim.log.levels.ERROR, "fake%-lsp and fake%-cop won't start"))
        local abs = vim.fn.getcwd():gsub("/$", "")
        assert.equals("bundle_install_failed", cache.load()[abs].reason)
      end)

      for _, exit_code in ipairs({ 0, 1 }) do
        it("completes other callers when a callback throws after bundle exit " .. exit_code, function()
          mock(
            { ["bundle check"] = 1, ["bundle install"] = exit_code },
            { ["bundle install"] = { "fake-lsp", "fake-cop" } }
          )
          local result
          installer.install("fake-lsp", function()
            error("consumer callback failed")
          end)
          installer.install("fake-cop", function(ok)
            result = ok
          end)

          assert.is_true(_G.test_helpers.wait_for(function()
            return result ~= nil
          end))
          assert.equals(exit_code == 0, result)
          assert.equals(1, count("bundle install"))
          assert.equals(1, notified(vim.log.levels.ERROR, "Install callback failed.*consumer callback failed"))
        end)
      end

      for _, command in ipairs({ "bundle install", "gem install fake-lsp" }) do
        it("reassembles split stdout and stderr lines from " .. command, function()
          mock({ ["bundle check"] = 1, ["bundle install"] = 1, ["gem install"] = 1 }, nil, {
            [command] = {
              { stream = "stdout", data = { "Could not find gem " } },
              { stream = "stderr", data = { "Permission " } },
              { stream = "stdout", data = { "private-" } },
              { stream = "stdout", data = { "server-" } },
              { stream = "stdout", data = { "tool", "", "detail one", "detail " } },
              { stream = "stderr", data = { "denied", "" } },
              { stream = "stdout", data = { "two", "unfinished" } },
              { stream = "stderr", data = { "stderr tail" } },
              { stream = "stdout", data = { "" } },
            },
          })
          if command:match("^gem install") then
            vim.fn.executable = function()
              return 0
            end
          end
          local result
          installer.install("fake-lsp", function(ok, _, err)
            result = { ok = ok, err = err }
          end)

          assert.is_true(_G.test_helpers.wait_for(function()
            return result ~= nil
          end))
          assert.is_false(result.ok)
          -- Six complete non-empty lines, including unterminated lines at process exit.
          local lines =
            "Could not find gem private-server-tool\ndetail one\nPermission denied\ndetail two\nunfinished\nstderr tail"
          local expected_tail = "detail one\nPermission denied\ndetail two\nunfinished\nstderr tail"
          assert.is_truthy(result.err:find(expected_tail, 1, true))
          assert.is_nil(result.err:find("Could not find gem", 1, true))
          assert.equals(1, notified(vim.log.levels.ERROR, "unfinished\nstderr tail"))
          local log = table.concat(vim.fn.readfile(require("gem_install").config.log_file), "\n")
          assert.is_truthy(log:find(lines, 1, true))
        end)
      end

      it("reports a skipped install only once per project per session", function()
        local abs = vim.fn.getcwd():gsub("/$", "")
        cache.save({ [abs] = { failed = true, reason = "timeout", timestamp = os.time() } })
        mock({})
        installer.install("fake-lsp", function() end)
        installer.install("fake-cop", function() end)

        assert.equals(1, notified(vim.log.levels.WARN, "bundle install timed out.*GemInstallCacheClear"))
        assert.equals(0, #jobs)
      end)

      it("does not stop bundle install without a configured timeout", function()
        mock({ ["bundle check"] = 1, ["bundle install"] = "hang" })
        local called = false
        installer.install("fake-lsp", function()
          called = true
        end)
        assert.is_false(_G.test_helpers.wait_for(function()
          return called
        end, 300))
      end)

      it("fails with a timeout when bundle_install_timeout is set", function()
        require("gem_install").config.bundle_install_timeout = 50
        mock({ ["bundle check"] = 1, ["bundle install"] = "hang" })
        local result
        installer.install("fake-lsp", function(ok, _, err)
          result = { ok = ok, err = err }
        end)

        assert.is_true(_G.test_helpers.wait_for(function()
          return result ~= nil
        end, 2000))
        assert.is_false(result.ok)
        assert.is_truthy(result.err:match("timed out"))
        assert.equals(1, notified(vim.log.levels.ERROR, "bundle install timed out"))
      end)

      it("uses a bundled gem even when its executable is outside PATH", function()
        mock({ ["bundle check"] = 0, ["bundle info --path fake-lsp"] = 0 })
        local result
        installer.install("fake-lsp", function(ok)
          result = ok
        end)

        assert.is_true(_G.test_helpers.wait_for(function()
          return result ~= nil
        end))
        assert.is_true(result)
        assert.equals(0, vim.fn.executable("fake-lsp"))
        assert.equals(1, count("bundle info --path fake-lsp"))
        assert.equals(0, count("gem install"))
        local abs = vim.fn.getcwd():gsub("/$", "")
        assert.is_false(cache.load()[abs].failed)
      end)

      it("falls back to gem install when the bundle doesn't provide the gem", function()
        mock(
          { ["bundle check"] = 0, ["bundle info --path fake-lsp"] = 1, ["gem install"] = 0 },
          { ["gem install"] = { "fake-lsp" } }
        )
        local result
        installer.install("fake-lsp", function(ok)
          result = ok
        end)

        assert.is_true(_G.test_helpers.wait_for(function()
          return result ~= nil
        end))
        assert.is_true(result)
        assert.equals(1, count("bundle info --path fake-lsp"))
        assert.equals(1, count("gem install fake-lsp"))
      end)

      it("fails and clears the shared run when bundle check can't start", function()
        mock({ ["bundle check"] = "spawn_fail" })
        local first
        installer.install("fake-lsp", function(ok)
          first = ok
        end)
        assert.is_true(_G.test_helpers.wait_for(function()
          return first ~= nil
        end))
        assert.is_false(first)

        -- A later caller starts a fresh run instead of joining a dead one
        local abs = vim.fn.getcwd():gsub("/$", "")
        cache.save({})
        mock({ ["bundle check"] = 0 }, { ["bundle check"] = { "fake-cop" } })
        local second
        installer.install("fake-cop", function(ok)
          second = ok
        end)
        assert.is_true(_G.test_helpers.wait_for(function()
          return second ~= nil
        end))
        assert.is_true(second)
        assert.is_false(cache.load()[abs].failed)
      end)

      it("fails when bundle install can't start", function()
        mock({ ["bundle check"] = 1, ["bundle install"] = "spawn_fail" })
        local result
        installer.install("fake-lsp", function(ok)
          result = ok
        end)
        assert.is_true(_G.test_helpers.wait_for(function()
          return result ~= nil
        end))
        assert.is_false(result)
        assert.equals(1, notified(vim.log.levels.ERROR, "couldn't start bundler"))
      end)

      it("keeps one gem's gem install failure from blocking or erasing another gem", function()
        local abs = vim.fn.getcwd():gsub("/$", "")
        mock({
          ["bundle check"] = 0,
          ["bundle info --path fake-lsp"] = 0,
          ["bundle info --path fake-cop"] = 1,
          ["gem install"] = 1,
        })
        local results = {}
        installer.install("fake-cop", function(ok)
          results.cop = ok
        end)
        assert.is_true(_G.test_helpers.wait_for(function()
          return results.cop ~= nil
        end))
        assert.is_false(results.cop)

        -- The other gem still installs, and doing so leaves rubocop's failure recorded
        installer.install("fake-lsp", function(ok)
          results.lsp = ok
        end)
        assert.is_true(_G.test_helpers.wait_for(function()
          return results.lsp ~= nil
        end))
        assert.is_true(results.lsp)
        local data = cache.load()
        assert.is_true(data[abs .. "::fake-cop"].failed)
        assert.is_false(data[abs].failed)

        -- Retrying the failed gem is skipped
        local before = count("gem install")
        installer.install("fake-cop", function() end)
        assert.equals(before, count("gem install"))
      end)

      it("doesn't repeat a failure it just reported when a later gem hits the cache", function()
        mock({ ["bundle check"] = 1, ["bundle install"] = 1 })
        local done = false
        installer.install("fake-lsp", function()
          done = true
        end)
        assert.is_true(_G.test_helpers.wait_for(function()
          return done
        end))
        installer.install("fake-cop", function() end)
        assert.equals(1, notified(vim.log.levels.ERROR, "bundle install failed"))
        assert.equals(0, notified(vim.log.levels.WARN, "Not installing"))
      end)

      it("runs installs without a prompt they could wait on", function()
        mock(
          { ["bundle check"] = 1, ["bundle install"] = 0, ["bundle info"] = 1, ["gem install"] = 0 },
          { ["gem install"] = { "fake-lsp" } }
        )
        local done = false
        installer.install("fake-lsp", function()
          done = true
        end)
        assert.is_true(_G.test_helpers.wait_for(function()
          return done
        end))
        for _, cmd in ipairs({ "bundle check", "bundle install", "bundle info --path fake-lsp", "gem install fake-lsp" }) do
          assert.equals("null", job_opts[cmd].stdin, cmd)
          assert.equals("0", job_opts[cmd].env.GIT_TERMINAL_PROMPT, cmd)
        end
      end)

      it("counts a bundle install that exits 0 as the timeout fires as a success", function()
        require("gem_install").config.bundle_install_timeout = 50
        mock({ ["bundle check"] = 1, ["bundle install"] = "hang" }, nil)
        local result
        installer.install("fake-lsp", function(ok)
          result = ok
        end)
        assert.is_true(_G.test_helpers.wait_for(function()
          return job_opts["bundle install"] ~= nil
        end))
        -- The process exits cleanly, but the timer fires before its exit is handled
        vim.fn.jobstop = function() end
        vim.wait(100, function()
          return false
        end)
        job_opts["bundle install"].on_exit(nil, 0)
        assert.is_true(_G.test_helpers.wait_for(function()
          return result ~= nil
        end))
        assert.is_true(result)
      end)

      it("doesn't cache a process that couldn't start", function()
        mock({ ["bundle check"] = "spawn_fail" })
        local result
        installer.install("fake-lsp", function(ok)
          result = ok
        end)
        assert.is_true(_G.test_helpers.wait_for(function()
          return result ~= nil
        end))
        assert.is_false(result)
        local abs = vim.fn.getcwd():gsub("/$", "")
        assert.is_nil(cache.load()[abs])
      end)

      it("moves a gem failure cached by an older version off the project key", function()
        local abs = vim.fn.getcwd():gsub("/$", "")
        cache.save({
          [abs] = { failed = true, reason = "gem_install_failed", gem = "fake-cop", timestamp = os.time() },
        })
        mock({ ["bundle check"] = 0, ["bundle info"] = 0 })
        local result
        installer.install("fake-lsp", function(ok)
          result = ok
        end)
        assert.is_true(_G.test_helpers.wait_for(function()
          return result ~= nil
        end))
        assert.is_true(result)
        assert.is_true(cache.load()[abs .. "::fake-cop"].failed)
      end)

      it("lists three or more gems in a shared failure naturally", function()
        mock({ ["bundle check"] = 1, ["bundle install"] = 1 })
        local done = 0
        for _, gem in ipairs({ "fake-a", "fake-b", "fake-c" }) do
          installer.install(gem, function()
            done = done + 1
          end)
        end
        assert.is_true(_G.test_helpers.wait_for(function()
          return done == 3
        end))
        assert.equals(1, notified(vim.log.levels.ERROR, "fake%-a, fake%-b and fake%-c won't start"))
      end)

      it("reports a bundled gem outside PATH as coming from the bundle", function()
        mock({ ["bundle check"] = 0, ["bundle info --path fake-lsp"] = 0 })
        local source
        installer.install("fake-lsp", function(_, _, _, src)
          source = src
        end)
        assert.is_true(_G.test_helpers.wait_for(function()
          return source ~= nil
        end))
        assert.equals("bundle", source)
      end)

      local function install(gem)
        local result
        installer.install(gem, function(ok, _, err, source)
          result = { ok = ok, err = err, source = source }
        end)
        assert.is_true(_G.test_helpers.wait_for(function()
          return result ~= nil
        end))
        return result
      end

      it("installs the bundle for a gem already on PATH", function()
        local available = mock({ ["bundle check"] = 1, ["bundle install"] = 0 })
        available["fake-lsp"] = true
        local result = install("fake-lsp")

        assert.is_true(result.ok)
        assert.equals("path", result.source)
        assert.equals(1, count("bundle install"))
        assert.equals(0, count("gem install"))
      end)

      it("only checks the bundle for a gem on PATH when it's installed", function()
        local available = mock({ ["bundle check"] = 0 })
        available["fake-lsp"] = true

        assert.is_true(install("fake-lsp").ok)
        assert.same({ "bundle check" }, jobs)
      end)

      it("still starts a gem on PATH when bundle install fails, and reports the failure", function()
        local available = mock({ ["bundle check"] = 1, ["bundle install"] = 1 })
        available["fake-lsp"] = true
        local result = install("fake-lsp")

        assert.is_true(result.ok)
        assert.equals("path", result.source)
        assert.equals(1, notified(vim.log.levels.ERROR, "bundle install failed.*fake%-lsp may not work"))

        -- The cached failure doesn't block it on the next file open either
        assert.is_true(install("fake-lsp").ok)
        assert.equals(1, count("bundle install"))
      end)

      it("skips the bundle for a gem on PATH outside a project", function()
        local available = mock({})
        available["fake-lsp"] = true
        vim.fn.delete(project_dir .. "/Gemfile")

        assert.is_true(install("fake-lsp").ok)
        assert.equals(0, #jobs)
      end)

      it("installs bundler once when the project has a Gemfile but no bundle", function()
        local available = mock(
          { ["gem install bundler"] = 0, ["bundle check"] = 1, ["bundle install"] = 0 },
          { ["gem install bundler"] = { "bundle" }, ["bundle install"] = { "fake-lsp", "fake-cop" } }
        )
        available.bundle = nil
        local results = {}
        installer.install("fake-lsp", function(ok)
          results.lsp = ok
        end)
        installer.install("fake-cop", function(ok)
          results.cop = ok
        end)

        assert.is_true(_G.test_helpers.wait_for(function()
          return results.lsp ~= nil and results.cop ~= nil
        end))
        assert.is_true(results.lsp and results.cop)
        assert.same({ "gem install bundler", "bundle check", "bundle install" }, jobs)
      end)

      it("falls back to gem install when bundler can't be installed", function()
        local available = mock({ ["gem install bundler"] = 1, ["gem install fake-lsp"] = 0 }, {
          ["gem install fake-lsp"] = { "fake-lsp" },
        })
        available.bundle = nil
        local result = install("fake-lsp")

        assert.is_true(result.ok)
        assert.equals("gem", result.source)
        assert.equals(0, count("bundle"))
        assert.equals(1, count("gem install fake-lsp"))
      end)

      describe("when the project names its Ruby version", function()
        local function env_output(gem_ruby, bundle_ruby)
          return {
            ["gem env"] = { { stream = "stdout", data = { "  - RUBY VERSION: " .. gem_ruby .. " (2026-11-19)", "" } } },
            ["bundle env"] = {
              { stream = "stdout", data = { "Ruby         " .. bundle_ruby .. "p208 (2026-11-19)", "" } },
            },
          }
        end

        it("won't gem install bundler with a gem that runs another Ruby", function()
          vim.fn.writefile({ "ruby-3.4.13@project" }, project_dir .. "/.ruby-version")
          local available = mock({}, nil, env_output("3.3.14", "3.3.14"))
          available.bundle = nil
          local result = install("fake-lsp")

          assert.is_false(result.ok)
          assert.same({ "gem env" }, jobs)
          assert.equals(
            1,
            notified(vim.log.levels.ERROR, "wrong Ruby.*runs Ruby 3%.3%.14, but .*%.ruby%-version asks for 3%.4%.13")
          )
          -- A Ruby setup problem, not a broken bundle: retried on the next file open
          assert.is_nil(cache.load()[vim.fn.getcwd():gsub("/$", "")])
        end)

        it("won't bundle install with a bundle that runs another Ruby, but still starts a gem on PATH", function()
          vim.fn.writefile({ "ruby 3.4.13", "nodejs 22" }, project_dir .. "/.tool-versions")
          local available = mock({ ["bundle check"] = 1 }, nil, env_output("3.4.13", "3.3.14"))
          available["fake-lsp"] = true
          local result = install("fake-lsp")

          assert.is_true(result.ok)
          assert.equals(0, count("bundle install"))
          assert.equals(1, notified(vim.log.levels.ERROR, "`bundle` %(.*%) runs Ruby 3%.3%.14"))
        end)

        it("installs when the Ruby matches the version the project names", function()
          vim.fn.writefile({ "3.4" }, project_dir .. "/.ruby-version")
          local available = mock(
            { ["gem install bundler"] = 0, ["bundle check"] = 1, ["bundle install"] = 0 },
            { ["gem install bundler"] = { "bundle" }, ["bundle install"] = { "fake-lsp" } },
            env_output("3.4.13", "3.4.13")
          )
          available.bundle = nil

          assert.is_true(install("fake-lsp").ok)
          assert.same({ "gem env", "gem install bundler", "bundle check", "bundle env", "bundle install" }, jobs)
        end)
      end)

      describe("with a gem installed outside PATH", function()
        local ruby_cmd =
          "ruby -e puts Gem.bindir, Gem.bindir(Gem.user_dir) if Gem::Specification.find_all_by_name(ARGV[0]).any? fake-lsp"
        local system_bin, user_bin

        -- Ruby reports `system_bin` (no gems) and `user_bin` as where gem install puts executables
        local function gem_dirs()
          return { [ruby_cmd] = { { stream = "stdout", data = { system_bin, user_bin, "" } } } }
        end

        local function path_has(dir)
          return vim.tbl_contains(vim.split(vim.env.PATH, ":", { plain = true }), dir)
        end

        before_each(function()
          system_bin = test_dir .. "/system/bin"
          user_bin = test_dir .. "/user/bin"
          vim.fn.mkdir(system_bin, "p")
          vim.fn.mkdir(user_bin, "p")
        end)

        it("adds the directory to PATH when gem install puts the executable there", function()
          mock({ ["bundle check"] = 0, ["bundle info --path fake-lsp"] = 1, ["gem install"] = 0 }, nil, gem_dirs())
          local mocked_jobstart = vim.fn.jobstart
          vim.fn.jobstart = function(cmd, opts)
            if type(cmd) == "table" and cmd[1] == "gem" then
              _G.test_helpers.create_mock_executable(user_bin, "fake-lsp")
            end
            return mocked_jobstart(cmd, opts)
          end
          local result, source
          installer.install("fake-lsp", function(ok, _, _, src)
            result, source = ok, src
          end)

          assert.is_true(_G.test_helpers.wait_for(function()
            return result ~= nil
          end))
          assert.is_true(result)
          assert.equals("gem", source)
          assert.is_true(path_has(user_bin))
          assert.is_false(path_has(system_bin))
          assert.equals(1, count("gem install fake-lsp"))
          -- Once before installing, once after
          assert.equals(2, count(ruby_cmd))
          assert.equals(1, notified(vim.log.levels.INFO, "Added .*/user/bin to PATH"))
        end)

        it("uses an executable an earlier gem install left outside PATH instead of reinstalling", function()
          _G.test_helpers.create_mock_executable(user_bin, "fake-lsp")
          mock({ ["bundle check"] = 0, ["bundle info --path fake-lsp"] = 1, ["gem install"] = 0 }, nil, gem_dirs())
          local result, source
          installer.install("fake-lsp", function(ok, _, _, src)
            result, source = ok, src
          end)

          assert.is_true(_G.test_helpers.wait_for(function()
            return result ~= nil
          end))
          assert.is_true(result)
          assert.equals("path", source)
          assert.is_true(path_has(user_bin))
          assert.equals(0, count("gem install"))
        end)

        it("fails when gem install succeeds but the executable can't be found", function()
          local abs = vim.fn.getcwd():gsub("/$", "")
          mock({ ["bundle check"] = 0, ["bundle info --path fake-lsp"] = 1, ["gem install"] = 0 }, nil, gem_dirs())
          local result, err
          installer.install("fake-lsp", function(ok, _, e)
            result, err = ok, e
          end)

          assert.is_true(_G.test_helpers.wait_for(function()
            return result ~= nil
          end))
          assert.is_false(result)
          assert.is_truthy(err:match("installed, but its executable isn't on PATH"))
          assert.is_false(path_has(user_bin))
          -- Cached for this gem only, so the next open doesn't reinstall it
          local data = cache.load()
          assert.is_true(data[abs .. "::fake-lsp"].failed)
          assert.is_falsy(data[abs] and data[abs].failed)
          installer.install("fake-lsp", function() end)
          assert.equals(1, count("gem install"))
        end)
      end)
    end)

    describe("callback invocation", function()
      it("should call callback with gem_name parameter", function()
        local received_gem_name = nil

        installer.install("ls", function(_installed, gem_name, _err)
          received_gem_name = gem_name
        end)

        assert.equals("ls", received_gem_name)
      end)

      it("should not error when callback is nil", function()
        -- Should not throw
        installer.install("ls", nil)
      end)
    end)
  end)
end)
