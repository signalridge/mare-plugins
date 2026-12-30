import { describe, expect, test } from "bun:test";
import { existsSync, readFileSync, readdirSync } from "node:fs";
import { join, resolve } from "node:path";
import {
  MARE_PANEL_PROTOCOL,
  MARE_PANEL_VERSION,
  buildPanelEntryUrl,
  createPanelHostBridge,
  formatRelativeTimeMs,
  mountMarePanel,
  mountPanel,
  type MarePanelContext,
  type PanelMountFn,
} from "@mare-web/panel-sdk";
import { mountSchedulePanel } from "../plugins/schedule/web/panel";
import { mountTeamPanel } from "../plugins/team/web/panel";
import { mountTerminalsPanel } from "../plugins/terminals/web/panel";
import { mountTodoPanel } from "../plugins/todo/web/panel";
import { mountWorkflowPanel } from "../plugins/workflow/web/panel";

const REPO_ROOT = resolve(import.meta.dir, "..");
const PANEL_PLUGINS = ["todo", "workflow", "terminals", "team", "schedule"];

describe("@mare-web/panel-sdk and official web panels", () => {
  test("mountPanel completes mare.panel/1 handshake, theme updates, RPC calls, and clean dispose", async () => {
    const entryUrl = buildPanelEntryUrl(
      "https://localhost:4321/plugins/todo/index.html",
      "https://localhost:4321",
    );
    const hash = new URL(entryUrl).hash;

    const fakeLocation = {
      hash,
      pathname: "/plugins/todo/index.html",
      search: "",
    };
    let replacedUrl: string | null = null;
    const fakeHistory = {
      replaceState(_data: unknown, _unused: string, url: string) {
        replacedUrl = url;
        fakeLocation.hash = "";
      },
    };

    let receivedPort: MessagePort | null = null;
    let helloOrigin = "";
    const fakeParentWindow = {
      postMessage(msg: unknown, targetOrigin: string, transfer?: Transferable[]) {
        helloOrigin = targetOrigin;
        expect((msg as { type: string }).type).toBe("HELLO");
        receivedPort = (transfer?.[0] as MessagePort) ?? null;
      },
    };

    const fakeWindow = {
      location: fakeLocation,
      history: fakeHistory,
      parent: fakeParentWindow,
      MessageChannel,
    } as unknown as Window;

    let cleanedUp = false;
    let observedThemeRev = 0;
    let abortedOnDispose = false;

    const mountPromise = mountPanel(
      async (ctx) => {
        expect(ctx.binding.plugin).toBe("todo");
        expect(ctx.binding.panel_id).toBe("checklist");
        expect(ctx.methods).toEqual(["todo.snapshot"]);
        observedThemeRev = ctx.theme?.revision ?? 0;
        ctx.onThemeChange((next) => {
          observedThemeRev = next.revision;
        });
        ctx.signal.addEventListener("abort", () => {
          abortedOnDispose = true;
        });

        const snap = await ctx.call<{ todos: unknown[] }>("todo.snapshot", {});
        expect(snap.todos).toEqual([]);

        return () => {
          cleanedUp = true;
        };
      },
      { windowObj: fakeWindow, parentWindow: fakeParentWindow },
    );

    // Wait a tick for HELLO to post
    await new Promise((r) => setTimeout(r, 10));
    expect(helloOrigin).toBe("https://localhost:4321");
    expect(replacedUrl).toBe("/plugins/todo/index.html");
    expect(fakeLocation.hash).toBe("");
    expect(receivedPort).not.toBeNull();

    const hostMessages: Array<{ type: string; id?: string; method?: string }> = [];
    let disposedAck = false;
    const port = receivedPort!;
    port.onmessage = (ev: MessageEvent) => {
      const msg = ev.data as { type: string; id?: string; method?: string };
      hostMessages.push(msg);
      if (msg.type === "CALL" && msg.method === "todo.snapshot") {
        port.postMessage({
          protocol: MARE_PANEL_PROTOCOL,
          v: MARE_PANEL_VERSION,
          type: "RESULT",
          id: msg.id,
          result: { todos: [], explanation: null },
        });
      } else if (msg.type === "DISPOSED") {
        disposedAck = true;
      }
    };
    port.start();

    port.postMessage({
      protocol: MARE_PANEL_PROTOCOL,
      v: MARE_PANEL_VERSION,
      type: "INIT",
      binding: {
        scope: "session",
        plugin: "todo",
        panel_id: "checklist",
        instance_id: "inst-1",
        mount_generation: "gen-1",
        session_id: "sess-1",
        session_epoch: "epoch-1",
      },
      methods: ["todo.snapshot"],
      theme: {
        active: "obsidian",
        appearance: "dark",
        revision: 1,
        styles: { MareAccent: { fg: "#38bdf8" } },
        icons: {},
      },
    });

    const mounted = await mountPromise;
    await new Promise((r) => setTimeout(r, 10));
    expect(observedThemeRev).toBe(1);
    expect(hostMessages.some((m) => m.type === "READY")).toBe(true);

    port.postMessage({
      protocol: MARE_PANEL_PROTOCOL,
      v: MARE_PANEL_VERSION,
      type: "THEME",
      theme: {
        active: "paper",
        appearance: "light",
        revision: 2,
        styles: { MareAccent: { fg: "#0284c7" } },
        icons: {},
      },
    });
    await new Promise((r) => setTimeout(r, 10));
    expect(observedThemeRev).toBe(2);

    port.postMessage({
      protocol: MARE_PANEL_PROTOCOL,
      v: MARE_PANEL_VERSION,
      type: "DISPOSE",
      reason: "test_unmount",
    });
    await new Promise((r) => setTimeout(r, 10));
    expect(abortedOnDispose).toBe(true);
    expect(cleanedUp).toBe(true);
    expect(disposedAck).toBe(true);
    mounted.dispose();
  });

  test("all 5 official plugin dist/ bundles and web-build.json contain zero local workspace paths", () => {
    for (const plugin of PANEL_PLUGINS) {
      const pluginDir = join(REPO_ROOT, "plugins", plugin);
      const htmlPath = join(pluginDir, "dist", "index.html");
      const bmPath = join(pluginDir, "web-build.json");
      const tomlPath = join(pluginDir, "mare-plugin.toml");

      expect(existsSync(htmlPath)).toBe(true);
      expect(existsSync(bmPath)).toBe(true);
      expect(existsSync(tomlPath)).toBe(true);

      for (const file of [htmlPath, bmPath, tomlPath]) {
        const text = readFileSync(file, "utf8");
        expect(text).not.toMatch(/\/(?:mnt|home|Users)\/[^/\s"']+\//);
      }

      const bm = JSON.parse(readFileSync(bmPath, "utf8")) as {
        schema_version: number;
        plugin: string;
        dist_digest: string;
        files: Array<{ path: string; size: number; sha256: string }>;
      };
      expect(bm.schema_version).toBe(1);
      expect(bm.plugin).toBe(plugin);
      expect(bm.dist_digest).toMatch(/^sha256:[0-9a-f]{64}$/);
      expect(bm.files.some((f) => f.path === "index.html")).toBe(true);

      const tomlText = readFileSync(tomlPath, "utf8");
      const iconMatch = /\[\[web\.panels\]\][\s\S]*?icon\s*=\s*"([^"]+)"/.exec(tomlText);
      expect(iconMatch?.[1]).toBeDefined();
      expect(["chart", "activity", "terminal", "layers", "list", "shield", "blocks", "cpu", "globe"]).toContain(
        iconMatch![1]!,
      );
    }

    const rootPkg = readFileSync(join(REPO_ROOT, "package.json"), "utf8");
    expect(rootPkg).not.toMatch(/\/(?:mnt|home|Users)\/[^/\s"']+\//);
    expect(readdirSync(join(REPO_ROOT, "packages/panel-sdk/src")).length).toBeGreaterThanOrEqual(5);
  });

  test("terminals panel skips terminals.inspect for retired sessions and avoids error banners", async () => {
    const dom = installMockDom();
    const calls: string[] = [];
    const controller = new AbortController();
    const mockCtx: MarePanelContext = {
      binding: {
        scope: "session",
        plugin: "terminals",
        panel_id: "sessions",
        instance_id: "inst-term",
        mount_generation: "gen-1",
      },
      methods: ["terminals.snapshot", "terminals.inspect", "terminals.signal"],
      theme: null,
      signal: controller.signal,
      async call<T>(method: string): Promise<T> {
        calls.push(method);
        if (method === "terminals.inspect") {
          throw new Error("terminals.unknown_terminal: should not inspect retired session");
        }
        return {
          backends: ["bash"],
          max_sessions: 4,
          sessions: [
            {
              session_id: "term-retired-1",
              name: "stale-job",
              type: "bash",
              status: "closing",
              stop_unconfirmed: true,
              retired: true,
              cleanup_error: "kill timed out",
              screen: "last screen output",
            },
          ],
        } as T;
      },
      onThemeChange() {
        return () => {};
      },
      releaseFocus() {},
    };

    try {
      const cleanup = await mountTerminalsPanel(mockCtx);
      try {
        await new Promise((r) => setTimeout(r, 20));
        expect(calls).toEqual(["terminals.snapshot"]);
        const all = dom.walkNodes();
        expect(
          all.some((n) => n.className.includes("error-banner") && n.textContent.includes("unknown_terminal")),
        ).toBe(false);
        expect(all.some((n) => n.tagName === "button" && n.textContent.includes("Inspect"))).toBe(false);
        expect(all.some((n) => n.tagName === "pre" && n.textContent === "last screen output")).toBe(true);
      } finally {
        controller.abort();
        cleanup();
      }
    } finally {
      dom.restore();
    }
  });

  test("all 5 panels complete READY handshake before sending any RPC CALL", async () => {
    const cases: Array<{
      plugin: string;
      panelId: string;
      methods: string[];
      expectedMethod: string;
      mountFn: PanelMountFn;
      payload: unknown;
    }> = [
      {
        plugin: "todo",
        panelId: "checklist",
        methods: ["todo.snapshot"],
        expectedMethod: "todo.snapshot",
        mountFn: mountTodoPanel,
        payload: { todos: [{ content: "ship it", status: "in_progress" }], explanation: null },
      },
      {
        plugin: "workflow",
        panelId: "runs",
        methods: ["workflows.snapshot", "workflows.inspect"],
        expectedMethod: "workflows.snapshot",
        mountFn: mountWorkflowPanel,
        payload: {
          enabled: true,
          tool_name: "workflow",
          counts: { total: 0, running: 0, completed: 0, failed: 0, cancelled: 0, interrupted: 0 },
          runs: [],
        },
      },
      {
        plugin: "terminals",
        panelId: "sessions",
        methods: ["terminals.snapshot", "terminals.inspect", "terminals.signal"],
        expectedMethod: "terminals.snapshot",
        mountFn: mountTerminalsPanel,
        payload: { sessions: [], backends: ["bash"], max_sessions: 4 },
      },
      {
        plugin: "team",
        panelId: "board",
        methods: ["team.snapshot", "team.release_lease"],
        expectedMethod: "team.snapshot",
        mountFn: mountTeamPanel,
        payload: {
          tasks: [],
          counts: { total: 0, pending: 0, ready: 0, blocked: 0, in_progress: 0, completed: 0, cancelled: 0 },
          members: [],
          now_ms: 1000,
        },
      },
      {
        plugin: "schedule",
        panelId: "overview",
        methods: ["schedule.snapshot", "schedule.history", "schedule.control", "schedule.toggle_durable"],
        expectedMethod: "schedule.snapshot",
        mountFn: mountSchedulePanel,
        payload: { loop_tasks: [], durable: { items: [], total: 0 }, limits: {}, now_ms: 1000 },
      },
    ];

    for (const c of cases) {
      const dom = installMockDom();
      const entryUrl = buildPanelEntryUrl(
        `https://localhost:4321/plugins/${c.plugin}/index.html`,
        "https://localhost:4321",
      );
      const fakeLocation = { hash: new URL(entryUrl).hash, pathname: `/plugins/${c.plugin}/index.html`, search: "" };
      let receivedPort: MessagePort | null = null;
      const fakeParentWindow = {
        postMessage(_msg: unknown, _origin: string, transfer?: Transferable[]) {
          receivedPort = (transfer?.[0] as MessagePort) ?? null;
        },
      };
      const fakeWindow = {
        location: fakeLocation,
        history: { replaceState() {} },
        parent: fakeParentWindow,
        MessageChannel,
      } as unknown as Window;

      try {
        const events: string[] = [];
        let readySeen = false;
        const mountPromise = mountPanel(c.mountFn, { windowObj: fakeWindow, parentWindow: fakeParentWindow });
        await new Promise((r) => setTimeout(r, 10));
        expect(receivedPort).not.toBeNull();
        const port = receivedPort!;
        port.onmessage = (ev: MessageEvent) => {
          const msg = ev.data as { type: string; id?: string; method?: string };
          if (msg.type === "READY") {
            readySeen = true;
            events.push("READY");
          } else if (msg.type === "CALL") {
            events.push(`CALL:${msg.method}`);
            if (!readySeen) {
              port.postMessage({
                protocol: MARE_PANEL_PROTOCOL,
                v: MARE_PANEL_VERSION,
                type: "ERROR",
                id: msg.id,
                error: { code: "not_ready", message: "Panel called RPC before READY" },
              });
              return;
            }
            port.postMessage({
              protocol: MARE_PANEL_PROTOCOL,
              v: MARE_PANEL_VERSION,
              type: "RESULT",
              id: msg.id,
              result: c.payload,
            });
          }
        };
        port.start();
        port.postMessage({
          protocol: MARE_PANEL_PROTOCOL,
          v: MARE_PANEL_VERSION,
          type: "INIT",
          binding: {
            scope: "session",
            plugin: c.plugin,
            panel_id: c.panelId,
            instance_id: `inst-${c.plugin}`,
            mount_generation: "gen-1",
            session_id: "sess-1",
            session_epoch: "epoch-1",
          },
          methods: c.methods,
          theme: null,
        });

        const mounted = await mountPromise;
        await new Promise((r) => setTimeout(r, 25));
        expect(events[0]).toBe("READY");
        expect(events).toContain(`CALL:${c.expectedMethod}`);
        expect(dom.walkNodes().some((n) => n.className.includes("error-banner"))).toBe(false);
        mounted.dispose();
      } finally {
        dom.restore();
      }
    }
  });

  test("schedule panel discards stale schedule.history responses when switching rows", async () => {
    const dom = installMockDom();
    const controller = new AbortController();
    let resolveSlowHistory: ((val: unknown) => void) | null = null;

    const mockCtx: MarePanelContext = {
      binding: {
        scope: "session",
        plugin: "schedule",
        panel_id: "overview",
        instance_id: "inst-sched",
        mount_generation: "gen-1",
      },
      methods: ["schedule.snapshot", "schedule.history", "schedule.toggle_durable", "schedule.control"],
      theme: null,
      signal: controller.signal,
      call<T>(method: string, params?: unknown): Promise<T> {
        if (method === "schedule.snapshot") {
          return Promise.resolve({
            loop_tasks: [],
            limits: {},
            now_ms: 1000,
            durable: {
              total: 2,
              items: [
                {
                  revision: 1,
                  status: "active",
                  updated_at: "2026-12-01T00:00:00Z",
                  record: { id: "dur-a", title: "Task A", prompt: "A", kind: "every", scheduled_at: "2026-12-01T00:00:00Z" },
                },
                {
                  revision: 1,
                  status: "active",
                  updated_at: "2026-12-01T00:00:00Z",
                  record: { id: "dur-b", title: "Task B", prompt: "B", kind: "every", scheduled_at: "2026-12-01T00:00:00Z" },
                },
              ],
            },
          } as T);
        }
        const id = (params as { request: { id: string } }).request.id;
        if (id === "dur-a") {
          return new Promise<T>((resolve) => {
            resolveSlowHistory = resolve as (val: unknown) => void;
          });
        }
        return Promise.resolve({
          records: [{ delivered_at: "2026-12-01T02:00:00Z", input_id: "rec-b", target_session_id: "s-b" }],
        } as T);
      },
      onThemeChange() {
        return () => {};
      },
      releaseFocus() {},
    };

    try {
      const cleanup = await mountSchedulePanel(mockCtx);
      try {
        await new Promise((r) => setTimeout(r, 20));
        const histButtons = dom.walkNodes().filter((n) => n.tagName === "button" && n.textContent === "History");
        expect(histButtons.length).toBe(2);

        // Click Task A (slow), immediately switch to Task B (fast), then resolve Task A late.
        histButtons[0]!.click();
        await Promise.resolve();
        const histButtons2 = dom.walkNodes().filter((n) => n.tagName === "button" && n.textContent === "History");
        histButtons2[0]!.click();
        await new Promise((r) => setTimeout(r, 15));

        expect(resolveSlowHistory).not.toBeNull();
        resolveSlowHistory!({
          records: [{ delivered_at: "2026-12-01T01:00:00Z", input_id: "stale-rec-a", target_session_id: "s-a" }],
        });
        await new Promise((r) => setTimeout(r, 15));

        const codeBoxes = dom.walkNodes().filter((n) => n.className.includes("code-box"));
        const combined = codeBoxes.map((n) => dom.textOf(n)).join("\n");
        expect(combined).toContain("rec-b");
        expect(combined).not.toContain("stale-rec-a");
      } finally {
        controller.abort();
        cleanup();
      }
    } finally {
      dom.restore();
    }
  });

  test("team panel preserves actionError across successful background refresh until dismissed", async () => {
    const dom = installMockDom();
    const controller = new AbortController();
    const mockCtx: MarePanelContext = {
      binding: {
        scope: "session",
        plugin: "team",
        panel_id: "board",
        instance_id: "inst-team",
        mount_generation: "gen-1",
      },
      methods: ["team.snapshot", "team.release_lease"],
      theme: null,
      signal: controller.signal,
      async call<T>(method: string): Promise<T> {
        if (method === "team.release_lease") {
          throw new Error("team.conflict: stale revision");
        }
        return {
          now_ms: 1000,
          members: [],
          counts: { total: 1, pending: 0, ready: 0, blocked: 0, in_progress: 1, completed: 0, cancelled: 0 },
          tasks: [
            {
              id: "T-1",
              seq: 1,
              title: "Active Task",
              status: "in_progress",
              priority: "medium",
              ready: false,
              blocked: false,
              blocked_by: [],
              blocks: [],
              unresolved_blockers: [],
              owner: "worker-1",
              lease_active: true,
              lease_stale: false,
              revision: 1,
              notes: [],
            },
          ],
        } as T;
      },
      onThemeChange() {
        return () => {};
      },
      releaseFocus() {},
    };

    try {
      const cleanup = await mountTeamPanel(mockCtx);
      try {
        await new Promise((r) => setTimeout(r, 20));
        const releaseBtn = dom.walkNodes().find((n) => n.tagName === "button" && n.textContent === "Release lease");
        expect(releaseBtn).toBeDefined();
        releaseBtn!.click();
        await new Promise((r) => setTimeout(r, 20));

        // Even though releaseLease's finally -> refresh() succeeded, actionError banner must stay visible!
        expect(
          dom.walkNodes().some((n) => n.className.includes("error-banner") && dom.textOf(n).includes("team.conflict")),
        ).toBe(true);

        const dismissBtn = dom.walkNodes().find((n) => n.tagName === "button" && n.textContent === "Dismiss");
        expect(dismissBtn).toBeDefined();
        dismissBtn!.click();
        expect(dom.walkNodes().some((n) => n.className.includes("error-banner"))).toBe(false);
      } finally {
        controller.abort();
        cleanup();
      }
    } finally {
      dom.restore();
    }
  });

  test("panel-sdk completes HELLO without nonce and settles large RESULT and ERROR frames cleanly", async () => {
    const entryUrl = buildPanelEntryUrl(
      "https://localhost:4321/plugins/todo/index.html",
      "https://localhost:4321",
    );
    const fakeLocation = {
      hash: new URL(entryUrl).hash,
      pathname: "/plugins/todo/index.html",
      search: "",
    };
    let receivedPort: MessagePort | null = null;
    let helloMessage: Record<string, unknown> | null = null;
    const fakeParentWindow = {
      postMessage(msg: unknown, _targetOrigin: string, transfer?: Transferable[]) {
        helloMessage = msg as Record<string, unknown>;
        receivedPort = (transfer?.[0] as MessagePort) ?? null;
      },
    };
    const fakeWindow = {
      location: fakeLocation,
      history: { replaceState() {} },
      parent: fakeParentWindow,
      MessageChannel,
    } as unknown as Window;

    let capturedCtx: MarePanelContext | null = null;
    const mountPromise = mountMarePanel(
      async (ctx) => {
        capturedCtx = ctx;
      },
      { windowObj: fakeWindow, parentWindow: fakeParentWindow },
    );

    await new Promise((r) => setTimeout(r, 10));
    expect(helloMessage?.["type"]).toBe("HELLO");
    expect(helloMessage?.["nonce"]).toBeUndefined();
    const port = receivedPort!;
    port.onmessage = (ev: MessageEvent) => {
      const msg = ev.data as { type: string; id?: string; method?: string };
      if (msg.type === "CALL" && msg.method === "todo.snapshot") {
        if (msg.id?.endsWith(":1")) {
          port.postMessage({
            protocol: MARE_PANEL_PROTOCOL,
            v: MARE_PANEL_VERSION,
            type: "RESULT",
            id: msg.id,
            result: { blob: "x".repeat(1024 * 1024 + 512) },
          });
        } else if (msg.id?.endsWith(":2")) {
          port.postMessage({
            protocol: MARE_PANEL_PROTOCOL,
            v: MARE_PANEL_VERSION,
            type: "ERROR",
            id: msg.id,
            error: { code: "huge_error", message: "e".repeat(1024 * 1024 + 512) },
          });
        } else {
          port.postMessage({
            protocol: MARE_PANEL_PROTOCOL,
            v: MARE_PANEL_VERSION,
            type: "RESULT",
            id: msg.id,
            result: { todos: [], explanation: null },
          });
        }
      }
    };
    port.start();
    port.postMessage({
      protocol: MARE_PANEL_PROTOCOL,
      v: MARE_PANEL_VERSION,
      type: "INIT",
      binding: {
        scope: "session",
        plugin: "todo",
        panel_id: "checklist",
        instance_id: "inst-large",
        mount_generation: "gen-1",
        session_id: "sess-1",
        session_epoch: "epoch-1",
      },
      methods: ["todo.snapshot"],
      theme: null,
    });

    const mounted = await mountPromise;
    try {
      const res1 = (await capturedCtx!.call<{ blob: string }>("todo.snapshot", {})) as { blob: string };
      expect(res1.blob.length).toBe(1024 * 1024 + 512);

      const rejectWithTimeout = async (promise: Promise<unknown>) => {
        return await Promise.race([
          promise.then(
            () => {
              throw new Error("Expected ERROR frame to reject");
            },
            (err) => err,
          ),
          new Promise((_, rej) => setTimeout(() => rej(new Error("Timed out waiting for ERROR settlement")), 200)),
        ]);
      };

      const err2 = (await rejectWithTimeout(capturedCtx!.call("todo.snapshot", {}))) as { code?: string };
      expect(err2.code).toBe("huge_error");

      // Subsequent normal call must still resolve cleanly.
      const ok = await capturedCtx!.call<{ todos: unknown[] }>("todo.snapshot", {});
      expect(ok.todos).toEqual([]);
    } finally {
      mounted.dispose();
    }
  });

  test("workflow panel discards stale workflows.inspect replies and isolates detail errors", async () => {
    const dom = installMockDom();
    const controller = new AbortController();
    let resolveRunA: ((val: unknown) => void) | null = null;
    let rejectRefreshInspect: ((err: Error) => void) | null = null;
    let inspectCount = 0;

    const makeRun = (id: string, name: string, summary: string) => ({
      run_id: id,
      name,
      description: `desc-${name}`,
      status: "completed",
      background: false,
      duration_ms: 100,
      counts: { total: 1, running: 0, queued: 0, completed: 1, failed: 0, cancelled: 0, interrupted: 0 },
      phases: [{ title: "Work", total: 1, running: 0, queued: 0, completed: 1, failed: 0, cancelled: 0, interrupted: 0, status: "completed" }],
      agents: [{ seq: 1, label: "a1", phase: "Work", status: "completed", duration_ms: 100, tool_calls: 1, summary }],
      logs: [{ phase: "Work", message: `log-${name}` }],
    });

    const mockCtx: MarePanelContext = {
      binding: {
        scope: "session",
        plugin: "workflow",
        panel_id: "runs",
        instance_id: "inst-wf",
        mount_generation: "gen-1",
        session_id: "sess-1",
        session_epoch: "epoch-1",
      },
      methods: ["workflows.snapshot", "workflows.inspect"],
      theme: null,
      signal: controller.signal,
      call<T>(method: string, params?: unknown): Promise<T> {
        if (method === "workflows.snapshot") {
          return Promise.resolve({
            enabled: true,
            tool_name: "workflow",
            counts: { total: 2, running: 0, completed: 2, failed: 0, cancelled: 0, interrupted: 0 },
            runs: [makeRun("run-a", "Run A", "snap-a"), makeRun("run-b", "Run B", "snap-b")],
          } as T);
        }
        inspectCount += 1;
        const runId = (params as { run_id: string }).run_id;
        if (inspectCount === 1) {
          return Promise.resolve(makeRun(runId, "Run B", "initial-b") as T);
        }
        if (runId === "run-a") {
          return new Promise<T>((resolve) => {
            resolveRunA = resolve as (val: unknown) => void;
          });
        }
        if (inspectCount === 3) {
          return Promise.resolve(makeRun("run-b", "Run B", "fresh-detail-b") as T);
        }
        return new Promise<T>((_resolve, reject) => {
          rejectRefreshInspect = reject;
        });
      },
      onThemeChange() {
        return () => {};
      },
      releaseFocus() {},
    };

    try {
      const cleanup = await mountWorkflowPanel(mockCtx);
      try {
        await new Promise((r) => setTimeout(r, 20));
        const runABtn = dom.walkNodes().find((n) => n.tagName === "button" && n.textContent.includes("Run A"));
        expect(runABtn).toBeDefined();
        runABtn!.click();
        await Promise.resolve();

        const runBBtn = dom.walkNodes().find((n) => n.tagName === "button" && n.textContent.includes("Run B"));
        runBBtn!.click();
        await new Promise((r) => setTimeout(r, 15));

        expect(resolveRunA).not.toBeNull();
        resolveRunA!(makeRun("run-a", "Run A", "stale-detail-a"));
        await new Promise((r) => setTimeout(r, 15));

        const textAfterRace = dom.walkNodes().map((n) => n.textContent).join("\n");
        expect(textAfterRace).toContain("fresh-detail-b");
        expect(textAfterRace).not.toContain("stale-detail-a");

        // Trigger background refresh where workflows.inspect fails; primary snapshot must remain valid and refreshError absent.
        const refreshBtn = dom.walkNodes().find((n) => n.tagName === "button" && n.textContent === "Refresh");
        refreshBtn!.click();
        await new Promise((r) => setTimeout(r, 10));
        rejectRefreshInspect?.(new Error("workflows.unknown_run: vanished"));
        await new Promise((r) => setTimeout(r, 15));

        const textAfterErr = dom.walkNodes().map((n) => n.textContent).join("\n");
        expect(textAfterErr).toContain("Run B");
        expect(textAfterErr).toContain("workflows.unknown_run");
      } finally {
        controller.abort();
        cleanup();
      }
    } finally {
      dom.restore();
    }
  });

  test("workflow panel shows resumed-from link, reused count, and result_text", async () => {
    const dom = installMockDom();
    const controller = new AbortController();
    const inspectedIds: string[] = [];

    const runOld = {
      run_id: "wf-old",
      name: "Old Run",
      description: "first attempt",
      status: "paused",
      background: false,
      duration_ms: 100,
      resumable: true,
      counts: { total: 2, running: 0, queued: 0, completed: 1, failed: 0, cancelled: 0, interrupted: 0 },
      phases: [],
      agents: [],
      logs: [],
    };
    const runNew = {
      run_id: "wf-new",
      name: "New Run",
      description: "second attempt",
      status: "completed",
      background: true,
      duration_ms: 200,
      resumable: true,
      resume_of: "wf-old",
      reused: 1,
      result_text: '{"ok":true}',
      counts: { total: 2, running: 0, queued: 0, completed: 2, failed: 0, cancelled: 0, interrupted: 0 },
      phases: [],
      agents: [],
      logs: [],
    };

    const mockCtx: MarePanelContext = {
      binding: {
        scope: "session",
        plugin: "workflow",
        panel_id: "runs",
        instance_id: "inst-wf-resume",
        mount_generation: "gen-1",
        session_id: "sess-1",
        session_epoch: "epoch-1",
      },
      methods: ["workflows.snapshot", "workflows.inspect"],
      theme: null,
      signal: controller.signal,
      call<T>(method: string, params?: unknown): Promise<T> {
        if (method === "workflows.snapshot") {
          return Promise.resolve({
            enabled: true,
            tool_name: "workflow",
            counts: { total: 2, running: 0, completed: 1, failed: 0, cancelled: 0, interrupted: 0, paused: 1 },
            runs: [runOld, runNew],
          } as T);
        }
        const runId = (params as { run_id: string }).run_id;
        inspectedIds.push(runId);
        return Promise.resolve((runId === "wf-old" ? runOld : runNew) as T);
      },
      onThemeChange() {
        return () => {};
      },
      releaseFocus() {},
    };

    try {
      const cleanup = await mountWorkflowPanel(mockCtx);
      try {
        await new Promise((r) => setTimeout(r, 15));
        const text = dom.walkNodes().map((n) => n.textContent).join("\n");
        expect(text).toContain("1 reused");
        expect(text).toContain("resumed from wf-old");
        expect(text).toContain('{"ok":true}');

        const linkBtn = dom.walkNodes().find(
          (n) => n.tagName === "button" && (n.textContent ?? "").includes("resumed from wf-old"),
        );
        expect(linkBtn).toBeDefined();
        linkBtn!.click();
        await new Promise((r) => setTimeout(r, 15));
        expect(inspectedIds).toContain("wf-old");
        const pausedBadges = dom.walkNodes().filter((n) => n.textContent === "paused");
        expect(pausedBadges.some((n) => n.className.includes("badge-warning"))).toBe(true);
      } finally {
        controller.abort();
        cleanup();
      }
    } finally {
      dom.restore();
    }
  });

  test("terminals panel discards stale terminals.inspect replies and isolates inspect errors", async () => {
    const dom = installMockDom();
    const controller = new AbortController();
    let resolveTermA: ((val: unknown) => void) | null = null;
    let inspectPhase = 0;

    const mockCtx: MarePanelContext = {
      binding: {
        scope: "session",
        plugin: "terminals",
        panel_id: "sessions",
        instance_id: "inst-term-race",
        mount_generation: "gen-1",
        session_id: "sess-1",
        session_epoch: "epoch-1",
      },
      methods: ["terminals.snapshot", "terminals.inspect", "terminals.signal"],
      theme: null,
      signal: controller.signal,
      call<T>(method: string, params?: unknown): Promise<T> {
        if (method === "terminals.snapshot") {
          return Promise.resolve({
            backends: ["bash"],
            max_sessions: 4,
            sessions: [
              { session_id: "term-a", name: "Term A", type: "bash", status: "running", stop_unconfirmed: false, screen: "screen-a" },
              { session_id: "term-b", name: "Term B", type: "bash", status: "running", stop_unconfirmed: false, screen: "screen-b" },
            ],
          } as T);
        }
        inspectPhase += 1;
        const tid = (params as { terminal_id: string }).terminal_id;
        if (inspectPhase === 1) {
          return Promise.resolve({
            session_id: tid,
            status: "running",
            text: "init-a",
            total_lines: 1,
            line_begin: 1,
            line_end: 1,
            truncated: false,
          } as T);
        }
        if (tid === "term-b" && inspectPhase === 2) {
          return new Promise<T>((resolve) => {
            resolveTermA = resolve as (val: unknown) => void;
          });
        }
        if (tid === "term-a" && inspectPhase === 3) {
          return Promise.resolve({
            session_id: "term-a",
            status: "running",
            text: "fresh-a",
            total_lines: 1,
            line_begin: 1,
            line_end: 1,
            truncated: false,
          } as T);
        }
        return Promise.reject(new Error("terminals.unknown_terminal: closed"));
      },
      onThemeChange() {
        return () => {};
      },
      releaseFocus() {},
    };

    try {
      const cleanup = await mountTerminalsPanel(mockCtx);
      try {
        await new Promise((r) => setTimeout(r, 20));
        const inspectBtns = dom.walkNodes().filter((n) => n.tagName === "button" && (n.textContent === "Inspect" || n.textContent === "Inspecting"));
        expect(inspectBtns.length).toBe(2);

        // Click Term B (slow), immediately switch back to Term A (fast), then resolve Term B late.
        inspectBtns[1]!.click();
        await Promise.resolve();
        const inspectBtns2 = dom.walkNodes().filter((n) => n.tagName === "button" && (n.textContent === "Inspect" || n.textContent === "Inspecting"));
        inspectBtns2[0]!.click();
        await new Promise((r) => setTimeout(r, 15));

        expect(resolveTermA).not.toBeNull();
        resolveTermA!({
          session_id: "term-b",
          status: "running",
          text: "stale-b",
          total_lines: 1,
          line_begin: 1,
          line_end: 1,
          truncated: false,
        });
        await new Promise((r) => setTimeout(r, 15));

        const preText = dom.walkNodes().find((n) => n.tagName === "pre")?.textContent ?? "";
        expect(preText).toBe("fresh-a");

        // Trigger refresh where terminals.inspect rejects; primary session list & fallback screen survive, error banner is dismissible.
        const refreshBtn = dom.walkNodes().find((n) => n.tagName === "button" && n.textContent === "Refresh");
        refreshBtn!.click();
        await new Promise((r) => setTimeout(r, 15));
        const dismissBtn = dom.walkNodes().find((n) => n.tagName === "button" && n.textContent === "Dismiss");
        expect(dismissBtn).toBeDefined();
      } finally {
        controller.abort();
        cleanup();
      }
    } finally {
      dom.restore();
    }
  });

  test("all 5 panels preserve DOM identity, focus, and scroll offsets across unchanged background refreshes", async () => {
    const panels: Array<{
      name: string;
      methods: string[];
      mountFn: PanelMountFn;
      responder: (method: string, tick: number) => unknown;
      focusSelector: (nodes: MockNode[]) => MockNode | undefined;
    }> = [
      {
        name: "todo",
        methods: ["todo.snapshot"],
        mountFn: mountTodoPanel,
        responder: () => ({ todos: [{ content: "Keep node", status: "in_progress" }], explanation: "note" }),
        focusSelector: (nodes) => nodes.find((n) => n.tagName === "button" && n.textContent === "Refresh"),
      },
      {
        name: "team",
        methods: ["team.snapshot", "team.release_lease"],
        mountFn: mountTeamPanel,
        responder: (_m, tick) => ({
          now_ms: 1000 + tick * 2500,
          members: [],
          counts: { total: 1, pending: 1, ready: 1, blocked: 0, in_progress: 0, completed: 0, cancelled: 0 },
          tasks: [
            {
              id: "T-1",
              seq: 1,
              title: "Pending task",
              status: "pending",
              priority: "medium",
              ready: true,
              blocked: false,
              blocked_by: [],
              blocks: [],
              unresolved_blockers: [],
              lease_active: false,
              lease_stale: false,
              revision: 1,
              notes: [],
            },
          ],
        }),
        focusSelector: (nodes) => nodes.find((n) => n.tagName === "button" && n.textContent.startsWith("Ready")),
      },
      {
        name: "schedule",
        methods: ["schedule.snapshot", "schedule.history", "schedule.control", "schedule.toggle_durable"],
        mountFn: mountSchedulePanel,
        responder: (_m, tick) => ({
          now_ms: 1000 + tick * 2500,
          loop_tasks: [],
          limits: {},
          durable: {
            total: 1,
            items: [
              {
                revision: 1,
                status: "active",
                updated_at: "2026-12-01T00:00:00Z",
                record: { id: "d-1", title: "Daily", prompt: "run", kind: "every", scheduled_at: "2026-12-01T00:00:00Z" },
              },
            ],
          },
        }),
        focusSelector: (nodes) => nodes.find((n) => n.tagName === "button" && n.textContent === "History"),
      },
      {
        name: "terminals",
        methods: ["terminals.snapshot", "terminals.inspect", "terminals.signal"],
        mountFn: mountTerminalsPanel,
        responder: (method) => {
          if (method === "terminals.inspect") {
            return { session_id: "t-1", status: "running", text: "line1\nline2", total_lines: 2, line_begin: 1, line_end: 2, truncated: false };
          }
          return {
            backends: ["bash"],
            max_sessions: 4,
            sessions: [{ session_id: "t-1", name: "dev", type: "bash", status: "running", stop_unconfirmed: false }],
          };
        },
        focusSelector: (nodes) => nodes.find((n) => n.tagName === "button" && n.textContent === "Inspecting"),
      },
      {
        name: "workflow",
        methods: ["workflows.snapshot", "workflows.inspect"],
        mountFn: mountWorkflowPanel,
        responder: (method) => {
          const run = {
            run_id: "r-1",
            name: "audit",
            description: "desc",
            status: "completed",
            background: false,
            duration_ms: 500,
            counts: { total: 1, running: 0, queued: 0, completed: 1, failed: 0, cancelled: 0, interrupted: 0 },
            phases: [{ title: "P1", total: 1, running: 0, queued: 0, completed: 1, failed: 0, cancelled: 0, interrupted: 0, status: "completed" }],
            agents: [{ seq: 1, label: "a1", phase: "P1", status: "completed", duration_ms: 500, tool_calls: 0 }],
            logs: [{ phase: "P1", message: "done" }],
          };
          return method === "workflows.inspect"
            ? run
            : { enabled: true, tool_name: "workflow", counts: { total: 1, running: 0, completed: 1, failed: 0, cancelled: 0, interrupted: 0 }, runs: [run] };
        },
        focusSelector: (nodes) => nodes.find((n) => n.tagName === "button" && n.textContent === "Refresh"),
      },
    ];

    for (const p of panels) {
      const dom = installMockDom();
      const controller = new AbortController();
      let tick = 0;
      const mockCtx: MarePanelContext = {
        binding: {
          scope: "session",
          plugin: p.name,
          panel_id: "panel",
          instance_id: `inst-${p.name}`,
          mount_generation: "gen-1",
          session_id: "sess-1",
          session_epoch: "epoch-1",
        },
        methods: p.methods,
        theme: null,
        signal: controller.signal,
        async call<T>(method: string): Promise<T> {
          return p.responder(method, tick) as T;
        },
        onThemeChange() {
          return () => {};
        },
        releaseFocus() {},
      };

      try {
        const cleanup = await p.mountFn(mockCtx);
        try {
          await new Promise((r) => setTimeout(r, 20));
          const initialNodes = dom.walkNodes();
          const bodyNode = initialNodes.find((n) => n.className.includes("panel-body"));
          expect(bodyNode).toBeDefined();
          bodyNode!.scrollTop = 140;

          const focusTarget = p.focusSelector(initialNodes);
          expect(focusTarget).toBeDefined();
          focusTarget!.focus();
          expect(dom.getActiveElement()).toBe(focusTarget);

          const cardBefore = initialNodes.find((n) => n.className.includes("card"));
          const refreshBtn = initialNodes.find((n) => n.tagName === "button" && n.textContent === "Refresh")!;

          tick = 1;
          refreshBtn.click();
          await new Promise((r) => setTimeout(r, 20));

          const afterNodes = dom.walkNodes();
          const bodyAfter = afterNodes.find((n) => n.className.includes("panel-body"));
          expect(bodyAfter).toBe(bodyNode);
          expect(bodyAfter!.scrollTop).toBe(140);
          expect(dom.getActiveElement()).toBe(focusTarget);
          if (cardBefore) {
            expect(afterNodes.includes(cardBefore)).toBe(true);
          }
        } finally {
          controller.abort();
          cleanup();
        }
      } finally {
        dom.restore();
      }
    }
  });

  test("schedule and team panels surface durable/task truncation cleanly", async () => {
    const dom = installMockDom();
    const controller = new AbortController();
    const schedCtx: MarePanelContext = {
      binding: {
        scope: "session",
        plugin: "schedule",
        panel_id: "overview",
        instance_id: "inst-sched-trunc",
        mount_generation: "gen-1",
        session_id: "sess-1",
        session_epoch: "epoch-1",
      },
      methods: ["schedule.snapshot", "schedule.history", "schedule.control", "schedule.toggle_durable"],
      theme: null,
      signal: controller.signal,
      async call<T>(): Promise<T> {
        return {
          now_ms: 1000,
          loop_tasks: [],
          limits: {},
          durable: {
            total: 250,
            shown: 1,
            truncated: true,
            items: [
              {
                revision: 1,
                status: "active",
                updated_at: "2026-12-01T00:00:00Z",
                record: { id: "d-1", title: "Task 1", prompt: "p", kind: "every", scheduled_at: "2026-12-01T00:00:00Z" },
              },
            ],
          },
        } as T;
      },
      onThemeChange() {
        return () => {};
      },
      releaseFocus() {},
    };

    try {
      const cleanup = await mountSchedulePanel(schedCtx);
      try {
        await new Promise((r) => setTimeout(r, 20));
        const allText = dom.walkNodes().map((n) => n.textContent).join("\n");
        expect(allText).toContain("1/250");
        expect(allText).toContain("truncated");
      } finally {
        controller.abort();
        cleanup();
      }
    } finally {
      dom.restore();
    }

    const dom2 = installMockDom();
    const controller2 = new AbortController();
    const teamCtx: MarePanelContext = {
      binding: {
        scope: "session",
        plugin: "team",
        panel_id: "board",
        instance_id: "inst-team-trunc",
        mount_generation: "gen-1",
        session_id: "sess-1",
        session_epoch: "epoch-1",
      },
      methods: ["team.snapshot", "team.release_lease"],
      theme: null,
      signal: controller2.signal,
      async call<T>(): Promise<T> {
        return {
          now_ms: 1000,
          truncated: true,
          members: [],
          counts: { total: 50, pending: 10, ready: 10, blocked: 0, in_progress: 0, completed: 40, cancelled: 0 },
          tasks: [
            {
              id: "T-1",
              seq: 1,
              title: "Kept Task",
              status: "pending",
              priority: "medium",
              ready: true,
              blocked: false,
              blocked_by: [],
              blocks: [],
              unresolved_blockers: [],
              lease_active: false,
              lease_stale: false,
              revision: 1,
              notes: [],
            },
          ],
        } as T;
      },
      onThemeChange() {
        return () => {};
      },
      releaseFocus() {},
    };
    try {
      const cleanup = await mountTeamPanel(teamCtx);
      try {
        await new Promise((r) => setTimeout(r, 20));
        const allText = dom2.walkNodes().map((n) => n.textContent).join("\n");
        expect(allText).toContain("1/50");
        expect(allText).toContain("truncated");
      } finally {
        controller2.abort();
        cleanup();
      }
    } finally {
      dom2.restore();
    }
  });

  test("team panel header separates live (active) and expired (stale) leases (#193)", async () => {
    const dom = installMockDom();
    const controller = new AbortController();
    const teamCtx: MarePanelContext = {
      binding: {
        scope: "session",
        plugin: "team",
        panel_id: "board",
        instance_id: "inst-team-stale",
        mount_generation: "gen-1",
        session_id: "sess-1",
        session_epoch: "epoch-1",
      },
      methods: ["team.snapshot", "team.release_lease"],
      theme: null,
      signal: controller.signal,
      async call<T>(): Promise<T> {
        return {
          now_ms: 1000,
          members: [],
          counts: {
            total: 2,
            pending: 0,
            ready: 0,
            blocked: 0,
            in_progress: 2,
            active: 1,
            stale: 1,
            completed: 0,
            cancelled: 0,
          },
          tasks: [],
        } as T;
      },
      onThemeChange() {
        return () => {};
      },
      releaseFocus() {},
    };
    try {
      const cleanup = await mountTeamPanel(teamCtx);
      try {
        await new Promise((r) => setTimeout(r, 20));
        const allText = dom.walkNodes().map((n) => n.textContent).join("\n");
        expect(allText).toContain("2 tasks · 1 active · 1 stale · 0 ready");
        expect(allText).not.toContain("2 active");
      } finally {
        controller.abort();
        cleanup();
      }
    } finally {
      dom.restore();
    }
  });

  test("terminals panel preserves .code-box node identity and scrollTop when output updates", async () => {
    const dom = installMockDom();
    const controller = new AbortController();
    let tick = 1;
    const mockCtx: MarePanelContext = {
      binding: {
        scope: "session",
        plugin: "terminals",
        panel_id: "sessions",
        instance_id: "inst-term-scroll",
        mount_generation: "gen-1",
        session_id: "sess-1",
        session_epoch: "epoch-1",
      },
      methods: ["terminals.snapshot", "terminals.inspect", "terminals.signal"],
      theme: null,
      signal: controller.signal,
      async call<T>(method: string): Promise<T> {
        if (method === "terminals.inspect") {
          return {
            session_id: "t-1",
            status: "running",
            text: `line1\nline2\ntick-${tick}`,
            total_lines: 2 + tick,
            line_begin: 1,
            line_end: 2 + tick,
            truncated: false,
          } as T;
        }
        return {
          backends: ["bash"],
          max_sessions: 4,
          sessions: [{ session_id: "t-1", name: "dev", type: "bash", status: "running", stop_unconfirmed: false }],
        } as T;
      },
      onThemeChange() {
        return () => {};
      },
      releaseFocus() {},
    };

    try {
      const cleanup = await mountTerminalsPanel(mockCtx);
      try {
        await new Promise((r) => setTimeout(r, 20));
        const preBefore = dom.walkNodes().find((n) => n.tagName === "pre");
        expect(preBefore).toBeDefined();
        preBefore!.scrollTop = 85;

        tick = 2;
        const refreshBtn = dom.walkNodes().find((n) => n.tagName === "button" && n.textContent === "Refresh")!;
        refreshBtn.click();
        await new Promise((r) => setTimeout(r, 20));

        const preAfter = dom.walkNodes().find((n) => n.tagName === "pre");
        expect(preAfter).toBe(preBefore);
        expect(preAfter!.scrollTop).toBe(85);
        expect(preAfter!.textContent).toContain("tick-2");
      } finally {
        controller.abort();
        cleanup();
      }
    } finally {
      dom.restore();
    }
  });

  test("patchChildren preserves child scrollTop and focus when preceding notice or banner is dismissed", async () => {
    const dom = installMockDom();
    const controller = new AbortController();
    let failInspect = true;
    const mockCtx: MarePanelContext = {
      binding: {
        scope: "session",
        plugin: "terminals",
        panel_id: "sessions",
        instance_id: "inst-patch-scroll",
        mount_generation: "gen-1",
        session_id: "sess-1",
        session_epoch: "epoch-1",
      },
      methods: ["terminals.snapshot", "terminals.inspect", "terminals.signal"],
      theme: null,
      signal: controller.signal,
      releaseFocus() {},
      call: async (method) => {
        if (method === "terminals.snapshot") {
          return {
            sessions: [
              {
                session_id: "term-1",
                type: "pty",
                name: "build",
                status: "running",
                retired: false,
                screen: "viewport line",
                view_truncated: true,
              },
            ],
            backends: ["pty"],
            max_sessions: 4,
          };
        }
        if (method === "terminals.inspect") {
          if (failInspect) throw new Error("temporary inspect failure");
          return {
            session_id: "term-1",
            status: "running",
            text: "line-1\nline-2\nline-3",
            line_begin: 1,
            line_end: 3,
            total_lines: 3,
            truncated: false,
          };
        }
        throw new Error(`unexpected ${method}`);
      },
      onThemeChange: () => () => {},
    };

    try {
      const cleanup = await mountTerminalsPanel(mockCtx);
      try {
        await new Promise((r) => setTimeout(r, 20));
        // Trigger detail-error banner above session cards and output card.
        const inspectBtn = dom.walkNodes().find((n) => n.tagName === "button" && n.textContent === "Inspecting")!;
        inspectBtn.click();
        await new Promise((r) => setTimeout(r, 20));

        const dismissBtn = dom.walkNodes().find((n) => n.tagName === "button" && n.textContent === "Dismiss");
        expect(dismissBtn).toBeDefined();

        const preBefore = dom.walkNodes().find((n) => n.tagName === "pre")!;
        preBefore.scrollTop = 120;
        const signalBtn = dom
          .walkNodes()
          .find((n) => n.tagName === "button" && n.textContent === "SIGINT (^C)")!;
        signalBtn.focus();
        expect(dom.getActiveElement()).toBe(signalBtn);
        expect(dom.walkNodes().map(dom.textOf).join("\n")).toContain("viewport snapshot (truncated)");

        // Dismiss preceding error-banner: output card & pre must NOT be re-inserted!
        dismissBtn!.click();
        await new Promise((r) => setTimeout(r, 20));

        const preAfter = dom.walkNodes().find((n) => n.tagName === "pre")!;
        expect(preAfter).toBe(preBefore);
        expect(preAfter.scrollTop).toBe(120);
        expect(dom.getActiveElement()).toBe(signalBtn);
      } finally {
        controller.abort();
        cleanup();
      }
    } finally {
      dom.restore();
    }
  });

  test("team panel keeps release button focused when task description appears or disappears", async () => {
    const dom = installMockDom();
    const controller = new AbortController();
    let showDescription = true;
    const mockCtx: MarePanelContext = {
      binding: {
        scope: "session",
        plugin: "team",
        panel_id: "team",
        instance_id: "inst-team-focus",
        mount_generation: "gen-1",
        session_id: "sess-1",
        session_epoch: "epoch-1",
      },
      methods: ["team.snapshot", "team.release_lease"],
      theme: null,
      signal: controller.signal,
      releaseFocus() {},
      call: async (method) => {
        if (method === "team.snapshot") {
          return {
            now_ms: 10_000,
            truncated: false,
            counts: { pending: 0, in_progress: 1, completed: 0, failed: 0, total: 1 },
            members: [],
            tasks: [
              {
                id: "t1",
                title: "Implement fix",
                description: showDescription ? "initial description" : "",
                priority: "high",
                status: "in_progress",
                owner: "worker-1",
                lease_expires_at_ms: 10_500,
                unresolved_blockers: [],
                blocks: [],
                notes: [],
              },
            ],
          };
        }
        throw new Error(`unexpected ${method}`);
      },
      onThemeChange: () => () => {},
    };

    try {
      const cleanup = await mountTeamPanel(mockCtx);
      try {
        await new Promise((r) => setTimeout(r, 20));
        const releaseBtn = dom
          .walkNodes()
          .find((n) => n.tagName === "button" && n.textContent === "Release lease")!;
        releaseBtn.focus();
        expect(dom.getActiveElement()).toBe(releaseBtn);
        expect(dom.walkNodes().map(dom.textOf).join("\n")).toContain("lease now");

        showDescription = false;
        const refreshBtn = dom.walkNodes().find((n) => n.tagName === "button" && n.textContent === "Refresh")!;
        refreshBtn.click();
        await new Promise((r) => setTimeout(r, 20));

        const releaseAfter = dom
          .walkNodes()
          .find((n) => n.tagName === "button" && n.textContent === "Release lease")!;
        expect(releaseAfter).toBe(releaseBtn);
        expect(dom.getActiveElement()).toBe(releaseBtn);
      } finally {
        controller.abort();
        cleanup();
      }
    } finally {
      dom.restore();
    }
  });

  test("mountPanel settles cleanly without unhandledRejection when parentWindow.postMessage throws", async () => {
    const entryUrl = buildPanelEntryUrl(
      "https://localhost:4321/plugins/todo/index.html",
      "https://localhost:4321",
    );
    const fakeLocation = {
      hash: new URL(entryUrl).hash,
      pathname: "/plugins/todo/index.html",
      search: "",
    };
    const fakeHistory = {
      replaceState() {
        fakeLocation.hash = "";
      },
    };
    const fakeParentWindow = {
      postMessage() {
        throw new Error("DataCloneError: MessagePort transfer failed");
      },
    };
    const fakeWindow = {
      location: fakeLocation,
      history: fakeHistory,
      parent: fakeParentWindow,
      top: fakeParentWindow,
      MessageChannel,
      addEventListener() {},
      removeEventListener() {},
    } as unknown as Window;
    const unhandled: unknown[] = [];
    const onUnhandled = (reason: unknown) => {
      unhandled.push(reason);
    };
    process.on("unhandledRejection", onUnhandled);
    try {
      await expect(
        mountPanel(() => () => {}, {
          windowObj: fakeWindow,
          parentWindow: fakeParentWindow,
        }),
      ).rejects.toThrow("DataCloneError");
      await new Promise((r) => setTimeout(r, 20));
      expect(unhandled).toHaveLength(0);
    } finally {
      process.off("unhandledRejection", onUnhandled);
    }
  });

  test("workflow and schedule panels surface truncation notices and formatRelativeTimeMs handles sub-second diffs", async () => {
    expect(formatRelativeTimeMs(9500, 10000)).toBe("now");
    expect(formatRelativeTimeMs(10000, 10000)).toBe("now");
    expect(formatRelativeTimeMs(10500, 10000)).toBe("now");
    expect(formatRelativeTimeMs(8000, 10000)).toBe("2s ago");
    expect(formatRelativeTimeMs(12000, 10000)).toBe("in 2s");

    const dom = installMockDom();
    const controller = new AbortController();
    const wfCtx: MarePanelContext = {
      binding: {
        scope: "session",
        plugin: "workflow",
        panel_id: "workflow",
        instance_id: "inst-wf-trunc",
        mount_generation: "gen-1",
        session_id: "sess-1",
        session_epoch: "epoch-1",
      },
      methods: ["workflows.snapshot", "workflows.inspect"],
      theme: null,
      signal: controller.signal,
      releaseFocus() {},
      call: async (method) => {
        if (method === "workflows.snapshot") {
          return {
            enabled: true,
            tool_name: "workflow",
            truncated: true,
            counts: { total: 1, running: 1, completed: 0, failed: 0, cancelled: 0, interrupted: 0 },
            runs: [
              {
                run_id: "run-1",
                name: "build",
                description: "",
                status: "running",
                background: false,
                counts: { total: 1, running: 1, queued: 0, completed: 0, failed: 0, cancelled: 0, interrupted: 0 },
                phases: [],
                agents: [],
                logs: [],
                truncated: true,
              },
            ],
          };
        }
        return null;
      },
      onThemeChange: () => () => {},
    };
    const schedCtx: MarePanelContext = {
      binding: {
        scope: "session",
        plugin: "schedule",
        panel_id: "schedule",
        instance_id: "inst-sched-trunc",
        mount_generation: "gen-1",
        session_id: "sess-1",
        session_epoch: "epoch-1",
      },
      methods: ["schedule.snapshot"],
      theme: null,
      signal: controller.signal,
      releaseFocus() {},
      call: async () => ({
        now_ms: 1000,
        truncated: true,
        durable: { supported: true, truncated: false, total: 0, shown: 0, items: [] },
        loop_tasks: [
          {
            id: "1",
            prompt: "poll",
            mode: "interval",
            status: "active",
            effective_delay: 5000,
            delay_reason: "configured",
            next_due: 6000,
            fire_count: 0,
          },
        ],
      }),
      onThemeChange: () => () => {},
    };

    try {
      const cleanupWf = await mountWorkflowPanel(wfCtx);
      await new Promise((r) => setTimeout(r, 20));
      expect(dom.walkNodes().map(dom.textOf).join("\n")).toContain(
        "Workflow snapshot truncated to fit panel payload budget.",
      );
      cleanupWf();

      const cleanupSched = await mountSchedulePanel(schedCtx);
      await new Promise((r) => setTimeout(r, 20));
      expect(dom.walkNodes().map(dom.textOf).join("\n")).toContain(
        "Schedule snapshot truncated to fit panel budget.",
      );
      cleanupSched();
    } finally {
      controller.abort();
      dom.restore();
    }
  });

  test("todo, team, and schedule panels surface todo truncation, distinct member keys, and independent loop truncation", async () => {
    const dom = installMockDom();
    const controller = new AbortController();

    const todoCtx: MarePanelContext = {
      binding: {
        scope: "session",
        plugin: "todo",
        panel_id: "checklist",
        instance_id: "inst-todo-trunc",
        mount_generation: "gen-1",
        session_id: "sess-1",
        session_epoch: "epoch-1",
      },
      methods: ["todo.snapshot"],
      theme: null,
      signal: controller.signal,
      releaseFocus() {},
      call: async <T>() =>
        ({
          todos: [{ content: "step 1", status: "in_progress" }],
          explanation: "trimmed plan",
          total: 240,
          truncated: true,
        }) as T,
      onThemeChange: () => () => {},
    };

    let phase = 0;
    const stableKey = "h:" + "a".repeat(64);
    const longOwner = "worker-with-shared-128-byte-prefix-0001-" + "x".repeat(200);
    const clippedOwner = "worker-with-shared-128-byte-prefix";
    const teamCtx: MarePanelContext = {
      binding: {
        scope: "session",
        plugin: "team",
        panel_id: "team",
        instance_id: "inst-team-keys",
        mount_generation: "gen-1",
        session_id: "sess-1",
        session_epoch: "epoch-1",
      },
      methods: ["team.snapshot"],
      theme: null,
      signal: controller.signal,
      releaseFocus() {},
      call: async <T>() => {
        if (phase === 1) {
          return {
            now_ms: 10_000,
            truncated: true,
            counts: { pending: 0, in_progress: 2, completed: 0, failed: 0, total: 2 },
            members: [
              {
                key: stableKey,
                owner: clippedOwner,
                active_count: 1,
                stale_count: 0,
                completed_count: 0,
                task_ids: [],
              },
              {
                key: "h:" + "b".repeat(64),
                owner: clippedOwner,
                active_count: 1,
                stale_count: 0,
                completed_count: 0,
                task_ids: [],
              },
            ],
            tasks: [],
          } as T;
        }
        return {
          now_ms: 10_000,
          counts: { pending: 0, in_progress: 1, completed: 0, failed: 0, total: 1 },
          members: [
            {
              key: stableKey,
              owner: longOwner,
              active_count: 1,
              stale_count: 0,
              completed_count: 0,
              task_ids: [],
            },
          ],
          tasks: [],
        } as T;
      },
      onThemeChange: () => () => {},
    };

    const schedCtx: MarePanelContext = {
      binding: {
        scope: "session",
        plugin: "schedule",
        panel_id: "schedule",
        instance_id: "inst-sched-both-trunc",
        mount_generation: "gen-1",
        session_id: "sess-1",
        session_epoch: "epoch-1",
      },
      methods: ["schedule.snapshot"],
      theme: null,
      signal: controller.signal,
      releaseFocus() {},
      call: async <T>() =>
        ({
          now_ms: 1000,
          truncated: true,
          durable: { supported: true, truncated: true, total: 10, shown: 2, items: [] },
          loop_total: 20,
          loop_truncated: true,
          loop_tasks: [
            {
              id: "1",
              revision: 1,
              prompt: "poll",
              mode: "fixed",
              status: "active",
              effective_delay: 5000,
              delay_reason: "configured",
              pending: false,
              next_due: 6000,
            },
          ],
          limits: {},
        }) as T,
      onThemeChange: () => () => {},
    };

    try {
      const cleanupTodo = await mountTodoPanel(todoCtx);
      await new Promise((r) => setTimeout(r, 20));
      const todoText = dom.walkNodes().map(dom.textOf).join("\n");
      expect(todoText).toContain("1/240 items (truncated)");
      expect(todoText).toContain("Showing first 1 of 240 checklist items (truncated to fit panel budget).");
      cleanupTodo();

      const cleanupTeam = await mountTeamPanel(teamCtx);
      await new Promise((r) => setTimeout(r, 20));
      const membersTab = dom.walkNodes().find((n) => n.tagName === "button" && n.textContent.startsWith("Members"))!;
      membersTab.click();
      await new Promise((r) => setTimeout(r, 20));
      const cards1 = dom
        .walkNodes()
        .filter((n) => n.tagName === "div" && n.className === "card" && n.dataset.panelKey?.startsWith("member:"));
      expect(cards1).toHaveLength(1);
      expect(cards1[0]!.dataset.panelKey).toBe(`member:${stableKey}`);
      expect(dom.textOf(cards1[0]!)).toContain(`@${longOwner}`);

      phase = 1;
      const refreshBtn = dom.walkNodes().find((n) => n.tagName === "button" && n.textContent === "Refresh")!;
      refreshBtn.click();
      await new Promise((r) => setTimeout(r, 20));
      const cards2 = dom
        .walkNodes()
        .filter((n) => n.tagName === "div" && n.className === "card" && n.dataset.panelKey?.startsWith("member:"));
      expect(cards2).toHaveLength(2);
      expect(cards2[0]).toBe(cards1[0]);
      expect(cards2[0]!.dataset.panelKey).toBe(`member:${stableKey}`);
      expect(dom.textOf(cards2[0]!)).toContain(`@${clippedOwner}`);

      phase = 2;
      refreshBtn.click();
      await new Promise((r) => setTimeout(r, 20));
      const cards3 = dom
        .walkNodes()
        .filter((n) => n.tagName === "div" && n.className === "card" && n.dataset.panelKey?.startsWith("member:"));
      expect(cards3).toHaveLength(1);
      expect(cards3[0]).toBe(cards1[0]);
      expect(dom.textOf(cards3[0]!)).toContain(`@${longOwner}`);
      cleanupTeam();

      const cleanupSched = await mountSchedulePanel(schedCtx);
      await new Promise((r) => setTimeout(r, 20));
      const schedText = dom.walkNodes().map(dom.textOf).join("\n");
      expect(schedText).toContain("0/10 durable (truncated) · 1/20 session loops (truncated)");
      expect(schedText).toContain("Showing first 0 of 10 durable schedules (truncated).");
      expect(schedText).toContain("Showing first 1 of 20 session loop timers (truncated).");
      cleanupSched();

      const terminalsCtx: MarePanelContext = {
        binding: {
          scope: "session",
          plugin: "terminals",
          panel_id: "sessions",
          instance_id: "inst-term-trunc",
          mount_generation: "gen-1",
          session_id: "sess-1",
          session_epoch: "epoch-1",
        },
        methods: ["terminals.snapshot"],
        theme: null,
        signal: controller.signal,
        releaseFocus() {},
        call: async <T>() =>
          ({
            sessions: [],
            backends: ["pty"],
            max_sessions: 4,
            truncated: true,
          }) as T,
        onThemeChange: () => () => {},
      };
      const cleanupTerms = await mountTerminalsPanel(terminalsCtx);
      await new Promise((r) => setTimeout(r, 20));
      expect(dom.walkNodes().map(dom.textOf).join("\n")).toContain(
        "Terminals snapshot truncated to fit panel payload budget.",
      );
      cleanupTerms();
    } finally {
      controller.abort();
      dom.restore();
    }
  });

  test("#66 panels render schedule last_error & history pagination, terminals read_error & foreground_signals, workflow stop_unconfirmed, and honest truncated todo progress", async () => {
    const dom = installMockDom();
    const controller = new AbortController();
    const historyCalls: Array<{ id: string; limit: number; before?: string }> = [];

    try {
      // 1. Schedule: last_error + byte-truncated history + Load older pagination
      const schedCtx: MarePanelContext = {
        binding: {
          scope: "session",
          plugin: "schedule",
          panel_id: "overview",
          instance_id: "inst-sched-66",
          mount_generation: "gen-1",
          session_id: "sess-1",
          session_epoch: "epoch-1",
        },
        methods: ["schedule.snapshot", "schedule.history", "schedule.toggle_durable", "schedule.control"],
        theme: null,
        signal: controller.signal,
        releaseFocus() {},
        call: async <T>(method: string, params?: unknown) => {
          if (method === "schedule.snapshot") {
            return {
              now_ms: 1000,
              limits: {},
              loop_tasks: [],
              durable: {
                total: 1,
                items: [
                  {
                    revision: 2,
                    status: "paused",
                    updated_at: "2026-12-02T00:00:00Z",
                    record: {
                      id: "d-err-1",
                      title: "Nightly check",
                      prompt: "run checks",
                      kind: "every",
                      scheduled_at: "2026-12-02T01:00:00Z",
                    },
                    last_error: {
                      code: "delivery_unavailable",
                      message: "Inbox adapter offline",
                      at: "2026-12-02T00:05:00Z",
                    },
                  },
                ],
              },
            } as T;
          }
          if (method === "schedule.history") {
            const req = (params as { request: { id: string; limit: number; before?: string } }).request;
            historyCalls.push(req);
            if (!req.before) {
              return {
                id: req.id,
                records: [{ message_id: "m-2", input_id: "m-2", delivered_at: "2026-12-02T00:04:00Z" }],
                truncated: true,
                next_before: "m-2",
              } as T;
            }
            return {
              id: req.id,
              records: [{ message_id: "m-1", input_id: "m-1", delivered_at: "2026-12-02T00:02:00Z" }],
              truncated: false,
              next_before: null,
            } as T;
          }
          throw new Error("unexpected " + method);
        },
        onThemeChange: () => () => {},
      };
      const cleanSched = await mountSchedulePanel(schedCtx);
      await new Promise((r) => setTimeout(r, 20));
      let text = dom.walkNodes().map(dom.textOf).join("\n");
      expect(text).toContain("[delivery_unavailable] Inbox adapter offline (2026-12-02T00:05:00Z)");
      const histBtn = dom.walkNodes().find((n) => n.tagName === "button" && n.textContent === "History");
      expect(histBtn).toBeDefined();
      histBtn!.click();
      await new Promise((r) => setTimeout(r, 20));
      text = dom.walkNodes().map(dom.textOf).join("\n");
      expect(text).toContain("m-2");
      expect(text).toContain("History page truncated to fit panel payload budget.");
      const olderBtn = dom.walkNodes().find((n) => n.tagName === "button" && n.textContent === "Load older");
      expect(olderBtn).toBeDefined();
      olderBtn!.click();
      await new Promise((r) => setTimeout(r, 20));
      text = dom.walkNodes().map(dom.textOf).join("\n");
      expect(text).toContain("m-1");
      expect(historyCalls).toEqual([
        { id: "d-err-1", limit: 15 },
        { id: "d-err-1", limit: 15, before: "m-2" },
      ]);
      expect(dom.walkNodes().find((n) => n.tagName === "button" && n.textContent === "Load older")).toBeUndefined();
      cleanSched();

      // 2. Terminals: foreground_signals === false hides buttons + renders inspected.read_error
      const termCtx: MarePanelContext = {
        binding: {
          scope: "session",
          plugin: "terminals",
          panel_id: "sessions",
          instance_id: "inst-term-66",
          mount_generation: "gen-1",
          session_id: "sess-1",
          session_epoch: "epoch-1",
        },
        methods: ["terminals.snapshot", "terminals.inspect", "terminals.signal"],
        theme: null,
        signal: controller.signal,
        releaseFocus() {},
        call: async <T>(method: string) => {
          if (method === "terminals.snapshot") {
            return {
              backends: ["bash"],
              max_sessions: 4,
              foreground_signals: false,
              sessions: [{ session_id: "t-win", name: "win", type: "bash", status: "running", stop_unconfirmed: false }],
            } as T;
          }
          return {
            session_id: "t-win",
            status: "running",
            text: "partial output",
            total_lines: 1,
            line_begin: 1,
            line_end: 1,
            truncated: false,
            read_error: "PTY reader failed: EIO",
          } as T;
        },
        onThemeChange: () => () => {},
      };
      const cleanTermFalse = await mountTerminalsPanel(termCtx);
      await new Promise((r) => setTimeout(r, 20));
      text = dom.walkNodes().map(dom.textOf).join("\n");
      expect(text).toContain("PTY reader failed: EIO");
      expect(text).toContain("Foreground signals are unsupported on this platform.");
      expect(dom.walkNodes().some((n) => n.tagName === "button" && n.textContent === "SIGINT (^C)")).toBe(false);
      cleanTermFalse();

      // Terminals with foreground_signals === true renders signal buttons
      const cleanTermTrue = await mountTerminalsPanel({
        ...termCtx,
        call: async <T>(method: string) => {
          if (method === "terminals.snapshot") {
            return {
              backends: ["bash"],
              max_sessions: 4,
              foreground_signals: true,
              sessions: [{ session_id: "t-unix", name: "unix", type: "bash", status: "running", stop_unconfirmed: false }],
            } as T;
          }
          return {
            session_id: "t-unix",
            status: "running",
            text: "ok",
            total_lines: 1,
            line_begin: 1,
            line_end: 1,
            truncated: false,
          } as T;
        },
      });
      await new Promise((r) => setTimeout(r, 20));
      expect(dom.walkNodes().some((n) => n.tagName === "button" && n.textContent === "SIGINT (^C)")).toBe(true);
      cleanTermTrue();

      // 3. Workflow: stop_unconfirmed renders badge and error banner
      const wfCtx: MarePanelContext = {
        binding: {
          scope: "session",
          plugin: "workflow",
          panel_id: "runs",
          instance_id: "inst-wf-66",
          mount_generation: "gen-1",
          session_id: "sess-1",
          session_epoch: "epoch-1",
        },
        methods: ["workflows.snapshot", "workflows.inspect"],
        theme: null,
        signal: controller.signal,
        releaseFocus() {},
        call: async <T>(method: string) => {
          if (method === "workflows.snapshot") {
            return {
              enabled: true,
              tool_name: "workflow",
              runs: [
                {
                  run_id: "wf-stop",
                  name: "Deploy",
                  description: "",
                  status: "cancelled",
                  background: false,
                  stop_unconfirmed: true,
                  counts: { total: 1, running: 0, queued: 0, completed: 0, failed: 0, cancelled: 1, interrupted: 0 },
                  phases: [],
                  agents: [],
                  logs: [],
                },
              ],
            } as T;
          }
          return {
            run_id: "wf-stop",
            name: "Deploy",
            description: "",
            status: "cancelled",
            background: false,
            stop_unconfirmed: true,
            counts: { total: 1, running: 0, queued: 0, completed: 0, failed: 0, cancelled: 1, interrupted: 0 },
            phases: [],
            agents: [],
            logs: [],
          } as T;
        },
        onThemeChange: () => () => {},
      };
      const cleanWf = await mountWorkflowPanel(wfCtx);
      await new Promise((r) => setTimeout(r, 20));
      text = dom.walkNodes().map(dom.textOf).join("\n");
      expect(text).toContain("stop unconfirmed");
      expect(text).toContain("Stop unconfirmed:");
      cleanWf();

      // 4. Todo: truncated completed visible items must never render 100% or full progress bar
      const cleanTodoTrunc = await mountTodoPanel({
        binding: {
          scope: "session",
          plugin: "todo",
          panel_id: "checklist",
          instance_id: "inst-todo-66",
          mount_generation: "gen-1",
          session_id: "sess-1",
          session_epoch: "epoch-1",
        },
        methods: ["todo.snapshot"],
        theme: null,
        signal: controller.signal,
        releaseFocus() {},
        call: async <T>() =>
          ({
            todos: Array.from({ length: 125 }, (_, i) => ({ content: `done-${i}`, status: "completed" })),
            explanation: null,
            total: 240,
            truncated: true,
          }) as T,
        onThemeChange: () => () => {},
      });
      await new Promise((r) => setTimeout(r, 20));
      text = dom.walkNodes().map(dom.textOf).join("\n");
      expect(text).not.toContain("100%");
      expect(text).toContain("Visible Prefix");
      expect(text).toContain("125/125 visible done");
      expect(dom.walkNodes().some((n) => n.className === "progress-track")).toBe(false);
      cleanTodoTrunc();
    } finally {
      controller.abort();
      dom.restore();
    }
  });

  test("#70 manifests split snapshot vs optional_methods and panels enforce read-only peer, unavailable, owner, and capability revocation states", async () => {
    const parseReq = (plugin: string) => {
      const toml = readFileSync(join(REPO_ROOT, "plugins", plugin, "mare-plugin.toml"), "utf8");
      const parsed = Bun.TOML.parse(toml) as {
        web?: { panels?: Array<{ requires_services?: Array<{ service: string; methods?: string[]; optional_methods?: string[] }> }> };
      };
      const req = parsed.web?.panels?.[0]?.requires_services?.[0];
      expect(req).toBeDefined();
      return {
        service: req!.service,
        methods: req!.methods ?? [],
        optional_methods: req!.optional_methods ?? [],
      };
    };

    const termReq = parseReq("terminals");
    expect(termReq.methods).toEqual(["snapshot"]);
    expect(termReq.optional_methods).toEqual(["inspect", "signal"]);
    const teamReq = parseReq("team");
    expect(teamReq.methods).toEqual(["snapshot"]);
    expect(teamReq.optional_methods).toEqual(["list", "release_lease"]);
    const schedReq = parseReq("schedule");
    expect(schedReq.methods).toEqual(["snapshot"]);
    expect(schedReq.optional_methods).toEqual(["view", "history", "control", "toggle_durable"]);

    const isPanelAvailable = (req: ReturnType<typeof parseReq>, grantedMethods: string[]) =>
      req.methods.every((m) => grantedMethods.includes(`${req.service}.${m}`));

    // (2) Peer without *.snapshot remains unavailable
    expect(isPanelAvailable(termReq, ["terminals.inspect", "terminals.signal"])).toBe(false);
    expect(isPanelAvailable(teamReq, ["team.list", "team.release_lease"])).toBe(false);
    expect(isPanelAvailable(schedReq, ["schedule.view", "schedule.control"])).toBe(false);
    // Peer with *.snapshot is mount-ready cleanly
    expect(isPanelAvailable(termReq, ["terminals.snapshot"])).toBe(true);
    expect(isPanelAvailable(teamReq, ["team.snapshot"])).toBe(true);
    expect(isPanelAvailable(schedReq, ["schedule.snapshot"])).toBe(true);

    const dom = installMockDom();
    const controller = new AbortController();
    const calls: string[] = [];

    const makeCall = () => async <T>(method: string): Promise<T> => {
      calls.push(method);
      if (method === "terminals.snapshot") {
        return {
          backends: ["bash"],
          max_sessions: 4,
          foreground_signals: true,
          sessions: [{ session_id: "t-1", name: "dev", type: "bash", status: "running", screen: "hello", stop_unconfirmed: false }],
        } as T;
      }
      if (method === "terminals.inspect") {
        return { session_id: "t-1", status: "running", text: "inspected", total_lines: 1, line_begin: 1, line_end: 1, truncated: false } as T;
      }
      if (method === "team.snapshot") {
        return {
          now_ms: 1000,
          counts: { total: 1, pending: 0, ready: 0, blocked: 0, in_progress: 1, completed: 0, cancelled: 0 },
          members: [{ owner: "worker-1", active_count: 1, stale_count: 0, completed_count: 0, task_ids: ["task-1"] }],
          tasks: [
            {
              id: "task-1",
              seq: 1,
              title: "In flight task",
              status: "in_progress",
              priority: "high",
              blocked_by: [],
              blocks: [],
              unresolved_blockers: [],
              ready: false,
              blocked: false,
              owner: "worker-1",
              lease_active: true,
              lease_stale: false,
              revision: 1,
              notes: [],
              created_at_ms: 1000,
              updated_at_ms: 1000,
            },
          ],
        } as T;
      }
      if (method === "team.release_lease") {
        return { id: "task-1", status: "pending", revision: 2, updated_at_ms: 2000 } as T;
      }
      if (method === "schedule.snapshot") {
        return {
          now_ms: 1000,
          limits: {},
          loop_tasks: [{ id: "1", revision: 1, mode: "fixed", prompt: "loop", status: "active", effective_delay: 60000, delay_reason: "fixed", pending: false }],
          durable: {
            total: 1,
            items: [
              {
                revision: 1,
                status: "active",
                updated_at: "2026-12-02T00:00:00Z",
                record: { id: "d-1", title: "Job", prompt: "ping", kind: "every", scheduled_at: "2026-12-02T01:00:00Z" },
              },
            ],
          },
        } as T;
      }
      throw new Error("forbidden: " + method);
    };

    try {
      // (1) Peer with snapshot only hides inspect/write controls across terminals, team, schedule
      const roTerm = await mountTerminalsPanel({
        binding: { scope: "session", plugin: "terminals", panel_id: "sessions", instance_id: "ro-t", mount_generation: "1" },
        methods: ["terminals.snapshot"],
        theme: null,
        signal: controller.signal,
        releaseFocus() {},
        call: makeCall(),
        onThemeChange: () => () => {},
      });
      await new Promise((r) => setTimeout(r, 20));
      expect(calls).toEqual(["terminals.snapshot"]);
      expect(dom.walkNodes().some((n) => n.tagName === "button" && (n.textContent === "Inspect" || n.textContent === "SIGINT (^C)"))).toBe(false);
      roTerm();

      const roTeam = await mountTeamPanel({
        binding: { scope: "session", plugin: "team", panel_id: "board", instance_id: "ro-team", mount_generation: "1" },
        methods: ["team.snapshot"],
        theme: null,
        signal: controller.signal,
        releaseFocus() {},
        call: makeCall(),
        onThemeChange: () => () => {},
      });
      await new Promise((r) => setTimeout(r, 20));
      expect(dom.walkNodes().map(dom.textOf).join("\n")).toContain("In flight task");
      expect(dom.walkNodes().some((n) => n.tagName === "button" && n.textContent === "Release lease")).toBe(false);
      roTeam();

      const roSched = await mountSchedulePanel({
        binding: { scope: "session", plugin: "schedule", panel_id: "overview", instance_id: "ro-sched", mount_generation: "1" },
        methods: ["schedule.snapshot"],
        theme: null,
        signal: controller.signal,
        releaseFocus() {},
        call: makeCall(),
        onThemeChange: () => () => {},
      });
      await new Promise((r) => setTimeout(r, 20));
      expect(dom.walkNodes().map(dom.textOf).join("\n")).toContain("Job");
      expect(dom.walkNodes().some((n) => n.tagName === "button" && ["History", "Pause", "Resume", "Stop"].includes(n.textContent))).toBe(false);
      roSched();

      // (3) Owner retains full controls + (4) revocation remount clears action buttons cleanly
      const ownerClean = await mountTeamPanel({
        binding: { scope: "session", plugin: "team", panel_id: "board", instance_id: "owner-team", mount_generation: "1" },
        methods: ["team.snapshot", "team.list", "team.release_lease"],
        theme: null,
        signal: controller.signal,
        releaseFocus() {},
        call: makeCall(),
        onThemeChange: () => () => {},
      });
      await new Promise((r) => setTimeout(r, 20));
      expect(dom.walkNodes().some((n) => n.tagName === "button" && n.textContent === "Release lease")).toBe(true);
      ownerClean();

      const revokedClean = await mountTeamPanel({
        binding: { scope: "session", plugin: "team", panel_id: "board", instance_id: "owner-team", mount_generation: "2" },
        methods: ["team.snapshot"],
        theme: null,
        signal: controller.signal,
        releaseFocus() {},
        call: makeCall(),
        onThemeChange: () => () => {},
      });
      await new Promise((r) => setTimeout(r, 20));
      expect(dom.walkNodes().map(dom.textOf).join("\n")).toContain("In flight task");
      expect(dom.walkNodes().some((n) => n.tagName === "button" && n.textContent === "Release lease")).toBe(false);
      revokedClean();
    } finally {
      controller.abort();
      dom.restore();
    }
  });

  test("terminals panel shows 1-based tail line range, paginates older/newer/latest lines, and wraps session rows at narrow widths (#131, #132)", async () => {
    const dom = installMockDom();
    const controller = new AbortController();
    const inspectCalls: Array<{ offset: number; count: number }> = [];

    const mockCtx: MarePanelContext = {
      binding: {
        scope: "session",
        plugin: "terminals",
        panel_id: "sessions",
        instance_id: "inst-term-paging",
        mount_generation: "1",
      },
      methods: ["terminals.snapshot", "terminals.inspect", "terminals.signal"],
      theme: null,
      signal: controller.signal,
      async call<T>(method: string, params?: unknown): Promise<T> {
        if (method === "terminals.snapshot") {
          return {
            backends: ["bash"],
            max_sessions: 4,
            sessions: [
              {
                session_id: "0123456789abcdef0123456789abcdef",
                name: "long-session",
                type: "bash",
                pid: 4242,
                status: "running",
                command_exit_code: 0,
                screen: "LINE_305",
              },
            ],
          } as T;
        }
        const p = (params ?? {}) as { offset?: number; count?: number };
        const offset = p.offset ?? 0;
        const count = p.count ?? 150;
        inspectCalls.push({ offset, count });
        const total = 306;
        const end = Math.max(0, total - offset);
        const start = Math.max(0, end - count);
        const returned = end - start;
        const lines: string[] = [];
        for (let i = start + 1; i <= end; i++) {
          lines.push(`LINE_${String(i).padStart(3, "0")}`);
        }
        return {
          session_id: "0123456789abcdef0123456789abcdef",
          status: "running",
          text: lines.join("\n"),
          total_lines: total,
          line_begin: offset,
          line_end: offset + returned,
          truncated: false,
        } as T;
      },
      onThemeChange: () => () => {},
      releaseFocus() {},
    };

    try {
      const cleanup = await mountTerminalsPanel(mockCtx);
      try {
        await new Promise((r) => setTimeout(r, 20));
        expect(inspectCalls[0]).toEqual({ offset: 0, count: 150 });
        const initialText = dom.walkNodes().map(dom.textOf).join("\n");
        expect(initialText).toContain("lines 157..306 of 306 (newest)");
        expect(initialText).not.toContain("lines 0..150");

        // #132: session card metadata/Inspect row includes row-wrap class
        const inspectBtn = dom.walkNodes().find((n) => n.tagName === "button" && n.textContent === "Inspecting");
        expect(inspectBtn).toBeDefined();
        expect(inspectBtn!.parentNode!.className).toContain("row-wrap");

        // #131: click Older -> requests offset 150 and updates range to 7..156
        const olderBtn = dom.walkNodes().find((n) => n.tagName === "button" && n.textContent === "Older");
        expect(olderBtn).toBeDefined();
        expect(Boolean(olderBtn!.disabled)).toBe(false);
        olderBtn!.click();
        await new Promise((r) => setTimeout(r, 20));
        expect(inspectCalls[inspectCalls.length - 1]).toEqual({ offset: 150, count: 150 });
        const olderText = dom.walkNodes().map(dom.textOf).join("\n");
        expect(olderText).toContain("lines 7..156 of 306");
        expect(olderText).toContain("LINE_007");

        // Refresh preserves current offset (150) rather than snapping back to newest
        const refreshBtn = dom.walkNodes().find((n) => n.tagName === "button" && n.textContent === "Refresh");
        refreshBtn!.click();
        await new Promise((r) => setTimeout(r, 20));
        expect(inspectCalls[inspectCalls.length - 1]).toEqual({ offset: 150, count: 150 });

        // Click Latest -> returns to offset 0
        const latestBtn = dom.walkNodes().find((n) => n.tagName === "button" && n.textContent === "Latest");
        expect(Boolean(latestBtn!.disabled)).toBe(false);
        latestBtn!.click();
        await new Promise((r) => setTimeout(r, 20));
        expect(inspectCalls[inspectCalls.length - 1]).toEqual({ offset: 0, count: 150 });
        expect(dom.walkNodes().map(dom.textOf).join("\n")).toContain("lines 157..306 of 306 (newest)");
      } finally {
        controller.abort();
        cleanup();
      }
    } finally {
      dom.restore();
    }
  });

  test("terminals panel Older/Newer steps by returned line_end when byte truncation returns < 150 lines and SDK keeps buttons/badges nowrap", async () => {
    const uiCss = readFileSync(join(REPO_ROOT, "packages/panel-sdk/src/ui.ts"), "utf8");
    expect(uiCss).toMatch(/\.btn\s*\{[^}]*white-space:\s*nowrap/);
    expect(uiCss).toMatch(/\.badge\s*\{[^}]*white-space:\s*nowrap/);

    const dom = installMockDom();
    const controller = new AbortController();
    const inspectCalls: Array<{ offset: number; count: number }> = [];

    const mockCtx: MarePanelContext = {
      binding: {
        scope: "session",
        plugin: "terminals",
        panel_id: "sessions",
        instance_id: "inst-term-trunc-paging",
        mount_generation: "1",
      },
      methods: ["terminals.snapshot", "terminals.inspect"],
      theme: null,
      signal: controller.signal,
      async call<T>(method: string, params?: unknown): Promise<T> {
        if (method === "terminals.snapshot") {
          return {
            backends: ["bash"],
            max_sessions: 4,
            sessions: [
              {
                session_id: "trunc-sess-1",
                name: "trunc-session",
                type: "bash",
                status: "running",
                screen: "END",
              },
            ],
          } as T;
        }
        const p = (params ?? {}) as { offset?: number; count?: number };
        const offset = p.offset ?? 0;
        const count = p.count ?? 150;
        inspectCalls.push({ offset, count });
        const total = 500;
        // Simulate 256 KiB byte truncation returning only 40 lines instead of 150
        const returned = Math.min(40, Math.max(0, total - offset));
        return {
          session_id: "trunc-sess-1",
          status: "running",
          text: `OFFSET_${offset}`,
          total_lines: total,
          line_begin: offset,
          line_end: offset + returned,
          truncated: true,
        } as T;
      },
      onThemeChange: () => () => {},
      releaseFocus() {},
    };

    try {
      const cleanup = await mountTerminalsPanel(mockCtx);
      try {
        await new Promise((r) => setTimeout(r, 20));
        expect(inspectCalls[0]).toEqual({ offset: 0, count: 150 });
        const olderBtn = dom.walkNodes().find((n) => n.tagName === "button" && n.textContent === "Older");
        expect(olderBtn).toBeDefined();
        olderBtn!.click();
        await new Promise((r) => setTimeout(r, 20));
        // Must advance to line_end (40), NOT 150
        expect(inspectCalls[inspectCalls.length - 1]).toEqual({ offset: 40, count: 150 });

        const newerBtn = dom.walkNodes().find((n) => n.tagName === "button" && n.textContent === "Newer");
        expect(newerBtn).toBeDefined();
        newerBtn!.click();
        await new Promise((r) => setTimeout(r, 20));
        expect(inspectCalls[inspectCalls.length - 1]).toEqual({ offset: 0, count: 150 });
      } finally {
        controller.abort();
        cleanup();
      }
    } finally {
      dom.restore();
    }
  });

  test("schedule panel hides Pause/Resume for other-session durable tasks and displays target session_id (#158)", async () => {
    const dom = installMockDom();
    const controller = new AbortController();
    try {
      const ctx: MarePanelContext = {
        binding: {
          scope: "session",
          plugin: "schedule",
          panel_id: "overview",
          instance_id: "inst-sched-158",
          mount_generation: "gen-1",
          session_id: "sess-a",
          session_epoch: "epoch-1",
        },
        methods: ["schedule.snapshot", "schedule.history", "schedule.toggle_durable", "schedule.control"],
        theme: null,
        signal: controller.signal,
        releaseFocus() {},
        call: async <T>(method: string) => {
          if (method === "schedule.snapshot") {
            return {
              now_ms: 1000,
              limits: {},
              loop_tasks: [],
              durable: {
                total: 3,
                items: [
                  {
                    revision: 1,
                    status: "active",
                    updated_at: "2026-12-02T00:00:00Z",
                    target: { kind: "session", session_id: "sess-a" },
                    record: { id: "d-own", title: "Own Session Job", prompt: "own", kind: "every", scheduled_at: "2026-12-02T01:00:00Z" },
                  },
                  {
                    revision: 1,
                    status: "paused",
                    updated_at: "2026-12-02T00:00:00Z",
                    target: { kind: "session", session_id: "sess-b" },
                    record: { id: "d-other", title: "Other Session Job", prompt: "other", kind: "every", scheduled_at: "2026-12-02T01:00:00Z" },
                  },
                  {
                    revision: 1,
                    status: "active",
                    updated_at: "2026-12-02T00:00:00Z",
                    target: { kind: "new" },
                    record: { id: "d-new", title: "Fresh Session Job", prompt: "fresh", kind: "every", scheduled_at: "2026-12-02T01:00:00Z" },
                  },
                ],
              },
            } as T;
          }
          throw new Error("unexpected " + method);
        },
        onThemeChange: () => () => {},
      };

      const cleanup = await mountSchedulePanel(ctx);
      try {
        await new Promise((r) => setTimeout(r, 20));
        const allText = dom.walkNodes().map(dom.textOf).join("\n");
        expect(allText).toContain("sess-a");
        expect(allText).toContain("sess-b");
        expect(allText).toContain("target: new");

        const cards = dom.walkNodes().filter((n) => n.className.split(" ").includes("card"));
        const ownCard = cards.find((c) => dom.textOf(c).includes("Own Session Job"));
        const otherCard = cards.find((c) => dom.textOf(c).includes("Other Session Job"));
        const newCard = cards.find((c) => dom.textOf(c).includes("Fresh Session Job"));
        expect(ownCard).toBeDefined();
        expect(otherCard).toBeDefined();
        expect(newCard).toBeDefined();

        const buttonsIn = (root: MockNode): string[] => {
          const out: string[] = [];
          const visit = (n: MockNode) => {
            if (n.tagName === "button") out.push(n.textContent);
            for (const ch of n.children) visit(ch);
          };
          visit(root);
          return out;
        };

        expect(buttonsIn(ownCard!)).toEqual(["History", "Pause"]);
        expect(buttonsIn(otherCard!)).toEqual(["History"]);
        expect(buttonsIn(newCard!)).toEqual(["History", "Pause"]);
      } finally {
        controller.abort();
        cleanup();
      }
    } finally {
      dom.restore();
    }
  });

  test("schedule panel refreshes expanded delivery history when snapshot record_count or last_delivery advances (#159)", async () => {
    const dom = installMockDom();
    const controller = new AbortController();
    const historyCalls: Array<{ id: string; limit: number; before?: string }> = [];
    let phase = 1;

    try {
      const ctx: MarePanelContext = {
        binding: {
          scope: "session",
          plugin: "schedule",
          panel_id: "overview",
          instance_id: "inst-sched-159",
          mount_generation: "gen-1",
          session_id: "sess-1",
          session_epoch: "epoch-1",
        },
        methods: ["schedule.snapshot", "schedule.history", "schedule.toggle_durable", "schedule.control"],
        theme: null,
        signal: controller.signal,
        releaseFocus() {},
        call: async <T>(method: string, params?: unknown) => {
          if (method === "schedule.snapshot") {
            const deliveryHistory =
              phase === 1
                ? {
                    record_count: 1,
                    earlier_records_unavailable: false,
                    earlier_records_pruned: false,
                    last_delivery: { message_id: "m-1", input_id: "m-1", delivered_at: "2026-12-02T00:01:00Z" },
                  }
                : phase === 2
                  ? {
                      record_count: 2,
                      earlier_records_unavailable: false,
                      earlier_records_pruned: false,
                      last_delivery: { message_id: "m-2", input_id: "m-2", delivered_at: "2026-12-02T00:02:00Z" },
                    }
                  : {
                      record_count: 2,
                      earlier_records_unavailable: false,
                      earlier_records_pruned: true,
                      last_delivery: { message_id: "m-3", input_id: "m-3", delivered_at: "2026-12-02T00:03:00Z" },
                    };
            return {
              now_ms: 1000 * phase,
              limits: {},
              loop_tasks: [],
              durable: {
                total: 1,
                items: [
                  {
                    revision: phase,
                    status: "active",
                    updated_at: `2026-12-02T00:0${phase}:00Z`,
                    target: { kind: "session", session_id: "sess-1" },
                    delivery_history: deliveryHistory,
                    last_delivery: deliveryHistory.last_delivery,
                    record: { id: "d-1", title: "Heartbeat", prompt: "ping", kind: "every", scheduled_at: "2026-12-02T01:00:00Z" },
                  },
                ],
              },
            } as T;
          }
          if (method === "schedule.history") {
            const req = (params as { request: { id: string; limit: number; before?: string } }).request;
            historyCalls.push(req);
            if (req.before === "m-1") {
              return {
                id: req.id,
                records: [{ message_id: "m-0", input_id: "m-0", delivered_at: "2026-12-02T00:00:00Z" }],
                truncated: false,
                next_before: null,
              } as T;
            }
            if (phase === 1) {
              return {
                id: req.id,
                records: [{ message_id: "m-1", input_id: "m-1", delivered_at: "2026-12-02T00:01:00Z" }],
                truncated: false,
                next_before: "m-1",
              } as T;
            }
            if (phase === 2) {
              return {
                id: req.id,
                records: [
                  { message_id: "m-2", input_id: "m-2", delivered_at: "2026-12-02T00:02:00Z" },
                  { message_id: "m-1", input_id: "m-1", delivered_at: "2026-12-02T00:01:00Z" },
                ],
                truncated: false,
                next_before: "m-1",
              } as T;
            }
            return {
              id: req.id,
              records: [
                { message_id: "m-3", input_id: "m-3", delivered_at: "2026-12-02T00:03:00Z" },
                { message_id: "m-2", input_id: "m-2", delivered_at: "2026-12-02T00:02:00Z" },
              ],
              truncated: false,
              next_before: null,
            } as T;
          }
          throw new Error("unexpected " + method);
        },
        onThemeChange: () => () => {},
      };

      const cleanup = await mountSchedulePanel(ctx);
      try {
        await new Promise((r) => setTimeout(r, 20));
        const histBtn = dom.walkNodes().find((n) => n.tagName === "button" && n.textContent === "History");
        expect(histBtn).toBeDefined();
        histBtn!.click();
        await new Promise((r) => setTimeout(r, 20));
        expect(dom.walkNodes().map(dom.textOf).join("\n")).toContain("m-1");

        const olderBtn = dom.walkNodes().find((n) => n.tagName === "button" && n.textContent === "Load older");
        expect(olderBtn).toBeDefined();
        olderBtn!.click();
        await new Promise((r) => setTimeout(r, 20));
        expect(dom.walkNodes().map(dom.textOf).join("\n")).toContain("m-0");
        expect(historyCalls).toEqual([
          { id: "d-1", limit: 15 },
          { id: "d-1", limit: 15, before: "m-1" },
        ]);

        // Unchanged snapshot refresh must not re-fetch history or clobber pagination.
        const refreshBtn = () => dom.walkNodes().find((n) => n.tagName === "button" && n.textContent === "Refresh");
        expect(refreshBtn()).toBeDefined();
        refreshBtn()!.click();
        await new Promise((r) => setTimeout(r, 20));
        expect(historyCalls).toHaveLength(2);
        expect(dom.walkNodes().map(dom.textOf).join("\n")).toContain("m-0");

        // Phase 2: record_count increases (1 -> 2) -> re-fetches first page & resets cursor.
        phase = 2;
        refreshBtn()!.click();
        await new Promise((r) => setTimeout(r, 20));
        expect(historyCalls).toEqual([
          { id: "d-1", limit: 15 },
          { id: "d-1", limit: 15, before: "m-1" },
          { id: "d-1", limit: 15 },
        ]);
        const phase2Text = dom.walkNodes().map(dom.textOf).join("\n");
        expect(phase2Text).toContain("m-2");
        expect(phase2Text).not.toContain("m-0");
        expect(dom.walkNodes().find((n) => n.tagName === "button" && n.textContent === "Load older")).toBeDefined();

        // Phase 3: record_count stays capped at 2, but last_delivery advances (m-2 -> m-3) -> re-fetches first page.
        phase = 3;
        refreshBtn()!.click();
        await new Promise((r) => setTimeout(r, 20));
        expect(historyCalls).toEqual([
          { id: "d-1", limit: 15 },
          { id: "d-1", limit: 15, before: "m-1" },
          { id: "d-1", limit: 15 },
          { id: "d-1", limit: 15 },
        ]);
        expect(dom.walkNodes().map(dom.textOf).join("\n")).toContain("m-3");
        expect(dom.walkNodes().find((n) => n.tagName === "button" && n.textContent === "Load older")).toBeUndefined();
      } finally {
        controller.abort();
        cleanup();
      }
    } finally {
      dom.restore();
    }
  });

  test("panel-sdk host rejects duplicate in-flight call IDs and guards pendingCalls settlement (mare-web#132)", async () => {
    const windowListeners: Record<string, Array<(ev: MessageEvent) => void>> = {};
    const fakeWindow = {
      addEventListener(type: string, fn: (ev: MessageEvent) => void) {
        windowListeners[type] ??= [];
        windowListeners[type]!.push(fn);
      },
      removeEventListener(type: string, fn: (ev: MessageEvent) => void) {
        const list = windowListeners[type];
        if (!list) return;
        const idx = list.indexOf(fn);
        if (idx >= 0) list.splice(idx, 1);
      },
    } as unknown as Window;

    const attrs: Record<string, string> = {};
    const fakeContentWindow = {} as Window;
    const fakeIframe = {
      src: "",
      referrerPolicy: "",
      isConnected: false,
      contentWindow: fakeContentWindow,
      setAttribute(k: string, v: string) {
        attrs[k] = v;
      },
      getAttribute(k: string) {
        return attrs[k] ?? null;
      },
      addEventListener() {},
      removeEventListener() {},
      remove() {},
    } as unknown as HTMLIFrameElement;

    const fakeDoc = {
      activeElement: null,
      contains: () => false,
    } as unknown as Document;

    const calls: Array<{ signal: AbortSignal; resolve: (val: unknown) => void }> = [];
    const bridge = createPanelHostBridge({
      iframe: fakeIframe,
      windowObj: fakeWindow,
      documentObj: fakeDoc,
      entryUrl: "/plugins/todo/index.html",
      exactParentOrigin: "https://localhost:4321",
      connectionGeneration: 1,
      viewGeneration: 1,
      disposeAckTimeoutMs: 25,
      binding: {
        scope: "session",
        plugin: "todo",
        panel_id: "checklist",
        instance_id: "inst-dup",
        mount_generation: "gen-dup",
        session_id: "sess-1",
        session_epoch: "epoch-1",
      },
      methods: ["todo.snapshot"],
      onCall: (_method, _params, ctx) =>
        new Promise((resolve) => {
          calls.push({ signal: ctx.signal, resolve });
        }),
    });

    const ch = new MessageChannel();
    const received: Array<Record<string, unknown>> = [];
    ch.port1.onmessage = (ev: MessageEvent) => {
      const data = ev.data as Record<string, unknown>;
      received.push(data);
      if (data.type === "INIT") {
        ch.port1.postMessage({
          protocol: MARE_PANEL_PROTOCOL,
          v: MARE_PANEL_VERSION,
          type: "READY",
        });
      }
    };
    ch.port1.start();

    try {
      for (const listener of windowListeners.message ?? []) {
        listener({
          data: { protocol: MARE_PANEL_PROTOCOL, v: MARE_PANEL_VERSION, type: "HELLO" },
          origin: "null",
          source: fakeContentWindow,
          ports: [ch.port2],
        } as unknown as MessageEvent);
      }
      await bridge.ready;

      ch.port1.postMessage({
        protocol: MARE_PANEL_PROTOCOL,
        v: MARE_PANEL_VERSION,
        type: "CALL",
        id: "dup-1",
        method: "todo.snapshot",
        params: { seq: 1 },
      });
      await new Promise((r) => setTimeout(r, 15));
      expect(calls.length).toBe(1);
      const firstCall = calls[0]!;
      expect(firstCall.signal.aborted).toBe(false);

      // Duplicate in-flight call id must be rejected with duplicate_call_id and must not replace first call.
      ch.port1.postMessage({
        protocol: MARE_PANEL_PROTOCOL,
        v: MARE_PANEL_VERSION,
        type: "CALL",
        id: "dup-1",
        method: "todo.snapshot",
        params: { seq: 2 },
      });
      await new Promise((r) => setTimeout(r, 15));
      expect(calls.length).toBe(1);
      const dupErr = received.find((m) => m.type === "ERROR" && m.id === "dup-1") as
        | { error?: { code?: string } }
        | undefined;
      expect(dupErr?.error?.code).toBe("duplicate_call_id");
      expect(firstCall.signal.aborted).toBe(false);

      // CANCEL aborts first call; reusing id starts second call; stale settlement of first must not clear second.
      ch.port1.postMessage({
        protocol: MARE_PANEL_PROTOCOL,
        v: MARE_PANEL_VERSION,
        type: "CANCEL",
        id: "dup-1",
      });
      await new Promise((r) => setTimeout(r, 15));
      expect(firstCall.signal.aborted).toBe(true);

      ch.port1.postMessage({
        protocol: MARE_PANEL_PROTOCOL,
        v: MARE_PANEL_VERSION,
        type: "CALL",
        id: "dup-1",
        method: "todo.snapshot",
        params: { seq: 3 },
      });
      await new Promise((r) => setTimeout(r, 15));
      expect(calls.length).toBe(2);
      const secondCall = calls[1]!;

      firstCall.resolve({ stale: true });
      await new Promise((r) => setTimeout(r, 15));
      expect(received.some((m) => m.type === "RESULT" && m.id === "dup-1")).toBe(false);

      await bridge.dispose("test_done");
      expect(secondCall.signal.aborted).toBe(true);
    } finally {
      ch.port1.close();
    }
  });
});

interface MockNode {
  nodeType: number;
  tagName: string;
  id: string;
  className: string;
  textContent: string;
  disabled?: boolean;
  scrollTop: number;
  scrollLeft: number;
  parentNode: MockNode | null;
  children: MockNode[];
  childNodes: MockNode[];
  style: { setProperty: () => void };
  dataset: Record<string, string>;
  attributes: Record<string, string>;
  listeners: Record<string, Array<(ev: unknown) => void>>;
  setAttribute: (k: string, v: string) => void;
  getAttribute: (k: string) => string | null;
  removeAttribute: (k: string) => void;
  appendChild: (child: MockNode) => MockNode;
  insertBefore: (child: MockNode, ref: MockNode | null) => MockNode;
  replaceChild: (next: MockNode, old: MockNode) => MockNode;
  removeChild: (child: MockNode) => MockNode;
  addEventListener: (event: string, fn: (ev: unknown) => void) => void;
  focus: () => void;
  click: () => void;
  get firstChild(): MockNode | null;
  get nextSibling(): MockNode | null;
}

function installMockDom() {
  let activeEl: MockNode | null = null;
  const resetSubtreeState = (node: MockNode) => {
    node.scrollTop = 0;
    node.scrollLeft = 0;
    if (activeEl === node) activeEl = null;
    for (const c of node.children) resetSubtreeState(c);
  };
  const detach = (child: MockNode) => {
    if (child.parentNode) {
      const idx = child.parentNode.children.indexOf(child);
      if (idx >= 0) child.parentNode.children.splice(idx, 1);
      child.parentNode = null;
      resetSubtreeState(child);
    }
  };
  const makeNode = (tagName: string, nodeType = 1): MockNode => ({
    nodeType,
    tagName,
    id: "",
    className: "",
    textContent: "",
    scrollTop: 0,
    scrollLeft: 0,
    parentNode: null,
    children: [],
    get childNodes() {
      return this.children;
    },
    style: { setProperty: () => {} },
    dataset: {},
    attributes: {},
    listeners: {},
    setAttribute(k: string, v: string) {
      this.attributes[k] = v;
    },
    getAttribute(k: string) {
      return Object.hasOwn(this.attributes, k) ? this.attributes[k]! : null;
    },
    removeAttribute(k: string) {
      delete this.attributes[k];
    },
    appendChild(child: MockNode) {
      detach(child);
      child.parentNode = this;
      this.children.push(child);
      return child;
    },
    insertBefore(child: MockNode, ref: MockNode | null) {
      if (!ref) return this.appendChild(child);
      detach(child);
      const idx = this.children.indexOf(ref);
      child.parentNode = this;
      if (idx < 0) this.children.push(child);
      else this.children.splice(idx, 0, child);
      return child;
    },
    replaceChild(next: MockNode, old: MockNode) {
      const idx = this.children.indexOf(old);
      if (idx < 0) return this.appendChild(next);
      detach(next);
      old.parentNode = null;
      next.parentNode = this;
      this.children[idx] = next;
      return old;
    },
    removeChild(child: MockNode) {
      const idx = this.children.indexOf(child);
      if (idx >= 0) {
        this.children.splice(idx, 1);
        child.parentNode = null;
      }
      if (activeEl === child) activeEl = null;
      return child;
    },
    addEventListener(event: string, fn: (ev: unknown) => void) {
      this.listeners[event] ??= [];
      this.listeners[event]!.push(fn);
    },
    focus() {
      activeEl = this;
    },
    click() {
      for (const fn of this.listeners.click ?? []) fn({});
    },
    get firstChild() {
      return this.children[0] ?? null;
    },
    get nextSibling() {
      if (!this.parentNode) return null;
      const idx = this.parentNode.children.indexOf(this);
      return idx >= 0 ? this.parentNode.children[idx + 1] ?? null : null;
    },
  });

  const appRoot = makeNode("div");
  appRoot.id = "app";
  const headNode = makeNode("head");
  const bodyNode = makeNode("body");
  const docElem = makeNode("html");
  const nodesById: Record<string, MockNode> = { app: appRoot };

  const origDocument = globalThis.document;
  globalThis.document = {
    documentElement: docElem,
    head: headNode,
    body: bodyNode,
    get activeElement() {
      return activeEl;
    },
    getElementById(id: string) {
      return nodesById[id] ?? null;
    },
    createElement(tag: string) {
      return makeNode(tag, 1);
    },
    createTextNode(text: string) {
      const n = makeNode("#text", 3);
      n.textContent = text;
      return n;
    },
    addEventListener: () => {},
    removeEventListener: () => {},
  } as unknown as Document;

  const walk = (node: MockNode): MockNode[] => {
    const acc = [node];
    for (const c of node.children) acc.push(...walk(c));
    return acc;
  };

  const textOf = (node: MockNode): string =>
    node.textContent || node.children.map((c) => textOf(c)).join("");

  return {
    walkNodes: () => walk(appRoot),
    textOf,
    getActiveElement: () => activeEl,
    restore: () => {
      globalThis.document = origDocument;
    },
  };
}
