import {
  DEFAULT_HANDSHAKE_TIMEOUT_MS,
  DEFAULT_MAX_MESSAGE_BYTES,
  MARE_PANEL_PROTOCOL,
  MARE_PANEL_VERSION,
  PanelSdkError,
  estimateMessageBytes,
  extractAndClearPanelBootstrap,
  isPanelProtocolEnvelope,
  isPlainObject,
  sanitizePanelBinding,
  validateExactParentOrigin,
  type FocusReleaseDirection,
  type PanelBinding,
  type PanelInitMessage,
} from "./protocol";
import { sanitizeThemeSnapshot, type SanitizedThemeSnapshot } from "./theme";

export type PanelCleanup = () => void;
export type PanelMountFn = (ctx: MarePanelContext) => PanelCleanup | void | Promise<PanelCleanup | void>;

export interface PanelClientOptions {
  parentOrigin?: string;
  handshakeTimeoutMs?: number;
  maxMessageBytes?: number;
  windowObj?: Window;
  parentWindow?: Pick<Window, "postMessage">;
  onThemeChange?: (theme: SanitizedThemeSnapshot) => void;
}

export interface MarePanelContext {
  readonly binding: PanelBinding;
  readonly methods: readonly string[];
  readonly theme: SanitizedThemeSnapshot | null;
  readonly signal: AbortSignal;
  call<T = unknown>(method: string, params?: unknown, opts?: { signal?: AbortSignal }): Promise<T>;
  onThemeChange(cb: (theme: SanitizedThemeSnapshot) => void): () => void;
  releaseFocus(direction?: FocusReleaseDirection): void;
}

export interface PanelClientConnection {
  readonly context: MarePanelContext;
  dispose(): void;
}

export interface MountedMarePanel {
  readonly context: MarePanelContext;
  dispose(): void;
}

/**
 * Connect an isolated iframe panel to its parent `PanelHost` over `mare.panel/1`.
 * Extracts and immediately strips the 128-bit CSPRNG fragment nonce, opens a `MessageChannel`,
 * posts a single `HELLO` with `port2` to `exactParentOrigin`, and waits for `INIT`.
 */
