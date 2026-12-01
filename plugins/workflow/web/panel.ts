import {
  callPanelMethod,
  clear,
  el,
  formatDurationMs,
  formatError,
  hasPanelMethod,
  mountPanel,
  renderStandaloneFallback,
  setupPanelLifecycle,
  type MarePanelContext,
} from "@mare-web/panel-sdk";

interface WorkflowPhase {
  title: string;
  detail?: string;
  provider?: string;
  model?: string;
  total: number;
  running: number;
  queued: number;
  completed: number;
  failed: number;
  cancelled: number;
  interrupted: number;
  status: string;
}

interface WorkflowAgent {
  seq: number;
  label: string;
  phase?: string;
  status: string;
  provider?: string;
  model?: string;
  duration_ms?: number | null;
  tool_calls: number;
  summary?: string | null;
  error?: string | null;
}

interface WorkflowLog {
  ts_ms?: number;
  phase?: string;
  message: string;
}

interface WorkflowRun {
  run_id: string;
  name: string;
  description: string;
  status: string;
  background: boolean;
  current_phase?: string | null;
  duration_ms?: number | null;
  error?: string | null;
  counts: {
    total: number;
    running: number;
    queued: number;
    completed: number;
    failed: number;
    cancelled: number;
    interrupted: number;
  };
  phases: WorkflowPhase[];
  agents: WorkflowAgent[];
  logs: WorkflowLog[];
  truncated?: boolean;
}

interface WorkflowSnapshot {
  enabled: boolean;
  tool_name: string;
  counts: {
    total: number;
    running: number;
    completed: number;
    failed: number;
    cancelled: number;
    interrupted: number;
  };
  runs: WorkflowRun[];
  truncated?: boolean;
}

function statusBadgeClass(status: string): string {
  switch (status) {
    case "completed":
      return "badge-success";
    case "running":
      return "badge-accent";
    case "cancelled":
    case "interrupted":
    case "stop_unconfirmed":
      return "badge-warning";
    case "failed":
      return "badge-danger";
    default:
      return "";
  }
}

