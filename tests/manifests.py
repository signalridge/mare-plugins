"""Validate the repository and plugin manifests."""

import hashlib
import json
import pathlib
import re
import struct
import tomllib

MANIFEST = "mare-plugin.toml"
LEGACY_MANIFEST = "mare-" + "pkg.toml"
RELEASE_MANIFEST = ".release-please-manifest.json"
CATEGORIES = {"agent", "coding", "lang", "tools", "integration", "ui"}
PLATFORMS = {"linux", "macos", "windows"}
PROVIDES = {
    "tools",
    "commands",
    "hooks",
    "skills",
    "prompts",
    "themes",
    "services",
    "flags",
    "mcp",
}
SHORT_ID_RE = re.compile(r"^[a-z][a-z0-9_-]{0,63}$")
ICON_KEY_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9_:-]{0,63}$")
SHA256_DIGEST_RE = re.compile(r"^sha256:([0-9a-f]{64})$")
GIT_OID_RE = re.compile(r"^(?:[0-9a-f]{40}|[0-9a-f]{64})$")

MAX_BUILD_MANIFEST_BYTES = 4 * 1024 * 1024
MAX_PANELS_PER_PLUGIN = 64
MAX_SERVICES_PER_PANEL = 64
MAX_METHODS_OR_CAPS_PER_SERVICE = 128
MAX_DIST_FILES = 4096
MAX_STATIC_FILE_BYTES = 32 * 1024 * 1024
MAX_DIST_TOTAL_BYTES = 256 * 1024 * 1024
DIST_DIGEST_PREFIX = b"mare-dist-v1\0"

# Matches the syntax consumed by semver::VersionReq in mare-plugin-manager's health check.
COMPARATOR = re.compile(
    r" *(?:>=|<=|>|<|=|\^|~)? *([0-9]+)"
    r"(?:\.([0-9]+|[xX*])(?:\.([0-9]+|[xX*]))?)?"
    r"(?:-([A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*))?"
    r"(?:\+([A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*))? *"
)


def valid_version_requirement(text: str) -> bool:
    if text.strip(" ") in {"*", "x", "X"}:
        return True
    comparators = text.split(",")
    if len(comparators) > 32:
        return False
    for comparator in comparators:
        match = COMPARATOR.fullmatch(comparator)
        if not match:
            return False
        major, minor, patch, prerelease, build = match.groups()
        for number in (major, minor, patch):
            if (
                number is not None
                and number.isdigit()
                and (
                    (len(number) > 1 and number.startswith("0"))
                    or int(number) > 2**64 - 1
                )
            ):
                return False
        if (
            minor in {"*", "x", "X"}
            and patch is not None
            and patch not in {"*", "x", "X"}
        ):
            return False
        if (prerelease or build) and (patch is None or patch in {"*", "x", "X"}):
            return False
        if prerelease and any(
            part.isdigit() and len(part) > 1 and part.startswith("0")
            for part in prerelease.split(".")
        ):
            return False
    return True


def string_list(value: object, *, nonempty: bool = False) -> bool:
    return (
        isinstance(value, list)
        and (not nonempty or bool(value))
        and all(isinstance(item, str) and item.strip() for item in value)
    )


def reject_legacy(data: object, path: pathlib.Path) -> None:
    if isinstance(data, dict):
        for key, value in data.items():
            if key == "packages":
                raise AssertionError(f"{path}: legacy packages section")
            if key in {"extras", "extensions"}:
                raise AssertionError(f"{path}: legacy {key} field")
            reject_legacy(value, path)
    elif isinstance(data, list):
        for item in data:
            reject_legacy(item, path)


def read_release_version(repo_root: pathlib.Path) -> str:
    path = repo_root / RELEASE_MANIFEST
    assert path.is_file(), f"{path}: missing {RELEASE_MANIFEST}"
    data = json.loads(path.read_text(encoding="utf-8"))
    version = data.get(".") if isinstance(data, dict) else None
    assert isinstance(version, str) and version.strip(), (
        f"{path}: missing root version in {RELEASE_MANIFEST}"
    )
    return version


def is_control_char(ch: str) -> bool:
    code = ord(ch)
    return code < 0x20 or code == 0x7F or 0x80 <= code <= 0x9F


def validate_normalized_relative_path(raw: object, context: str) -> str:
    assert isinstance(raw, str) and 1 <= len(raw.encode("utf-8")) <= 512, (
        f"{context}: relative path must be 1..=512 bytes"
    )
    assert raw == raw.strip(), (
        f"{context}: relative path {raw!r} must not have leading or trailing whitespace"
    )
    assert not any(is_control_char(ch) for ch in raw), (
        f"{context}: relative path {raw!r} contains control characters"
    )
    for bad in ("\\", "?", "#", "%", ":"):
        assert bad not in raw, (
            f"{context}: relative path {raw!r} contains forbidden characters"
        )
    assert not raw.startswith("/") and not raw.endswith("/"), (
        f"{context}: relative path {raw!r} must not start or end with '/'"
    )
    for seg in raw.split("/"):
        assert seg not in {"", ".", ".."}, (
            f"{context}: relative path {raw!r} contains invalid segment {seg!r}"
        )
    return raw


