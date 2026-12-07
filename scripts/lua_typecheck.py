#!/usr/bin/env python3
"""Strict LuaLS contract typechecking and boundary schema audit for mare-plugins.

Each official plugin is checked in an isolated workspace against Mare's public
`types/` declarations and the repository's `types/` declarations (without cross-plugin
implementation leakage), enforcing strict boundary diagnostics including
`inject-field`, `missing-fields`, `await-in-sync`, `undefined-field`,
`param-type-mismatch`, `assign-type-mismatch`, and `redundant-parameter`.
"""

from __future__ import annotations

import argparse
import concurrent.futures
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
from pathlib import Path
from urllib.parse import unquote, urlparse

sys.path.insert(0, str(Path(__file__).resolve().parent))
from lua_api_rules import _run_ast_grep, _unwrap_parens

ROOT = Path(__file__).resolve().parents[1]

STRICT_DIAGNOSTICS = {
    "undefined-field",
    "undefined-doc-name",
    "param-type-mismatch",
    "assign-type-mismatch",
    "return-type-mismatch",
    "missing-parameter",
    "redundant-parameter",
    "missing-return",
    "missing-return-value",
    "redundant-return-value",
    "missing-fields",
    "inject-field",
    "await-in-sync",
    "cast-local-type",
    "need-check-nil",
    "unbalanced-assignments",
    "luadoc-miss-symbol",
    "undefined-global",
    "lowercase-global",
}

LUARC_TEMPLATE = {
    "runtime.version": "Lua 5.5",
    "runtime.path": ["lua/?.lua", "lua/?/init.lua"],
    "workspace.checkThirdParty": False,
    "diagnostics.globals": ["mare", "ui"],
    "type.checkTableShape": True,
    "diagnostics.severity": {
        "inject-field": "Warning",
        "missing-fields": "Warning",
        "await-in-sync": "Warning",
    },
}

OPTIONS_RECEIVER_RE = re.compile(
    r"(?:^|[.(])options$|^opts$|:get\(\s*[\"']options[\"']\s*\)$|options_of\s*\(\s*\)$"
)


def resolve_types_dir(explicit: Path | None, root: Path = ROOT) -> Path | None:
    if explicit is not None:
        resolved = explicit.resolve()
        if not (resolved / "mare.lua").is_file():
            raise ValueError(f"invalid Mare types directory (missing mare.lua): {resolved}")
        return resolved

    for env_name in ("MARE_TYPES_DIR", "MARE_DIR"):
        raw = os.environ.get(env_name, "").strip()
        if not raw:
            continue
        candidates = (
            (Path(raw) / "types", Path(raw) / "crates" / "mare-plugin" / "preset" / "types")
            if env_name == "MARE_DIR"
            else (Path(raw),)
        )
        for candidate in candidates:
            if (candidate / "mare.lua").is_file():
                return candidate.resolve()

    mare_bin = os.environ.get("MARE_BIN", "").strip()
    if mare_bin:
        candidate = Path(mare_bin).resolve().parent / "types"
        if (candidate / "mare.lua").is_file():
            return candidate

    sibling = root.resolve().parent / "mare" / "crates" / "mare-plugin" / "preset" / "types"
    if (sibling / "mare.lua").is_file():
        return sibling.resolve()

    return None


def _run_luals(workspace: Path, logs_dir: Path, meta_dir: Path) -> dict:
    report = workspace / "diagnostics.json"
    env = dict(
        os.environ,
        MARE_TMPDIR=str(workspace.parent),
        TMPDIR=str(workspace.parent),
        TEMP=str(workspace.parent),
        TMP=str(workspace.parent),
    )
    result = subprocess.run(
        [
            "lua-language-server",
            f"--check={workspace}",
            "--check_format=json",
            f"--check_out_path={report}",
            f"--logpath={logs_dir}",
            f"--metapath={meta_dir}",
        ],
        env=env,
        stdout=subprocess.PIPE,
        stderr=subprocess.STDOUT,
        text=True,
        encoding="utf-8",
        timeout=300,
        check=False,
    )
    if result.returncode not in (0, 1) or not report.is_file():
        raise RuntimeError(f"lua-language-server failed ({result.returncode}): {result.stdout}")
    report_text = report.read_text(encoding="utf-8").strip()
    if not report_text:
        raise RuntimeError(f"lua-language-server wrote empty report ({result.returncode}): {result.stdout}")
    try:
        parsed = json.loads(report_text)
    except json.JSONDecodeError as err:
        raise RuntimeError(f"lua-language-server wrote invalid JSON report: {err}") from err
    if isinstance(parsed, list):
        return {}
    if not isinstance(parsed, dict):
        raise RuntimeError(
            f"lua-language-server wrote unexpected report type {type(parsed).__name__}"
        )
    return parsed


