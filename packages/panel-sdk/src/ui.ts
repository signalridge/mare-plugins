import type { MarePanelContext } from "./client";
import { PanelSdkError } from "./protocol";
import { applyPanelThemeToDocument } from "./theme";

export const PANEL_BASE_CSS = `
:where(:root) {
  color-scheme: dark;
  --bg-app: oklch(0.16 0.014 252);
  --bg-surface: oklch(0.195 0.015 252);
  --bg-elevated: oklch(0.23 0.017 252);
  --bg-hover: oklch(0.265 0.019 252);
  --bg-code: oklch(0.145 0.014 252);
  --border: oklch(0.295 0.018 252);
  --border-strong: oklch(0.385 0.022 252);
  --text: oklch(0.92 0.012 248);
  --text-muted: oklch(0.75 0.018 248);
  --text-dim: oklch(0.64 0.018 248);
  --accent: oklch(0.74 0.145 205);
  --accent-fg: oklch(0.15 0.02 220);
  --accent-bg: color-mix(in oklch, var(--accent) 14%, transparent);
  --info: oklch(0.76 0.115 225);
  --success: oklch(0.78 0.135 156);
  --success-bg: color-mix(in oklch, var(--success) 13%, transparent);
  --warning: oklch(0.83 0.13 78);
  --warning-bg: color-mix(in oklch, var(--warning) 13%, transparent);
  --danger: oklch(0.71 0.175 18);
  --danger-bg: color-mix(in oklch, var(--danger) 13%, transparent);
}
:where(:root[data-mare-appearance="light"]) {
  color-scheme: light;
  --bg-app: oklch(0.98 0.004 250);
  --bg-surface: oklch(0.998 0.002 250);
  --bg-elevated: oklch(0.952 0.006 250);
  --bg-hover: oklch(0.925 0.008 250);
  --bg-code: oklch(0.958 0.006 250);
  --border: oklch(0.875 0.008 250);
  --border-strong: oklch(0.76 0.012 250);
  --text: oklch(0.21 0.018 252);
  --text-muted: oklch(0.42 0.018 252);
  --text-dim: oklch(0.51 0.016 252);
  --accent: oklch(0.49 0.16 212);
  --accent-fg: oklch(0.99 0.002 250);
  --accent-bg: color-mix(in oklch, var(--accent) 11%, transparent);
  --info: oklch(0.50 0.14 232);
  --success: oklch(0.47 0.14 156);
  --success-bg: color-mix(in oklch, var(--success) 11%, transparent);
  --warning: oklch(0.56 0.15 72);
  --warning-bg: color-mix(in oklch, var(--warning) 12%, transparent);
  --danger: oklch(0.52 0.19 18);
  --danger-bg: color-mix(in oklch, var(--danger) 11%, transparent);
}
* { box-sizing: border-box; }
html, body, #app {
  margin: 0;
  padding: 0;
  height: 100%;
  width: 100%;
  background: var(--bg-app);
  color: var(--text);
  font-family: ui-sans-serif, -apple-system, BlinkMacSystemFont, "Segoe UI", Roboto, sans-serif;
  font-size: 13px;
  line-height: 1.45;
  -webkit-font-smoothing: antialiased;
}
button, input, select { font: inherit; color: inherit; }
:focus-visible { outline: 2px solid var(--accent); outline-offset: 2px; }
.mono {
  font-family: ui-monospace, "SFMono-Regular", Menlo, Consolas, monospace;
  font-variant-numeric: tabular-nums;
}
.tabular { font-variant-numeric: tabular-nums; }
.panel-shell {
  display: flex;
  flex-direction: column;
  height: 100%;
  background: var(--bg-app);
  color: var(--text);
}
.panel-header {
  display: flex;
  align-items: center;
  justify-content: space-between;
  gap: 8px;
  padding: 10px 12px;
  border-bottom: 1px solid var(--border);
  background: var(--bg-surface);
  flex-shrink: 0;
}
.panel-title-wrap {
  display: flex;
  flex-direction: column;
  gap: 2px;
  min-width: 0;
}
.panel-title {
  font-size: 13px;
  font-weight: 650;
  letter-spacing: -0.01em;
  color: var(--text);
}
.panel-subtitle {
  font-size: 11px;
  color: var(--text-muted);
  white-space: nowrap;
  overflow: hidden;
  text-overflow: ellipsis;
}
.panel-actions {
  display: flex;
  align-items: center;
  gap: 6px;
  flex-shrink: 0;
}
.panel-body {
  flex: 1 1 auto;
  overflow-y: auto;
  padding: 10px 12px 16px;
  display: flex;
  flex-direction: column;
  gap: 10px;
}
.btn {
  display: inline-flex;
  align-items: center;
  gap: 4px;
  padding: 4px 9px;
  border-radius: 6px;
  border: 1px solid var(--border);
  background: var(--bg-elevated);
  color: var(--text);
  font-size: 11px;
  font-weight: 500;
  white-space: nowrap;
  cursor: pointer;
  transition: background 120ms ease, border-color 120ms ease;
}
.btn:hover:not(:disabled) {
  background: var(--bg-hover);
  border-color: var(--border-strong);
}
.btn:disabled { opacity: 0.48; cursor: not-allowed; }
.btn-accent {
  background: var(--accent-bg);
  border-color: color-mix(in oklch, var(--accent) 45%, transparent);
  color: var(--accent);
}
.btn-danger {
  background: var(--danger-bg);
  border-color: color-mix(in oklch, var(--danger) 45%, transparent);
  color: var(--danger);
}
.btn-sm { padding: 2px 7px; font-size: 11px; }
.card {
  border: 1px solid var(--border);
  border-radius: 8px;
  background: var(--bg-surface);
  padding: 9px 10px;
  display: flex;
  flex-direction: column;
  gap: 6px;
}
.card.is-selected {
  border-color: var(--accent);
  box-shadow: inset 0 0 0 1px color-mix(in oklch, var(--accent) 30%, transparent);
}
.row {
  display: flex;
  align-items: center;
  justify-content: space-between;
  gap: 8px;
}
.row-wrap {
  display: flex;
  align-items: center;
  flex-wrap: wrap;
  gap: 6px;
  min-width: 0;
  max-width: 100%;
  overflow-wrap: anywhere;
}
.badge {
  display: inline-flex;
  align-items: center;
  gap: 4px;
  padding: 1px 7px;
  border-radius: 999px;
  font-size: 11px;
  font-weight: 550;
  white-space: nowrap;
  border: 1px solid var(--border);
  background: var(--bg-elevated);
  color: var(--text-muted);
}
.badge-accent { background: var(--accent-bg); color: var(--accent); border-color: color-mix(in oklch, var(--accent) 36%, transparent); }
.badge-success { background: var(--success-bg); color: var(--success); border-color: color-mix(in oklch, var(--success) 36%, transparent); }
.badge-warning { background: var(--warning-bg); color: var(--warning); border-color: color-mix(in oklch, var(--warning) 36%, transparent); }
.badge-danger { background: var(--danger-bg); color: var(--danger); border-color: color-mix(in oklch, var(--danger) 36%, transparent); }
.badge-info { background: color-mix(in oklch, var(--info) 14%, transparent); color: var(--info); border-color: color-mix(in oklch, var(--info) 36%, transparent); }
.progress-track {
  width: 100%;
  height: 6px;
  border-radius: 999px;
  background: var(--bg-elevated);
  overflow: hidden;
  border: 1px solid var(--border);
}
.progress-fill {
  height: 100%;
  background: var(--accent);
  transition: width 180ms ease;
}
.progress-fill.is-done { background: var(--success); }
.progress-fill.is-danger { background: var(--danger); }
.tabs {
  display: flex;
  align-items: center;
  gap: 4px;
  flex-wrap: wrap;
}
.tab {
  padding: 3px 9px;
  border-radius: 6px;
  border: 1px solid transparent;
  background: transparent;
  color: var(--text-muted);
  font-size: 11px;
  font-weight: 550;
  cursor: pointer;
}
.tab:hover { background: var(--bg-elevated); color: var(--text); }
.tab.is-active {
  background: var(--accent-bg);
  color: var(--accent);
  border-color: color-mix(in oklch, var(--accent) 35%, transparent);
}
.empty-state {
  padding: 20px 14px;
  border: 1px dashed var(--border);
  border-radius: 8px;
  text-align: center;
  color: var(--text-muted);
  background: var(--bg-surface);
  font-size: 12px;
}
.error-banner {
  padding: 8px 10px;
  border-radius: 7px;
  border: 1px solid color-mix(in oklch, var(--danger) 42%, transparent);
  background: var(--danger-bg);
  color: var(--danger);
  font-size: 12px;
}
.code-box {
  background: var(--bg-code);
  border: 1px solid var(--border);
  border-radius: 6px;
  padding: 8px 10px;
  font-family: ui-monospace, "SFMono-Regular", Menlo, Consolas, monospace;
  font-size: 11px;
  line-height: 1.45;
  white-space: pre-wrap;
  word-break: break-word;
  overflow-x: auto;
  max-height: 260px;
  overflow-y: auto;
  color: var(--text);
}
.muted { color: var(--text-muted); }
.dim { color: var(--text-dim); }
.section-label {
  font-size: 11px;
  font-weight: 600;
  text-transform: uppercase;
  letter-spacing: 0.04em;
  color: var(--text-dim);
}
`;