def validate_normalized_html_entry(raw: object, context: str) -> str:
    norm = validate_normalized_relative_path(raw, context)
    lower = norm.lower()
    assert lower.endswith((".html", ".htm")), (
        f"{context}: panel entry {raw!r} must be an .html or .htm file"
    )
    return norm


def compute_dist_digest(entries: list[tuple[str, int, bytes]]) -> str:
    sorted_entries = sorted(entries, key=lambda item: item[0].encode("utf-8"))
    hasher = hashlib.sha256(DIST_DIGEST_PREFIX)
    for rel_path, size, raw_sha256 in sorted_entries:
        path_bytes = rel_path.encode("utf-8")
        hasher.update(struct.pack(">I", len(path_bytes)))
        hasher.update(path_bytes)
        hasher.update(struct.pack(">Q", size))
        hasher.update(raw_sha256)
    return f"sha256:{hasher.hexdigest()}"


def verify_no_symlink_components(root: pathlib.Path, rel: str, context: str) -> pathlib.Path:
    cur = root
    for seg in rel.split("/"):
        cur = cur / seg
        assert cur.exists() or cur.is_symlink(), f"{context}: missing path {rel!r}"
        assert not cur.is_symlink(), (
            f"{context}: {rel!r} must not traverse or be a symlink"
        )
    return cur


def validate_web_panels(
    panels: object, dist_dir: pathlib.Path, manifest_path: pathlib.Path
) -> list[str]:
    assert isinstance(panels, list), f"{manifest_path}: invalid web.panels list"
    assert len(panels) <= MAX_PANELS_PER_PLUGIN, (
        f"{manifest_path}: web.panels exceeds maximum of {MAX_PANELS_PER_PLUGIN} panels"
    )
    allowed_panel_keys = {
        "panel_id",
        "title",
        "icon",
        "slot",
        "entry",
        "scope",
        "requires_services",
        "requires_remote_admin",
        "order",
    }
    seen_ids: set[str] = set()
    entries: list[str] = []
    for idx, panel in enumerate(panels):
        ctx = f"{manifest_path}: web.panels[{idx}]"
        assert isinstance(panel, dict), f"{ctx}: panel must be a table"
        assert "plugin" not in panel, (
            f"{ctx}: panel declaration must not specify `plugin`; plugin identity is derived by the host"
        )
        unknown = set(panel.keys()) - allowed_panel_keys
        assert not unknown, f"{ctx}: unsupported panel fields {sorted(unknown)}"

        panel_id = panel.get("panel_id")
        assert isinstance(panel_id, str) and SHORT_ID_RE.fullmatch(panel_id), (
            f"{ctx}: invalid panel_id {panel_id!r}"
        )
        assert panel_id not in seen_ids, (
            f"{manifest_path}: duplicate panel_id {panel_id!r} in web.panels"
        )
        seen_ids.add(panel_id)

        title = panel.get("title")
        assert (
            isinstance(title, str)
            and title.strip()
            and 1 <= len(title) <= 128
            and not any(is_control_char(ch) for ch in title)
        ), f"{ctx}: invalid title"

        if "icon" in panel:
            icon = panel["icon"]
            assert isinstance(icon, str) and ICON_KEY_RE.fullmatch(icon), (
                f"{ctx}: invalid icon key {icon!r}"
            )

        slot = panel.get("slot")
        assert isinstance(slot, str) and SHORT_ID_RE.fullmatch(slot), (
            f"{ctx}: invalid slot {slot!r}"
        )

        entry = validate_normalized_html_entry(panel.get("entry"), ctx)
        entry_file = verify_no_symlink_components(dist_dir, entry, ctx)
        assert entry_file.is_file(), f"{ctx}: panel entry missing on disk: {entry!r}"
        entries.append(entry)

        if "scope" in panel:
            assert panel["scope"] in {"session", "host"}, (
                f"{ctx}: invalid scope {panel['scope']!r}"
            )

        if "requires_remote_admin" in panel:
            assert isinstance(panel["requires_remote_admin"], bool), (
                f"{ctx}: requires_remote_admin must be boolean"
            )

        if "order" in panel:
            order = panel["order"]
            assert (
                isinstance(order, int)
                and not isinstance(order, bool)
                and -(2**31) <= order <= 2**31 - 1
            ), f"{ctx}: order must be a 32-bit signed integer"

        if "requires_services" in panel:
            reqs = panel["requires_services"]
            assert isinstance(reqs, list) and len(reqs) <= MAX_SERVICES_PER_PANEL, (
                f"{ctx}: invalid requires_services"
            )
            seen_services: set[str] = set()
            for ridx, req in enumerate(reqs):
                rctx = f"{ctx}.requires_services[{ridx}]"
                assert isinstance(req, dict), f"{rctx}: requirement must be a table"
                unknown_req = set(req.keys()) - {
                    "service",
                    "methods",
                    "optional_methods",
                    "capabilities",
                }
                assert not unknown_req, (
                    f"{rctx}: unsupported fields {sorted(unknown_req)}"
                )
                service = req.get("service")
                assert (
                    isinstance(service, str)
                    and "*" not in service
                    and "?" not in service
                    and SHORT_ID_RE.fullmatch(service)
                ), f"{rctx}: invalid service name {service!r}"
                assert service not in seen_services, (
                    f"{ctx}: duplicate service {service!r}"
                )
                seen_services.add(service)
                for field in ("methods", "optional_methods", "capabilities"):
                    if field not in req:
                        continue
                    vals = req[field]
                    assert (
                        isinstance(vals, list)
                        and len(vals) <= MAX_METHODS_OR_CAPS_PER_SERVICE
                    ), f"{rctx}: invalid {field}"
                    seen_vals: set[str] = set()
                    for item in vals:
                        assert (
                            isinstance(item, str)
                            and "*" not in item
                            and "?" not in item
                            and SHORT_ID_RE.fullmatch(item)
                        ), f"{rctx}: invalid {field} identifier {item!r}"
                        assert item not in seen_vals, (
                            f"{rctx}: duplicate {field} identifier {item!r}"
                        )
                        seen_vals.add(item)
                overlap = sorted(
                    set(req.get("methods", []) or [])
                    & set(req.get("optional_methods", []) or [])
                )
                assert not overlap, (
                    f"{rctx}: methods and optional_methods must not overlap: {overlap}"
                )
    return entries


