# tool-spill news

## 1.2.0

- Align bundled plugin version to 1.2.0 (no plugin-specific changes).

## 1.1.4

- Align bundled plugin version to 1.1.4 (no plugin-specific changes).

## 1.1.3

- Align bundled plugin version to 1.1.3 (no plugin-specific changes).

## 1.1.2

- Raise `requires` floor to `>=1.1.2` for Mare `v1.1.2` compatibility.

## 1.1.1

- Probe `storage.read` before skipping `storage.save` on spill-notice-shaped output, call `mare.text.retain` directly, sanitize spill errors, and require `mare >=1.1.1`.

## 1.1.0

- Align spill budget and schema helpers with Mare 1.1.0 plugin contracts and strict LuaLS type checks.

## 1.0.0

- Initial release of `tool-spill` with automatic oversized tool-output spilling, paginated `read_spill` recovery, and token-budget fallback via `mare.text.tokens`.