export interface ElementAttrs {
  key?: string;
  className?: string;
  text?: string;
  title?: string;
  type?: "button" | "submit" | "reset";
  disabled?: boolean;
  role?: string;
  ariaLabel?: string;
  ariaBusy?: boolean;
  onClick?: (ev: MouseEvent) => void;
}

const clickHandlers = new WeakMap<Node, (ev: MouseEvent) => void>();
const boundClickNodes = new WeakSet<Node>();

function bindClickHandler(node: HTMLElement, handler: (ev: MouseEvent) => void): void {
  clickHandlers.set(node, handler);
  if (!boundClickNodes.has(node)) {
    boundClickNodes.add(node);
    node.addEventListener("click", (ev: Event) => {
      clickHandlers.get(node)?.(ev as MouseEvent);
    });
  }
}

export function el<K extends keyof HTMLElementTagNameMap>(
  tag: K,
  attrs?: ElementAttrs,
  children?: Array<Node | string | null | undefined | false>,
): HTMLElementTagNameMap[K] {
  const node = document.createElement(tag);
  if (attrs) {
    if (attrs.key !== undefined && node.dataset) node.dataset.panelKey = attrs.key;
    if (attrs.className) node.className = attrs.className;
    if (attrs.text !== undefined) node.textContent = attrs.text;
    if (attrs.title) node.title = attrs.title;
    if (attrs.type && "type" in node) (node as HTMLButtonElement).type = attrs.type;
    if (attrs.disabled !== undefined && "disabled" in node) (node as HTMLButtonElement).disabled = attrs.disabled;
    if (attrs.role) node.setAttribute("role", attrs.role);
    if (attrs.ariaLabel) node.setAttribute("aria-label", attrs.ariaLabel);
    if (attrs.ariaBusy !== undefined) node.setAttribute("aria-busy", attrs.ariaBusy ? "true" : "false");
    if (attrs.onClick) bindClickHandler(node, attrs.onClick);
  }
  if (children) {
    for (const child of children) {
      if (child === null || child === undefined || child === false) continue;
      node.appendChild(typeof child === "string" ? document.createTextNode(child) : child);
    }
  }
  return node;
}

