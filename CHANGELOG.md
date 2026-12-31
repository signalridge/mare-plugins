# Changelog

All notable changes to mare-plugins will be documented in this file.

## [1.2.0](https://github.com/signalridge/mare-plugins/compare/v1.1.4...v1.2.0) (2026-12-30)


### Features

* **external-agents:** background runs and continuation of earlier sessions ([#235](https://github.com/signalridge/mare-plugins/issues/235)) ([27ace38](https://github.com/signalridge/mare-plugins/commit/27ace3875522e400998ec90a2308cc33b07586e9))
* **external-agents:** bridge Codex approvals and questions into mare ([#223](https://github.com/signalridge/mare-plugins/issues/223)) ([a84822b](https://github.com/signalridge/mare-plugins/commit/a84822b283610ad690cb2ce5a8f2654b66f9d129))
* **external-agents:** delegate a task to the local Codex CLI ([#219](https://github.com/signalridge/mare-plugins/issues/219)) ([437acd7](https://github.com/signalridge/mare-plugins/commit/437acd73b5dbd5ea070454d25f47e7b04118532f))
* **external-agents:** delegate tasks to Claude Code ([#229](https://github.com/signalridge/mare-plugins/issues/229)) ([e1c8f07](https://github.com/signalridge/mare-plugins/commit/e1c8f070db7a4424e3569a684802dc2510146152))
* **external-agents:** delegate to ACP agents and Gemini CLI ([#233](https://github.com/signalridge/mare-plugins/issues/233)) ([ea6c4dc](https://github.com/signalridge/mare-plugins/commit/ea6c4dcfe3d2daad7935cf52a05303a11ce864af))
* **external-agents:** show what Codex is doing and which agents are ready ([#221](https://github.com/signalridge/mare-plugins/issues/221)) ([3c656a7](https://github.com/signalridge/mare-plugins/commit/3c656a7b59659f89b321f2bf99679e80bf2864bf))
* **memory:** add agent-managed memory plugin ([#203](https://github.com/signalridge/mare-plugins/issues/203)) ([b17e1b0](https://github.com/signalridge/mare-plugins/commit/b17e1b0981d5366224a9003cd88420b08b2071fb))
* **otel:** add opt-in OTLP/HTTP JSON export of turns, tool calls and usage ([#204](https://github.com/signalridge/mare-plugins/issues/204)) ([838d291](https://github.com/signalridge/mare-plugins/commit/838d2915e954b7ffb082b3544593abba88b5c571))
* **provider-vertex:** add Google Vertex AI provider for Claude and Gemini ([#205](https://github.com/signalridge/mare-plugins/issues/205)) ([3ff97a7](https://github.com/signalridge/mare-plugins/commit/3ff97a7e943c0f520085c617e974c5fd0163dedd))
* **schedule:** keep /loop tasks when their session is resumed ([#217](https://github.com/signalridge/mare-plugins/issues/217)) ([4835fe0](https://github.com/signalridge/mare-plugins/commit/4835fe04b6b9fd09c7e0603219a10bc6c3dc677b))
* **usage-stats:** add /stats for cross-session usage and cost ([#201](https://github.com/signalridge/mare-plugins/issues/201)) ([94d5588](https://github.com/signalridge/mare-plugins/commit/94d5588711afa663d745a2defb23921f5f936277))
* **workflow:** add /workflow resume, pause and a run list ([#225](https://github.com/signalridge/mare-plugins/issues/225)) ([1a894c2](https://github.com/signalridge/mare-plugins/commit/1a894c26551212f33aaf61391d5cf82a2a92d2bc))
* **workflow:** resume earlier runs and keep their results ([#215](https://github.com/signalridge/mare-plugins/issues/215)) ([e13187b](https://github.com/signalridge/mare-plugins/commit/e13187bb869b03eebabf19b84838cc2ca9e9b285))
* **workflow:** save, list and run workflows by name ([#227](https://github.com/signalridge/mare-plugins/issues/227)) ([d8d2c83](https://github.com/signalridge/mare-plugins/commit/d8d2c83fa0f8a9a526595b14b8a03df97cf8bdcf))


### Bug Fixes

* goal, workflow, team, schedule and hooks defects; drop stale plugins.toml ([#211](https://github.com/signalridge/mare-plugins/issues/211)) ([0335eff](https://github.com/signalridge/mare-plugins/commit/0335effa536c4a9be93f2b6f214b71ea1ee8bd54))
* **goal,todo,plan-mode:** keep live state out of the system prompt and stop unattended goal resumes ([#213](https://github.com/signalridge/mare-plugins/issues/213)) ([a9e41ea](https://github.com/signalridge/mare-plugins/commit/a9e41ea45f5d91c2b802925b498169f0a93d7ee6))


### Dependencies

* **actions:** bump the actions group with 2 updates ([#198](https://github.com/signalridge/mare-plugins/issues/198)) ([f3e6d98](https://github.com/signalridge/mare-plugins/commit/f3e6d98b0d22213c26efd1658f91834088e5159c))

## [1.1.4](https://github.com/signalridge/mare-plugins/compare/v1.1.3...v1.1.4) (2026-12-20)


### Bug Fixes

* resolve audit issues [#185](https://github.com/signalridge/mare-plugins/issues/185)–[#193](https://github.com/signalridge/mare-plugins/issues/193) (plan gate, workflow approvals, toolbelt, hooks, mermaid, session-title, compat, schedule, polish) ([#194](https://github.com/signalridge/mare-plugins/issues/194)) ([c1b95ca](https://github.com/signalridge/mare-plugins/commit/c1b95ca5ad5801a8fba2920a8983857114d4b352))

## [1.1.3](https://github.com/signalridge/mare-plugins/compare/v1.1.2...v1.1.3) (2026-12-15)


### Bug Fixes

* **workflow,schedule:** bound append concat cost and coalesce delivery scans ([#182](https://github.com/signalridge/mare-plugins/issues/182)) ([1114b68](https://github.com/signalridge/mare-plugins/commit/1114b6800cd0cec46e547b2ce503764fde8e6813))

## [1.1.2](https://github.com/signalridge/mare-plugins/compare/v1.1.1...v1.1.2) (2026-12-15)


### Bug Fixes

* **todo:** render widget above-editor and expanded by default ([#176](https://github.com/signalridge/mare-plugins/issues/176)) ([85e415b](https://github.com/signalridge/mare-plugins/commit/85e415b28ff6b0e2130cf91d17e0242abdba9ec0))

## [1.1.1](https://github.com/signalridge/mare-plugins/compare/v1.1.0...v1.1.1) (2026-12-14)


### Bug Fixes

* harden workflow deferred tools, schedule ownership checks, hooks navigation trust, and terminal signal capture ([#96](https://github.com/signalridge/mare-plugins/issues/96)) ([da8ea0d](https://github.com/signalridge/mare-plugins/commit/da8ea0dca5519f50d214ec8a1c510875c9d137a9))
* **hooks,panel-sdk:** wire tool/before cancel token and sync panel-sdk host ([#164](https://github.com/signalridge/mare-plugins/issues/164)) ([383044e](https://github.com/signalridge/mare-plugins/commit/383044e4b3d91812418b1ba0cedcd3ef40a424bb))
* **panel-sdk,plugins,tests:** remove compat nonce, add panel-sdk SHA-256 lock, and apply post-review fixes ([#144](https://github.com/signalridge/mare-plugins/issues/144)) ([7d6b680](https://github.com/signalridge/mare-plugins/commit/7d6b6801e5fa99bce50245ca116e982b58d751d7))
* **panels,tests:** rebuild todo panel bundle and deflake mermaid_spec SIGTERM probe ([#165](https://github.com/signalridge/mare-plugins/issues/165)) ([db2ba88](https://github.com/signalridge/mare-plugins/commit/db2ba88fae7d7fa8fef41e68e0b40d2c4222f2e8))
* **plugins,panel-sdk:** replace workflow validator with mare.schema, unify v2 panel-sdk, and split oversized modules ([#142](https://github.com/signalridge/mare-plugins/issues/142)) ([9b46ae7](https://github.com/signalridge/mare-plugins/commit/9b46ae7b0f1536ac41c7197f95aa1f71983fa99a))
* **plugins,themes,docs:** resolve UI rendering, error sanitization, config validation, theme contrast, and doc issues ([#134](https://github.com/signalridge/mare-plugins/issues/134)) ([50be35e](https://github.com/signalridge/mare-plugins/commit/50be35ee416d5154d01e94e345912f6270b39e18)), closes [#101](https://github.com/signalridge/mare-plugins/issues/101) [#102](https://github.com/signalridge/mare-plugins/issues/102) [#104](https://github.com/signalridge/mare-plugins/issues/104) [#106](https://github.com/signalridge/mare-plugins/issues/106) [#107](https://github.com/signalridge/mare-plugins/issues/107) [#108](https://github.com/signalridge/mare-plugins/issues/108) [#109](https://github.com/signalridge/mare-plugins/issues/109) [#110](https://github.com/signalridge/mare-plugins/issues/110) [#111](https://github.com/signalridge/mare-plugins/issues/111) [#112](https://github.com/signalridge/mare-plugins/issues/112) [#113](https://github.com/signalridge/mare-plugins/issues/113) [#114](https://github.com/signalridge/mare-plugins/issues/114) [#118](https://github.com/signalridge/mare-plugins/issues/118) [#119](https://github.com/signalridge/mare-plugins/issues/119) [#122](https://github.com/signalridge/mare-plugins/issues/122) [#123](https://github.com/signalridge/mare-plugins/issues/123) [#125](https://github.com/signalridge/mare-plugins/issues/125) [#126](https://github.com/signalridge/mare-plugins/issues/126) [#128](https://github.com/signalridge/mare-plugins/issues/128)
* **plugins:** bump requires floor and fix tool-spill, mermaid, team, schedule, workflow, and e2e-web ([#162](https://github.com/signalridge/mare-plugins/issues/162)) ([ec1bacd](https://github.com/signalridge/mare-plugins/commit/ec1bacd6e385ea3ddf9693d2385afcbdfa3f3ae4))
* **plugins:** resolve workflow UI error display, hooks/title P0 bugs, and remove tuning/default duplication ([#141](https://github.com/signalridge/mare-plugins/issues/141)) ([bc28293](https://github.com/signalridge/mare-plugins/commit/bc282939aa0ef77b4fc280e80606c347a5c86ee3))
* **team,hooks,schedule:** emit command feedback and wrap schedule JSON errors ([#168](https://github.com/signalridge/mare-plugins/issues/168)) ([e6ce21a](https://github.com/signalridge/mare-plugins/commit/e6ce21ad67915a6ab96890d2648bbc1d6c70bd2c))
* **terminals,hooks:** fix background idle settlement, sequential op:read, plugin_root dedup, and JSON array rejection ([#163](https://github.com/signalridge/mare-plugins/issues/163)) ([7f4a6d1](https://github.com/signalridge/mare-plugins/commit/7f4a6d1b7b5e5045293b4fa3962cd8a5dc73ca62))
* **tests:** assert current command contracts in e2e drivers ([#148](https://github.com/signalridge/mare-plugins/issues/148)) ([ebe9b09](https://github.com/signalridge/mare-plugins/commit/ebe9b09d902afe8b95105f1a7d5dc630743b4ca8))
* **workflow,plugins:** harden subagent ceilings, session isolation, and contract alignment ([#95](https://github.com/signalridge/mare-plugins/issues/95)) ([c91bb48](https://github.com/signalridge/mare-plugins/commit/c91bb483138a8c24d23eb99baf3870d238cac21f))
* **workflow:** support agent() type option with read-only ceilings ([#93](https://github.com/signalridge/mare-plugins/issues/93)) ([147df8a](https://github.com/signalridge/mare-plugins/commit/147df8a339b323b6f2fdab85af8f18044d7e818c))


### Refactoring

* **ask_user_question:** move parameter length and item bounds into schema ([#143](https://github.com/signalridge/mare-plugins/issues/143)) ([6fae28e](https://github.com/signalridge/mare-plugins/commit/6fae28ed3b1b6f72c0832f269c0e4234eb13ce1f))


### Dependencies

* **actions:** bump googleapis/release-please-action from 5.0.0 to 5.0.2 in the actions group ([#172](https://github.com/signalridge/mare-plugins/issues/172)) ([dcf846e](https://github.com/signalridge/mare-plugins/commit/dcf846ecb2bab418442e6926fc8a0885c92cfacc))

## [1.1.0](https://github.com/signalridge/mare-plugins/compare/v1.0.0...v1.1.0) (2026-12-05)


### Features

* **web:** co-located official web panels and service projections (W3) ([#37](https://github.com/signalridge/mare-plugins/issues/37)) ([f43e1ff](https://github.com/signalridge/mare-plugins/commit/f43e1ff6e74c9a26b596f4d161cda4bfcb5cc7e7))


### Bug Fixes

* **ci:** support release-please CHANGELOG headings and add root 1.1.0 NEWS.md ([#92](https://github.com/signalridge/mare-plugins/issues/92)) ([62534b4](https://github.com/signalridge/mare-plugins/commit/62534b456218c3bdc60d7a0074f1dc71088752b8))
* **hooks,e2e:** declare task inject dependency and sync E2E drivers with core main ([#90](https://github.com/signalridge/mare-plugins/issues/90)) ([fd660a8](https://github.com/signalridge/mare-plugins/commit/fd660a8e7ecb98040db6f3395ed17a4498b60a7c))
* **hooks:** drain async hooks before cancelling and forward prompt provenance ([#24](https://github.com/signalridge/mare-plugins/issues/24)) ([5e5ed56](https://github.com/signalridge/mare-plugins/commit/5e5ed5676f4294122891a51294020d37fad87a9b)), closes [#12](https://github.com/signalridge/mare-plugins/issues/12) [#13](https://github.com/signalridge/mare-plugins/issues/13)
* **hooks:** fail closed on unsupported hook types and surface warnings in UI ([#7](https://github.com/signalridge/mare-plugins/issues/7)) ([363356d](https://github.com/signalridge/mare-plugins/commit/363356d2bea62ba712da82b318db79a4e7bc551a))
* **plan-mode,todo:** let plan-mode gate govern todo_write cleanly ([#6](https://github.com/signalridge/mare-plugins/issues/6)) ([b5ac37c](https://github.com/signalridge/mare-plugins/commit/b5ac37cac04d20d0a74aa1e3bef1434560df0b80))
* **plan-mode:** match options:get and option/changed contracts for workflow tool_name ([#34](https://github.com/signalridge/mare-plugins/issues/34)) ([e29e15a](https://github.com/signalridge/mare-plugins/commit/e29e15a4244731dd8a08e2afd4f3e8cbc517ffc7))
* **plugins,ci:** resolve workflow, team, hooks, mermaid, CI, and todo issues ([#52](https://github.com/signalridge/mare-plugins/issues/52)-[#57](https://github.com/signalridge/mare-plugins/issues/57)) ([#61](https://github.com/signalridge/mare-plugins/issues/61)) ([83e3efb](https://github.com/signalridge/mare-plugins/commit/83e3efbc71af596912e79795ae56617974cc7ed7))
* **plugins:** align workflow, hooks, terminals, toolbelt, and schema contracts ([#60](https://github.com/signalridge/mare-plugins/issues/60)) ([66879e7](https://github.com/signalridge/mare-plugins/commit/66879e7933d2a7242a5dcb7a7d3ed08c98a5f6a2))
* **plugins:** preserve durability across journal restore, hooks state, and cancellations ([#59](https://github.com/signalridge/mare-plugins/issues/59)) ([ea3164d](https://github.com/signalridge/mare-plugins/commit/ea3164df6f89401b9a9118092a01257a6a9dfead))
* **plugins:** resolve [#63](https://github.com/signalridge/mare-plugins/issues/63)-[#88](https://github.com/signalridge/mare-plugins/issues/88) across official plugins and web panels ([#89](https://github.com/signalridge/mare-plugins/issues/89)) ([d256ea4](https://github.com/signalridge/mare-plugins/commit/d256ea4cfa227b49d89c0c000683a4aef7d552cf))
* **plugins:** sync live config options and guard goal plan_mode teardown ([#30](https://github.com/signalridge/mare-plugins/issues/30)) ([b14a666](https://github.com/signalridge/mare-plugins/commit/b14a6662d15cc65d0557b477f6501961ffd21758))
* **schedule:** reject /loop fixed intervals &gt;= 7-day task lifetime ([#8](https://github.com/signalridge/mare-plugins/issues/8)) ([409af89](https://github.com/signalridge/mare-plugins/commit/409af8963be93ace8cdbb89989b0bd23d4a9b653))
* **session-search:** apply search_timeout_ms dynamically on each search ([#5](https://github.com/signalridge/mare-plugins/issues/5)) ([ce1b63f](https://github.com/signalridge/mare-plugins/commit/ce1b63f3156c82de102ec81085d6786f9ab7fdb7))
* **session-title:** error instead of falling back when explicit model fails to resolve ([#4](https://github.com/signalridge/mare-plugins/issues/4)) ([7bf9d09](https://github.com/signalridge/mare-plugins/commit/7bf9d09c3b654fa8453d63f25008a08ffc71091b))
* **team:** remove unsupported tool-schema bounds for lease_ms ([#62](https://github.com/signalridge/mare-plugins/issues/62)) ([d3fc31b](https://github.com/signalridge/mare-plugins/commit/d3fc31bb74020c25021c7f57ef16742ac76242cd))
* **terminals:** keep enable_run_in_background schema and reload metadata consistent ([#35](https://github.com/signalridge/mare-plugins/issues/35)) ([1af7825](https://github.com/signalridge/mare-plugins/commit/1af7825091edc50e7a399803e753eed07bd9401a))
* **terminals:** resolve command analysis shell and launch argv from target backend ([#31](https://github.com/signalridge/mare-plugins/issues/31)) ([b1a9190](https://github.com/signalridge/mare-plugins/commit/b1a919071359fcaeb6ba54be92155cdeb8e5f336))


### Dependencies

* **actions:** bump the actions group across 1 directory with 3 updates ([d6092b3](https://github.com/signalridge/mare-plugins/commit/d6092b3984bfdbdb5ba0d4ea11c7a238368d4587))

## 1.0.0 (2026-11-26)

### Features

* Initial public release (v1.0.0).