def walk_dist_dir(dist_dir: pathlib.Path, context: str) -> dict[str, tuple[int, bytes, str]]:
    assert not dist_dir.is_symlink(), f"{context}: web.dir must not be a symlink"
    disk_files: dict[str, tuple[int, bytes, str]] = {}
    seen_folded: set[str] = set()
    total_bytes = 0

    def walk(cur_dir: pathlib.Path, prefix: str) -> None:
        nonlocal total_bytes
        for child in sorted(cur_dir.iterdir(), key=lambda p: p.name):
            assert not child.is_symlink(), (
                f"{context}: symlinks are not allowed in web.dir: {child.name}"
            )
            rel = f"{prefix}/{child.name}" if prefix else child.name
            validate_normalized_relative_path(rel, context)
            folded = rel.lower()
            assert folded not in seen_folded, (
                f"{context}: case-alias collision in web assets: {rel!r}"
            )
            seen_folded.add(folded)
            if child.is_dir():
                walk(child, rel)
                continue
            assert child.is_file(), (
                f"{context}: non-regular file in web assets: {rel!r}"
            )
            assert len(disk_files) < MAX_DIST_FILES, (
                f"{context}: web assets exceed maximum of {MAX_DIST_FILES} files"
            )
            raw = child.read_bytes()
            size = len(raw)
            assert size <= MAX_STATIC_FILE_BYTES, (
                f"{context}: web asset {rel!r} exceeds {MAX_STATIC_FILE_BYTES} bytes"
            )
            total_bytes += size
            assert total_bytes <= MAX_DIST_TOTAL_BYTES, (
                f"{context}: web assets exceed {MAX_DIST_TOTAL_BYTES} total bytes"
            )
            raw_hash = hashlib.sha256(raw).digest()
            disk_files[rel] = (size, raw_hash, f"sha256:{raw_hash.hex()}")

    walk(dist_dir, "")
    return disk_files


