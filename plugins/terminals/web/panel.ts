import {
  callPanelMethod,
  createPanelShell,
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
  foreground_signals?: boolean;
  truncated?: boolean;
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
  const PAGE_SIZE = 150;
  const root = document.getElementById("app") ?? document.body;
  let snapshot: TerminalsSnapshot = { sessions: [], backends: [], max_sessions: 4 };
  let selectedId: string | null = null;
  let inspectOffset = 0;
  let offsetHistory: number[] = [];
  let inspected: TerminalInspectPage | null = null;
  let inspectSeq = 0;
  let notice: string | null = null;
  let refreshError: string | null = null;
  let detailError: string | null = null;
  let actionError: string | null = null;
  let loading = false;
  let signalling = false;

  let refresh!: () => Promise<void>;
  const shell = createPanelShell(root, {
    title: "Terminals",
    onRefresh: () => void refresh(),
  });

  const canInspect = hasPanelMethod(ctx, "terminals.inspect");
  const canSignal = hasPanelMethod(ctx, "terminals.signal");

  const sendSignal = async (terminalId: string, signal: "SIGINT" | "SIGTERM" | "SIGHUP"): Promise<void> => {
    if (!canSignal || snapshot.foreground_signals === false || signalling) return;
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

  const formatLineMeta = (page: TerminalInspectPage): string => {
    const returned = Math.max(0, page.line_end - page.line_begin);
    const endLine = Math.max(0, page.total_lines - page.line_begin);
    const startLine = returned > 0 ? Math.max(1, endLine - returned + 1) : 0;
    const trunc = page.truncated ? " (truncated)" : "";
    if (returned > 0 && endLine >= startLine) {
      const tailLabel = page.line_begin === 0 ? " (newest)" : "";
      return `lines ${startLine}..${endLine} of ${page.total_lines}${tailLabel}${trunc}`;
    }
    return `0 of ${page.total_lines} lines${trunc}`;
  };

  const selectTerminal = async (terminalId: string, offset = 0, preserveHistory = false): Promise<void> => {
    const reqSeq = ++inspectSeq;
    const nextOffset = Math.max(0, offset);
    if (!preserveHistory || terminalId !== selectedId || nextOffset === 0) {
      offsetHistory = [];
    }
    selectedId = terminalId;
    inspectOffset = nextOffset;
    detailError = null;
    const target = (snapshot.sessions ?? []).find((s) => s.session_id === terminalId) ?? null;
    if (!canInspect || !target || target.retired) {
      inspected = null;
      render();
      return;
    }
    render();
    try {
      const page = await callPanelMethod<TerminalInspectPage>(ctx, "terminals.inspect", {
        terminal_id: terminalId,
        offset: inspectOffset,
        count: PAGE_SIZE,
      });
      if (ctx.signal.aborted || reqSeq !== inspectSeq || selectedId !== terminalId) {
        return;
      }
      inspected = page;
      detailError = null;
    } catch (err) {
      if (ctx.signal.aborted || reqSeq !== inspectSeq || selectedId !== terminalId) {
        return;
      }
      detailError = formatError(err);
    }
    if (!ctx.signal.aborted) render();
  };

  const resolveSelected = (sessions: TerminalSession[]): TerminalSession | null =>
    sessions.find((s) => s.session_id === selectedId) ??
    sessions.find((s) => !s.retired) ??
    sessions[0] ??
    null;

  const renderHeader = (): void => {
    const sessions = snapshot.sessions ?? [];
    const subtitle = `${sessions.length}/${snapshot.max_sessions} active · backends: ${
      snapshot.backends.join(", ") || "none"
    }`;
    shell.setHeader(subtitle, loading);
  };

  const render = (): void => {
    renderHeader();
    const sessions = snapshot.sessions ?? [];
    const selected = resolveSelected(sessions);
    const activeInspected =
      selected && inspected && inspected.session_id === selected.session_id ? inspected : null;
    const bodyKey = JSON.stringify({
      snapshot,
      selectedId: selected?.session_id ?? null,
      inspectOffset,
      inspected: activeInspected,
      notice,
      refreshError,
      detailError,
      actionError,
      signalling,
    });

    shell.renderBody(bodyKey, () => {
      const bodyChildren: Array<Node | null> = [];
      if (actionError) {
        bodyChildren.push(
          el("div", { key: "action-error", className: "error-banner row" }, [
            el("span", { text: actionError }),
            el("button", {
              key: "action-error-dismiss",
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
      if (detailError) {
        bodyChildren.push(
          el("div", { key: "detail-error", className: "error-banner row" }, [
            el("span", { text: detailError }),
            el("button", {
              key: "detail-error-dismiss",
              className: "btn btn-sm",
              type: "button",
              text: "Dismiss",
              onClick: () => {
                detailError = null;
                render();
              },
            }),
          ]),
        );
      }
      if (refreshError) {
        bodyChildren.push(el("div", { key: "refresh-error", className: "error-banner", text: refreshError }));
      }
      if (notice) {
        bodyChildren.push(el("div", { key: "notice", className: "card muted", text: notice }));
      }
      if (snapshot?.truncated) {
        bodyChildren.push(
          el("div", {
            key: "truncated-notice",
            className: "card muted",
            text: "Terminals snapshot truncated to fit panel payload budget.",
          }),
        );
      }

      if (sessions.length === 0) {
        bodyChildren.push(
          el("div", {
            key: "empty-sessions",
            className: "empty-state",
            text: "No active or background PTY terminal sessions.",
          }),
        );
      } else {
        for (const s of sessions) {
          const isSel = selected?.session_id === s.session_id;
          bodyChildren.push(
            el("div", { key: `session:${s.session_id}`, className: `card${isSel ? " is-selected" : ""}` }, [
              el("div", { className: "row row-wrap" }, [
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
              el("div", { className: "row row-wrap" }, [
                el("div", { className: "row-wrap muted mono" }, [
                  el("span", { text: `id:${s.session_id}` }),
                  s.pid != null && el("span", { text: `pid:${s.pid}` }),
                  s.command_exit_code != null && el("span", { text: `cmd_exit:${s.command_exit_code}` }),
                  s.exit_code != null && el("span", { text: `exit:${s.exit_code}` }),
                ]),
                canInspect &&
                  !s.retired &&
                  el("button", {
                    key: `inspect:${s.session_id}`,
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
          const outputText = activeInspected ? activeInspected.text : selected.screen ?? "";
          const viewTruncatedSuffix = selected.view_truncated ? " (truncated)" : "";
          const lineMeta = activeInspected
            ? formatLineMeta(activeInspected)
            : selected.retired
              ? `viewport snapshot (retired)${viewTruncatedSuffix}`
              : `viewport snapshot${viewTruncatedSuffix}`;
          const hasOlder = activeInspected ? activeInspected.line_end < activeInspected.total_lines : false;
          const showPaging =
            activeInspected != null &&
            (activeInspected.total_lines > PAGE_SIZE || inspectOffset > 0 || hasOlder);

          bodyChildren.push(
            el("div", { key: `output-card:${selected.session_id}`, className: "card" }, [
              el("div", { className: "row row-wrap" }, [
                el("span", { className: "section-label", text: `Output · ${selected.name || selected.session_id}` }),
                el("span", { className: "mono dim", text: lineMeta }),
              ]),
              showPaging &&
                activeInspected &&
                el("div", { key: `paging:${selected.session_id}`, className: "row-wrap" }, [
                  el("button", {
                    key: `page-older:${selected.session_id}`,
                    className: "btn btn-sm",
                    type: "button",
                    disabled: !hasOlder,
                    text: "Older",
                    onClick: () => {
                      const nextOffset = Math.min(
                        Math.max(0, activeInspected.total_lines - 1),
                        Math.max(inspectOffset + 1, activeInspected.line_end),
                      );
                      offsetHistory.push(inspectOffset);
                      void selectTerminal(selected.session_id, nextOffset, true);
                    },
                  }),
                  el("button", {
                    key: `page-newer:${selected.session_id}`,
                    className: "btn btn-sm",
                    type: "button",
                    disabled: inspectOffset <= 0,
                    text: "Newer",
                    onClick: () => {
                      const prevOffset = offsetHistory.pop();
                      const nextOffset =
                        prevOffset !== undefined ? prevOffset : Math.max(0, inspectOffset - PAGE_SIZE);
                      void selectTerminal(selected.session_id, nextOffset, true);
                    },
                  }),
                  el("button", {
                    key: `page-latest:${selected.session_id}`,
                    className: "btn btn-sm",
                    type: "button",
                    disabled: inspectOffset <= 0,
                    text: "Latest",
                    onClick: () => void selectTerminal(selected.session_id, 0),
                  }),
                ]),
              activeInspected?.read_error &&
                el("div", {
                  key: `read-error:${selected.session_id}`,
                  className: "error-banner",
                  text: activeInspected.read_error,
                }),
              el("pre", {
                key: `output:${selected.session_id}`,
                className: "code-box",
                text:
                  outputText ||
                  (!activeInspected && selected.view_truncated
                    ? "(viewport truncated to fit panel budget; click Inspect for scrollback)"
                    : "(no terminal output yet)"),
              }),
              canSignal &&
                !selected.retired &&
                selected.status === "running" &&
                snapshot.foreground_signals === false &&
                el("div", {
                  key: `signals-unsupported:${selected.session_id}`,
                  className: "muted",
                  text: "Foreground signals are unsupported on this platform.",
                }),
              canSignal &&
                snapshot.foreground_signals !== false &&
                !selected.retired &&
                selected.status === "running" &&
                el("div", { key: `signals:${selected.session_id}`, className: "row-wrap" }, [
                  el("button", {
                    key: `sig:${selected.session_id}:SIGINT`,
                    className: "btn btn-sm btn-accent",
                    type: "button",
                    disabled: signalling,
                    text: "SIGINT (^C)",
                    onClick: () => void sendSignal(selected.session_id, "SIGINT"),
                  }),
                  el("button", {
                    key: `sig:${selected.session_id}:SIGTERM`,
                    className: "btn btn-sm btn-danger",
                    type: "button",
                    disabled: signalling,
                    text: "SIGTERM",
                    onClick: () => void sendSignal(selected.session_id, "SIGTERM"),
                  }),
                  el("button", {
                    key: `sig:${selected.session_id}:SIGHUP`,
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

      return bodyChildren;
    });
  };

  refresh = async (): Promise<void> => {
    if (ctx.signal.aborted || loading) return;
    loading = true;
    renderHeader();
    try {
      let next: TerminalsSnapshot;
      try {
        next = await callPanelMethod<TerminalsSnapshot>(ctx, "terminals.snapshot", {});
      } catch (err) {
        if (ctx.signal.aborted) return;
        refreshError = formatError(err);
        return;
      }
      if (ctx.signal.aborted) return;
      snapshot = next;
      refreshError = null;

      const sessions = next.sessions ?? [];
      if (!selectedId || !sessions.some((s) => s.session_id === selectedId)) {
        const fallbackId = sessions.find((s) => !s.retired)?.session_id ?? sessions[0]?.session_id ?? null;
        if (fallbackId !== selectedId) {
          inspectSeq += 1;
          selectedId = fallbackId;
          inspectOffset = 0;
          offsetHistory = [];
          inspected = null;
          detailError = null;
        }
      }
      const selectedSession = sessions.find((s) => s.session_id === selectedId) ?? null;
      if (selectedSession && canInspect && !selectedSession.retired) {
        const targetId = selectedSession.session_id;
        const reqSeq = ++inspectSeq;
        try {
          const page = await callPanelMethod<TerminalInspectPage>(ctx, "terminals.inspect", {
            terminal_id: targetId,
            offset: inspectOffset,
            count: PAGE_SIZE,
          });
          if (!ctx.signal.aborted && reqSeq === inspectSeq && selectedId === targetId) {
            inspected = page;
            detailError = null;
          }
        } catch (err) {
          if (!ctx.signal.aborted && reqSeq === inspectSeq && selectedId === targetId) {
            detailError = formatError(err);
          }
        }
      } else if (!selectedSession || selectedSession.retired) {
        inspectSeq += 1;
        inspected = null;
        detailError = null;
      }
    } finally {
      loading = false;
      if (!ctx.signal.aborted) render();
    }
  };

  const disposeLifecycle = setupPanelLifecycle(ctx, refresh, 2000);
  render();

  return () => {
    disposeLifecycle();
    shell.dispose();
  };
}

if (typeof document !== "undefined" && typeof window !== "undefined") {
  void mountPanel(mountTerminalsPanel).catch((err) => {
    renderStandaloneFallback("Terminals", err);
  });
}
