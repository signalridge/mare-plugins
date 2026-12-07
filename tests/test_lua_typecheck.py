"""Unit tests for scripts/lua_typecheck.py (strict LuaLS and contract-shape checks)."""

from __future__ import annotations

import pathlib
import subprocess
import sys
import tempfile
import unittest

REPO_ROOT = pathlib.Path(__file__).resolve().parent.parent
SCRIPT = REPO_ROOT / "scripts" / "lua_typecheck.py"
sys.path.insert(0, str(REPO_ROOT / "scripts"))
import lua_typecheck  # noqa: E402


def _write_minimal_mare_types(types_dir: pathlib.Path) -> None:
    (types_dir / "mare" / "services").mkdir(parents=True, exist_ok=True)
    (types_dir / "mare.lua").write_text("---@meta\nmare = {}\n", encoding="utf-8")
    (types_dir / "mare" / "events.lua").write_text(
        "---@meta\n"
        "---@class (exact) mare.event.option__changed\n"
        "---@field name string\n"
        "---@field value? any\n",
        encoding="utf-8",
    )
    (types_dir / "mare" / "services" / "ctx.lua").write_text(
        "---@meta\n"
        "---@class (exact) mare.OptionsGetOpts\n"
        "---@field describe? boolean\n"
        "---@class (exact) mare.OptionsSetOpts\n"
        "---@field validate_only? boolean\n"
        "---@class mare.OptionsService\n"
        "local Options = {}\n"
        "---@param keys? string[]\n"
        "---@param opts? mare.OptionsGetOpts\n"
        "---@return table<string, any>\n"
        "function Options:get(keys, opts) end\n"
        "---@param values table<string, any>\n"
        "---@param opts? mare.OptionsSetOpts\n"
        "---@return table\n"
        "function Options:set(values, opts) end\n"
        "---@class mare.ToolsService\n"
        "local Tools = {}\n"
        "---@param name string\n"
        "---@param opts { description: string, parameters: table, execute: (fun(args: table): string), admit?: (fun(): boolean) }\n"
        "function Tools:register(name, opts) end\n"
        "---@class mare.Ctx\n"
        "---@field options mare.OptionsService\n"
        "---@field tools mare.ToolsService\n"
        "local Ctx = {}\n"
        '---@overload fun(self: mare.Ctx, name: "option/changed", listener: fun(ev: mare.event.option__changed)): fun()\n'
        "function Ctx:on(name, listener) end\n"
        "---@class (exact) mare.ConfigEntry\n"
        "---@field type string\n"
        "---@field desc string\n"
        "---@class mare.PluginDef\n"
        "---@field name string\n"
        "---@field inject? string[]\n"
        "---@field config_schema? table<string, mare.ConfigEntry>\n"
        "---@field apply? fun(ctx: mare.Ctx, cfg: table)\n",
        encoding="utf-8",
    )


