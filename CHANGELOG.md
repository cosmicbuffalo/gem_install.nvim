# Changelog

All notable changes to this project will be documented in this file.

The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.0.0/),
and this project adheres to [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## [Unreleased]

## [1.0.3] - 2026-12-17

### Fixed
- A gem already on `PATH` no longer skips the project's bundle. In a project with a `Gemfile`, `bundle check` runs (and `bundle install` if needed) first, since gems like `ruby-lsp` and `rubocop` load the project's bundle and crash without it. Outside a project, a gem on `PATH` is still used right away
  - If `bundle install` fails, the gem on `PATH` is still reported as available, as before, and the failure is reported once
- A project with a `Gemfile` but no `bundle` (e.g. a new Ruby or gemset) gets bundler installed with `gem install bundler`, then its bundle installed. Before, only the gem itself was installed, without the project's bundle. If bundler can't be installed, the gem is installed by itself as before
- Gems sharing a bundle install (e.g. `ruby-lsp` and `rubocop`) show one progress display, under the gem that asked first, instead of one identical display each. A gem's display only appears once it has progress to report, so nothing shows when the bundle is already installed
- An install Neovim stops as it quits (e.g. a `bundle install` still running) is no longer cached as a failure, which blocked installs in that project on the next start
- Installs no longer run with a Ruby other than the project's. Before `bundle install` or `gem install`, the Ruby that `bundle` or `gem` runs (from `bundle env`/`gem env`) is compared with the version in the project's `.ruby-version` or `.tool-versions`. On a mismatch nothing is installed, and a notification names the executable, the Ruby it runs and the version the project asks for
  - This happened when a version manager pointed `GEM_HOME` and `PATH` at a Ruby that wasn't installed yet (e.g. while rvm was still installing it): `gem` fell through to the system Ruby, which filled the project's gem directory with gems built for the wrong Ruby

## [1.0.2] - 2026-12-16

### Fixed
- An executable found outside `PATH` is only used when its gem resolves in the current environment. With `GEM_HOME`/`GEM_PATH` set (e.g. by rvm), Ruby still reports the user install directory, and an executable left there by an earlier install couldn't load its gem, so the language server exited on start. Now the gem is installed for the current environment instead

## [1.0.1] - 2026-12-16

### Fixed
- A gem that `gem install` put outside `PATH` is no longer reported as installed when its executable can't start. RubyGems installs to the user directory (e.g. `~/.gem/ruby/3.3.0/bin`) when the default one isn't writable, which is usual with a system Ruby
  - The executable is looked for where Ruby says `gem install` puts executables, and its directory is added to Neovim's `PATH` for the session, with a notification
  - Later sessions find it there instead of running `gem install` again
  - If it still can't be found after `gem install`, that's reported as a `gem install` failure for the gem, instead of succeeding

## [1.0.0] - 2026-12-09

First tagged release.

### Added
- **`install(gem_name, callback)`**: makes a gem's executable available, trying in order:
  - the executable already on `PATH`
  - the project's bundle: `bundle check`, then `bundle install` if needed (projects with a `Gemfile`)
  - the bundle already providing the gem, even when its executable isn't on `PATH` (e.g. under `vendor/bundle`)
  - `gem install` as a fallback
- **Callback** `callback(installed, gem_name, err, source)`, where `source` is `"path"`, `"bundle"` or `"gem"`. Use `bundle exec` when it's `"bundle"`
- **Progress** through fidget.nvim, with the latest line of install output
- **Failure cache**: a failed project isn't retried for `cache_ttl_days` (default 7); `:GemInstallCacheClear` retries now
- **Commands**: `:GemInstall`, `:GemInstallLog`, `:GemInstallLogClear`, `:GemInstallCache`, `:GemInstallCacheClear`
- **Options**: `bundle_install_timeout`, `notify`, `cache_ttl_days`, `cache_file`, `log_file`

### Behavior worth knowing
- `bundle install` has **no time limit** by default (`bundle_install_timeout = nil`), because stopping it halfway leaves the bundle incomplete. Installs run without a terminal, so a credentials or password prompt fails the install instead of hanging it
- Gems that ask for the same project at once (e.g. `ruby-lsp` and `rubocop`) **share one** `bundle check`/`bundle install`
- A failure is reported **once**, naming every gem it affects, with a suggested fix and the last lines of output. The full output is in `:GemInstallLog`
- A `bundle install` failure blocks every gem in that project; a `gem install` failure only blocks that gem. A process that couldn't start isn't cached
