import {
  DEFAULT_DISPOSE_ACK_TIMEOUT_MS,
  DEFAULT_HANDSHAKE_TIMEOUT_MS,
  MARE_PANEL_PROTOCOL,
  MARE_PANEL_VERSION,
  PanelSdkError,
  buildPanelEntryUrl,
  isPanelProtocolEnvelope,
  isPlainObject,
  sanitizePanelBinding,
  validateExactParentOrigin,
  type FocusReleaseDirection,
  type PanelBinding,
  type PanelInitMessage,
  type PanelPortErrorMessage,
  type PanelResultMessage,
  type PanelThemeMessage,
} from "./protocol";
import {
  sanitizeThemeSnapshot,
  type PanelThemeSnapshotInput,
  type SanitizedThemeSnapshot,
} from "./theme";

export type PanelHostState =
  | "handshaking"
  | "init_sent"
  | "ready"
  | "error"
  | "disposing"
  | "disposed";

export type HandshakeRejectionReason =
  | "wrong_source"
  | "wrong_origin"
  | "wrong_protocol"
  | "replayed_hello"
  | "invalid_ports"
  | "not_handshaking";

export interface PanelCallContext {
  signal: AbortSignal;
  instanceId: string;
  connectionGeneration: number;
  viewGeneration: number;
  mountGeneration: string;
  binding: PanelBinding;
}

/**
 * Temporary URL-fragment compat placeholder for pre-v2 `mare-plugins` bundles whose
 * embedded client checks `mare_nonce` (>=32 chars) during mount. The v2 host bridge
 * neither generates nor checks nonces; remove once `mare-plugins#135` rebuilds panels.
 */
const LEGACY_PANEL_COMPAT_NONCE = "mare_panel_v1_compat_bootstrap_0000";

export interface PanelHostBridgeOptions {
  container?: HTMLElement | null;
  iframe?: HTMLIFrameElement;
  iframeTitle?: string;
  entryUrl: string;
  exactParentOrigin: string;
  binding: PanelBinding;
  methods: readonly string[];
  theme?: PanelThemeSnapshotInput | SanitizedThemeSnapshot | null;
  connectionGeneration: number;
  viewGeneration: number;
  triggerElement?: HTMLElement | null | (() => HTMLElement | null | undefined);
  slotContainer?: HTMLElement | null;
  handshakeTimeoutMs?: number;
  disposeAckTimeoutMs?: number;
  windowObj?: Window;
  documentObj?: Document;
  onCall: (method: string, params: unknown, ctx: PanelCallContext) => Promise<unknown> | unknown;
  onReady?: () => void;
  onError?: (err: PanelSdkError) => void;
  onHandshakeRejected?: (reason: HandshakeRejectionReason) => void;
  onCloseInstance?: (info: { instanceId: string; reason: string }) => void;
  onFocusRestored?: (target: HTMLElement) => void;
}

export interface PanelHostBridge {
  readonly iframe: HTMLIFrameElement;
  readonly contentWindow: Window | null;
  readonly instanceId: string;
  readonly mountGeneration: string;
  readonly connectionGeneration: number;
  readonly viewGeneration: number;
  readonly state: PanelHostState;
  readonly ready: Promise<void>;
  updateTheme(theme: PanelThemeSnapshotInput | SanitizedThemeSnapshot): boolean;
  dispose(reason?: string): Promise<void>;
}

function toPanelErrorPayload(err: unknown): { code: string; message: string; data?: unknown } {
  if (err instanceof PanelSdkError) {
    return {
      code: err.code,
      message: err.message,
      ...(err.data !== undefined ? { data: err.data } : {}),
    };
  }
  if (isPlainObject(err)) {
    const code = typeof err.code === "string" && err.code ? err.code : "call_failed";
    const message = typeof err.message === "string" && err.message ? err.message : "Panel call failed";
    return {
      code,
      message,
      ...(err.data !== undefined ? { data: err.data } : {}),
    };
  }
  if (err instanceof Error) {
    return { code: "call_failed", message: err.message || "Panel call failed" };
  }
  return { code: "call_failed", message: "Panel call failed" };
}