class LuaTypecheckTests(unittest.TestCase):
    def run_checker(self, *args: str, env: dict[str, str] | None = None) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            [sys.executable, str(SCRIPT), *args],
            cwd=REPO_ROOT,
            env=env,
            text=True,
            capture_output=True,
            check=False,
            encoding="utf-8",
        )

    def test_detects_options_contract_and_event_schema_mismatches(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            mare_types = root / "mare-types"
            _write_minimal_mare_types(mare_types)
            pdir = root / "plugins" / "probe"
            pdir.mkdir(parents=True)
            (pdir / "init.lua").write_text(
                "\n".join(
                    [
                        "return {",  # 1
                        '\tname = "probe",',  # 2
                        '\tinject = { "options", "tools" },',  # 3
                        "\tconfig_schema = {",  # 4
                        '\t\tbad_opt = { type = "string" },',  # 5: missing-fields (desc)
                        "\t},",  # 6
                        "\tapply = function(ctx)",  # 7
                        '\t\tctx.options:get({ keys = { "a" } })',  # 8: contract-shape
                        '\t\tlocal opts = ctx.options',  # 9
                        '\t\tpcall(opts.get, opts, { keys = { "b" } })',  # 10: contract-shape
                        '\t\tctx.options:get({ "a" }, { bogus = true })',  # 11: contract-shape
                        '\t\tctx.options:set({ a = 1 }, { extra = true })',  # 12: contract-shape
                        '\t\tctx:on("option/changed", function(ev)',  # 13
                        "\t\t\tlocal _ = ev.key",  # 14: undefined-field
                        "\t\t\tev.injected = 1",  # 15: inject-field
                        "\t\tend)",  # 16
                        '\t\tctx.tools:register("demo", {',  # 17
                        '\t\t\tdescription = "demo",',  # 18
                        "\t\t\tparameters = {},",  # 19
                        '\t\t\texecute = function() return "ok" end,',  # 20
                        "\t\t\tadmit = function(_unused) return true end,",  # 21: redundant-parameter
                        "\t\t})",  # 22
                        '\t\tlocal _bad_get = ctx.options:get(123)',  # 23: param-type-mismatch
                        "\tend,",  # 24
                        "}",  # 25
                    ]
                )
                + "\n",
                encoding="utf-8",
            )
            res = self.run_checker("--root", str(root), "--types-dir", str(mare_types), "--require-types")
            self.assertNotEqual(res.returncode, 0, res.stdout + res.stderr)
            out = res.stdout + res.stderr
            for expected in (
                "init.lua:5:",
                "missing-fields",
                "init.lua:8:",
                "init.lua:10:",
                "init.lua:11:",
                "init.lua:12:",
                "contract-shape",
                "init.lua:14:",
                "undefined-field",
                "init.lua:15:",
                "inject-field",
                "init.lua:21:",
                "redundant-parameter",
                "init.lua:23:",
                "param-type-mismatch",
            ):
                self.assertIn(expected, out, out)

    def test_valid_plugin_with_own_types_and_themes_passes(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            mare_types = root / "mare-types"
            _write_minimal_mare_types(mare_types)
            (root / "types").mkdir()
            (root / "types" / "demo.lua").write_text(
                "---@meta\n---@class demo.Info\n---@field ok boolean\n",
                encoding="utf-8",
            )
            (root / "themes").mkdir()
            (root / "themes" / "demo.lua").write_text("return { name = 'demo' }\n", encoding="utf-8")
            pdir = root / "plugins" / "demo"
            (pdir / "lua" / "demo").mkdir(parents=True)
            (pdir / "types.lua").write_text(
                "---@meta\n---@class demo.Info\n---@field ok boolean\n",
                encoding="utf-8",
            )
            (pdir / "lua" / "demo" / "helper.lua").write_text(
                "local M = {}\n---@return demo.Info\nfunction M.info() return { ok = true } end\nreturn M\n",
                encoding="utf-8",
            )
            (pdir / "init.lua").write_text(
                "\n".join(
                    [
                        "return {",
                        '\tname = "demo",',
                        '\tinject = { "options" },',
                        "\tapply = function(ctx)",
                        '\t\tlocal _a = ctx.options:get({ "plugins.demo.x" })',
                        "\t\tlocal _b = ctx.options:get(nil, { describe = true })",
                        "\t\tlocal _c = ctx.options:set({ x = 1 }, { validate_only = true })",
                        '\t\tctx:on("option/changed", function(ev)',
                        "\t\t\tlocal _n = ev.name",
                        "\t\tend)",
                        '\t\tlocal _i = require("demo.helper").info()',
                        "\tend,",
                        "}",
                    ]
                )
                + "\n",
                encoding="utf-8",
            )
            res = self.run_checker("--root", str(root), "--types-dir", str(mare_types), "--require-types")
            self.assertEqual(res.returncode, 0, res.stdout + res.stderr)

    def test_require_types_fails_when_types_dir_missing(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            (root / "plugins" / "empty").mkdir(parents=True)
            env = {
                k: v
                for k, v in __import__("os").environ.items()
                if k not in ("MARE_TYPES_DIR", "MARE_DIR", "MARE_BIN")
            }
            res = self.run_checker("--root", str(root), "--require-types", env=env)
            self.assertEqual(res.returncode, 2, res.stdout + res.stderr)

    def test_resolve_types_dir_supports_mare_dir_repo_preset_layout(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            mare_repo = root / "mare-src"
            preset_types = mare_repo / "crates" / "mare-plugin" / "preset" / "types"
            _write_minimal_mare_types(preset_types)
            orig_mare_types = __import__("os").environ.pop("MARE_TYPES_DIR", None)
            orig_mare_dir = __import__("os").environ.get("MARE_DIR")
            try:
                __import__("os").environ["MARE_DIR"] = str(mare_repo)
                self.assertEqual(lua_typecheck.resolve_types_dir(None, root=root), preset_types.resolve())
            finally:
                if orig_mare_types is not None:
                    __import__("os").environ["MARE_TYPES_DIR"] = orig_mare_types
                if orig_mare_dir is not None:
                    __import__("os").environ["MARE_DIR"] = orig_mare_dir
                else:
                    __import__("os").environ.pop("MARE_DIR", None)

    def test_uri_to_path_handles_windows_and_posix_file_uris(self) -> None:
        win_workspace = pathlib.PureWindowsPath("C:/work/plugin_demo")
        win_file = pathlib.PureWindowsPath(
            lua_typecheck._uri_to_path("file:///C:/work/plugin_demo/init.lua").as_posix()
        )
        self.assertEqual(win_file.relative_to(win_workspace), pathlib.PureWindowsPath("init.lua"))

        encoded = lua_typecheck._uri_to_path("file://localhost/D:/my%20repo/c%3A/lua/mod.lua")
        self.assertEqual(encoded.as_posix(), "D:/my repo/c:/lua/mod.lua")

        unc = lua_typecheck._uri_to_path("file://server/share/dir/init.lua")
        self.assertEqual(unc.as_posix(), "//server/share/dir/init.lua")

        posix = lua_typecheck._uri_to_path("file:///tmp/workspace/types/demo.lua")
        self.assertEqual(posix, pathlib.Path("/tmp/workspace/types/demo.lua"))

    def test_detects_contract_shape_with_comments_and_lexical_edge_cases(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            mare_types = root / "mare-types"
            _write_minimal_mare_types(mare_types)
            pdir = root / "plugins" / "commented"
            pdir.mkdir(parents=True)
            (pdir / "init.lua").write_text(
                "\n".join(
                    [
                        "local mode = 'fast'",  # 1
                        "local function pick(a, _b) return a end",  # 2
                        "return {",  # 3
                        '\tname = "commented",',  # 4
                        '\tinject = { "options" },',  # 5
                        "\tapply = function(ctx)",  # 6
                        "\t\tctx.options:get({",  # 7
                        "\t\t\t-- select a key",  # 8
                        '\t\t\tkeys = { "a" },',  # 9
                        "\t\t})",  # 10
                        "\t\tctx.options:get({",  # 11
                        '\t\t\t"a",',  # 12
                        "\t\t\t--[[ block comment before key ]]",  # 13
                        "\t\t\tbogus = true,",  # 14
                        "\t\t})",  # 15
                        "\t\tctx.options:get((",  # 16
                        "\t\t\t-- note )",  # 17
                        '\t\t\t{ keys = { "wrapped" } }',  # 18
                        "\t\t))",  # 19
                        "\t\tctx.options:get({",  # 20
                        "\t\t\t--[[ valid positional list with comment ]]",  # 21
                        '\t\t\t"-- not a comment",',  # 22
                        "\t\t}, {",  # 23
                        "\t\t\t-- option comment",  # 24
                        "\t\t\tdescribe = true,",  # 25
                        "\t\t})",  # 26
                        '\t\tctx.options:get({ mode == "fast" and "a" or "b" })',  # 27
                        '\t\tctx.options:get({ pick("a", "b") })',  # 28
                        '\t\tctx.options:set({ x = 1 }, { validate_only = "-- not a comment" == "x" })',  # 29
                        "\t\tctx.options:set({ x = 1 }, {",  # 30
                        "\t\t\t-- unknown flag after comment",  # 31
                        "\t\t\textra = true,",  # 32
                        "\t\t})",  # 33
                        "\tend,",  # 34
                        "}",  # 35
                    ]
                )
                + "\n",
                encoding="utf-8",
            )
            res = self.run_checker("--root", str(root), "--types-dir", str(mare_types), "--require-types")
            self.assertNotEqual(res.returncode, 0, res.stdout + res.stderr)
            out = res.stdout + res.stderr
            self.assertIn("init.lua:7:", out, out)
            self.assertIn("options:get `keys` argument must be a string[] array (or nil), not a keyed table ({ keys })", out)
            self.assertIn("init.lua:11:", out, out)
            self.assertIn("options:get `keys` argument must be a string[] array (or nil), not a keyed table ({ bogus })", out)
            self.assertIn("init.lua:16:", out, out)
            self.assertIn("init.lua:30:", out, out)
            self.assertIn("options:set opts has unknown field(s): extra", out)
            for valid_line in ("init.lua:20:", "init.lua:27:", "init.lua:28:", "init.lua:29:"):
                self.assertNotIn(valid_line, out, out)


if __name__ == "__main__":
    unittest.main()