export async function connectPanelClient(
  options?: PanelClientOptions,
  internalHooks?: { onHostDispose?: () => void },
): Promise<PanelClientConnection> {
  const win = options?.windowObj ?? window;
  const parentWin = options?.parentWindow ?? win.parent;
  if (!parentWin || typeof parentWin.postMessage !== "function") {
    throw new PanelSdkError("missing_parent", "Parent window is unavailable for panel handshake");
  }

  const bootstrap = extractAndClearPanelBootstrap(win);
  const exactParentOrigin = validateExactParentOrigin(
    options?.parentOrigin ?? bootstrap.parentOrigin ?? "",
  );
  const handshakeTimeoutMs = Math.max(1, options?.handshakeTimeoutMs ?? DEFAULT_HANDSHAKE_TIMEOUT_MS);
  const maxMessageBytes = Math.max(256, options?.maxMessageBytes ?? DEFAULT_MAX_MESSAGE_BYTES);

  const ChannelCtor =
    (win as Window & { MessageChannel?: typeof MessageChannel }).MessageChannel ?? MessageChannel;
  const channel = new ChannelCtor();
  const port = channel.port1;

  const abortController = new AbortController();
  const themeListeners = new Set<(theme: SanitizedThemeSnapshot) => void>();
  if (options?.onThemeChange) {
    themeListeners.add(options.onThemeChange);
  }

  let disposed = false;
  let requestSeq = 0;
  let currentTheme: SanitizedThemeSnapshot | null = null;
  let lastThemeRevision = -Infinity;

  const pending = new Map<
    string,
    {
      resolve: (value: unknown) => void;
      reject: (err: Error) => void;
      cleanupAbort?: () => void;
    }
  >();

  let resolveInit!: (msg: PanelInitMessage) => void;
  let rejectInit!: (err: Error) => void;
  let initReceived = false;
  const initPromise = new Promise<PanelInitMessage>((resolve, reject) => {
    resolveInit = resolve;
    rejectInit = reject;
  });
  initPromise.catch(() => {});

  const finalizeDispose = (sendAck: boolean, beforeAck?: () => void): void => {
    if (disposed) return;
    disposed = true;
    abortController.abort();

    for (const [id, entry] of pending) {
      entry.cleanupAbort?.();
      entry.reject(new PanelSdkError("disposed", `Panel disposed while call '${id}' was pending`));
    }
    pending.clear();
    themeListeners.clear();

    if (!initReceived) {
      rejectInit(new PanelSdkError("disposed", "Panel disposed before INIT completed"));
    }

    if (beforeAck) {
      try {
        beforeAck();
      } catch {
        // Never allow panel cleanup errors to block DISPOSED ACK or port teardown.
      }
    }

    if (sendAck) {
      try {
        port.postMessage({
          protocol: MARE_PANEL_PROTOCOL,
          v: MARE_PANEL_VERSION,
          type: "DISPOSED",
        });
      } catch {
        // Ignore closed port.
      }
    }
    port.onmessage = null;
    try {
      port.close();
    } catch {
      // Ignore already-closed port.
    }
  };

  port.onmessage = (event: MessageEvent) => {
    const data = event.data;
    if (!isPanelProtocolEnvelope(data)) {
      return;
    }

    if (data.type === "DISPOSE") {
      finalizeDispose(true, internalHooks?.onHostDispose);
      return;
    }

    if (disposed) {
      return;
    }

    const settleOversizedOrUnmeasurable = (code: string, message: string): void => {
      if ((data.type === "RESULT" || data.type === "ERROR") && typeof data.id === "string") {
        const entry = pending.get(data.id);
        if (entry) {
          pending.delete(data.id);
          entry.cleanupAbort?.();
          entry.reject(new PanelSdkError(code, message));
        }
        return;
      }
      if (data.type === "INIT" && !initReceived) {
        rejectInit(new PanelSdkError(code, message));
        finalizeDispose(false);
      }
    };

    try {
      if (estimateMessageBytes(data) > maxMessageBytes) {
        settleOversizedOrUnmeasurable(
          "response_too_large",
          "Inbound panel message exceeds message size limit",
        );
        return;
      }
    } catch (err) {
      settleOversizedOrUnmeasurable(
        "invalid_message",
        err instanceof Error ? err.message : "Inbound panel message could not be measured",
      );
      return;
    }

    if (data.type === "INIT" && !initReceived) {
      try {
        const binding = sanitizePanelBinding(data.binding as PanelBinding);
        const methods = Array.isArray(data.methods)
          ? data.methods.filter((m): m is string => typeof m === "string")
          : [];
        const theme = sanitizeThemeSnapshot(data.theme as SanitizedThemeSnapshot | null | undefined);
        initReceived = true;
        currentTheme = theme;
        lastThemeRevision = theme ? theme.revision : -Infinity;
        resolveInit({
          protocol: MARE_PANEL_PROTOCOL,
          v: MARE_PANEL_VERSION,
          type: "INIT",
          binding,
          methods,
          theme,
        });
      } catch (err) {
        rejectInit(
          err instanceof Error ? err : new PanelSdkError("invalid_init", "Invalid INIT payload"),
        );
        finalizeDispose(false);
      }
      return;
    }

    if (!initReceived) {
      return;
    }

    if (data.type === "THEME") {
      const nextTheme = sanitizeThemeSnapshot(data.theme as SanitizedThemeSnapshot | null | undefined);
      if (!nextTheme || nextTheme.revision <= lastThemeRevision) {
        return;
      }
      lastThemeRevision = nextTheme.revision;
      currentTheme = nextTheme;
      for (const listener of [...themeListeners]) {
        if (disposed) break;
        try {
          listener(nextTheme);
        } catch {
          // Keep other theme subscribers alive.
        }
      }
      return;
    }

    if (data.type === "RESULT" && typeof data.id === "string") {
      const entry = pending.get(data.id);
      if (!entry) return;
      pending.delete(data.id);
      entry.cleanupAbort?.();
      entry.resolve(data.result);
      return;
    }

    if (data.type === "ERROR" && typeof data.id === "string") {
      const entry = pending.get(data.id);
      if (!entry) return;
      pending.delete(data.id);
      entry.cleanupAbort?.();
      const errObj = isPlainObject(data.error) ? data.error : {};
      const code = typeof errObj.code === "string" ? errObj.code : "call_failed";
      const message = typeof errObj.message === "string" ? errObj.message : "Panel call failed";
      entry.reject(new PanelSdkError(code, message, errObj.data));
    }
  };

  if (typeof port.start === "function") {
    port.start();
  }

  try {
    parentWin.postMessage(
      {
        protocol: MARE_PANEL_PROTOCOL,
        v: MARE_PANEL_VERSION,
        type: "HELLO",
        nonce: bootstrap.nonce,
      },
      exactParentOrigin,
      [channel.port2],
    );
  } catch (err) {
    finalizeDispose(false);
    throw err;
  }

  let timer: ReturnType<typeof setTimeout> | undefined;
  let init: PanelInitMessage;
  try {
    init = await Promise.race([
      initPromise,
      new Promise<never>((_, reject) => {
        timer = setTimeout(() => {
          reject(new PanelSdkError("handshake_timeout", "Timed out waiting for host INIT"));
        }, handshakeTimeoutMs);
      }),
    ]);
  } catch (err) {
    finalizeDispose(false);
    throw err;
  } finally {
    if (timer !== undefined) {
      clearTimeout(timer);
    }
  }

  const allowedMethods = new Set(init.methods);
  const frozenMethods = Object.freeze([...init.methods]);

  const context: MarePanelContext = Object.freeze({
    binding: init.binding,
    methods: frozenMethods,
    get theme() {
      return currentTheme;
    },
    signal: abortController.signal,
    call<T = unknown>(method: string, params?: unknown, callOpts?: { signal?: AbortSignal }): Promise<T> {
      if (disposed || abortController.signal.aborted) {
        return Promise.reject(new PanelSdkError("disposed", "Panel context has been disposed"));
      }
      if (typeof method !== "string" || !allowedMethods.has(method)) {
        return Promise.reject(
          new PanelSdkError("method_not_allowed", `Method '${String(method)}' is not available in this panel`),
        );
      }
      if (callOpts?.signal?.aborted) {
        return Promise.reject(new PanelSdkError("aborted", "Call was aborted before dispatch"));
      }

      requestSeq += 1;
      const id = `${init.binding.instance_id}:${requestSeq}`;
      const payload = {
        protocol: MARE_PANEL_PROTOCOL,
        v: MARE_PANEL_VERSION,
        type: "CALL" as const,
        id,
        method,
        ...(params !== undefined ? { params } : {}),
      };
      if (estimateMessageBytes(payload) > maxMessageBytes) {
        return Promise.reject(
          new PanelSdkError("request_too_large", "Panel call payload exceeds message size limit"),
        );
      }

      return new Promise<T>((resolve, reject) => {
        let cleanupAbort: (() => void) | undefined;
        if (callOpts?.signal) {
          const onCallerAbort = () => {
            if (!pending.has(id)) return;
            pending.delete(id);
            cleanupAbort?.();
            try {
              port.postMessage({
                protocol: MARE_PANEL_PROTOCOL,
                v: MARE_PANEL_VERSION,
                type: "CANCEL",
                id,
              });
            } catch {
              // Ignore closed port.
            }
            reject(new PanelSdkError("aborted", "Panel call was cancelled"));
          };
          callOpts.signal.addEventListener("abort", onCallerAbort, { once: true });
          cleanupAbort = () => callOpts.signal?.removeEventListener("abort", onCallerAbort);
        }

        pending.set(id, {
          resolve: resolve as (v: unknown) => void,
          reject,
          cleanupAbort,
        });

        try {
          port.postMessage(payload);
        } catch (err) {
          pending.delete(id);
          cleanupAbort?.();
          reject(err instanceof Error ? err : new PanelSdkError("post_failed", "Failed to post CALL"));
        }
      });
    },
    onThemeChange(cb: (theme: SanitizedThemeSnapshot) => void): () => void {
      if (disposed || abortController.signal.aborted) {
        return () => {};
      }
      themeListeners.add(cb);
      return () => {
        themeListeners.delete(cb);
      };
    },
    releaseFocus(direction?: FocusReleaseDirection): void {
      if (disposed || abortController.signal.aborted) return;
      try {
        port.postMessage({
          protocol: MARE_PANEL_PROTOCOL,
          v: MARE_PANEL_VERSION,
          type: "FOCUS_RELEASE",
          ...(direction ? { direction } : {}),
        });
      } catch {
        // Ignore closed port.
      }
    },
  });

  internalHandles.set(context, {
    port,
    finalizeDispose,
    isDisposed: () => disposed,
  });

  return {
    context,
    dispose: () => finalizeDispose(true, internalHooks?.onHostDispose),
  };
}

