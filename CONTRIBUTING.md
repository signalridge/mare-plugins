# Contributing to mare-plugins

## Prerequisites

- [StyLua](https://github.com/JohnnyMorganz/StyLua) (`stylua`, pinned to `2.6.0` in CI)
- [ast-grep](https://ast-grep.github.io/) (`ast-grep`, for `scripts/lua_api_rules.py` and `scripts/lua_typecheck.py`)
- [lua-language-server](https://github.com/LuaLS/lua-language-server) (`lua-language-server`, pinned to `3.19.2` in CI, for strict contract checking in `scripts/lua_typecheck.py`)
- Python 3 (`python3`)
- Lua 5.4 (`lua`)
- A `mare` 1.1.0+ binary (for `run-specs.sh` and E2E suites)

## Manifest Conventions

- The root `mare-plugin.toml` and each `plugins/<name>/mare-plugin.toml` must declare `name`, `version` (matching `.release-please-manifest.json["."]`), `requires` (`>=1.1.0`), `description`, and `category`.
- Plugin directory names must match their manifest `name` (without `.`).

## One file, one job

Put new code in the module it belongs to, or add a focused module. A Lua file over about 800 lines needs a stated reason, or a split. A split does not change behavior; specs change only where they must, such as adding a new module to a spec's `package.preload` list. `scripts/check_file_size.py` (run by `just lint` and the CI verify job, ported from Mare core) records the files already over the limit in `scripts/file_size_baseline.json` and only lets that list shrink: a listed file may not grow, no other file may cross the limit, and the change that shrinks or splits a listed file runs `python3 scripts/check_file_size.py --update` to lower or remove its entry. The baseline is compared with the one at the merge-base with `origin/main`, so a branch cannot raise or add entries, including by renaming a listed file. Not counted, as in core: any directory named `tests` or ending in `_tests`, `*_spec.lua` and `*.gen.lua` files, and the LuaLS declarations under `types/`.

## Verification Before Opening a PR

Run these checks locally from the repository root:

```bash
MARE_TYPES_DIR=/path/to/mare/types just lint
MARE_BIN=/path/to/mare just specs
```

For full E2E coverage across all plugins, run `just test` with `MARE_BIN` pointing to a `faux`-enabled `mare` build.

## Core Compatibility and Version Pins

`signalridge/mare` runs this repository's specs, API rules, and LuaLS checks against its pull requests (advisory `plugins-compat.yml` workflow) and releases (via release acceptance). To test a `mare-plugins` branch against a core change, trigger `plugins-compat.yml` in `signalridge/mare` via `workflow_dispatch` with `plugins_ref` set to your branch.

`.github/workflows/ci-mare-version.yaml` checks daily for new stable `signalridge/mare` releases and opens or updates a single PR to bump `.mare-version`. CI tool pins in `.github/ci-tools.json` remain on the weekly `.github/workflows/ci-deps-update.yaml` schedule.