def _is_options_receiver(expr: str) -> bool:
    return bool(OPTIONS_RECEIVER_RE.search(_unwrap_parens(expr).strip()))


TABLE_KEY_RE = re.compile(r"^(?:\[\s*(['\"])(.+?)\1\s*\]|([A-Za-z_]\w*))\s*=(?!=)")


def _long_bracket_close(text: str, pos: int) -> int | None:
    """Return index immediately after a Lua long-bracket `[=[...]=]` starting at `pos`."""
    if pos >= len(text) or text[pos] != "[":
        return None
    eq = 0
    while pos + 1 + eq < len(text) and text[pos + 1 + eq] == "=":
        eq += 1
    if pos + 1 + eq >= len(text) or text[pos + 1 + eq] != "[":
        return None
    closer = "]" + ("=" * eq) + "]"
    end = text.find(closer, pos + 2 + eq)
    return len(text) if end == -1 else end + len(closer)


def _strip_lua_comments(text: str) -> str:
    """Replace Lua `--` line and `--[[...]]` block comments outside strings with spaces."""
    out: list[str] = []
    i = 0
    n = len(text)
    while i < n:
        ch = text[i]
        if ch in ("'", '"'):
            start = i
            i += 1
            while i < n:
                if text[i] == "\\" and i + 1 < n:
                    i += 2
                    continue
                if text[i] == ch:
                    i += 1
                    break
                i += 1
            out.append(text[start:i])
            continue
        if ch == "-" and i + 1 < n and text[i + 1] == "-":
            end = _long_bracket_close(text, i + 2)
            out.append(" ")
            if end is not None:
                i = end
            else:
                nl = text.find("\n", i + 2)
                if nl == -1:
                    break
                out.append("\n")
                i = nl + 1
            continue
        if ch == "[":
            end = _long_bracket_close(text, i)
            if end is not None:
                out.append(text[i:end])
                i = end
                continue
        out.append(ch)
        i += 1
    return "".join(out)


def _unwrap_lua_parens(expr: str) -> str:
    """Unwrap balanced outer parentheses while ignoring Lua strings."""
    expr = expr.strip()
    while expr.startswith("(") and expr.endswith(")"):
        depth = 0
        wrapped = True
        in_str: str | None = None
        i = 0
        n = len(expr)
        while i < n:
            ch = expr[i]
            if in_str is not None:
                if ch == "\\" and i + 1 < n:
                    i += 2
                    continue
                if ch == in_str:
                    in_str = None
                i += 1
                continue
            if ch in ("'", '"'):
                in_str = ch
                i += 1
                continue
            if ch == "[":
                end = _long_bracket_close(expr, i)
                if end is not None:
                    i = end
                    continue
            if ch == "(":
                depth += 1
            elif ch == ")":
                depth -= 1
                if depth == 0 and i < n - 1:
                    wrapped = False
                    break
            i += 1
        if not wrapped or depth != 0:
            break
        expr = expr[1:-1].strip()
    return expr


def _extract_table_key(segment: str) -> str | None:
    match = TABLE_KEY_RE.match(segment.strip())
    if not match:
        return None
    return match.group(2) or match.group(3)


