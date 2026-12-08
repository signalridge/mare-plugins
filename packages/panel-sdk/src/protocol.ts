import type { SanitizedThemeSnapshot } from "./theme";

export const MARE_PANEL_PROTOCOL = "mare.panel/1" as const;
export const MARE_PANEL_VERSION = 1 as const;

export const DEFAULT_HANDSHAKE_TIMEOUT_MS = 10_000;
export const DEFAULT_DISPOSE_ACK_TIMEOUT_MS = 500;

export type PanelScope = "session" | "host";
export type FocusReleaseDirection = "next" | "prev" | "escape";

export interface SessionPanelBinding {
  scope: "session";
  plugin: string;
  panel_id: string;
  instance_id: string;
  mount_generation: string;
  session_id: string;
  session_epoch: string;
}

export interface HostPanelBinding {
  scope: "host";
  plugin: string;
  panel_id: string;
  instance_id: string;
  mount_generation: string;
}

export type PanelBinding = SessionPanelBinding | HostPanelBinding;

export interface PanelRpcErrorPayload {
  code: string;
  message: string;
  data?: unknown;
}

export interface PanelHelloMessage {
  protocol: typeof MARE_PANEL_PROTOCOL;
  v: typeof MARE_PANEL_VERSION;
  type: "HELLO";
  nonce?: string;
}

export interface PanelInitMessage {
  protocol: typeof MARE_PANEL_PROTOCOL;
  v: typeof MARE_PANEL_VERSION;
  type: "INIT";
  binding: PanelBinding;
  methods: string[];
  theme: SanitizedThemeSnapshot | null;
}

export interface PanelResultMessage {
  protocol: typeof MARE_PANEL_PROTOCOL;
  v: typeof MARE_PANEL_VERSION;
  type: "RESULT";
  id: string;
  result: unknown;
}

export interface PanelPortErrorMessage {
  protocol: typeof MARE_PANEL_PROTOCOL;
  v: typeof MARE_PANEL_VERSION;
  type: "ERROR";
  id?: string;
  error: PanelRpcErrorPayload;
}

export interface PanelThemeMessage {
  protocol: typeof MARE_PANEL_PROTOCOL;
  v: typeof MARE_PANEL_VERSION;
  type: "THEME";
  theme: SanitizedThemeSnapshot;
}

export interface PanelDisposeMessage {
  protocol: typeof MARE_PANEL_PROTOCOL;
  v: typeof MARE_PANEL_VERSION;
  type: "DISPOSE";
  reason?: string;
}

export interface PanelReadyMessage {
  protocol: typeof MARE_PANEL_PROTOCOL;
  v: typeof MARE_PANEL_VERSION;
  type: "READY";
}

export interface PanelMountErrorMessage {
  protocol: typeof MARE_PANEL_PROTOCOL;
  v: typeof MARE_PANEL_VERSION;
  type: "ERROR";
  code: string;
  message?: string;
}

export interface PanelCallMessage {
  protocol: typeof MARE_PANEL_PROTOCOL;
  v: typeof MARE_PANEL_VERSION;
  type: "CALL";
  id: string;
  method: string;
  params?: unknown;
}

export interface PanelCancelMessage {
  protocol: typeof MARE_PANEL_PROTOCOL;
  v: typeof MARE_PANEL_VERSION;
  type: "CANCEL";
  id: string;
}

export interface PanelFocusReleaseMessage {
  protocol: typeof MARE_PANEL_PROTOCOL;
  v: typeof MARE_PANEL_VERSION;
  type: "FOCUS_RELEASE";
  direction?: FocusReleaseDirection;
}

export interface PanelDisposedMessage {
  protocol: typeof MARE_PANEL_PROTOCOL;
  v: typeof MARE_PANEL_VERSION;
  type: "DISPOSED";
}

export type HostToPanelPortMessage =
  | PanelInitMessage
  | PanelResultMessage
  | PanelPortErrorMessage
  | PanelThemeMessage
  | PanelDisposeMessage;

export type PanelToHostPortMessage =
  | PanelReadyMessage
  | PanelMountErrorMessage
  | PanelCallMessage
  | PanelCancelMessage
  | PanelFocusReleaseMessage
  | PanelDisposedMessage;

export class PanelSdkError extends Error {
  override readonly name = "PanelSdkError";
  constructor(
    readonly code: string,
    message: string,
    readonly data?: unknown,
  ) {
    super(message);
  }
}

export function isPlainObject(value: unknown): value is Record<string, unknown> {
  return typeof value === "object" && value !== null && !Array.isArray(value);
}

