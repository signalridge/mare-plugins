"""Exercise the manifest checker against isolated plugin repositories."""

import json
import pathlib
import re
import shutil
import subprocess
import sys
import tempfile
import tomllib
import unittest

REPO_ROOT = pathlib.Path(__file__).resolve().parent.parent
VALIDATOR = pathlib.Path(__file__).with_name("manifests.py")
MANIFEST = "mare-plugin.toml"
LEGACY_MANIFEST = "mare-" + "pkg.toml"
RELEASE_MANIFEST = ".release-please-manifest.json"


class ManifestCheckerTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = pathlib.Path(self.temp.name)
        (self.root / "tests").mkdir()
        shutil.copy2(VALIDATOR, self.root / "tests" / "manifests.py")
        self.write_release_manifest("1.0.0")
        self.write_renames_table()
        self.write_manifest(self.root, "signalridge/mare-plugins")
        self.write_manifest(self.root / "plugins" / "alpha", "alpha")
        self.write_manifest(self.root / "plugins" / "beta", "beta")

    def write_release_manifest(self, version="1.0.0"):
        (self.root / RELEASE_MANIFEST).write_text(
            json.dumps({".": version}, indent=2) + "\n",
            encoding="utf-8",
        )

    def write_renames_table(self, content="[renamed]\n\n[deprecated]\n"):
        (self.root / "plugins.toml").write_text(content, encoding="utf-8")

    def write_manifest(
        self,
        directory,
        name,
        suffix="",
        *,
        version="1.0.0",
        write_news=True,
        write_readme=True,
    ):
        directory.mkdir(parents=True, exist_ok=True)
        version_line = f'version = "{version}"\n' if version is not None else ""
        (directory / MANIFEST).write_text(
            f'name = "{name}"\n{version_line}description = "Fixture plugin"\ncategory = "agent"\n'
            f'requires = ">=0.1.0"\n{suffix}',
            encoding="utf-8",
        )
        if directory != self.root:
            if write_news and version is not None:
                (directory / "NEWS.md").write_text(
                    f"# {name} news\n\n## {version}\n\n- Initial release.\n",
                    encoding="utf-8",
                )
            if write_readme:
                (directory / "README.md").write_text(
                    f"# {name}\n\nFixture plugin README.\n",
                    encoding="utf-8",
                )

    def check(self):
        return subprocess.run(
            [sys.executable, str(self.root / "tests" / "manifests.py")],
            cwd=self.root,
            text=True,
            capture_output=True,
            check=False,
            encoding="utf-8",
        )

    def assert_rejected(self, message):
        result = self.check()
        self.assertNotEqual(result.returncode, 0, result.stdout)
        self.assertIn(
            message, (result.stderr or result.stdout).strip().splitlines()[-1]
        )

    def test_valid_repository_and_root_repository_name(self):
        self.write_manifest(
            self.root / "plugins" / "beta",
            "beta",
            "plugins = []\n[deps]\nrequired = []\noptional = []\n",
        )
        result = self.check()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_plugin_names_must_be_unique_and_not_dot_prefixed(self):
        cases = (
            ("alpha", "duplicate plugin name"),
            ("agent.beta", "plugin name must not contain '.'"),
        )
        for name, message in cases:
            with self.subTest(name=name):
                self.write_manifest(self.root / "plugins" / "beta", name)
                self.assert_rejected(message)

    def test_requires_must_be_at_root_even_when_root_value_exists(self):
        for section in ("recommended", "deps", "provides"):
            with self.subTest(section=section):
                self.write_manifest(
                    self.root / "plugins" / "beta",
                    "beta",
                    f'[{section}]\nrequires = ">=1"\n',
                )
                self.assert_rejected(
                    f"`requires` must be at root, not inside [{section}]"
                )

    def test_requires_is_mandatory_for_root_and_plugins(self):
        for directory in (self.root, self.root / "plugins" / "beta"):
            with self.subTest(directory=directory):
                manifest = directory / MANIFEST
                original = manifest.read_text(encoding="utf-8")
                manifest.write_text('name = "named"\n', encoding="utf-8")
                self.assert_rejected("missing root `requires`")
                manifest.write_text(original, encoding="utf-8")

    def test_rejects_legacy_manifest_alongside_new_one(self):
        for directory in (
            self.root,
            self.root / "plugins" / "alpha",
            self.root / "tests" / "fixtures",
        ):
            with self.subTest(directory=directory):
                directory.mkdir(parents=True, exist_ok=True)
                legacy = directory / LEGACY_MANIFEST
                legacy.write_text('name = "old"\n', encoding="utf-8")
                self.assert_rejected("legacy manifest")
                legacy.unlink()

    def test_rejects_legacy_manifest_fields(self):
        for suffix, message in (
            ("extras" + " = []\n", "legacy extras field"),
            ("extensions" + " = []\n", "legacy extensions field"),
            ("[" + "packages" + "]\nrequired = []\n", "legacy packages section"),
        ):
            with self.subTest(message=message):
                self.write_manifest(self.root / "plugins" / "beta", "beta", suffix)
                self.assert_rejected(message)

    def test_rejects_legacy_plugin_field_inside_sections(self):
        legacy_key = "extras"
        for section in ("recommended", "deps"):
            with self.subTest(section=section):
                self.write_manifest(
                    self.root / "plugins" / "beta",
                    "beta",
                    f"[{section}]\n{legacy_key} = []\n",
                )
                self.assert_rejected("legacy extras field")

    def test_plugin_name_must_match_its_directory(self):
        self.write_manifest(self.root / "plugins" / "beta", "different")
        self.assert_rejected("must match directory")

    def test_plugin_references_must_exist(self):
        for field in ("plugins", "conflicts"):
            with self.subTest(field=field):
                self.write_manifest(
                    self.root / "plugins" / "beta", "beta", f'{field} = ["missing"]\n'
                )
                self.assert_rejected(f"unknown plugin in {field}")
        self.write_manifest(
            self.root / "plugins" / "beta",
            "beta",
            'plugins = ["alpha"]\nconflicts = ["alpha"]\n',
        )
        result = self.check()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_plugin_references_are_string_arrays(self):
        for field in ("plugins", "conflicts"):
            for value in ('"alpha"', "[7]", '[" "]'):
                with self.subTest(field=field, value=value):
                    self.write_manifest(
                        self.root / "plugins" / "beta", "beta", f"{field} = {value}\n"
                    )
                    self.assert_rejected(f"invalid {field}")

    def test_rejects_invalid_platforms(self):
        for value in (
            '["solaris"]',
            '["darwin"]',
            '["win32"]',
            '["wsl"]',
            '"linux"',
            '["linux", ""]',
        ):
            with self.subTest(value=value):
                self.write_manifest(
                    self.root / "plugins" / "beta", "beta", f"platforms = {value}\n"
                )
                self.assert_rejected("invalid platforms")
        self.write_manifest(
            self.root / "plugins" / "beta",
            "beta",
            'platforms = ["linux", "macos", "windows"]\n',
        )
        result = self.check()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_rejects_invalid_provides(self):
        for entry in (
            'tools = "tool"',
            "tools = []",
            'tools = ["ok", 1]',
            'tools = [" "]',
            'bogus = ["value"]',
        ):
            with self.subTest(entry=entry):
                self.write_manifest(
                    self.root / "plugins" / "beta", "beta", f"[provides]\n{entry}\n"
                )
                self.assert_rejected("invalid provides")
        self.write_manifest(
            self.root / "plugins" / "beta", "beta", 'provides = "tool"\n'
        )
        self.assert_rejected("invalid provides")

    def test_all_supported_provides_keys_accept_nonempty_arrays(self):
        keys = (
            "tools",
            "commands",
            "hooks",
            "skills",
            "prompts",
            "themes",
            "services",
            "flags",
            "mcp",
        )
        fields = "".join(f'{key} = ["value"]\n' for key in keys)
        self.write_manifest(
            self.root / "plugins" / "beta", "beta", "[provides]\n" + fields
        )
        result = self.check()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_dependency_table_has_string_arrays(self):
        for suffix in (
            'deps = "wrong"\n',
            '[deps]\nrequired = "bad"\n',
            "[deps]\noptional = [1]\n",
        ):
            with self.subTest(suffix=suffix):
                self.write_manifest(self.root / "plugins" / "beta", "beta", suffix)
                self.assert_rejected("invalid deps")

    def test_root_manifest_must_exist_and_parse(self):
        manifest = self.root / MANIFEST
        manifest.unlink()
        self.assertNotEqual(self.check().returncode, 0)
        manifest.write_text("not valid TOML [", encoding="utf-8")
        self.assertNotEqual(self.check().returncode, 0)

    def test_description_category_and_version_are_validated(self):
        manifest = self.root / "plugins" / "beta" / MANIFEST
        original = manifest.read_text(encoding="utf-8")
        for before, after, message in (
            ('description = "Fixture plugin"', 'description = " "', "description"),
            ('category = "agent"', 'category = "unknown"', "invalid category"),
            ('category = "agent"', 'category = ["agent"]', "invalid category"),
            ('requires = ">=0.1.0"', 'requires = ">=oops"', "semver"),
        ):
            with self.subTest(after=after):
                manifest.write_text(original.replace(before, after), encoding="utf-8")
                self.assert_rejected(message)
        manifest.write_text(original, encoding="utf-8")

    def test_semver_ranges_follow_core_version_requirement_syntax(self):
        manifest = self.root / "plugins" / "beta" / MANIFEST
        original = manifest.read_text(encoding="utf-8")
        valid = ("*", "1", "^1.2", "1.2.*", ">= 1.2.3-alpha.1+build.2, < 2")
        invalid = (
            "banana",
            "1.2.3.4",
            "01.2.3",
            "1.2-alpha",
            ">=1 <2",
            "1.*.3",
            "1.2.3-01",
            "* , >=1",
            "18446744073709551616.0.0",
        )
        for requirement in valid:
            with self.subTest(valid=requirement):
                manifest.write_text(
                    original.replace(">=0.1.0", requirement), encoding="utf-8"
                )
                result = self.check()
                self.assertEqual(result.returncode, 0, result.stdout + result.stderr)
        for requirement in invalid:
            with self.subTest(invalid=requirement):
                manifest.write_text(
                    original.replace(">=0.1.0", requirement), encoding="utf-8"
                )
                self.assert_rejected("semver")
        manifest.write_text(original, encoding="utf-8")

    def test_rejects_recommended_lua_even_if_the_file_exists(self):
        for directory, name in (
            (self.root, "signalridge/mare-plugins"),
            (self.root / "plugins" / "beta", "beta"),
        ):
            for value in ('"recommend.lua"', '"missing.lua"', "false"):
                with self.subTest(directory=directory, value=value):
                    self.write_manifest(self.root, "signalridge/mare-plugins")
                    self.write_manifest(self.root / "plugins" / "beta", "beta")
                    (directory / "recommend.lua").write_text("return true", encoding="utf-8")
                    self.write_manifest(directory, name, f"[recommended]\nlua = {value}\n")
                    self.assert_rejected("recommended.lua is not supported")

    def test_recommended_declarative_fields_are_allowed(self):
        self.write_manifest(
            self.root / "plugins" / "beta",
            "beta",
            '[recommended]\nroot = ["Cargo.toml"]\ncmd = ["git"]\n',
        )
        result = self.check()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

        self.write_manifest(
            self.root / "plugins" / "beta",
            "beta",
            '[recommended]\nroot = ["Cargo.toml"]\ncmd = ["git"]\nenv = ["CI"]\n',
        )
        self.assert_rejected("unsupported recommended fields")

    def test_web_directory_is_required_and_must_exist(self):
        beta = self.root / "plugins" / "beta"
        self.write_manifest(beta, "beta", '[web]\nprefix = "/ui"\n')
        self.assert_rejected("missing web.dir")
        self.write_manifest(beta, "beta", '[web]\ndir = "web"\n')
        self.assert_rejected("web.dir")
        (beta / "web").mkdir()
        result = self.check()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_web_directory_cannot_point_outside_the_plugin(self):
        alpha = self.root / "plugins" / "alpha"
        beta = self.root / "plugins" / "beta"
        (alpha / "web").mkdir()
        self.write_manifest(beta, "beta", '[web]\ndir = "../alpha/web"\n')
        self.assert_rejected("web.dir")

    def test_root_optional_metadata_is_validated(self):
        self.write_manifest(
            self.root, "signalridge/mare-plugins", '[web]\ndir = "web"\n'
        )
        self.assert_rejected("web.dir")
        (self.root / "web").mkdir()
        self.write_manifest(
            self.root, "signalridge/mare-plugins", '[provides]\ntools = "bad"\n'
        )
        self.assert_rejected("invalid provides")

    def test_rejects_missing_plugin_manifest(self):
        (self.root / "plugins" / "beta" / MANIFEST).unlink()
        self.assert_rejected("missing plugin manifests")

    def test_manifest_versions_must_match_release_please_manifest(self):
        for directory, name in (
            (self.root, "signalridge/mare-plugins"),
            (self.root / "plugins" / "beta", "beta"),
        ):
            with self.subTest(case="missing", directory=directory):
                self.write_manifest(directory, name, version=None)
                self.assert_rejected("missing root `version`")
                self.write_manifest(directory, name, version="1.0.0")
            with self.subTest(case="mismatch", directory=directory):
                self.write_manifest(directory, name, version="2.0.0")
                self.assert_rejected("does not match .release-please-manifest.json")
                self.write_manifest(directory, name, version="1.0.0")

        release_manifest = self.root / RELEASE_MANIFEST
        release_manifest.write_text("{}\n", encoding="utf-8")
        self.assert_rejected(".release-please-manifest.json")
        release_manifest.unlink()
        self.assert_rejected(".release-please-manifest.json")

    def test_release_please_config_tracks_all_manifests(self):
        config = json.loads(
            (REPO_ROOT / "release-please-config.json").read_text(encoding="utf-8")
        )
        extra_files = config["packages"]["."]["extra-files"]
        self.assertIn(
            {
                "type": "toml",
                "path": "mare-plugin.toml",
                "jsonpath": "$.version",
            },
            extra_files,
        )
        self.assertIn(
            {
                "type": "toml",
                "path": "plugins/*/mare-plugin.toml",
                "jsonpath": "$.version",
                "glob": True,
            },
            extra_files,
        )
        plugin_manifests = sorted(REPO_ROOT.glob("plugins/*/mare-plugin.toml"))
        self.assertEqual(len(plugin_manifests), 20)

    def test_plugins_require_readme_and_matching_news_section(self):
        beta = self.root / "plugins" / "beta"
        (beta / "README.md").unlink()
        self.assert_rejected("missing plugin README.md")
        (beta / "README.md").write_text("# beta\n", encoding="utf-8")

        (beta / "NEWS.md").unlink()
        self.assert_rejected("missing plugin NEWS.md")
        (beta / "NEWS.md").write_text("# beta news\n\n## 0.9.0\n\n- Old.\n", encoding="utf-8")
        self.assert_rejected("NEWS.md missing section for version '1.0.0'")
        (beta / "NEWS.md").write_text("# beta news\n\n## 1.0.0\n\n", encoding="utf-8")
        self.assert_rejected("NEWS.md missing section for version '1.0.0'")

    def test_plugins_toml_rename_table_is_required_and_validated(self):
        (self.root / "plugins.toml").unlink()
        self.assert_rejected("missing plugins.toml")

        self.write_renames_table('[unknown]\na = "b"\n')
        self.assert_rejected("unsupported plugins.toml sections")

        self.write_renames_table('[renamed]\nold-name = "missing"\n')
        self.assert_rejected("unknown target plugin")

        self.write_renames_table('[renamed]\nalpha = "beta"\n')
        self.assert_rejected("conflicts with active plugin")

        self.write_renames_table('[deprecated]\nalpha = "removed"\n')
        self.assert_rejected("conflicts with active plugin")

        self.write_renames_table('[renamed]\nold-beta = "beta"\n\n[deprecated]\nold-gone = "retired"\n')
        result = self.check()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_third_party_themes_require_notices_entries(self):
        syntax_dir = self.root / "themes" / "syntax"
        syntax_dir.mkdir(parents=True)
        (syntax_dir / "sample.tmTheme").write_text("<plist version=\"1.0\"></plist>\n", encoding="utf-8")
        (self.root / "themes" / "inline.lua").write_text(
            'return { syntax = [=[<plist version="1.0"></plist>]=] }\n',
            encoding="utf-8",
        )
        (self.root / "themes" / "palette-only.lua").write_text(
            'return { base = "dark", palette = {} }\n',
            encoding="utf-8",
        )
        self.assert_rejected("missing THIRD_PARTY_NOTICES.md")

        notices = self.root / "THIRD_PARTY_NOTICES.md"
        license_markers = (
            "Permission is hereby granted, free of charge\n"
            "Redistribution and use in source and binary forms\n"
        )
        notices.write_text(
            "themes/syntax/sample.tmTheme\n" + license_markers,
            encoding="utf-8",
        )
        self.assert_rejected("THIRD_PARTY_NOTICES.md missing third-party theme: themes/inline.lua")

        notices.write_text(
            "themes/inline.lua\n" + license_markers,
            encoding="utf-8",
        )
        self.assert_rejected(
            "THIRD_PARTY_NOTICES.md missing third-party theme: themes/syntax/sample.tmTheme"
        )

        notices.write_text(
            "themes/syntax/sample.tmTheme\nthemes/inline.lua\n" + license_markers,
            encoding="utf-8",
        )
        result = self.check()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_repo_third_party_notices_cover_all_13_themes(self):
        tm_files = sorted((REPO_ROOT / "themes" / "syntax").glob("*.tmTheme"))
        inline_files = sorted(
            p
            for p in (REPO_ROOT / "themes").glob("*.lua")
            if "<plist" in p.read_text(encoding="utf-8", errors="replace")
        )
        self.assertEqual(len(tm_files), 8)
        self.assertEqual(len(inline_files), 5)

    def test_rejects_undeclared_plugin_hooks(self):
        plugin_dir = self.root / "plugins" / "alpha"
        (plugin_dir / "init.lua").write_text(
            'return { name = "alpha", apply = function(ctx) ctx:on("option/changed", function() end) end }\n',
            encoding="utf-8",
        )
        self.assert_rejected("[provides].hooks missing subscribed events ['option/changed']")

        self.write_manifest(
            plugin_dir,
            "alpha",
            '[provides]\nhooks = ["option/changed"]\n',
        )
        result = self.check()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

    def test_web_panels_and_build_manifest_golden_vectors_and_tampering(self):
        import hashlib
        import importlib.util

        spec = importlib.util.spec_from_file_location("manifests_mod", VALIDATOR)
        assert spec and spec.loader
        manifests_mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(manifests_mod)

        # 1. Exact Core golden vectors: empty tree and 5-file UTF-8 byte-sorted tree
        empty_digest = manifests_mod.compute_dist_digest([])
        self.assertEqual(
            empty_digest,
            "sha256:9eb52ef1e7aaac977683e269968ced9ab06c4486c1d454d8ca14a3c368bc8f4a",
        )

        golden_files = [
            ("assets/app.js", b"console.log(1);\n"),
            ("empty.bin", b""),
            ("index.html", b"<h1>mare</h1>\n"),
            ("utf8/\uff01.txt", b"fullwidth-bang\n"),
            ("utf8/\U0001f600.txt", b"grinning\n"),
        ]
        golden_entries = [
            (p, len(b), hashlib.sha256(b).digest()) for p, b in reversed(golden_files)
        ]
        self.assertEqual(
            manifests_mod.compute_dist_digest(golden_entries),
            "sha256:6b1fe741e02f6b435d4fa40b584a29dd84519da48e69a5eb547bde156532d0ad",
        )

        # 2. Valid [[web.panels]] + web-build.json passes
        beta = self.root / "plugins" / "beta"
        dist = beta / "dist"
        dist.mkdir()
        index_bytes = b"<!doctype html><html><body>beta</body></html>\n"
        (dist / "index.html").write_bytes(index_bytes)
        index_hash = hashlib.sha256(index_bytes)
        digest = manifests_mod.compute_dist_digest(
            [("index.html", len(index_bytes), index_hash.digest())]
        )
        bm_data = {
            "schema_version": 1,
            "plugin": "beta",
            "dist_digest": digest,
            "files": [
                {
                    "path": "index.html",
                    "size": len(index_bytes),
                    "sha256": f"sha256:{index_hash.hexdigest()}",
                }
            ],
        }
        (beta / "web-build.json").write_text(
            json.dumps(bm_data, indent=2) + "\n", encoding="utf-8"
        )
        valid_web = (
            '[web]\n'
            'dir = "dist"\n'
            'build_manifest = "web-build.json"\n\n'
            '[[web.panels]]\n'
            'panel_id = "overview"\n'
            'title = "Beta Overview"\n'
            'icon = "chart"\n'
            'slot = "inspector"\n'
            'entry = "index.html"\n'
            'scope = "session"\n'
            'requires_services = [{ service = "beta", methods = ["snapshot"] }]\n'
            'order = 10\n'
        )
        self.write_manifest(beta, "beta", valid_web)
        result = self.check()
        self.assertEqual(result.returncode, 0, result.stdout + result.stderr)

        # 3. Reject plugin forgery in [[web.panels]]
        self.write_manifest(beta, "beta", valid_web + 'plugin = "forged"\n')
        self.assert_rejected("must not specify `plugin`")

        # 4. Reject duplicate panel_id
        self.write_manifest(
            beta,
            "beta",
            valid_web
            + '\n[[web.panels]]\npanel_id = "overview"\ntitle = "Dup"\nslot = "main"\nentry = "index.html"\n',
        )
        self.assert_rejected("duplicate panel_id")

        # 5. Reject wildcards in requires_services
        self.write_manifest(
            beta,
            "beta",
            valid_web.replace('methods = ["snapshot"]', 'methods = ["*"]'),
        )
        self.assert_rejected("invalid methods identifier")

        # 5b. Valid optional_methods passes, while wildcards/duplicates/overlap reject
        valid_with_optional = valid_web.replace(
            'methods = ["snapshot"]',
            'methods = ["snapshot"], optional_methods = ["inspect", "signal"]',
        )
        self.write_manifest(beta, "beta", valid_with_optional)
        self.assertEqual(self.check().returncode, 0)
        self.write_manifest(
            beta,
            "beta",
            valid_web.replace(
                'methods = ["snapshot"]',
                'methods = ["snapshot"], optional_methods = ["*"]',
            ),
        )
        self.assert_rejected("invalid optional_methods identifier")
        self.write_manifest(
            beta,
            "beta",
            valid_web.replace(
                'methods = ["snapshot"]',
                'methods = ["snapshot"], optional_methods = ["snapshot"]',
            ),
        )
        self.assert_rejected("must not overlap")
        self.write_manifest(beta, "beta", valid_web)

        # 6. Reject non-html entry or traversal
        for bad_entry in ("app.js", "../index.html", "/index.html"):
            with self.subTest(bad_entry=bad_entry):
                self.write_manifest(
                    beta,
                    "beta",
                    valid_web.replace('entry = "index.html"', f'entry = "{bad_entry}"'),
                )
                self.assertNotEqual(self.check().returncode, 0)

        self.write_manifest(beta, "beta", valid_web)

        # 7. Reject extra file on disk and modified byte in dist/
        (dist / "extra.js").write_bytes(b"console.log(1);\n")
        self.assert_rejected("missing extra file on disk")
        (dist / "extra.js").unlink()

        (dist / "index.html").write_bytes(b"<!doctype html><html><body>tampered</body></html>\n")
        self.assert_rejected("size mismatch")
        (dist / "index.html").write_bytes(index_bytes)

        # 8. Reject case-alias collision in web-build.json
        bad_bm = dict(bm_data)
        bad_bm["files"] = [
            bm_data["files"][0],
            {
                "path": "INDEX.HTML",
                "size": len(index_bytes),
                "sha256": f"sha256:{index_hash.hexdigest()}",
            },
        ]
        (beta / "web-build.json").write_text(json.dumps(bad_bm), encoding="utf-8")
        self.assert_rejected("duplicate or colliding path")
        (beta / "web-build.json").write_text(json.dumps(bm_data), encoding="utf-8")

        # 9. Reject build_manifest placed inside web.dir
        (dist / "inside.json").write_text(json.dumps(bm_data), encoding="utf-8")
        self.write_manifest(
            beta,
            "beta",
            valid_web.replace('build_manifest = "web-build.json"', 'build_manifest = "dist/inside.json"'),
        )
        self.assert_rejected("must live outside web.dir")
        (dist / "inside.json").unlink()
        self.write_manifest(beta, "beta", valid_web)

        # 10. Reject symlink inside dist/
        (dist / "leak.html").symlink_to(beta / "web-build.json")
        self.assert_rejected("symlinks are not allowed")
        (dist / "leak.html").unlink()

    def test_plugin_catalog_parity_and_dynamic_tool_name(self):
        import hashlib

        manifests_mod = __import__("manifests")
        alpha = self.root / "plugins" / "alpha"
        dist = alpha / "dist"
        dist.mkdir()
        index_bytes = b"<!doctype html><html><body>alpha</body></html>\n"
        (dist / "index.html").write_bytes(index_bytes)
        index_hash = hashlib.sha256(index_bytes)
        bm_data = {
            "schema_version": 1,
            "plugin": "alpha",
            "dist_digest": manifests_mod.compute_dist_digest(
                [("index.html", len(index_bytes), index_hash.digest())]
            ),
            "files": [
                {
                    "path": "index.html",
                    "size": len(index_bytes),
                    "sha256": f"sha256:{index_hash.hexdigest()}",
                }
            ],
        }
        (alpha / "web-build.json").write_text(json.dumps(bm_data), encoding="utf-8")

        base_toml = (
            '[provides]\n'
            'tools = ["alpha_run"]\n'
            'commands = ["/alpha"]\n'
            'services = ["alpha_svc"]\n'
            'hooks = ["session/changed"]\n\n'
            '[web]\n'
            'dir = "dist"\n'
            'build_manifest = "web-build.json"\n\n'
            '[[web.panels]]\n'
            'panel_id = "overview"\n'
            'title = "Alpha"\n'
            'slot = "inspector"\n'
            'entry = "index.html"\n'
            'requires_services = [{ service = "alpha_svc", methods = ["snapshot"], optional_methods = ["inspect"] }]\n'
        )
        base_lua = (
            'return {\n'
            '  name = "alpha",\n'
            '  provide = { "alpha_svc" },\n'
            '  contracts = {\n'
            '    alpha_svc = {\n'
            '      methods = {\n'
            '        snapshot = { expose = "both" },\n'
            '        inspect = { expose = "both" },\n'
            '      },\n'
            '    },\n'
            '  },\n'
            '  apply = function(ctx)\n'
            '    ctx.tools:register("alpha_run", { execute = function() end })\n'
            '    ctx.commands:register("alpha", { run = function() end })\n'
            '    ctx:on("session/changed", function() end)\n'
            '  end,\n'
            '}\n'
        )
        self.write_manifest(alpha, "alpha", base_toml)
        (alpha / "init.lua").write_text(base_lua, encoding="utf-8")
        res = self.check()
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)

        # Reject missing command, unregistered tool, missing service, and missing panel contract method
        self.write_manifest(alpha, "alpha", base_toml.replace('commands = ["/alpha"]', 'commands = ["/alpha", "/stale"]'))
        self.assert_rejected("unregistered commands")

        self.write_manifest(alpha, "alpha", base_toml.replace('tools = ["alpha_run"]', 'tools = ["alpha_run", "stale_tool"]'))
        self.assert_rejected("unregistered tools")

        self.write_manifest(alpha, "alpha", base_toml.replace('services = ["alpha_svc"]', 'services = ["other_svc"]'))
        self.assert_rejected("missing provided/registered services")

        self.write_manifest(alpha, "alpha", base_toml)
        (alpha / "init.lua").write_text(base_lua.replace("inspect = { expose = \"both\" },\n", ""), encoding="utf-8")
        self.assert_rejected("missing from init.lua contracts.alpha_svc.methods")

        # Dynamic cfg.tool_name (workflow pattern) preserves configurable registration while checking default
        dyn_lua = (
            'return {\n'
            '  name = "alpha",\n'
            '  config_schema = {\n'
            '    tool_name = { type = "string", default = "alpha_dyn" },\n'
            '  },\n'
            '  apply = function(ctx, cfg)\n'
            '    local name = cfg.tool_name or "alpha_dyn"\n'
            '    ctx.tools:register(name, { execute = function() end })\n'
            '  end,\n'
            '}\n'
        )
        (alpha / "init.lua").write_text(dyn_lua, encoding="utf-8")
        self.write_manifest(alpha, "alpha", '[provides]\ntools = ["alpha_dyn"]\n')
        res_dyn = self.check()
        self.assertEqual(res_dyn.returncode, 0, res_dyn.stdout + res_dyn.stderr)

        self.write_manifest(alpha, "alpha", '[provides]\ntools = ["wrong_name"]\n')
        self.assert_rejected("missing configured tool_name default")

    def test_plugin_types_parity_rejects_drift(self):
        alpha = self.root / "plugins" / "alpha"
        types_dir = self.root / "types"
        types_dir.mkdir(exist_ok=True)
        (alpha / "types.lua").write_text("---@meta\n", encoding="utf-8")
        (types_dir / "alpha.lua").write_text("---@meta\n", encoding="utf-8")
        res = self.check()
        self.assertEqual(res.returncode, 0, res.stdout + res.stderr)

        (types_dir / "alpha.lua").write_text("---@meta\n-- drifted\n", encoding="utf-8")
        self.assert_rejected("drifted from")

    def test_repo_manifests_and_readmes_require_mare_1_1_0_or_newer(self):
        def parse_floor(req: str) -> tuple[int, int, int]:
            match = re.fullmatch(r">=\s*(\d+)\.(\d+)\.(\d+)", req.strip())
            self.assertIsNotNone(match, f"expected >=X.Y.Z floor, got {req!r}")
            assert match is not None
            return tuple(int(part) for part in match.groups())

        manifests = [
            REPO_ROOT / MANIFEST,
            *sorted((REPO_ROOT / "plugins").glob(f"*/{MANIFEST}")),
        ]
        self.assertGreater(len(manifests), 1)
        for path in manifests:
            data = tomllib.loads(path.read_text(encoding="utf-8"))
            self.assertGreaterEqual(
                parse_floor(data["requires"]),
                (1, 1, 0),
                f"{path}: requires {data['requires']!r} is below Mare 1.1.0",
            )
        root = tomllib.loads((REPO_ROOT / MANIFEST).read_text(encoding="utf-8"))
        floor = ".".join(str(part) for part in parse_floor(root["requires"]))
        for readme_name in ("README.md", "README.zh-CN.md"):
            first_lines = "\n".join(
                (REPO_ROOT / readme_name).read_text(encoding="utf-8").splitlines()[:5]
            )
            # the README version line tracks the root manifest's version and Mare floor
            self.assertIn(f"`{root['version']}`", first_lines, f"{readme_name} must name version {root['version']}")
            self.assertIn(f">= {floor}", first_lines, f"{readme_name} must document Mare >= {floor}")


if __name__ == "__main__":
    unittest.main()
