# mermaid news

## 1.2.0

- Align bundled plugin version to 1.2.0 (no plugin-specific changes).

## 1.1.4

- Use zero-argument `invalidate_presentations()`, restore 200-row modal zoom default, slice summaries UTF-8 safely, keep streaming previews ephemeral, and deduplicate concurrent preview promotion (`#189`).

## 1.1.3

- Align bundled plugin version to 1.1.3 (no plugin-specific changes).

## 1.1.2

- Raise `requires` floor to `>=1.1.2` for Mare `v1.1.2` compatibility.

## 1.1.1

- Preserve committed PNG spills after cancellation post-`add_record`, refine SIGTERM process cleanup in tests, and raise `requires` to `>=1.1.1`.

## 1.1.0

- Isolate diagram presenter registration in child fibers with coalesced reloads and updated plugin contract alignment.

## 1.0.0

- Initial release of `mermaid` with automatic Markdown diagram rendering, the `mermaid` tool, interactive Mermaid Viewer, and `/mermaid`.