def validate_web_build_manifest(
    plugin_root: pathlib.Path,
    dist_dir: pathlib.Path,
    build_manifest_rel: str,
    expected_plugin: str,
    panel_entries: list[str],
    manifest_path: pathlib.Path,
) -> None:
    rel = validate_normalized_relative_path(
        build_manifest_rel, f"{manifest_path}: web.build_manifest"
    )
    canon_root = plugin_root.resolve()
    canon_dist = dist_dir.resolve()
    bm_path = verify_no_symlink_components(
        canon_root, rel, f"{manifest_path}: web.build_manifest"
    )
    canon_bm = bm_path.resolve()
    assert canon_bm.is_relative_to(canon_root), (
        f"{manifest_path}: web.build_manifest escapes plugin root"
    )
    assert not canon_bm.is_relative_to(canon_dist), (
        f"{manifest_path}: web.build_manifest must live outside web.dir"
    )
    assert canon_bm.is_file(), (
        f"{manifest_path}: web.build_manifest must be a regular file"
    )
    raw_bytes = canon_bm.read_bytes()
    assert len(raw_bytes) <= MAX_BUILD_MANIFEST_BYTES, (
        f"{manifest_path}: web.build_manifest exceeds {MAX_BUILD_MANIFEST_BYTES} bytes"
    )
    doc = json.loads(raw_bytes.decode("utf-8"))
    assert isinstance(doc, dict), f"{bm_path}: web-build.json must be a JSON object"
    unknown_keys = set(doc.keys()) - {
        "schema_version",
        "plugin",
        "source_commit",
        "release_tag",
        "dist_digest",
        "files",
    }
    assert not unknown_keys, (
        f"{bm_path}: unsupported web-build.json fields {sorted(unknown_keys)}"
    )
    sv = doc.get("schema_version")
    assert isinstance(sv, int) and not isinstance(sv, bool) and sv == 1, (
        f"{bm_path}: unsupported schema_version {sv!r}; expected 1"
    )
    assert doc.get("plugin") == expected_plugin, (
        f"{bm_path}: plugin {doc.get('plugin')!r} does not match {expected_plugin!r}"
    )
    if "source_commit" in doc:
        sc = doc["source_commit"]
        assert isinstance(sc, str) and GIT_OID_RE.fullmatch(sc), (
            f"{bm_path}: invalid source_commit {sc!r}"
        )
    if "release_tag" in doc:
        tag = doc["release_tag"]
        assert (
            isinstance(tag, str)
            and tag.strip()
            and tag == tag.strip()
            and not any(is_control_char(ch) for ch in tag)
        ), f"{bm_path}: invalid release_tag"
    dist_digest = doc.get("dist_digest")
    assert isinstance(dist_digest, str) and SHA256_DIGEST_RE.fullmatch(dist_digest), (
        f"{bm_path}: invalid dist_digest {dist_digest!r}"
    )
    files = doc.get("files")
    assert isinstance(files, list) and len(files) <= MAX_DIST_FILES, (
        f"{bm_path}: invalid files array"
    )

    manifest_files: dict[str, tuple[int, str]] = {}
    seen_folded: set[str] = set()
    for idx, entry in enumerate(files):
        ectx = f"{bm_path}: files[{idx}]"
        assert isinstance(entry, dict), f"{ectx}: entry must be an object"
        unknown_e = set(entry.keys()) - {"path", "size", "sha256"}
        assert not unknown_e, f"{ectx}: unsupported fields {sorted(unknown_e)}"
        epath = validate_normalized_relative_path(entry.get("path"), ectx)
        esize = entry.get("size")
        assert (
            isinstance(esize, int)
            and not isinstance(esize, bool)
            and 0 <= esize <= MAX_STATIC_FILE_BYTES
        ), f"{ectx}: invalid size {esize!r}"
        esha = entry.get("sha256")
        assert isinstance(esha, str) and SHA256_DIGEST_RE.fullmatch(esha), (
            f"{ectx}: invalid sha256 {esha!r}"
        )
        folded = epath.lower()
        assert folded not in seen_folded and epath not in manifest_files, (
            f"{bm_path}: duplicate or colliding path {epath!r}"
        )
        seen_folded.add(folded)
        manifest_files[epath] = (esize, esha)

    disk_files = walk_dist_dir(canon_dist, str(manifest_path))
    for path in disk_files:
        assert path in manifest_files, (
            f"{bm_path}: missing extra file on disk: {path!r}"
        )
    for path, (exp_size, exp_sha) in manifest_files.items():
        assert path in disk_files, f"{bm_path}: lists missing file: {path!r}"
        act_size, _, act_sha = disk_files[path]
        assert act_size == exp_size, (
            f"{bm_path}: size mismatch for {path!r}: manifest {exp_size}, disk {act_size}"
        )
        assert act_sha == exp_sha, (
            f"{bm_path}: sha256 mismatch for {path!r}: manifest {exp_sha}, disk {act_sha}"
        )
    for entry in panel_entries:
        assert entry in manifest_files, (
            f"{bm_path}: missing declared panel entry {entry!r}"
        )

    computed = compute_dist_digest(
        [(p, sz, raw_hash) for p, (sz, raw_hash, _) in disk_files.items()]
    )
    assert computed == dist_digest, (
        f"{bm_path}: dist_digest mismatch: manifest {dist_digest}, computed {computed}"
    )