def _top_level_table_keys(expr_text: str) -> list[str]:
    """Return top-level named or string-bracketed keys of a Lua table constructor."""
    stripped = _unwrap_lua_parens(_strip_lua_comments(expr_text)).strip()
    if not (stripped.startswith("{") and stripped.endswith("}")):
        return []
    top_keys: list[str] = []
    depth = 0
    paren_depth = 0
    i = 0
    in_str: str | None = None
    token_start: int | None = None
    while i < len(stripped):
        ch = stripped[i]
        if in_str is not None:
            if ch == "\\" and i + 1 < len(stripped):
                i += 2
                continue
            if ch == in_str:
                in_str = None
            i += 1
            continue
        if ch in ("'", '"'):
            in_str = ch
            i += 1
            continue
        if ch == "[":
            end = _long_bracket_close(stripped, i)
            if end is not None:
                i = end
                continue
        if ch == "{":
            depth += 1
            if depth == 1:
                token_start = i + 1
        elif ch == "}":
            if depth == 1 and token_start is not None:
                key = _extract_table_key(stripped[token_start:i])
                if key is not None:
                    top_keys.append(key)
            depth -= 1
        elif ch == "(":
            paren_depth += 1
        elif ch == ")" and paren_depth > 0:
            paren_depth -= 1
        elif ch in (",", ";") and depth == 1 and paren_depth == 0 and token_start is not None:
            key = _extract_table_key(stripped[token_start:i])
            if key is not None:
                top_keys.append(key)
            token_start = i + 1
        i += 1
    return top_keys


def options_contract_violations(root: Path, files: list[Path]) -> list[str]:
    """Catch options:get/set contract-shape mismatches that LuaLS array typing overlooks.

    Specifically:
    - `options:get({ keys = ... })` or any keyed table passed as `keys` (`string[]?`).
    - `options:get(keys, { ... })` with unknown option flags (only `describe` is valid).
    - `options:set(values, { ... })` with unknown option flags (only `validate_only` is valid).
    """
    if not files:
        return []
    rel_files = [path.relative_to(root).as_posix() for path in files]
    errors: list[tuple[tuple[str, int, int], str]] = []
    seen: set[tuple[str, int, int, str]] = set()

    def record(rel: str, start: dict, msg: str) -> None:
        key = (rel, start["line"], start["column"], msg)
        if key in seen:
            return
        seen.add(key)
        errors.append(
            (
                (rel, start["line"], start["column"]),
                f"{rel}:{start['line'] + 1}:{start['column'] + 1}: contract-shape: {msg}",
            )
        )

    # Check direct method calls and pcall-wrapped calls.
    call_specs = (
        ("$RECV:get($ARG1)", "get", 1),
        ("$RECV:get($ARG1, $ARG2)", "get", 2),
        ("pcall($RECV.get, $RECV2, $ARG1)", "get", 1),
        ("pcall($RECV.get, $RECV2, $ARG1, $ARG2)", "get", 2),
        ("$RECV:set($ARG1, $ARG2)", "set", 2),
        ("pcall($RECV.set, $RECV2, $ARG1, $ARG2)", "set", 2),
    )
    for pattern, method, argc in call_specs:
        for match in _run_ast_grep(root, rel_files, pattern, f"options.{method} contract scanner"):
            single = match["metaVariables"]["single"]
            recv = single["RECV"]["text"]
            if not _is_options_receiver(recv):
                continue
            rel = Path(match["file"]).as_posix()
            start = match["range"]["start"]
            if method == "get":
                arg1 = single["ARG1"]["text"]
                top_keys1 = _top_level_table_keys(arg1)
                if top_keys1:
                    record(
                        rel,
                        start,
                        f"options:get `keys` argument must be a string[] array (or nil), not a keyed table ({{ {', '.join(top_keys1)} }})",
                    )
                if argc == 2:
                    arg2 = single["ARG2"]["text"]
                    bad = [k for k in _top_level_table_keys(arg2) if k != "describe"]
                    if bad:
                        record(
                            rel,
                            start,
                            f"options:get opts has unknown field(s): {', '.join(bad)} (expected only `describe`)",
                        )
            elif method == "set" and argc == 2:
                arg2 = single["ARG2"]["text"]
                bad = [k for k in _top_level_table_keys(arg2) if k != "validate_only"]
                if bad:
                    record(
                        rel,
                        start,
                        f"options:set opts has unknown field(s): {', '.join(bad)} (expected only `validate_only`)",
                    )

    return [msg for _, msg in sorted(errors)]