function nodeKeyOf(node: Node): string | undefined {
  if (node.nodeType !== 1) return undefined;
  return (node as HTMLElement).dataset?.panelKey;
}

function nodeTagKey(node: Node): string {
  return node.nodeType === 1 ? (node as Element).tagName.toLowerCase() : `#${node.nodeType}`;
}

function syncAttr(cur: HTMLElement, next: HTMLElement, name: string): void {
  if (typeof cur.getAttribute !== "function" || typeof next.getAttribute !== "function") return;
  const val = next.getAttribute(name);
  const prev = cur.getAttribute(name);
  if (val === null) {
    if (prev !== null && typeof cur.removeAttribute === "function") cur.removeAttribute(name);
  } else if (prev !== val) {
    cur.setAttribute(name, val);
  }
}

function patchNode(cur: Node, next: Node): void {
  if (cur.nodeType === 3 || next.nodeType === 3) {
    if (cur.textContent !== next.textContent) {
      cur.textContent = next.textContent ?? "";
    }
    return;
  }

  const curEl = cur as HTMLElement;
  const nextEl = next as HTMLElement;

  if (curEl.className !== nextEl.className) curEl.className = nextEl.className;
  if (curEl.title !== nextEl.title) curEl.title = nextEl.title;
  if ("disabled" in curEl && "disabled" in nextEl) {
    const curBtn = curEl as HTMLButtonElement;
    const nextBtn = nextEl as HTMLButtonElement;
    if (curBtn.disabled !== nextBtn.disabled) curBtn.disabled = nextBtn.disabled;
  }
  syncAttr(curEl, nextEl, "role");
  syncAttr(curEl, nextEl, "aria-label");
  syncAttr(curEl, nextEl, "aria-busy");
  if (curEl.style && nextEl.style && curEl.style.width !== nextEl.style.width) {
    curEl.style.width = nextEl.style.width;
  }

  const nextClick = clickHandlers.get(nextEl);
  if (nextClick) {
    bindClickHandler(curEl, nextClick);
  } else {
    clickHandlers.delete(curEl);
  }

  const prevTop = curEl.scrollTop ?? 0;
  const prevLeft = curEl.scrollLeft ?? 0;

  const curKids = Array.from(curEl.childNodes ?? []);
  const nextKids = Array.from(nextEl.childNodes ?? []);
  if (curKids.length === 0 && nextKids.length === 0) {
    if (curEl.textContent !== nextEl.textContent) {
      curEl.textContent = nextEl.textContent ?? "";
    }
  } else {
    patchChildren(curEl, nextKids);
  }

  if (prevTop > 0) curEl.scrollTop = prevTop;
  if (prevLeft > 0) curEl.scrollLeft = prevLeft;
}