function isFocusableAttached(el: HTMLElement | null | undefined, doc: Document): el is HTMLElement {
  if (!el || !el.isConnected || !doc.contains(el)) return false;
  if ((el as HTMLButtonElement).disabled === true) return false;
  if (typeof el.closest === "function" && el.closest("[inert], [hidden], [aria-hidden='true']")) {
    return false;
  }
  return true;
}

/**
 * Create a sandboxed iframe host bridge for the `mare.panel/1` isolation protocol.
 * Guarantees opaque-origin `sandbox="allow-scripts"`, strict `event.source` + `"null"`
 * origin verification, `MessageChannel` port transfer, bounded handshake/dispose timeouts,
 * and synchronous one-way `dispose()`.
 */
export function createPanelHostBridge(options: PanelHostBridgeOptions): PanelHostBridge {
  const win = options.windowObj ?? window;
  const doc = options.documentObj ?? win.document;
  const exactParentOrigin = validateExactParentOrigin(options.exactParentOrigin);
  const v2EntryUrl = buildPanelEntryUrl(options.entryUrl, exactParentOrigin);
  const binding = sanitizePanelBinding(options.binding);
  const allowedMethods = new Set(options.methods.filter((m) => typeof m === "string" && m.length > 0));

  const handshakeTimeoutMs = Math.max(1, options.handshakeTimeoutMs ?? DEFAULT_HANDSHAKE_TIMEOUT_MS);
  const disposeAckTimeoutMs = Math.max(1, options.disposeAckTimeoutMs ?? DEFAULT_DISPOSE_ACK_TIMEOUT_MS);

  const iframe = options.iframe ?? doc.createElement("iframe");
  iframe.setAttribute("sandbox", "allow-scripts");
  iframe.setAttribute("referrerpolicy", "no-referrer");
  iframe.referrerPolicy = "no-referrer";
  const resolvedTitle =
    typeof options.iframeTitle === "string" && options.iframeTitle.trim()
      ? options.iframeTitle.trim()
      : `${binding.plugin}/${binding.panel_id}`;
  if (!iframe.getAttribute("title") || (typeof options.iframeTitle === "string" && options.iframeTitle.trim())) {
    iframe.setAttribute("title", resolvedTitle);
  }

  let state: PanelHostState = "handshaking";
  let helloAccepted = false;
  let port: MessagePort | null = null;
  let expectedContentWindow: Window | null = null;
  let loadCount = 0;

  let currentTheme = sanitizeThemeSnapshot(options.theme ?? null);
  let lastThemeRevision = currentTheme ? currentTheme.revision : -Infinity;

  const pendingCalls = new Map<string, AbortController>();

  let handshakeTimer: ReturnType<typeof setTimeout> | undefined;
  let disposeTimer: ReturnType<typeof setTimeout> | undefined;
  let disposePromise: Promise<void> | null = null;
  let resolveDisposeAck: (() => void) | null = null;
  let instanceCloseNotified = false;

  let resolveReady!: () => void;
  let rejectReady!: (err: PanelSdkError) => void;
  let readySettled = false;
  const ready = new Promise<void>((resolve, reject) => {
    resolveReady = () => {
      if (readySettled) return;
      readySettled = true;
      resolve();
    };
    rejectReady = (err: PanelSdkError) => {
      if (readySettled) return;
      readySettled = true;
      reject(err);
    };
  });
  // Prevent unhandled rejection crashes when callers only await dispose() after a failure.
  ready.catch(() => {});

  const postToPort = (msg: PanelInitMessage | PanelResultMessage | PanelPortErrorMessage | PanelThemeMessage): void => {
    port?.postMessage(msg);
  };

  const postError = (id: string, err: unknown): void => {
    if (!port) return;
    const payload: PanelPortErrorMessage = {
      protocol: MARE_PANEL_PROTOCOL,
      v: MARE_PANEL_VERSION,
      type: "ERROR",
      id,
      error: toPanelErrorPayload(err),
    };
    try {
      postToPort(payload);
    } catch {
      try {
        postToPort({
          protocol: MARE_PANEL_PROTOCOL,
          v: MARE_PANEL_VERSION,
          type: "ERROR",
          id,
          error: {
            code: "call_failed",
            message: err instanceof Error ? err.message : "Panel call failed",
          },
        });
      } catch {
        // Port may already be closing or detached.
      }
    }
  };

  const failAndDispose = (code: string, message: string): void => {
    const err = new PanelSdkError(code, message);
    if (state !== "disposing" && state !== "disposed") {
      state = "error";
      rejectReady(err);
      try {
        options.onError?.(err);
      } catch {
        // Ensure dispose() always runs even if user error hook throws.
      }
    }
    void dispose(code);
  };

  const handleCallMessage = (msg: Record<string, unknown>): void => {
    const id = msg.id;
    const method = msg.method;
    if (typeof id !== "string" || id.length === 0) {
      return;
    }

    if (typeof method !== "string" || !allowedMethods.has(method)) {
      postError(
        id,
        new PanelSdkError("method_not_allowed", `Method '${String(method)}' is not delegated to this panel`),
      );
      return;
    }

    const callController = new AbortController();
    pendingCalls.set(id, callController);
    const callCtx: PanelCallContext = {
      signal: callController.signal,
      instanceId: binding.instance_id,
      connectionGeneration: options.connectionGeneration,
      viewGeneration: options.viewGeneration,
      mountGeneration: binding.mount_generation,
      binding,
    };

    Promise.resolve()
      .then(() => options.onCall(method, msg.params, callCtx))
      .then(
        (result) => {
          if (state !== "ready" || !pendingCalls.has(id) || callController.signal.aborted) {
            return;
          }
          pendingCalls.delete(id);
          try {
            postToPort({
              protocol: MARE_PANEL_PROTOCOL,
              v: MARE_PANEL_VERSION,
              type: "RESULT",
              id,
              result: result === undefined ? null : result,
            });
          } catch (err) {
            postError(id, err);
          }
        },
        (err) => {
          if (state !== "ready" || !pendingCalls.has(id) || callController.signal.aborted) {
            return;
          }
          pendingCalls.delete(id);
          postError(id, err);
        },
      );
  };

  const handleFocusRelease = (_direction: FocusReleaseDirection | undefined): void => {
    const activeEl = doc.activeElement;
    const focusInsideIframe =
      activeEl === iframe ||
      (activeEl !== null && typeof iframe.contains === "function" && iframe.contains(activeEl));
    if (!focusInsideIframe) {
      return;
    }
    const resolvedTrigger =
      typeof options.triggerElement === "function"
        ? options.triggerElement()
        : options.triggerElement;
    const candidates = [resolvedTrigger, options.slotContainer];
    for (const candidate of candidates) {
      if (!isFocusableAttached(candidate, doc)) continue;
      candidate.focus();
      if (doc.activeElement === candidate) {
        options.onFocusRestored?.(candidate);
        return;
      }
    }
  };

  const onPortMessage = (event: MessageEvent): void => {
    const data = event.data;
    if (!isPanelProtocolEnvelope(data)) {
      return;
    }

    if (state === "disposing") {
      if (data.type === "DISPOSED") {
        resolveDisposeAck?.();
      }
      return;
    }

    if (state === "disposed" || state === "error") {
      return;
    }

    if (state === "init_sent") {
      if (data.type === "READY") {
        state = "ready";
        if (handshakeTimer !== undefined) {
          clearTimeout(handshakeTimer);
          handshakeTimer = undefined;
        }
        resolveReady();
        options.onReady?.();
        return;
      }
      if (data.type === "ERROR") {
        const code = typeof data.code === "string" && data.code ? data.code : "mount_failed";
        const message = typeof data.message === "string" && data.message ? data.message : "Panel failed to mount";
        failAndDispose(code, message);
        return;
      }
      if (data.type === "DISPOSED") {
        void dispose("panel_disposed");
        return;
      }
      if (data.type === "CALL" && typeof data.id === "string") {
        try {
          postToPort({
            protocol: MARE_PANEL_PROTOCOL,
            v: MARE_PANEL_VERSION,
            type: "ERROR",
            id: data.id,
            error: { code: "not_ready", message: "Panel cannot invoke RPC methods before READY" },
          });
        } catch {
          // Ignore send failure during teardown.
        }
      }
      return;
    }

    if (state === "ready") {
      switch (data.type) {
        case "CALL":
          handleCallMessage(data);
          break;
        case "CANCEL":
          if (typeof data.id === "string") {
            const ctrl = pendingCalls.get(data.id);
            if (ctrl) {
              pendingCalls.delete(data.id);
              ctrl.abort();
            }
          }
          break;
        case "FOCUS_RELEASE": {
          const dir =
            data.direction === "next" || data.direction === "prev" || data.direction === "escape"
              ? data.direction
              : undefined;
          handleFocusRelease(dir);
          break;
        }
        case "DISPOSED":
          void dispose("panel_disposed");
          break;
      }
    }
  };

  const onWindowMessage = (event: MessageEvent): void => {
    const liveWin = expectedContentWindow ?? iframe.contentWindow;
    const looksLikePanelHello =
      isPlainObject(event.data) &&
      (event.data.protocol === MARE_PANEL_PROTOCOL || event.data.type === "HELLO");

    if (!liveWin || event.source !== liveWin) {
      if (looksLikePanelHello) {
        options.onHandshakeRejected?.("wrong_source");
      }
      return;
    }

    if (helloAccepted || state !== "handshaking") {
      if (looksLikePanelHello) {
        options.onHandshakeRejected?.(helloAccepted ? "replayed_hello" : "not_handshaking");
      }
      return;
    }

    if (event.origin !== "null") {
      options.onHandshakeRejected?.("wrong_origin");
      return;
    }

    if (
      !isPanelProtocolEnvelope(event.data) ||
      event.data.type !== "HELLO"
    ) {
      options.onHandshakeRejected?.("wrong_protocol");
      return;
    }

    const ports = event.ports;
    if (!ports || ports.length !== 1 || !ports[0]) {
      options.onHandshakeRejected?.("invalid_ports");
      return;
    }

    helloAccepted = true;
    expectedContentWindow = liveWin;
    state = "init_sent";
    port = ports[0];
    port.onmessage = onPortMessage;
    if (typeof port.start === "function") {
      port.start();
    }

    try {
      postToPort({
        protocol: MARE_PANEL_PROTOCOL,
        v: MARE_PANEL_VERSION,
        type: "INIT",
        binding,
        methods: [...allowedMethods],
        theme: currentTheme,
      });
    } catch (err) {
      failAndDispose("init_failed", err instanceof Error ? err.message : "Failed to send INIT");
    }
  };

  const onIframeLoad = (): void => {
    loadCount += 1;
    if (state === "disposing" || state === "disposed") {
      return;
    }
    if (loadCount > 1) {
      void dispose("unexpected_navigation");
    }
  };

  const cleanupDomAndListeners = (): void => {
    if (handshakeTimer !== undefined) {
      clearTimeout(handshakeTimer);
      handshakeTimer = undefined;
    }
    if (disposeTimer !== undefined) {
      clearTimeout(disposeTimer);
      disposeTimer = undefined;
    }
    win.removeEventListener("message", onWindowMessage);
    iframe.removeEventListener("load", onIframeLoad);
    if (port) {
      port.onmessage = null;
      try {
        port.close();
      } catch {
        // Ignore already-closed ports.
      }
      port = null;
    }
    try {
      iframe.remove();
    } catch {
      // Ignore detached iframe.
    }
    expectedContentWindow = null;
    currentTheme = null;
  };

  const dispose = (reason = "disposed"): Promise<void> => {
    if (disposePromise) {
      return disposePromise;
    }

    // Synchronous one-way transition: revoke all delegation and cancel pending calls immediately.
    state = "disposing";
    if (handshakeTimer !== undefined) {
      clearTimeout(handshakeTimer);
      handshakeTimer = undefined;
    }
    for (const ctrl of pendingCalls.values()) {
      ctrl.abort();
    }
    pendingCalls.clear();
    rejectReady(new PanelSdkError("disposed", `Panel bridge disposed (${reason})`));

    if (!instanceCloseNotified) {
      instanceCloseNotified = true;
      try {
        options.onCloseInstance?.({ instanceId: binding.instance_id, reason });
      } catch {
        // Ensure teardown continues even if close callback throws.
      }
    }

    const activePort = port;
    if (activePort) {
      try {
        activePort.postMessage({
          protocol: MARE_PANEL_PROTOCOL,
          v: MARE_PANEL_VERSION,
          type: "DISPOSE",
          reason,
        });
      } catch {
        // Port may already be detached.
      }
    }

    disposePromise = (async () => {
      if (activePort) {
        await new Promise<void>((resolve) => {
          resolveDisposeAck = () => {
            if (disposeTimer !== undefined) {
              clearTimeout(disposeTimer);
              disposeTimer = undefined;
            }
            resolveDisposeAck = null;
            resolve();
          };
          disposeTimer = setTimeout(() => {
            disposeTimer = undefined;
            resolveDisposeAck = null;
            resolve();
          }, disposeAckTimeoutMs);
        });
      }
      state = "disposed";
      cleanupDomAndListeners();
    })();

    return disposePromise;
  };

  win.addEventListener("message", onWindowMessage);
  iframe.src = `${v2EntryUrl}&mare_nonce=${LEGACY_PANEL_COMPAT_NONCE}`;
  iframe.addEventListener("load", onIframeLoad);

  if (options.container && !iframe.isConnected) {
    options.container.appendChild(iframe);
  }
  expectedContentWindow = iframe.contentWindow;

  handshakeTimer = setTimeout(() => {
    handshakeTimer = undefined;
    if (state === "handshaking" || state === "init_sent") {
      failAndDispose("handshake_timeout", "Panel iframe did not complete handshake in time");
    }
  }, handshakeTimeoutMs);

  return {
    get iframe() {
      return iframe;
    },
    get contentWindow() {
      return expectedContentWindow ?? iframe.contentWindow;
    },
    get instanceId() {
      return binding.instance_id;
    },
    get mountGeneration() {
      return binding.mount_generation;
    },
    get connectionGeneration() {
      return options.connectionGeneration;
    },
    get viewGeneration() {
      return options.viewGeneration;
    },
    get state() {
      return state;
    },
    ready,
    updateTheme(themeInput) {
      if (state === "disposing" || state === "disposed" || state === "error") {
        return false;
      }
      const sanitized = sanitizeThemeSnapshot(themeInput);
      if (!sanitized || sanitized.revision <= lastThemeRevision) {
        return false;
      }
      lastThemeRevision = sanitized.revision;
      currentTheme = sanitized;
      if (port && (state === "init_sent" || state === "ready")) {
        try {
          postToPort({
            protocol: MARE_PANEL_PROTOCOL,
            v: MARE_PANEL_VERSION,
            type: "THEME",
            theme: sanitized,
          });
          return true;
        } catch {
          return false;
        }
      }
      return true;
    },
    dispose,
  };
}