export async function mountWorkflowPanel(ctx: MarePanelContext) {
  const root = document.getElementById("app") ?? document.body;
  let snapshot: WorkflowSnapshot | null = null;
  let selectedRunId: string | null = null;
  let inspectedRun: WorkflowRun | null = null;
  let errorMsg: string | null = null;
  let loading = false;

  const getActiveRun = (): WorkflowRun | null => {
    const runs = snapshot?.runs ?? [];
    if (runs.length === 0) return null;
    if (inspectedRun && inspectedRun.run_id === selectedRunId) {
      return inspectedRun;
    }
    return (
      runs.find((r) => r.run_id === selectedRunId) ??
      runs[runs.length - 1] ??
      null
    );
  };

  const inspectSelected = async (runId: string): Promise<void> => {
    selectedRunId = runId;
    if (hasPanelMethod(ctx, "workflows.inspect")) {
      try {
        inspectedRun = await callPanelMethod<WorkflowRun>(ctx, "workflows.inspect", {
          run_id: runId,
        });
      } catch (err) {
        if (!ctx.signal.aborted) {
          errorMsg = formatError(err);
        }
      }
    }
    if (!ctx.signal.aborted) render();
  };

  const render = (): void => {
    clear(root);
    const runs = snapshot?.runs ?? [];
    const activeRun = getActiveRun();
    const subtitle = snapshot
      ? `${runs.length} run${runs.length === 1 ? "" : "s"} · tool ${snapshot.enabled ? "enabled" : "disabled"} (${snapshot.tool_name})`
      : "Loading workflow state…";

    const bodyChildren: Array<Node | null> = [];
    if (errorMsg) {
      bodyChildren.push(el("div", { className: "error-banner", text: errorMsg }));
    }

    if (runs.length === 0) {
      bodyChildren.push(
        el("div", {
          className: "empty-state",
          text: snapshot?.enabled
            ? "No workflow runs recorded in this session yet."
            : "Workflow orchestration is disabled (/workflow on to enable).",
        }),
      );
    } else {
      if (runs.length > 1) {
        const tabs = el("div", { className: "tabs" });
        for (const run of [...runs].reverse()) {
          tabs.appendChild(
            el("button", {
              className: `tab${activeRun?.run_id === run.run_id ? " is-active" : ""}`,
              type: "button",
              text: `${run.name} (${run.status})`,
              onClick: () => void inspectSelected(run.run_id),
            }),
          );
        }
        bodyChildren.push(tabs);
      }

      if (activeRun) {
        const total = activeRun.counts.total;
        const done =
          activeRun.counts.completed +
          activeRun.counts.failed +
          activeRun.counts.cancelled +
          activeRun.counts.interrupted;
        const pct = total > 0 ? Math.round((done / total) * 100) : 0;

        bodyChildren.push(
          el("div", { className: "card" }, [
            el("div", { className: "row" }, [
              el("div", { className: "row-wrap" }, [
                el("strong", { text: activeRun.name }),
                activeRun.background &&
                  el("span", { className: "badge badge-info", text: "background" }),
              ]),
              el("span", {
                className: `badge ${statusBadgeClass(activeRun.status)}`,
                text: activeRun.status,
              }),
            ]),
            activeRun.description
              ? el("div", { className: "muted", text: activeRun.description })
              : null,
            el("div", { className: "progress-track" }, [
              (() => {
                const fill = el("div", {
                  className: `progress-fill${
                    activeRun.status === "failed"
                      ? " is-danger"
                      : activeRun.status === "completed"
                        ? " is-done"
                        : ""
                  }`,
                });
                fill.style.width = `${pct}%`;
                return fill;
              })(),
            ]),
            el("div", { className: "row-wrap" }, [
              el("span", {
                className: "badge tabular",
                text: `${done}/${total} agents`,
              }),
              el("span", {
                className: "badge mono tabular",
                text: formatDurationMs(activeRun.duration_ms),
              }),
              activeRun.current_phase &&
                el("span", {
                  className: "badge badge-accent",
                  text: `phase: ${activeRun.current_phase}`,
                }),
            ]),
            activeRun.error
              ? el("div", { className: "error-banner", text: activeRun.error })
              : null,
          ]),
        );

        if (activeRun.phases.length > 0) {
          bodyChildren.push(el("div", { className: "section-label", text: "Phases & Nodes" }));
          for (const phase of activeRun.phases) {
            const phaseAgents = activeRun.agents.filter(
              (a) => (a.phase && a.phase.length > 0 ? a.phase : "(default)") === phase.title,
            );
            bodyChildren.push(
              el(
                "div",
                {
                  className: `card${
                    activeRun.current_phase === phase.title && activeRun.status === "running"
                      ? " is-selected"
                      : ""
                  }`,
                },
                [
                  el("div", { className: "row" }, [
                    el("strong", { text: phase.title }),
                    el("div", { className: "row-wrap" }, [
                      el("span", {
                        className: "badge mono tabular",
                        text: `${phase.completed}/${phase.total}`,
                      }),
                      el("span", {
                        className: `badge ${statusBadgeClass(phase.status)}`,
                        text: phase.status,
                      }),
                    ]),
                  ]),
                  phase.detail ? el("div", { className: "muted", text: phase.detail }) : null,
                  ...phaseAgents.map((agent) =>
                    el("div", { className: "card" }, [
                      el("div", { className: "row" }, [
                        el("div", { className: "row-wrap" }, [
                          el("span", { className: "mono dim", text: `#${agent.seq}` }),
                          el("span", { text: agent.label }),
                        ]),
                        el("span", {
                          className: `badge ${statusBadgeClass(agent.status)}`,
                          text: agent.status,
                        }),
                      ]),
                      el("div", { className: "row-wrap muted" }, [
                        agent.model && el("span", { className: "mono", text: agent.model }),
                        el("span", {
                          className: "mono tabular",
                          text: formatDurationMs(agent.duration_ms),
                        }),
                        agent.tool_calls > 0 &&
                          el("span", {
                            className: "mono tabular",
                            text: `${agent.tool_calls} tools`,
                          }),
                      ]),
                      (agent.error || agent.summary) &&
                        el("div", {
                          className: agent.error ? "error-banner" : "muted",
                          text: agent.error ?? agent.summary ?? "",
                        }),
                    ]),
                  ),
                ],
              ),
            );
          }
        }

        if (activeRun.logs.length > 0) {
          bodyChildren.push(el("div", { className: "section-label", text: "Recent Logs" }));
          bodyChildren.push(
            el("pre", {
              className: "code-box",
              text: activeRun.logs
                .map((l) => (l.phase ? `[${l.phase}] ${l.message}` : l.message))
                .join("\n"),
            }),
          );
        }
      }
    }

    root.appendChild(
      el("div", { className: "panel-shell" }, [
        el("div", { className: "panel-header" }, [
          el("div", { className: "panel-title-wrap" }, [
            el("div", { className: "panel-title", text: "Workflows" }),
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
      const next = await callPanelMethod<WorkflowSnapshot>(ctx, "workflows.snapshot", {});
      if (ctx.signal.aborted) return;
      snapshot = next;
      if (!selectedRunId && next.runs.length > 0) {
        selectedRunId = next.runs[next.runs.length - 1]!.run_id;
      }
      if (selectedRunId && hasPanelMethod(ctx, "workflows.inspect")) {
        const exists = next.runs.some((r) => r.run_id === selectedRunId);
        if (exists) {
          inspectedRun = await callPanelMethod<WorkflowRun>(ctx, "workflows.inspect", {
            run_id: selectedRunId,
          });
        } else {
          inspectedRun = null;
          selectedRunId = next.runs[next.runs.length - 1]?.run_id ?? null;
        }
      }
      errorMsg = null;
    } catch (err) {
      if (ctx.signal.aborted) return;
      errorMsg = formatError(err);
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
  void mountPanel(mountWorkflowPanel).catch((err) => {
    renderStandaloneFallback("Workflows", err);
  });
}