export function patchChildren(
  parent: HTMLElement,
  nextChildren: Array<Node | string | null | undefined | false>,
): void {
  const nextNodes: Node[] = [];
  for (const item of nextChildren) {
    if (item === null || item === undefined || item === false) continue;
    nextNodes.push(typeof item === "string" ? document.createTextNode(item) : item);
  }

  const prevTop = parent.scrollTop ?? 0;
  const prevLeft = parent.scrollLeft ?? 0;

  const existing = Array.from(parent.childNodes ?? []);
  const keyedPool = new Map<string, Node>();
  const unkeyedPool: Node[] = [];

  for (const node of existing) {
    const k = nodeKeyOf(node);
    if (k !== undefined && !keyedPool.has(k)) {
      keyedPool.set(k, node);
    } else {
      unkeyedPool.push(node);
    }
  }

  const used = new Set<Node>();
  let unkeyedIdx = 0;

  const takeMatch = (nextNode: Node): Node | null => {
    const k = nodeKeyOf(nextNode);
    const wantTag = nodeTagKey(nextNode);
    if (k !== undefined) {
      const candidate = keyedPool.get(k);
      if (candidate && !used.has(candidate) && nodeTagKey(candidate) === wantTag) {
        used.add(candidate);
        return candidate;
      }
      return null;
    }
    for (let i = unkeyedIdx; i < unkeyedPool.length; i += 1) {
      const candidate = unkeyedPool[i]!;
      if (used.has(candidate)) continue;
      if (nodeTagKey(candidate) === wantTag) {
        used.add(candidate);
        if (i === unkeyedIdx) unkeyedIdx += 1;
        return candidate;
      }
      // Keep positional stability if tags diverge without keys.
      break;
    }
    return null;
  };

  const matches = nextNodes.map((nextNode) => takeMatch(nextNode));

  // Remove unused existing nodes before positioning surviving nodes so
  // removing a preceding sibling never forces live nodes to be re-inserted.
  for (const node of existing) {
    if (!used.has(node) && node.parentNode === parent) {
      parent.removeChild(node);
    }
  }

  let cursor: Node | null = parent.firstChild;
  for (let i = 0; i < nextNodes.length; i += 1) {
    const nextNode = nextNodes[i]!;
    const match = matches[i] ?? null;
    if (match) {
      patchNode(match, nextNode);
      if (match !== cursor) {
        parent.insertBefore(match, cursor);
      } else {
        cursor = cursor.nextSibling;
      }
    } else {
      parent.insertBefore(nextNode, cursor);
    }
  }

  if (prevTop > 0) parent.scrollTop = prevTop;
  if (prevLeft > 0) parent.scrollLeft = prevLeft;
}