def check_manifest(
    path: pathlib.Path,
    *,
    plugin: bool = False,
    expected_version: str | None = None,
) -> dict:
    data = tomllib.loads(path.read_text(encoding="utf-8"))
    assert isinstance(data.get("name"), str) and data["name"].strip(), (
        f"{path}: missing root `name`"
    )
    assert isinstance(data.get("requires"), str) and data["requires"].strip(), (
        f"{path}: missing root `requires`"
    )
    assert valid_version_requirement(data["requires"]), (
        f"{path}: invalid semver requirement"
    )
    reject_legacy(data, path)
    for section in ("recommended", "deps", "provides"):
        sub = data.get(section)
        if isinstance(sub, dict):
            assert "requires" not in sub, (
                f"{path}: `requires` must be at root, not inside [{section}]"
            )
    if "deps" in data:
        deps = data["deps"]
        assert isinstance(deps, dict), f"{path}: invalid deps table"
        for key in ("required", "optional"):
            if key in deps:
                assert string_list(deps[key]), f"{path}: invalid deps.{key}"
    if plugin:
        assert (
            isinstance(data.get("description"), str) and data["description"].strip()
        ), f"{path}: missing description"
        category = data.get("category")
        assert isinstance(category, str) and category in CATEGORIES, (
            f"{path}: invalid category"
        )
    if "platforms" in data:
        platforms = data["platforms"]
        assert string_list(platforms, nonempty=True) and set(platforms) <= PLATFORMS, (
            f"{path}: invalid platforms"
        )
    if "keywords" in data:
        keywords = data["keywords"]
        assert string_list(keywords) and 2 <= len(keywords) <= 5, (
            f"{path}: invalid keywords"
        )
    if "license" in data:
        assert isinstance(data["license"], str) and data["license"].strip(), (
            f"{path}: invalid license"
        )
    if "provides" in data:
        provides = data["provides"]
        assert isinstance(provides, dict) and provides, (
            f"{path}: invalid provides table"
        )
        for key, value in provides.items():
            assert key in PROVIDES and string_list(value, nonempty=True), (
                f"{path}: invalid provides.{key}"
            )

    version = data.get("version")
    assert isinstance(version, str) and version.strip(), (
        f"{path}: missing root `version`"
    )
    if expected_version is not None:
        assert version == expected_version, (
            f"{path}: version {version!r} does not match {RELEASE_MANIFEST} ({expected_version!r})"
        )
    if "recommended" in data:
        recommended = data["recommended"]
        assert isinstance(recommended, dict), f"{path}: invalid recommended table"
        assert "lua" not in recommended, f"{path}: recommended.lua is not supported"
        unknown_rec = set(recommended.keys()) - {"root", "cmd"}
        assert not unknown_rec, (
            f"{path}: unsupported recommended fields {sorted(unknown_rec)}"
        )
        for key in ("root", "cmd"):
            if key in recommended:
                assert string_list(recommended[key]), f"{path}: invalid recommended.{key}"
    if "web" in data:
        web = data["web"]
        assert isinstance(web, dict), f"{path}: invalid web table"
        unknown_web = set(web.keys()) - {
            "dir",
            "prefix",
            "index",
            "fallback",
            "build_manifest",
            "panels",
        }
        assert not unknown_web, (
            f"{path}: unsupported web fields {sorted(unknown_web)}"
        )
        assert "dir" in web, f"{path}: missing web.dir"
        value = web["dir"]
        assert isinstance(value, str) and value.strip(), (
            f"{path}: invalid web.dir"
        )
        raw_dir = path.parent / value
        assert not raw_dir.is_symlink(), f"{path}: web.dir must not be a symlink"
        candidate = raw_dir.resolve()
        assert candidate.is_relative_to(path.parent.resolve()) and candidate.is_dir(), (
            f"{path}: missing or external web.dir: {value}"
        )
        for key in ("prefix", "index", "fallback"):
            if key in web:
                assert isinstance(web[key], str) and web[key].strip(), (
                    f"{path}: invalid web.{key}"
                )
        panel_entries: list[str] = []
        if "panels" in web:
            panel_entries = validate_web_panels(web["panels"], candidate, path)
        if "build_manifest" in web:
            validate_web_build_manifest(
                path.parent,
                candidate,
                web["build_manifest"],
                data["name"],
                panel_entries,
                path,
            )
    return data


def main() -> None:
    repo_root = pathlib.Path(__file__).resolve().parent.parent
    legacy_manifests = [
        path
        for path in repo_root.rglob(LEGACY_MANIFEST)
        if ".git" not in path.relative_to(repo_root).parts
    ]
    assert not legacy_manifests, f"legacy manifest is not permitted: {legacy_manifests}"

    expected_version = read_release_version(repo_root)
    root = check_manifest(repo_root / MANIFEST, expected_version=expected_version)
    plugin_dirs = sorted(p for p in (repo_root / "plugins").iterdir() if p.is_dir())
    plugin_manifests = [directory / MANIFEST for directory in plugin_dirs]
    missing = [str(manifest) for manifest in plugin_manifests if not manifest.is_file()]
    assert not missing, f"missing plugin manifests: {missing}"
    assert plugin_manifests, "expected at least one plugin manifest"
    names = {}
    plugins = []
    for manifest in plugin_manifests:
        data = check_manifest(manifest, plugin=True, expected_version=expected_version)
        name = data["name"]
        assert "." not in name, (
            f"{manifest}: plugin name must not contain '.': {name!r}"
        )
        assert name not in names, (
            f"{manifest}: duplicate plugin name {name!r} (also {names.get(name)})"
        )
        names[name] = manifest
        plugins.append((manifest, data))
    for manifest, data in plugins:
        assert data["name"] == manifest.parent.name, (
            f"{manifest}: plugin name must match directory"
        )

    for manifest, data in [(repo_root / MANIFEST, root), *plugins]:
        for key in ("plugins", "conflicts"):
            if key in data:
                assert string_list(data[key]), f"{manifest}: invalid {key}"
                for name in data[key]:
                    assert name in names, (
                        f"{manifest}: unknown plugin in {key}: {name!r}"
                    )

    for manifest, data in plugins:
        plugin_dir = manifest.parent
        readme = plugin_dir / "README.md"
        assert readme.is_file() and readme.read_text(encoding="utf-8").strip(), (
            f"{plugin_dir}: missing plugin README.md"
        )
        news = plugin_dir / "NEWS.md"
        assert news.is_file(), f"{plugin_dir}: missing plugin NEWS.md"
        assert has_news_section(news.read_text(encoding="utf-8"), data["version"]), (
            f"{news}: NEWS.md missing section for version {data['version']!r}"
        )
        check_plugin_hooks(plugin_dir, data)
        check_plugin_catalog(plugin_dir, data)
        check_plugin_types_parity(plugin_dir, repo_root)

    check_renames_table(repo_root / "plugins.toml", set(names.keys()))
    check_third_party_notices(repo_root)
    print(f"{MANIFEST} checks passed (1 root + {len(plugin_manifests)} plugins)")


