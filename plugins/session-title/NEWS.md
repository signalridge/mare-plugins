# session-title news

## 1.2.0

- Align bundled plugin version to 1.2.0 (no plugin-specific changes).

## 1.1.4

- Bound oversized inputs by encoded byte budget via binary search instead of failing retitling (`#190`).

## 1.1.3

- Align bundled plugin version to 1.1.3 (no plugin-specific changes).

## 1.1.2

- Raise `requires` floor to `>=1.1.2` for Mare `v1.1.2` compatibility.

## 1.1.1

- Preserve U+200D ZWJ sequences during title normalization and raise `requires` to `>=1.1.1`.

## 1.1.0

- Error instead of falling back when an explicit model fails to resolve and align with Mare 1.1.0 contracts.

## 1.0.0

- Initial release of `session-title` with immediate prompt-excerpt fallback naming, optional background LLM titles, `/title`, and the `session_title` service.