export function isPanelProtocolEnvelope(
  value: unknown,
): value is { protocol: string; v: number; type: string; [k: string]: unknown } {
  return (
    isPlainObject(value) &&
    value.protocol === MARE_PANEL_PROTOCOL &&
    value.v === MARE_PANEL_VERSION &&
    typeof value.type === "string"
  );
}

export function validateExactParentOrigin(origin: string): string {
  if (typeof origin !== "string" || origin.length === 0 || origin === "*" || origin === "null") {
    throw new PanelSdkError("invalid_origin", "Parent origin must be a concrete http(s) origin");
  }
  let parsed: URL;
  try {
    parsed = new URL(origin);
  } catch {
    throw new PanelSdkError("invalid_origin", "Parent origin is not a valid URL");
  }
  if (
    (parsed.protocol !== "http:" && parsed.protocol !== "https:") ||
    parsed.origin !== origin ||
    parsed.origin === "null"
  ) {
    throw new PanelSdkError("invalid_origin", "Parent origin must be an exact scheme://host[:port] origin");
  }
  return parsed.origin;
}

export function sanitizePanelBinding(binding: PanelBinding): PanelBinding {
  if (!binding || typeof binding !== "object") {
    throw new PanelSdkError("invalid_binding", "Panel binding is required");
  }
  const base = {
    plugin: String(binding.plugin ?? ""),
    panel_id: String(binding.panel_id ?? ""),
    instance_id: String(binding.instance_id ?? ""),
    mount_generation: String(binding.mount_generation ?? ""),
  };
  if (!base.plugin || !base.panel_id || !base.instance_id || !base.mount_generation) {
    throw new PanelSdkError("invalid_binding", "Panel binding is missing required identity fields");
  }
  if (binding.scope === "host") {
    return Object.freeze({
      scope: "host",
      ...base,
    });
  }
  if (binding.scope === "session") {
    if (!binding.session_id || !binding.session_epoch) {
      throw new PanelSdkError("invalid_binding", "Session panel binding requires session_id and session_epoch");
    }
    return Object.freeze({
      scope: "session",
      ...base,
      session_id: String(binding.session_id),
      session_epoch: String(binding.session_epoch),
    });
  }
  throw new PanelSdkError("invalid_binding", "Panel binding scope must be 'session' or 'host'");
}

const FRAGMENT_ORIGIN_KEY = "mare_origin";

export function buildPanelEntryUrl(
  entryUrl: string,
  exactParentOrigin?: string,
): string {
  if (typeof entryUrl !== "string" || !entryUrl.trim()) {
    throw new PanelSdkError("invalid_entry_url", "Panel entry URL is missing");
  }
  const base = entryUrl.trim().split("#")[0]!;
  if (!base) {
    throw new PanelSdkError("invalid_entry_url", "Panel entry URL is missing");
  }
  if (exactParentOrigin === undefined) {
    return base;
  }
  const params = new URLSearchParams();
  params.set(FRAGMENT_ORIGIN_KEY, validateExactParentOrigin(exactParentOrigin));
  return `${base}#${params.toString()}`;
}

export function extractAndClearPanelBootstrap(win?: {
  location: Pick<Location, "hash" | "pathname" | "search">;
  history?: Pick<History, "replaceState">;
}): { parentOrigin?: string } {
  const target = win ?? (typeof window !== "undefined" ? window : undefined);
  if (!target?.location) {
    throw new PanelSdkError("missing_location", "Window location is unavailable");
  }

  const rawHash = target.location.hash || "";

  // Immediately strip the hash so bootstrap parameters never linger on error paths.
  try {
    target.history?.replaceState(null, "", `${target.location.pathname}${target.location.search}`);
  } catch {
    // Opaque origins may disallow replaceState in some engines; clear hash directly below.
  }
  if (target.location.hash) {
    try {
      (target.location as Location).hash = "";
    } catch {
      // Ignore read-only mock location objects in tests.
    }
  }

  const trimmed = rawHash.startsWith("#") ? rawHash.slice(1) : rawHash;
  let parentOrigin: string | undefined;

  if (trimmed.includes("=")) {
    const params = new URLSearchParams(trimmed);
    const rawOrigin = params.get(FRAGMENT_ORIGIN_KEY);
    if (rawOrigin !== null && rawOrigin.length > 0) {
      parentOrigin = validateExactParentOrigin(rawOrigin);
    }
  }

  return parentOrigin ? { parentOrigin } : {};
}