def check_third_party_notices(repo_root: pathlib.Path) -> None:
    """Every bundled .tmTheme file and inline plist theme must be listed in THIRD_PARTY_NOTICES.md."""
    themes_dir = repo_root / "themes"
    if not themes_dir.is_dir():
        return
    assets: list[str] = []
    syntax_dir = themes_dir / "syntax"
    if syntax_dir.is_dir():
        for path in sorted(syntax_dir.glob("*.tmTheme")):
            assets.append(path.relative_to(repo_root).as_posix())
    for path in sorted(themes_dir.glob("*.lua")):
        if "<plist" in path.read_text(encoding="utf-8", errors="replace"):
            assets.append(path.relative_to(repo_root).as_posix())
    if not assets:
        return
    notices_path = repo_root / "THIRD_PARTY_NOTICES.md"
    assert notices_path.is_file(), f"{notices_path}: missing THIRD_PARTY_NOTICES.md"
    notices = notices_path.read_text(encoding="utf-8")
    for rel in assets:
        assert rel in notices, f"THIRD_PARTY_NOTICES.md missing third-party theme: {rel}"
    required_markers = ["Permission is hereby granted, free of charge"]
    if "themes/syntax/zenburn.tmTheme" in assets:
        required_markers.append("Redistribution and use in source and binary forms")
    if "themes/github.lua" in assets:
        required_markers.append("DO WHAT THE FUCK YOU WANT TO PUBLIC LICENSE")
    for marker in required_markers:
        assert marker in notices, (
            f"THIRD_PARTY_NOTICES.md missing license text marker: {marker}"
        )


def has_news_section(text: str, version: str) -> bool:
    """Mirror mare's news.lua section(text, version) extraction."""
    body: list[str] = []
    in_section = False
    for line in text.splitlines():
        match = re.match(r"^##\s+v?([A-Za-z0-9._-]+)", line)
        if match:
            if in_section:
                break
            in_section = match.group(1) == version
        elif in_section:
            body.append(line)
    return bool("\n".join(body).strip())


def _find_matching_brace(text: str, start: int) -> int:
    depth = 0
    in_str: str | None = None
    i = start
    n = len(text)
    while i < n:
        ch = text[i]
        if in_str:
            if ch == "\\":
                i += 2
                continue
            if ch == in_str:
                in_str = None
        else:
            if ch in ('"', "'"):
                in_str = ch
            elif ch == "-" and text[i : i + 2] == "--":
                nl = text.find("\n", i)
                i = n if nl == -1 else nl
            elif ch == "{":
                depth += 1
            elif ch == "}":
                depth -= 1
                if depth == 0:
                    return i
        i += 1
    return -1


def _top_level_table_keys(block: str) -> set[str]:
    keys: set[str] = set()
    depth = 0
    in_str: str | None = None
    i = 0
    n = len(block)
    while i < n:
        ch = block[i]
        if in_str:
            if ch == "\\":
                i += 2
                continue
            if ch == in_str:
                in_str = None
            i += 1
            continue
        if ch in ('"', "'"):
            in_str = ch
        elif ch == "-" and block[i : i + 2] == "--":
            nl = block.find("\n", i)
            i = n if nl == -1 else nl
        elif ch == "{":
            depth += 1
        elif ch == "}":
            depth -= 1
        elif depth == 1:
            match = re.match(r"([A-Za-z_][A-Za-z0-9_]*)\s*=", block[i:])
            if match and (i == 0 or block[i - 1] in " \t\r\n{,;"):
                keys.add(match.group(1))
                i += match.end()
                continue
        i += 1
    return keys


def _strip_lua_comments(text: str) -> str:
    out: list[str] = []
    in_str: str | None = None
    i = 0
    n = len(text)
    while i < n:
        ch = text[i]
        if in_str:
            out.append(ch)
            if ch == "\\" and i + 1 < n:
                out.append(text[i + 1])
                i += 2
                continue
            if ch == in_str:
                in_str = None
            i += 1
            continue
        if ch in ('"', "'"):
            in_str = ch
            out.append(ch)
            i += 1
            continue
        if ch == "-" and text[i : i + 2] == "--":
            if text[i : i + 4] == "--[[":
                end = text.find("]]", i + 4)
                i = n if end == -1 else end + 2
            else:
                nl = text.find("\n", i)
                i = n if nl == -1 else nl
            continue
        out.append(ch)
        i += 1
    return "".join(out)


