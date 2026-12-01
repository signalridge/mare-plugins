import {
  callPanelMethod,
  clear,
  el,
  formatError,
  hasPanelMethod,
  mountPanel,
  renderStandaloneFallback,
  setupPanelLifecycle,
  type MarePanelContext,
} from "@mare-web/panel-sdk";

interface TerminalSession {
  session_id: string;
  name?: string | null;
  type: string;
  pid?: number | null;
  job_id?: string | null;
  status: "running" | "exited" | "closing";
  exit_code?: number | null;
  exit_signal?: string | null;
  command_exit_code?: number | null;
  prompt_seq?: number | null;
  screen?: string | null;
  view_truncated?: boolean;
  alternate_screen?: boolean;
  stop_unconfirmed?: boolean;
  retired?: boolean;
  cleanup_error?: string | null;
}

interface TerminalsSnapshot {
  sessions: TerminalSession[];
  backends: string[];
  max_sessions: number;
}

interface TerminalInspectPage {
  session_id: string;
  status: string;
  text: string;
  total_lines: number;
  line_begin: number;
  line_end: number;
  truncated: boolean;
  screen?: string | null;
  alternate_screen?: boolean;
  command_exit_code?: number | null;
  read_error?: string | null;
}

function terminalBadge(status: string, stopUnconfirmed?: boolean): string {
  if (stopUnconfirmed) return "badge-danger";
  switch (status) {
    case "running":
      return "badge-accent";
    case "exited":
      return "badge-success";
    case "closing":
      return "badge-warning";
    default:
      return "";
  }
}

