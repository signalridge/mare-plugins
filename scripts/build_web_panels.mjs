#!/usr/bin/env bun
import { createHash } from "node:crypto";
import {
  lstatSync,
  mkdirSync,
  readdirSync,
  readFileSync,
  rmSync,
  writeFileSync,
} from "node:fs";
import { join, resolve } from "node:path";

const REPO_ROOT = resolve(import.meta.dir, "..");
const DIST_DIGEST_PREFIX = Buffer.from("mare-dist-v1\0", "utf8");
const SHA256_RE = /^sha256:([0-9a-f]{64})$/;

const PANELS = [
  { plugin: "todo", title: "Todos" },
  { plugin: "workflow", title: "Workflows" },
  { plugin: "terminals", title: "Terminals" },
  { plugin: "team", title: "Team Board" },
  { plugin: "schedule", title: "Schedule" },
];

export function compareUtf8Bytes(a, b) {
  const minLen = Math.min(a.length, b.length);
  for (let i = 0; i < minLen; i++) {
    const diff = a[i] - b[i];
    if (diff !== 0) return diff;
  }
  return a.length - b.length;
}

export function normalizeRelativePath(rawPath) {
  if (typeof rawPath !== "string" || rawPath.length === 0 || rawPath.length > 512) {
    throw new Error(`Invalid relative path length: ${rawPath}`);
  }
  if (rawPath !== rawPath.trim()) {
    throw new Error(`Relative path must not have surrounding whitespace: ${rawPath}`);
  }
  for (let i = 0; i < rawPath.length; i++) {
    const c = rawPath.charCodeAt(i);
    if (c < 0x20 || c === 0x7f || (c >= 0x80 && c <= 0x9f)) {
      throw new Error(`Relative path contains control character: ${rawPath}`);
    }
  }
  if (/[\\?#%:]/.test(rawPath)) {
    throw new Error(`Relative path contains forbidden character: ${rawPath}`);
  }
  if (rawPath.startsWith("/") || rawPath.endsWith("/")) {
    throw new Error(`Relative path must not start or end with '/': ${rawPath}`);
  }
  for (const seg of rawPath.split("/")) {
    if (!seg || seg === "." || seg === "..") {
      throw new Error(`Invalid relative path segment '${seg}' in: ${rawPath}`);
    }
  }
  return rawPath;
}

export function computeDistDigestV1(files) {
  const prepared = files.map((entry) => {
    const path = normalizeRelativePath(entry.path);
    const match = SHA256_RE.exec(entry.sha256);
    if (!match?.[1]) {
      throw new Error(`Invalid sha256 digest for '${path}': ${entry.sha256}`);
    }
    return {
      path,
      pathBytes: Buffer.from(path, "utf8"),
      size: entry.size,
      rawSha256: Buffer.from(match[1], "hex"),
    };
  });

  prepared.sort((a, b) => compareUtf8Bytes(a.pathBytes, b.pathBytes));

  const seenExact = new Set();
  const seenFolded = new Set();
  for (const item of prepared) {
    if (seenExact.has(item.path)) {
      throw new Error(`Duplicate path: ${item.path}`);
    }
    seenExact.add(item.path);
    const folded = item.path.toLowerCase();
    if (seenFolded.has(folded)) {
      throw new Error(`Case-collision detected: ${item.path}`);
    }
    seenFolded.add(folded);
  }

  const hasher = createHash("sha256");
  hasher.update(DIST_DIGEST_PREFIX);
  const lenBuf = Buffer.allocUnsafe(4);
  const sizeBuf = Buffer.allocUnsafe(8);
  for (const item of prepared) {
    lenBuf.writeUInt32BE(item.pathBytes.byteLength, 0);
    sizeBuf.writeBigUInt64BE(BigInt(item.size), 0);
    hasher.update(lenBuf);
    hasher.update(item.pathBytes);
    hasher.update(sizeBuf);
    hasher.update(item.rawSha256);
  }
  return `sha256:${hasher.digest("hex")}`;
}

export function scanDistFiles(distDir) {
  const entries = [];
  const seenFolded = new Set();

  const walk = (dir, prefix) => {
    const dirents = readdirSync(dir, { withFileTypes: true });
    for (const d of dirents) {
      const rel = prefix ? `${prefix}/${d.name}` : d.name;
      normalizeRelativePath(rel);
      const abs = join(dir, d.name);
      const st = lstatSync(abs);
      if (st.isSymbolicLink()) {
        throw new Error(`Symlink forbidden in dist: ${rel}`);
      }
      const folded = rel.toLowerCase();
      if (seenFolded.has(folded)) {
        throw new Error(`Path case-collision in dist: ${rel}`);
      }
      seenFolded.add(folded);
      if (st.isDirectory()) {
        walk(abs, rel);
        continue;
      }
      if (!st.isFile()) {
        throw new Error(`Non-regular file forbidden in dist: ${rel}`);
      }
      const buf = readFileSync(abs);
      entries.push({
        path: rel,
        size: buf.byteLength,
        sha256: `sha256:${createHash("sha256").update(buf).digest("hex")}`,
      });
    }
  };

  walk(distDir, "");
  entries.sort((a, b) =>
    compareUtf8Bytes(Buffer.from(a.path, "utf8"), Buffer.from(b.path, "utf8")),
  );
  return entries;
}

function escapeHtmlTitle(text) {
  return text.replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;");
}

function renderPanelHtml(title, compiledJs) {
  const safeJs = compiledJs.replace(/<\/script>/gi, "<\\/script>");
  return `<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8" />
<meta name="viewport" content="width=device-width, initial-scale=1" />
<title>Mare Panel — ${escapeHtmlTitle(title)}</title>
</head>
<body>
<div id="app"></div>
<script>${safeJs}</script>
</body>
</html>
`;
}

async function buildPanel({ plugin, title }) {
  const pluginDir = join(REPO_ROOT, "plugins", plugin);
  const entryTs = join(pluginDir, "web", "panel.ts");
  const distDir = join(pluginDir, "dist");
  const manifestPath = join(pluginDir, "web-build.json");

  const result = await Bun.build({
    entrypoints: [entryTs],
    format: "iife",
    target: "browser",
    minify: true,
    sourcemap: "none",
  });
  if (!result.success) {
    const msgs = result.logs.map((l) => l.message).join("\n");
    throw new Error(`Failed building ${plugin} panel:\n${msgs}`);
  }
  const output = result.outputs[0];
  if (!output) {
    throw new Error(`No JS output produced for ${plugin}`);
  }
  const jsText = await output.text();
  if (/\/(?:mnt|home|Users)\/[^/\s"']+\//.test(jsText)) {
    throw new Error(`Forbidden local path found in built bundle for ${plugin}`);
  }

  rmSync(distDir, { recursive: true, force: true });
  mkdirSync(distDir, { recursive: true });
  const html = renderPanelHtml(title, jsText);
  writeFileSync(join(distDir, "index.html"), html, "utf8");

  const files = scanDistFiles(distDir);
  const dist_digest = computeDistDigestV1(files);
  const manifest = {
    schema_version: 1,
    plugin,
    dist_digest,
    files,
  };
  writeFileSync(manifestPath, JSON.stringify(manifest, null, 2) + "\n", "utf8");
  return manifest;
}

function verifyPanel({ plugin }) {
  const pluginDir = join(REPO_ROOT, "plugins", plugin);
  const distDir = join(pluginDir, "dist");
  const manifestPath = join(pluginDir, "web-build.json");
  const manifest = JSON.parse(readFileSync(manifestPath, "utf8"));
  if (manifest.schema_version !== 1 || manifest.plugin !== plugin) {
    throw new Error(`${plugin}: invalid web-build.json header`);
  }
  const diskFiles = scanDistFiles(distDir);
  const computed = computeDistDigestV1(diskFiles);
  if (JSON.stringify(diskFiles) !== JSON.stringify(manifest.files)) {
    throw new Error(`${plugin}: web-build.json files do not match dist/`);
  }
  if (computed !== manifest.dist_digest) {
    throw new Error(
      `${plugin}: dist_digest mismatch (${manifest.dist_digest} != ${computed})`,
    );
  }
  return manifest;
}

function runSelfTest() {
  // Golden vectors matching crates/mare-host/src/web_assets.rs
  const emptyDigest = computeDistDigestV1([]);
  const wantEmpty =
    "sha256:9eb52ef1e7aaac977683e269968ced9ab06c4486c1d454d8ca14a3c368bc8f4a";
  if (emptyDigest !== wantEmpty) {
    throw new Error(`Empty golden mismatch: ${emptyDigest} != ${wantEmpty}`);
  }

  const sha = (s) => `sha256:${createHash("sha256").update(s, "utf8").digest("hex")}`;
  const multiFiles = [
    { path: "utf8/\u{1f600}.txt", size: 9, sha256: sha("grinning\n") },
    { path: "utf8/\u{ff01}.txt", size: 15, sha256: sha("fullwidth-bang\n") },
    { path: "index.html", size: 14, sha256: sha("<h1>mare</h1>\n") },
    { path: "empty.bin", size: 0, sha256: sha("") },
    { path: "assets/app.js", size: 16, sha256: sha("console.log(1);\n") },
  ];
  const multiDigest = computeDistDigestV1(multiFiles);
  const wantMulti =
    "sha256:6b1fe741e02f6b435d4fa40b584a29dd84519da48e69a5eb547bde156532d0ad";
  if (multiDigest !== wantMulti) {
    throw new Error(`Multi-file golden mismatch: ${multiDigest} != ${wantMulti}`);
  }
  console.log("web_build self-test passed (golden vectors matched)");
}

const args = new Set(process.argv.slice(2));
if (args.has("--self-test")) {
  runSelfTest();
} else if (args.has("--verify")) {
  runSelfTest();
  for (const p of PANELS) {
    const m = verifyPanel(p);
    console.log(`verified ${p.plugin}: ${m.dist_digest} (${m.files.length} file(s))`);
  }
} else {
  runSelfTest();
  for (const p of PANELS) {
    const m = await buildPanel(p);
    console.log(`built ${p.plugin}: ${m.dist_digest} (${m.files.length} file(s))`);
  }
}
