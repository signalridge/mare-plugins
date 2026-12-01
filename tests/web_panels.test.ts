import { describe, expect, test } from "bun:test";
import { existsSync, readFileSync, readdirSync } from "node:fs";
import { join, resolve } from "node:path";
import {
  MARE_PANEL_PROTOCOL,
  MARE_PANEL_VERSION,
  buildPanelEntryUrl,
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
      "0123456789abcdef0123456789abcdef",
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
        "0123456789abcdef0123456789abcdef",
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
});

interface MockNode {
  tagName: string;
  id: string;
  className: string;
  textContent: string;
  disabled?: boolean;
  children: MockNode[];
  style: { setProperty: () => void };
  dataset: Record<string, string>;
  listeners: Record<string, Array<(ev: unknown) => void>>;
  setAttribute: () => void;
  appendChild: (child: MockNode) => MockNode;
  removeChild: (child: MockNode) => void;
  addEventListener: (event: string, fn: (ev: unknown) => void) => void;
  click: () => void;
  get firstChild(): MockNode | null;
}

function installMockDom() {
  const makeNode = (tagName: string): MockNode => ({
    tagName,
    id: "",
    className: "",
    textContent: "",
    children: [],
    style: { setProperty: () => {} },
    dataset: {},
    listeners: {},
    setAttribute: () => {},
    appendChild(child: MockNode) {
      this.children.push(child);
      return child;
    },
    removeChild(child: MockNode) {
      const idx = this.children.indexOf(child);
      if (idx >= 0) this.children.splice(idx, 1);
    },
    addEventListener(event: string, fn: (ev: unknown) => void) {
      this.listeners[event] ??= [];
      this.listeners[event]!.push(fn);
    },
    click() {
      for (const fn of this.listeners.click ?? []) fn({});
    },
    get firstChild() {
      return this.children[0] ?? null;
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
    getElementById(id: string) {
      return nodesById[id] ?? null;
    },
    createElement(tag: string) {
      return makeNode(tag);
    },
    createTextNode(text: string) {
      const n = makeNode("#text");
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
    restore: () => {
      globalThis.document = origDocument;
    },
  };
}