export interface PanelShellController {
  readonly bodyEl: HTMLElement;
  setHeader(subtitle: string, loading: boolean): void;
  renderBody(renderKey: string, buildBody: () => Array<Node | string | null | undefined | false>): void;
  dispose(): void;
}

export function createPanelShell(
  root: HTMLElement,
  opts: { title: string; onRefresh: () => void },
): PanelShellController {
  const subtitleEl = el("div", { className: "panel-subtitle tabular", text: "" });
  const refreshBtn = el("button", {
    key: "panel-refresh",
    className: "btn",
    type: "button",
    text: "Refresh",
    onClick: opts.onRefresh,
  });
  const bodyEl = el("div", { className: "panel-body" });
  const shell = el("div", { className: "panel-shell" }, [
    el("div", { className: "panel-header" }, [
      el("div", { className: "panel-title-wrap" }, [
        el("div", { className: "panel-title", text: opts.title }),
        subtitleEl,
      ]),
      el("div", { className: "panel-actions" }, [refreshBtn]),
    ]),
    bodyEl,
  ]);

  clear(root);
  root.appendChild(shell);

  let lastSubtitle: string | null = null;
  let lastLoading: boolean | null = null;
  let lastBodyKey: string | null = null;

  return {
    bodyEl,
    setHeader(subtitle: string, loading: boolean): void {
      if (subtitle !== lastSubtitle) {
        lastSubtitle = subtitle;
        subtitleEl.textContent = subtitle;
      }
      if (loading !== lastLoading) {
        lastLoading = loading;
        const label = loading ? "Refreshing…" : "Refresh";
        if (refreshBtn.textContent !== label) refreshBtn.textContent = label;
        refreshBtn.setAttribute("aria-busy", loading ? "true" : "false");
      }
    },
    renderBody(renderKey: string, buildBody: () => Array<Node | string | null | undefined | false>): void {
      if (renderKey === lastBodyKey) return;
      lastBodyKey = renderKey;
      patchChildren(bodyEl, buildBody());
    },
    dispose(): void {
      lastBodyKey = null;
      lastSubtitle = null;
      lastLoading = null;
      clear(root);
    },
  };
}

export function clear(node: HTMLElement): void {
  while (node.firstChild) {
    node.removeChild(node.firstChild);
  }
}

export function ensureBaseStyles(doc: Document = document): void {
  if (doc.getElementById("mare-panel-base-styles")) return;
  const style = doc.createElement("style");
  style.id = "mare-panel-base-styles";
  style.textContent = PANEL_BASE_CSS;
  doc.head?.appendChild(style);
}