def _extract_contract_methods(init_text: str) -> dict[str, set[str]]:
    contracts: dict[str, set[str]] = {}
    match = re.search(r"\bcontracts\s*=\s*\{", init_text)
    if not match:
        return contracts
    c_end = _find_matching_brace(init_text, match.end() - 1)
    if c_end == -1:
        return contracts
    c_block = init_text[match.end() - 1 : c_end + 1]
    for svc in _top_level_table_keys(c_block):
        svc_match = re.search(rf"\b{re.escape(svc)}\s*=\s*\{{", c_block)
        if not svc_match:
            continue
        s_end = _find_matching_brace(c_block, svc_match.end() - 1)
        if s_end == -1:
            continue
        s_block = c_block[svc_match.end() - 1 : s_end + 1]
        meth_match = re.search(r"\bmethods\s*=\s*\{", s_block)
        if not meth_match:
            contracts[svc] = set()
            continue
        me_end = _find_matching_brace(s_block, meth_match.end() - 1)
        if me_end == -1:
            contracts[svc] = set()
            continue
        contracts[svc] = _top_level_table_keys(s_block[meth_match.end() - 1 : me_end + 1])
    return contracts


def _extract_dynamic_tool_name_default(init_text: str) -> str | None:
    schema_match = re.search(r"\bconfig_schema\s*=\s*\{", init_text)
    if not schema_match:
        return None
    s_end = _find_matching_brace(init_text, schema_match.end() - 1)
    if s_end == -1:
        return None
    s_block = init_text[schema_match.end() - 1 : s_end + 1]
    tn_match = re.search(r"\btool_name\s*=\s*\{", s_block)
    if not tn_match:
        return None
    tn_end = _find_matching_brace(s_block, tn_match.end() - 1)
    if tn_end == -1:
        return None
    tn_block = s_block[tn_match.end() - 1 : tn_end + 1]
    def_match = re.search(r"""\bdefault\s*=\s*["']([^"']+)["']""", tn_block)
    return def_match.group(1) if def_match else None


def check_plugin_catalog(plugin_dir: pathlib.Path, data: dict) -> None:
    """Verify services, commands, literal/dynamic tools, and [web.panels] service contracts."""
    lua_files = sorted(plugin_dir.rglob("*.lua"))
    if not lua_files:
        return

    manifest_path = plugin_dir / MANIFEST
    provides = data.get("provides") or {}
    declared_services = set(provides.get("services") or [])
    declared_commands = set(provides.get("commands") or [])
    declared_tools = set(provides.get("tools") or [])

    init_path = plugin_dir / "init.lua"
    init_text = (
        _strip_lua_comments(init_path.read_text(encoding="utf-8"))
        if init_path.is_file()
        else ""
    )

    init_services: set[str] = set()
    prov_match = re.search(r"\bprovide\s*=\s*\{", init_text)
    if prov_match:
        p_end = _find_matching_brace(init_text, prov_match.end() - 1)
        if p_end != -1:
            p_block = init_text[prov_match.end() - 1 : p_end + 1]
            init_services.update(re.findall(r"""["']([^"']+)["']""", p_block))

    contracts = _extract_contract_methods(init_text) if init_text else {}
    dynamic_tool_default = _extract_dynamic_tool_name_default(init_text) if init_text else None

    registered_services: set[str] = set()
    literal_commands: set[str] = set()
    has_dynamic_commands = False
    literal_tools: set[str] = set()
    has_dynamic_tools = False

    for path in lua_files:
        text = _strip_lua_comments(path.read_text(encoding="utf-8"))
        for match in re.finditer(
            r"""(?:mare_lib|lib)\.service\(\s*[^,]+,\s*["']([^"']+)["']""", text
        ):
            registered_services.add(match.group(1))
        for match in re.finditer(
            r"""\bctx(?::provide\(\s*|\.\s*provide\(\s*[^,]+,\s*)["']([^"']+)["']""",
            text,
        ):
            registered_services.add(match.group(1))
        for match in re.finditer(r"""\bcommands:register\(\s*([^\s,)]+)""", text):
            arg = match.group(1)
            str_m = re.fullmatch(r"""["']([^"']+)["']""", arg)
            if str_m:
                literal_commands.add("/" + str_m.group(1).lstrip("/"))
            else:
                has_dynamic_commands = True
        for match in re.finditer(r"""\btools:register\(\s*([^\s,)]+)""", text):
            arg = match.group(1)
            str_m = re.fullmatch(r"""["']([^"']+)["']""", arg)
            if str_m:
                literal_tools.add(str_m.group(1))
            else:
                has_dynamic_tools = True

    all_impl_services = init_services | registered_services
    missing_services = sorted(all_impl_services - declared_services)
    assert not missing_services, (
        f"{manifest_path}: [provides].services missing provided/registered services {missing_services}"
    )
    stale_services = sorted(declared_services - all_impl_services)
    assert not stale_services, (
        f"{manifest_path}: [provides].services lists unprovided services {stale_services}"
    )
    stale_contracts = sorted(set(contracts.keys()) - declared_services)
    assert not stale_contracts, (
        f"{manifest_path}: [provides].services missing contracted services {stale_contracts}"
    )

    missing_commands = sorted(literal_commands - declared_commands)
    assert not missing_commands, (
        f"{manifest_path}: [provides].commands missing registered commands {missing_commands}"
    )
    if not has_dynamic_commands:
        stale_commands = sorted(declared_commands - literal_commands)
        assert not stale_commands, (
            f"{manifest_path}: [provides].commands lists unregistered commands {stale_commands}"
        )
    elif declared_commands and not literal_commands:
        pass

    missing_tools = sorted(literal_tools - declared_tools)
    assert not missing_tools, (
        f"{manifest_path}: [provides].tools missing registered tools {missing_tools}"
    )
    if dynamic_tool_default is not None:
        assert dynamic_tool_default in declared_tools, (
            f"{manifest_path}: [provides].tools missing configured tool_name default {dynamic_tool_default!r}"
        )
    if declared_tools and not literal_tools and not has_dynamic_tools:
        raise AssertionError(
            f"{manifest_path}: [provides].tools declares {sorted(declared_tools)} without any tools:register() call"
        )
    if not has_dynamic_tools:
        stale_tools = sorted(declared_tools - literal_tools)
        assert not stale_tools, (
            f"{manifest_path}: [provides].tools lists unregistered tools {stale_tools}"
        )

    panels = (data.get("web") or {}).get("panels") or []
    for idx, panel in enumerate(panels):
        for ridx, req in enumerate(panel.get("requires_services") or []):
            svc = req.get("service")
            pctx = f"{manifest_path}: web.panels[{idx}].requires_services[{ridx}]"
            assert svc in declared_services, (
                f"{pctx}: service {svc!r} is missing from [provides].services"
            )
            if init_text:
                assert svc in contracts, (
                    f"{pctx}: service {svc!r} has no declared contract in init.lua"
                )
                contract_methods = contracts[svc]
                wanted = sorted(
                    set(req.get("methods") or []) | set(req.get("optional_methods") or [])
                )
                missing_methods = [m for m in wanted if m not in contract_methods]
                assert not missing_methods, (
                    f"{pctx}: methods {missing_methods} missing from init.lua contracts.{svc}.methods"
                )