type InternalPortHandle = {
  port: MessagePort;
  finalizeDispose: (sendAck: boolean, beforeAck?: () => void) => void;
  isDisposed: () => boolean;
};

const internalHandles = new WeakMap<MarePanelContext, InternalPortHandle>();

/**
 * Connect and mount an isolated iframe panel.
 * Runs `mountFn(ctx)` after `INIT`, sends `READY` (or `ERROR` if `mountFn` throws),
 * aborts `ctx.signal`, runs the returned cleanup function at most once on `DISPOSE`,
 * and sends the `DISPOSED` ACK cleanly.
 */
export async function mountMarePanel(
  mountFn: PanelMountFn,
  options?: PanelClientOptions,
): Promise<MountedMarePanel> {
  let cleanup: PanelCleanup | undefined;
  let cleanupRan = false;
  let handle: InternalPortHandle | undefined;

  const runCleanupOnce = (): void => {
    if (cleanupRan || typeof cleanup !== "function") return;
    cleanupRan = true;
    const fn = cleanup;
    cleanup = undefined;
    try {
      fn();
    } catch {
      // Never allow panel cleanup failure to block DISPOSED ACK.
    }
  };

  const disposeAndAck = (): void => {
    handle?.finalizeDispose(true, runCleanupOnce);
  };

  const conn = await connectPanelClient(options, {
    onHostDispose: runCleanupOnce,
  });
  handle = internalHandles.get(conn.context);
  if (!handle) {
    throw new PanelSdkError("internal_error", "Panel client handle missing");
  }

  try {
    const maybeCleanup = await mountFn(conn.context);
    if (typeof maybeCleanup === "function") {
      cleanup = maybeCleanup;
    }

    if (handle.isDisposed() || conn.context.signal.aborted) {
      runCleanupOnce();
      return { context: conn.context, dispose: disposeAndAck };
    }

    handle.port.postMessage({
      protocol: MARE_PANEL_PROTOCOL,
      v: MARE_PANEL_VERSION,
      type: "READY",
    });
  } catch (err) {
    runCleanupOnce();
    if (!handle.isDisposed()) {
      const code = err instanceof PanelSdkError ? err.code : "mount_failed";
      const message = err instanceof Error ? err.message : "Panel mount failed";
      try {
        handle.port.postMessage({
          protocol: MARE_PANEL_PROTOCOL,
          v: MARE_PANEL_VERSION,
          type: "ERROR",
          code,
          message,
        });
      } catch {
        // Ignore closed port.
      }
      handle.finalizeDispose(false);
    }
    throw err;
  }

  return {
    context: conn.context,
    dispose: disposeAndAck,
  };
}

export const mountPanel = mountMarePanel;
