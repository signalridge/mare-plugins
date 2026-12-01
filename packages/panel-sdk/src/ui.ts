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
}
.badge {
  display: inline-flex;
  align-items: center;
  gap: 4px;
  padding: 1px 7px;
  border-radius: 999px;
  font-size: 11px;
  font-weight: 550;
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

export function el<K extends keyof HTMLElementTagNameMap>(
  tag: K,
  attrs?: {
    className?: string;
    text?: string;
    title?: string;
    type?: string;
    disabled?: boolean;
    role?: string;
    ariaLabel?: string;
    onClick?: (ev: MouseEvent) => void;
  },
  children?: Array<Node | string | null | undefined | false>,
): HTMLElementTagNameMap[K] {
  const node = document.createElement(tag);
  if (attrs) {
    if (attrs.className) node.className = attrs.className;
    if (attrs.text !== undefined) node.textContent = attrs.text;
    if (attrs.title) node.title = attrs.title;
    if (attrs.type && "type" in node) (node as HTMLButtonElement).type = attrs.type;
    if (attrs.disabled !== undefined && "disabled" in node) (node as HTMLButtonElement).disabled = attrs.disabled;
    if (attrs.role) node.setAttribute("role", attrs.role);
    if (attrs.ariaLabel) node.setAttribute("aria-label", attrs.ariaLabel);
    if (attrs.onClick) node.addEventListener("click", attrs.onClick);
  }
  if (children) {
    for (const child of children) {
      if (child === null || child === undefined || child === false) continue;
      node.appendChild(typeof child === "string" ? document.createTextNode(child) : child);
    }
  }
  return node;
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