def check_plugin_hooks(plugin_dir: pathlib.Path, data: dict) -> None:
    """Every static bus/policy event literal subscribed by a plugin must be listed in [provides].hooks."""
    lua_files = sorted(plugin_dir.rglob("*.lua"))
    if not lua_files:
        return
    declared = set((data.get("provides") or {}).get("hooks") or [])
    patterns = (
        re.compile(r"""(?:ctx|self\.ctx|s\.ctx):on\(\s*["']([^"']+)["']"""),
        re.compile(r"""policy:(?:voter|rewriter)\(\s*["']([^"']+)["']"""),
    )
    subscribed: set[str] = set()
    for path in lua_files:
        text = path.read_text(encoding="utf-8")
        for pat in patterns:
            subscribed.update(pat.findall(text))
    missing = sorted(subscribed - declared)
    assert not missing, (
        f"{plugin_dir / MANIFEST}: [provides].hooks missing subscribed events {missing}"
    )


def check_plugin_types_parity(plugin_dir: pathlib.Path, repo_root: pathlib.Path) -> None:
    """When a plugin provides both `plugins/<name>/types.lua` and `types/<mod>.lua`, keep them identical."""
    plugin_types = plugin_dir / "types.lua"
    if not plugin_types.is_file():
        return
    shared_types = repo_root / "types" / f"{plugin_dir.name.replace('-', '_')}.lua"
    assert shared_types.is_file(), (
        f"{plugin_types}: missing matching package type declaration {shared_types}"
    )
    assert plugin_types.read_text(encoding="utf-8") == shared_types.read_text(encoding="utf-8"), (
        f"{plugin_types}: drifted from {shared_types}; keep plugin and package types identical"
    )


def check_renames_table(path: pathlib.Path, active_plugins: set[str]) -> None:
    assert path.is_file(), f"{path}: missing plugins.toml"
    data = tomllib.loads(path.read_text(encoding="utf-8"))
    unknown = set(data.keys()) - {"renamed", "deprecated"}
    assert not unknown, f"{path}: unsupported plugins.toml sections {sorted(unknown)}"
    for section in ("renamed", "deprecated"):
        if section not in data:
            continue
        table = data[section]
        assert isinstance(table, dict), f"{path}: [{section}] must be a table"
        for old_name, target in table.items():
            assert isinstance(old_name, str) and old_name.strip(), (
                f"{path}: invalid key in [{section}]: {old_name!r}"
            )
            assert isinstance(target, str) and target.strip(), (
                f"{path}: invalid value for {old_name!r} in [{section}]"
            )
            assert old_name not in active_plugins, (
                f"{path}: [{section}] key {old_name!r} conflicts with active plugin"
            )
            if section == "renamed":
                assert target in active_plugins, (
                    f"{path}: [renamed] {old_name!r} points to unknown target plugin {target!r}"
                )


if __name__ == "__main__":
    main()