export function resolvePanelMethod(ctx: MarePanelContext, fullMethod: string): string {
  if (ctx.methods.includes(fullMethod)) return fullMethod;
  const dot = fullMethod.indexOf(".");
  if (dot >= 0) {
    const shortName = fullMethod.slice(dot + 1);
    if (ctx.methods.includes(shortName)) return shortName;
  }
  return fullMethod;
}

export function hasPanelMethod(ctx: MarePanelContext, fullMethod: string): boolean {
  const dot = fullMethod.indexOf(".");
  const shortName = dot >= 0 ? fullMethod.slice(dot + 1) : fullMethod;
  return ctx.methods.includes(fullMethod) || ctx.methods.includes(shortName);
}

export async function callPanelMethod<T = unknown>(
  ctx: MarePanelContext,
  fullMethod: string,
  params?: unknown,
): Promise<T> {
  const target = resolvePanelMethod(ctx, fullMethod);
  return ctx.call<T>(target, params, { signal: ctx.signal });
}

export function formatDurationMs(ms: number | null | undefined): string {
  if (typeof ms !== "number" || !Number.isFinite(ms) || ms < 0) return "—";
  const sec = Math.floor(ms / 1000);
  if (sec < 60) return `${sec}s`;
  const min = Math.floor(sec / 60);
  if (min < 60) return `${min}m ${sec % 60}s`;
  const hr = Math.floor(min / 60);
  return `${hr}h ${min % 60}m`;
}

export function formatRelativeTimeMs(targetMs: number | null | undefined, nowMs: number): string {
  if (typeof targetMs !== "number" || !Number.isFinite(targetMs)) return "—";
  const diff = targetMs - nowMs;
  const abs = Math.abs(diff);
  if (abs < 1000) return "now";
  const label = formatDurationMs(abs);
  if (diff < 0) return `${label} ago`;
  return `in ${label}`;
}

export function formatError(err: unknown): string {
  if (err instanceof PanelSdkError) {
    return `${err.code}: ${err.message}`;
  }
  if (err instanceof Error) {
    return err.message;
  }
  return String(err);
}

export function setupPanelLifecycle(
  ctx: MarePanelContext,
  refreshFn: () => Promise<void> | void,
  pollIntervalMs = 2500,
): () => void {
  ensureBaseStyles();
  applyPanelThemeToDocument(ctx.theme);
  const unsubTheme = ctx.onThemeChange((theme) => {
    applyPanelThemeToDocument(theme);
  });

  const onKeyDown = (ev: KeyboardEvent): void => {
    if (ev.key === "Escape") {
      ev.preventDefault();
      ctx.releaseFocus("escape");
    }
  };
  document.addEventListener("keydown", onKeyDown);

  const initTimer = setTimeout(() => {
    if (ctx.signal.aborted) return;
    void refreshFn();
  }, 0);

  let timer: ReturnType<typeof setInterval> | undefined;
  if (pollIntervalMs > 0) {
    timer = setInterval(() => {
      if (ctx.signal.aborted) return;
      void refreshFn();
    }, pollIntervalMs);
  }

  return () => {
    clearTimeout(initTimer);
    if (timer !== undefined) {
      clearInterval(timer);
      timer = undefined;
    }
    document.removeEventListener("keydown", onKeyDown);
    unsubTheme();
  };
}

export function renderStandaloneFallback(title: string, err: unknown): void {
  ensureBaseStyles();
  const root = document.getElementById("app") ?? document.body;
  clear(root);
  root.appendChild(
    el("div", { className: "panel-shell" }, [
      el("div", { className: "panel-header" }, [
        el("div", { className: "panel-title-wrap" }, [
          el("div", { className: "panel-title", text: title }),
          el("div", { className: "panel-subtitle", text: "Standalone preview mode" }),
        ]),
      ]),
      el("div", { className: "panel-body" }, [
        el("div", {
          className: "empty-state",
          text: `Awaiting Mare PanelHost handshake (${formatError(err)}).`,
        }),
      ]),
    ]),
  );
}
