# ask_user_question news

## 1.2.0

- Align bundled plugin version to 1.2.0 (no plugin-specific changes).

## 1.1.4

- Fix CJK wrapping, preserve selection on Esc in Other input, and persist drafts once per UI round (`#193`).

## 1.1.3

- Align bundled plugin version to 1.1.3 (no plugin-specific changes).

## 1.1.2

- Raise `requires` floor to `>=1.1.2` for Mare `v1.1.2` compatibility.

## 1.1.1

- Move parameter string length and array item count bounds into `mare.schema` and strip Lua file/line prefixes from validation errors.
- Hide checkboxes on single-select prompts, preserve compact `60x15` multi-select layout, support content-block `render` output, and require `mare >=1.1.1`.

## 1.1.0

- Focus the first unanswered question on the Review tab and align strict LuaLS annotations and helper cleanups.

## 1.0.0

- Initial release of `ask_user_question` with structured multi-choice prompts, recommendations, optional previews, free-text answers, and interactive UI availability checks.