def _uri_to_path(uri: str) -> Path:
    parsed = urlparse(uri)
    raw_path = unquote(parsed.path)
    if parsed.netloc and parsed.netloc != "localhost":
        raw_path = f"//{parsed.netloc}{raw_path}"
    elif re.match(r"^/[A-Za-z]:(?:[/\\]|$)", raw_path):
        raw_path = raw_path[1:]
    return Path(raw_path)


def check_plugin(
    root: Path,
    name: str,
    mare_types_dir: Path,
    tmp_root: Path,
) -> list[str]:
    plugin_dir = root / "plugins" / name
    init_path = plugin_dir / "init.lua"
    if not init_path.is_file():
        raise ValueError(f"missing plugin init.lua: {init_path}")

    work_dir = tmp_root / f"plugin_{name}"
    workspace = work_dir / "workspace"
    workspace.mkdir(parents=True)

    shutil.copytree(mare_types_dir, workspace / "mare_types")
    plugin_types_dst = workspace / "plugin_types"
    plugin_types_dst.mkdir()
    repo_types_dir = root / "types"
    own_type_stem = name.replace("-", "_")
    if repo_types_dir.is_dir():
        for type_file in sorted(repo_types_dir.glob("*.lua")):
            if (plugin_dir / "types.lua").is_file() and type_file.stem == own_type_stem:
                continue
            shutil.copy2(type_file, plugin_types_dst / type_file.name)

    source = init_path.read_text(encoding="utf-8")
    definition = re.search(r"(?m)^return \{", source)
    if definition is None:
        raise ValueError(f"cannot locate `return {{` PluginDef in {init_path}")
    annotation_line: int | None = None
    if "---@type mare.PluginDef" not in source[: definition.start()]:
        annotation_line = source[: definition.start()].count("\n") + 1
        source = (
            source[: definition.start()]
            + "---@type mare.PluginDef\n"
            + source[definition.start() :]
        )
    (workspace / "init.lua").write_text(source, encoding="utf-8")

    if (plugin_dir / "types.lua").is_file():
        shutil.copy2(plugin_dir / "types.lua", workspace / "types.lua")
    if (plugin_dir / "lua").is_dir():
        shutil.copytree(plugin_dir / "lua", workspace / "lua")

    config = dict(LUARC_TEMPLATE, **{"workspace.library": ["mare_types", "plugin_types"]})
    (workspace / ".luarc.json").write_text(json.dumps(config), encoding="utf-8")

    reports = _run_luals(workspace, work_dir / "logs", work_dir / "meta")
    errors: list[str] = []
    for uri, diagnostics in sorted(reports.items()):
        relative = _uri_to_path(uri).relative_to(workspace)
        if relative.parts[0] in ("mare_types", "plugin_types"):
            continue
        actual_source = plugin_dir / relative
        for diag in diagnostics:
            code = diag.get("code")
            if code not in STRICT_DIAGNOSTICS:
                continue
            start = diag["range"]["start"]
            line = start["line"] + 1
            if relative == Path("init.lua") and annotation_line is not None and line > annotation_line:
                line -= 1
            message = diag["message"].replace("\n", " ")
            errors.append(
                f"{actual_source.relative_to(root).as_posix()}:{line}:{start['character'] + 1}: "
                f"{code}: {message}"
            )
    return errors


