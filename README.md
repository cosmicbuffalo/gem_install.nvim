# gem_install.nvim

Install Ruby gems from Neovim! Handles `bundle install` and `gem install` with progress notifications and caching to prevent retries when installs fail. Useful for LSP servers and other tools that depend on gems being available.

## Features

- Runs `bundle check` before attempting installs
- Runs `bundle install` if needed (with configurable timeout)
- Installs gems via `gem install` if not already present
- Finds executables that `gem install` put outside `PATH` (e.g. RubyGems' user install) and adds their directory to Neovim's `PATH`
- Caches failures per-project to avoid repeated attempts
- Shows progress via [fidget.nvim](https://github.com/j-hui/fidget.nvim)
- Logs all output for debugging

## Dependencies

- [fidget.nvim](https://github.com/j-hui/fidget.nvim) (for progress UI)

## Installation

Using [lazy.nvim](https://github.com/folke/lazy.nvim):

```lua
{
    "cosmicbuffalo/gem_install.nvim",
    opts = {},
    dependencies = { "j-hui/fidget.nvim" },
}
```


## Usage

```lua
require("gem_install").install("ruby-lsp")
```

Pass a callback to act once the gem is ready, for example to start a language server:

```lua
require("gem_install").install("ruby-lsp", function(installed, gem_name, err, source)
    if not installed then
        return -- err says why; a notification has already been shown
    end
    -- source is "path", "bundle" or "gem". "bundle" means the gem is in the project's
    -- bundle but its executable may not be on PATH, so run it with `bundle exec`.
    vim.lsp.enable("ruby_lsp")
end)
```

## Configuration

```lua
-- Optional, below are built in defaults
require("gem_install").setup({
    -- Milliseconds before bundle install is stopped and counted as failed.
    -- nil or 0 means no limit (the default); stopping it halfway leaves the bundle incomplete.
    bundle_install_timeout = nil,
    -- Show notifications when installation starts, fails, or is skipped after an earlier failure
    notify = true,
    -- Days before a failed project is retried automatically
    cache_ttl_days = 7,
    -- Cache file for tracking failed installs
    cache_file = vim.fn.stdpath("cache") .. "/bundle_install_cache.json",
    -- Log file for debug output
    log_file = vim.fn.stdpath("log") .. "/bundle_gem_debug.log",
})
```

## Commands

| Command | Description |
|---------|-------------|
| `:GemInstall <gem>` | Install a gem |
| `:GemInstallLog` | Open the debug log file |
| `:GemInstallLogClear` | Clear the debug log |
| `:GemInstallCache` | Open the failure cache file |
| `:GemInstallCacheClear` | Clear failure cache (retries failed projects) |

## Caveats

- The project's bundle is used when a `Gemfile` is found in the current directory or a parent directory, even when the gem is already on `PATH`, because gems like `ruby-lsp` and `rubocop` load the project's bundle. If `bundle` isn't available, bundler is installed first with `gem install bundler`. Without a `Gemfile`, a gem already on `PATH` is used as is, and anything else is installed with `gem install`.
- A gem already on `PATH` is always reported as available, even when the project's `bundle install` fails; the failure is still reported.
- Before installing, the Ruby that `bundle` or `gem` runs is checked against the version in the project's `.ruby-version` or `.tool-versions` (when one names a version). If they differ, nothing is installed and a notification explains why, so gems built for one Ruby don't end up in another Ruby's gem directory.
- Once a project fails `bundle install`, it won't retry automatically until the failure is `cache_ttl_days` old (7 by default). A notification says so the first time it's skipped in a session. Use `:GemInstallCacheClear` to reset and try again.
- Gems that ask for the same project at once (e.g. `ruby-lsp` and `rubocop`) share a single `bundle install`.
- If the bundle is installed but doesn't include the gem, it is installed with `gem install` instead.
- When a gem's executable isn't on `PATH`, Ruby (run in the project directory, so a version manager picks the project's Ruby) is asked where `gem install` puts executables: `Gem.bindir`, and the user directory RubyGems falls back to when that isn't writable. Ruby only answers if the gem resolves on its `Gem.path`, so an executable left by an install in another environment (e.g. before `GEM_HOME`/`GEM_PATH` were set) isn't used. If the executable is there, that directory is added to `PATH` for the Neovim session and a notification says so. Add it to your shell's `PATH` to run the gem in a terminal too.
- If `gem install` succeeds but the executable still can't be found, it's reported and cached as a `gem install` failure for that gem, instead of succeeding.
