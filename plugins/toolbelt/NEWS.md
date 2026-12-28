# toolbelt news

## 1.2.0

- Align bundled plugin version to 1.2.0 (no plugin-specific changes).

## 1.1.4

- Retain valid matches on `rg` exit 2 with a byte-capped stderr warning and make `content`/`count` pagination deterministic even when captures truncate (`#187`).

## 1.1.3

- Align bundled plugin version to 1.1.3 (no plugin-specific changes).

## 1.1.2

- Raise `requires` floor to `>=1.1.2` for Mare `v1.1.2` compatibility.

## 1.1.1

- Align module structure with Mare 1.1.1 contracts and raise `requires` to `>=1.1.1`.

## 1.1.0

- Make path normalization platform-aware (preserving POSIX backslashes and Windows UNC roots) and align schema contracts.

## 1.0.0

- Initial release of `toolbelt` with read-only `grep`, `find`, `code_search`, and `doc_search` wrappers for installed `rg`, `fd`, `ast-grep`, and `rga` binaries.