def check_types_and_themes(root: Path, mare_types_dir: Path, tmp_root: Path) -> list[str]:
    work_dir = tmp_root / "types_and_themes"
    workspace = work_dir / "workspace"
    workspace.mkdir(parents=True)
    shutil.copytree(mare_types_dir, workspace / "mare_types")
    has_targets = False
    for rel in ("types", "themes"):
        src = root / rel
        if src.is_dir():
            shutil.copytree(src, workspace / rel)
            has_targets = True
    if not has_targets:
        return []
    config = dict(LUARC_TEMPLATE, **{"workspace.library": ["mare_types"]})
    (workspace / ".luarc.json").write_text(json.dumps(config), encoding="utf-8")
    reports = _run_luals(workspace, work_dir / "logs", work_dir / "meta")
    errors: list[str] = []
    for uri, diagnostics in sorted(reports.items()):
        relative = _uri_to_path(uri).relative_to(workspace)
        if relative.parts[0] == "mare_types":
            continue
        for diag in diagnostics:
            code = diag.get("code")
            if code not in STRICT_DIAGNOSTICS:
                continue
            start = diag["range"]["start"]
            line = start["line"] + 1
            message = diag["message"].replace("\n", " ")
            errors.append(
                f"{relative.as_posix()}:{line}:{start['character'] + 1}: {code}: {message}"
            )
    return errors


def check_repo(
    root: Path,
    mare_types_dir: Path,
    plugins: list[str] | None = None,
    jobs: int = 4,
) -> tuple[list[str], int]:
    plugins_dir = root / "plugins"
    names = plugins or sorted(p.name for p in plugins_dir.iterdir() if p.is_dir())
    all_lua_files: list[Path] = []
    for name in names:
        pdir = plugins_dir / name
        if pdir.is_dir():
            all_lua_files.extend(sorted(pdir.rglob("*.lua")))

    errors: list[str] = []
    errors.extend(options_contract_violations(root, all_lua_files))

    with tempfile.TemporaryDirectory(prefix="mare-plugins-luals-") as tmp:
        tmp_root = Path(tmp)
        with concurrent.futures.ThreadPoolExecutor(max_workers=max(1, jobs)) as pool:
            futures = [pool.submit(check_plugin, root, name, mare_types_dir, tmp_root) for name in names]
            if not plugins:
                futures.append(pool.submit(check_types_and_themes, root, mare_types_dir, tmp_root))
            for fut in concurrent.futures.as_completed(futures):
                errors.extend(fut.result())

    return sorted(errors), len(names)