export async function mountTerminalsPanel(ctx: MarePanelContext) {
  const root = document.getElementById("app") ?? document.body;
  let snapshot: TerminalsSnapshot = { sessions: [], backends: [], max_sessions: 4 };
  let selectedId: string | null = null;
  let inspected: TerminalInspectPage | null = null;
  let notice: string | null = null;
  let refreshError: string | null = null;
  let actionError: string | null = null;
  let loading = false;
  let signalling = false;

  const canInspect = hasPanelMethod(ctx, "terminals.inspect");
  const canSignal = hasPanelMethod(ctx, "terminals.signal");

  const sendSignal = async (terminalId: string, signal: "SIGINT" | "SIGTERM" | "SIGHUP"): Promise<void> => {
    if (!canSignal || signalling) return;
    signalling = true;
    notice = null;
    actionError = null;
    render();
    try {
      const res = await callPanelMethod<{ delivered: boolean; target_pgid?: number | null }>(
        ctx,
        "terminals.signal",
        { terminal_id: terminalId, signal },
      );
      if (!ctx.signal.aborted) {
        notice = res.delivered
          ? `Sent ${signal} to foreground pgid ${res.target_pgid ?? "?"}.`
          : `Signal ${signal} not delivered.`;
      }
    } catch (err) {
      if (!ctx.signal.aborted) {
        actionError = formatError(err);
      }
    } finally {
      signalling = false;
      if (!ctx.signal.aborted) await refresh();
    }
  };

  const selectTerminal = async (terminalId: string): Promise<void> => {
    selectedId = terminalId;
    actionError = null;
    const target = (snapshot.sessions ?? []).find((s) => s.session_id === terminalId) ?? null;
    if (canInspect && target && !target.retired) {
      try {
        inspected = await callPanelMethod<TerminalInspectPage>(ctx, "terminals.inspect", {
          terminal_id: terminalId,
          offset: 0,
          count: 150,
        });
      } catch (err) {
        if (!ctx.signal.aborted) {
          actionError = formatError(err);
        }
      }
    } else {
      inspected = null;
    }
    if (!ctx.signal.aborted) render();
  };

  const render = (): void => {
    clear(root);
    const sessions = snapshot.sessions ?? [];
    const selected =
      sessions.find((s) => s.session_id === selectedId) ??
      sessions.find((s) => !s.retired) ??
      sessions[0] ??
      null;
    const subtitle = `${sessions.length}/${snapshot.max_sessions} active · backends: ${
      snapshot.backends.join(", ") || "none"
    }`;

    const bodyChildren: Array<Node | null> = [];
    if (actionError) {
      bodyChildren.push(
        el("div", { className: "error-banner row" }, [
          el("span", { text: actionError }),
          el("button", {
            className: "btn btn-sm",
            type: "button",
            text: "Dismiss",
            onClick: () => {
              actionError = null;
              render();
            },
          }),
        ]),
      );
    }
    if (refreshError) {
      bodyChildren.push(el("div", { className: "error-banner", text: refreshError }));
    }
    if (notice) {
      bodyChildren.push(el("div", { className: "card muted", text: notice }));
    }

    if (sessions.length === 0) {
      bodyChildren.push(
        el("div", {
          className: "empty-state",
          text: "No active or background PTY terminal sessions.",
        }),
      );
    } else {
      for (const s of sessions) {
        const isSel = selected?.session_id === s.session_id;
        bodyChildren.push(
          el("div", { className: `card${isSel ? " is-selected" : ""}` }, [
            el("div", { className: "row" }, [
              el("div", { className: "row-wrap" }, [
                el("strong", { className: "mono", text: s.name || s.session_id }),
                el("span", { className: "badge mono", text: s.type }),
                s.job_id && el("span", { className: "badge badge-info mono", text: `job:${s.job_id}` }),
                s.alternate_screen && el("span", { className: "badge", text: "alt-screen" }),
              ]),
              el("span", {
                className: `badge ${terminalBadge(s.status, s.stop_unconfirmed)}`,
                text: s.stop_unconfirmed ? "stop_unconfirmed" : s.status,
              }),
            ]),
            el("div", { className: "row" }, [
              el("div", { className: "row-wrap muted mono" }, [
                el("span", { text: `id:${s.session_id}` }),
                s.pid != null && el("span", { text: `pid:${s.pid}` }),
                s.command_exit_code != null && el("span", { text: `cmd_exit:${s.command_exit_code}` }),
                s.exit_code != null && el("span", { text: `exit:${s.exit_code}` }),
              ]),
              canInspect &&
                !s.retired &&
                el("button", {
                  className: "btn btn-sm",
                  type: "button",
                  text: isSel ? "Inspecting" : "Inspect",
                  onClick: () => void selectTerminal(s.session_id),
                }),
            ]),
            s.cleanup_error && el("div", { className: "error-banner", text: s.cleanup_error }),
          ]),
        );
      }

      if (selected) {
        const outputText =
          inspected && inspected.session_id === selected.session_id
            ? inspected.text
            : selected.screen ?? "";
        const lineMeta =
          inspected && inspected.session_id === selected.session_id
            ? `lines ${inspected.line_begin}..${inspected.line_end} of ${inspected.total_lines}${
                inspected.truncated ? " (truncated)" : ""
              }`
            : selected.retired
              ? "viewport snapshot (retired)"
              : "viewport snapshot";

        bodyChildren.push(
          el("div", { className: "card" }, [
            el("div", { className: "row" }, [
              el("span", { className: "section-label", text: `Output · ${selected.name || selected.session_id}` }),
              el("span", { className: "mono dim", text: lineMeta }),
            ]),
            el("pre", {
              className: "code-box",
              text: outputText || "(no terminal output yet)",
            }),
            canSignal &&
              !selected.retired &&
              selected.status === "running" &&
              el("div", { className: "row-wrap" }, [
                el("button", {
                  className: "btn btn-sm btn-accent",
                  type: "button",
                  disabled: signalling,
                  text: "SIGINT (^C)",
                  onClick: () => void sendSignal(selected.session_id, "SIGINT"),
                }),
                el("button", {
                  className: "btn btn-sm btn-danger",
                  type: "button",
                  disabled: signalling,
                  text: "SIGTERM",
                  onClick: () => void sendSignal(selected.session_id, "SIGTERM"),
                }),
                el("button", {
                  className: "btn btn-sm",
                  type: "button",
                  disabled: signalling,
                  text: "SIGHUP",
                  onClick: () => void sendSignal(selected.session_id, "SIGHUP"),
                }),
              ]),
          ]),
        );
      }
    }

    root.appendChild(
      el("div", { className: "panel-shell" }, [
        el("div", { className: "panel-header" }, [
          el("div", { className: "panel-title-wrap" }, [
            el("div", { className: "panel-title", text: "Terminals" }),
            el("div", { className: "panel-subtitle tabular", text: subtitle }),
          ]),
          el("div", { className: "panel-actions" }, [
            el("button", {
              className: "btn",
              type: "button",
              disabled: loading,
              text: loading ? "Refreshing…" : "Refresh",
              onClick: () => void refresh(),
            }),
          ]),
        ]),
        el("div", { className: "panel-body" }, bodyChildren),
      ]),
    );
  };

  const refresh = async (): Promise<void> => {
    if (ctx.signal.aborted || loading) return;
    loading = true;
    render();
    try {
      const next = await callPanelMethod<TerminalsSnapshot>(ctx, "terminals.snapshot", {});
      if (ctx.signal.aborted) return;
      snapshot = next;
      const sessions = next.sessions ?? [];
      if (!selectedId || !sessions.some((s) => s.session_id === selectedId)) {
        selectedId = sessions.find((s) => !s.retired)?.session_id ?? sessions[0]?.session_id ?? null;
      }
      const selectedSession = sessions.find((s) => s.session_id === selectedId) ?? null;
      if (selectedSession && canInspect && !selectedSession.retired) {
        inspected = await callPanelMethod<TerminalInspectPage>(ctx, "terminals.inspect", {
          terminal_id: selectedSession.session_id,
          offset: 0,
          count: 150,
        });
      } else {
        inspected = null;
      }
      refreshError = null;
    } catch (err) {
      if (ctx.signal.aborted) return;
      refreshError = formatError(err);
    } finally {
      loading = false;
      if (!ctx.signal.aborted) render();
    }
  };

  const disposeLifecycle = setupPanelLifecycle(ctx, refresh, 2000);
  render();

  return () => {
    disposeLifecycle();
    clear(root);
  };
}

if (typeof document !== "undefined" && typeof window !== "undefined") {
  void mountPanel(mountTerminalsPanel).catch((err) => {
    renderStandaloneFallback("Terminals", err);
  });
}