def self_test() -> None:
    with tempfile.TemporaryDirectory(prefix="mare-plugins-luals-selftest-") as tmp:
        root = Path(tmp)
        mare_types = root / "mare-types"
        (mare_types / "mare" / "services").mkdir(parents=True)
        (mare_types / "mare.lua").write_text("---@meta\nmare = {}\n", encoding="utf-8")
        (mare_types / "mare" / "events.lua").write_text(
            "---@meta\n"
            "---@class (exact) mare.event.option__changed\n"
            "---@field name string\n"
            "---@field value? any\n",
            encoding="utf-8",
        )
        (mare_types / "mare" / "services" / "ctx.lua").write_text(
            "---@meta\n"
            "---@class (exact) mare.OptionsGetOpts\n"
            "---@field describe? boolean\n"
            "---@class mare.OptionsService\n"
            "local Options = {}\n"
            "---@param keys? string[]\n"
            "---@param opts? mare.OptionsGetOpts\n"
            "---@return table<string, any>\n"
            "function Options:get(keys, opts) end\n"
            "---@class mare.Ctx\n"
            "---@field options mare.OptionsService\n"
            "local Ctx = {}\n"
            '---@overload fun(self: mare.Ctx, name: "option/changed", listener: fun(ev: mare.event.option__changed)): fun()\n'
            "function Ctx:on(name, listener) end\n"
            "---@class mare.PluginDef\n"
            "---@field name string\n"
            "---@field inject? string[]\n"
            "---@field apply? fun(ctx: mare.Ctx, cfg: table)\n",
            encoding="utf-8",
        )

        # 1. Valid plugin passes cleanly.
        good_dir = root / "plugins" / "good"
        good_dir.mkdir(parents=True)
        (good_dir / "init.lua").write_text(
            "\n".join(
                [
                    "return {",
                    '\tname = "good",',
                    '\tinject = { "options" },',
                    "\tapply = function(ctx)",
                    '\t\tlocal _v = ctx.options:get({ "plugins.good.flag" })',
                    '\t\tctx:on("option/changed", function(ev)',
                    "\t\t\tlocal _n = ev.name",
                    "\t\tend)",
                    "\tend,",
                    "}",
                ]
            )
            + "\n",
            encoding="utf-8",
        )
        ok_errors, _ = check_repo(root, mare_types, plugins=["good"], jobs=1)
        assert not ok_errors, f"expected clean check for valid fixture, got {ok_errors}"

        # 2. Invalid plugin fails on options:get({ keys = ... }), unknown option/changed field,
        #    inject-field, param-type-mismatch, and redundant-parameter.
        bad_dir = root / "plugins" / "bad"
        bad_dir.mkdir(parents=True)
        (bad_dir / "init.lua").write_text(
            "\n".join(
                [
                    "return {",  # 1
                    '\tname = "bad",',  # 2
                    '\tinject = { "options" },',  # 3
                    "\tapply = function(ctx)",  # 4
                    '\t\tctx.options:get({ keys = { "a" } })',  # 5: contract-shape
                    '\t\tctx:on("option/changed", function(ev)',  # 6
                    "\t\t\tlocal _k = ev.key",  # 7: undefined-field
                    "\t\t\tev.injected = 1",  # 8: inject-field
                    "\t\tend)",  # 9
                    '\t\tlocal _x = ctx.options:get(123, { describe = true }, "extra")',  # 10: param-type-mismatch + redundant-parameter
                    "\tend,",  # 11
                    "}",  # 12
                ]
            )
            + "\n",
            encoding="utf-8",
        )
        bad_errors, _ = check_repo(root, mare_types, plugins=["bad"], jobs=1)
        joined = "\n".join(bad_errors)
        for needle in (
            "contract-shape",
            "undefined-field",
            "inject-field",
            "param-type-mismatch",
            "redundant-parameter",
        ):
            assert needle in joined, f"expected {needle} in diagnostics, got:\n{joined}"


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--root",
        type=Path,
        default=ROOT,
        help="repository root to scan (defaults to this repository)",
    )
    parser.add_argument(
        "--types-dir",
        type=Path,
        default=None,
        help="Mare public types/ directory (defaults to MARE_TYPES_DIR, MARE_DIR/types, MARE_BIN sibling types/, or ../mare/.../types)",
    )
    parser.add_argument(
        "--plugin",
        action="append",
        help="check only the named plugin directory (repeatable)",
    )
    parser.add_argument(
        "--require-types",
        action="store_true",
        help="exit non-zero if Mare public types/ directory cannot be located",
    )
    parser.add_argument(
        "--jobs",
        type=int,
        default=min(4, os.cpu_count() or 2),
        help="parallel LuaLS worker count",
    )
    parser.add_argument(
        "--self-test",
        action="store_true",
        help="run built-in self-test against synthetic Lua fixtures",
    )
    args = parser.parse_args()

    if not shutil.which("lua-language-server"):
        parser.error("lua-language-server is required")
    if not shutil.which("ast-grep"):
        parser.error("ast-grep with Lua support is required")

    if args.self_test:
        self_test()
        print("lua_typecheck: self-test passed")
        return 0

    root = args.root.resolve()
    types_dir = resolve_types_dir(args.types_dir, root=root)
    if types_dir is None:
        msg = "lua_typecheck: Mare types directory not found (pass --types-dir or set MARE_TYPES_DIR / MARE_DIR)"
        if args.require_types:
            print(f"ERROR: {msg}", file=sys.stderr)
            return 2
        print(f"SKIP: {msg}")
        return 0

    errors, plugin_count = check_repo(root, types_dir, plugins=args.plugin, jobs=args.jobs)
    for err in errors:
        print(err)
    print(f"lua_typecheck: {len(errors)} violation(s) across {plugin_count} plugin(s) (types={types_dir})")
    return int(bool(errors))


if __name__ == "__main__":
    raise SystemExit(main())
