import {
  callPanelMethod,
  createPanelShell,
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
  stop_unconfirmed?: boolean;
  resumable?: boolean;
  resume_of?: string | null;
  reused?: number | null;
  result_text?: string | null;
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
    paused?: number;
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
    case "paused":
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
  let inspectSeq = 0;
  let refreshError: string | null = null;
  let detailError: string | null = null;
  let loading = false;

  let refresh!: () => Promise<void>;
  const shell = createPanelShell(root, {
    title: "Workflows",
    onRefresh: () => void refresh(),
  });

  const canInspect = hasPanelMethod(ctx, "workflows.inspect");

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
    const reqSeq = ++inspectSeq;
    selectedRunId = runId;
    detailError = null;
    render();
    if (canInspect) {
      try {
        const detail = await callPanelMethod<WorkflowRun>(ctx, "workflows.inspect", {
          run_id: runId,
        });
        if (ctx.signal.aborted || reqSeq !== inspectSeq || selectedRunId !== runId) {
          return;
        }
        inspectedRun = detail;
        detailError = null;
      } catch (err) {
        if (ctx.signal.aborted || reqSeq !== inspectSeq || selectedRunId !== runId) {
          return;
        }
        detailError = formatError(err);
      }
    }
    if (!ctx.signal.aborted) render();
  };

  const renderHeader = (): void => {
    const runs = snapshot?.runs ?? [];
    const subtitle = snapshot
      ? `${runs.length} run${runs.length === 1 ? "" : "s"} · tool ${snapshot.enabled ? "enabled" : "disabled"} (${snapshot.tool_name})`
      : "Loading workflow state…";
    shell.setHeader(subtitle, loading);
  };

  const render = (): void => {
    renderHeader();
    const runs = snapshot?.runs ?? [];
    const activeRun = getActiveRun();
    const bodyKey = JSON.stringify({
      snapshot,
      activeRun,
      refreshError,
      detailError,
    });

    shell.renderBody(bodyKey, () => {
      const bodyChildren: Array<Node | null> = [];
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
      if (snapshot?.truncated || activeRun?.truncated) {
        bodyChildren.push(
          el("div", {
            key: "truncated-notice",
            className: "card muted",
            text: "Workflow snapshot truncated to fit panel payload budget.",
          }),
        );
      }

      if (runs.length === 0) {
        bodyChildren.push(
          el("div", {
            key: "empty-runs",
            className: "empty-state",
            text: snapshot?.enabled
              ? "No workflow runs recorded in this session yet."
              : "Workflow orchestration is disabled (/workflow on to enable).",
          }),
        );
      } else {
        if (runs.length > 1) {
          const tabs = el("div", { key: "run-tabs", className: "tabs" });
          for (const run of [...runs].reverse()) {
            tabs.appendChild(
              el("button", {
                key: `tab:${run.run_id}`,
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
            el("div", { key: `run-summary:${activeRun.run_id}`, className: "card" }, [
              el("div", { className: "row" }, [
                el("div", { className: "row-wrap" }, [
                  el("strong", { text: activeRun.name }),
                  activeRun.background &&
                    el("span", { className: "badge badge-info", text: "background" }),
                  activeRun.stop_unconfirmed &&
                    el("span", { className: "badge badge-danger", text: "stop unconfirmed" }),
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
                activeRun.reused != null &&
                  activeRun.reused > 0 &&
                  el("span", {
                    className: "badge badge-info tabular",
                    text: `${activeRun.reused} reused`,
                  }),
                activeRun.resume_of &&
                  (runs.some((r) => r.run_id === activeRun.resume_of)
                    ? el("button", {
                        key: `resume-of:${activeRun.run_id}`,
                        className: "btn btn-sm",
                        type: "button",
                        text: `resumed from ${activeRun.resume_of}`,
                        onClick: () => void inspectSelected(activeRun.resume_of!),
                      })
                    : el("span", {
                        className: "badge mono",
                        text: `resumed from ${activeRun.resume_of}`,
                      })),
              ]),
              activeRun.result_text
                ? el("div", { key: `result-wrap:${activeRun.run_id}` }, [
                    el("div", { className: "section-label", text: "Result" }),
                    el("pre", {
                      key: `result:${activeRun.run_id}`,
                      className: "code-box",
                      text: activeRun.result_text,
                    }),
                  ])
                : null,
              activeRun.stop_unconfirmed
                ? el("div", {
                    className: "error-banner",
                    text: "Stop unconfirmed: one or more workflow tasks could not be confirmed stopped.",
                  })
                : null,
              activeRun.error
                ? el("div", { className: "error-banner", text: activeRun.error })
                : null,
            ]),
          );

          if (activeRun.phases.length > 0) {
            bodyChildren.push(el("div", { key: "phases-label", className: "section-label", text: "Phases & Nodes" }));
            for (const phase of activeRun.phases) {
              const phaseAgents = activeRun.agents.filter(
                (a) => (a.phase && a.phase.length > 0 ? a.phase : "(default)") === phase.title,
              );
              bodyChildren.push(
                el(
                  "div",
                  {
                    key: `phase:${activeRun.run_id}:${phase.title}`,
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
                      el("div", { key: `agent:${activeRun.run_id}:${agent.seq}`, className: "card" }, [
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
            bodyChildren.push(el("div", { key: "logs-label", className: "section-label", text: "Recent Logs" }));
            bodyChildren.push(
              el("pre", {
                key: `logs:${activeRun.run_id}`,
                className: "code-box",
                text: activeRun.logs
                  .map((l) => (l.phase ? `[${l.phase}] ${l.message}` : l.message))
                  .join("\n"),
              }),
            );
          }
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
      let next: WorkflowSnapshot;
      try {
        next = await callPanelMethod<WorkflowSnapshot>(ctx, "workflows.snapshot", {});
      } catch (err) {
        if (ctx.signal.aborted) return;
        refreshError = formatError(err);
        return;
      }
      if (ctx.signal.aborted) return;
      snapshot = next;
      refreshError = null;

      if (!selectedRunId || !next.runs.some((r) => r.run_id === selectedRunId)) {
        const fallbackId = next.runs[next.runs.length - 1]?.run_id ?? null;
        if (fallbackId !== selectedRunId) {
          inspectSeq += 1;
          selectedRunId = fallbackId;
          inspectedRun = null;
          detailError = null;
        }
      }

      if (selectedRunId && canInspect) {
        const targetRunId = selectedRunId;
        const reqSeq = ++inspectSeq;
        try {
          const detail = await callPanelMethod<WorkflowRun>(ctx, "workflows.inspect", {
            run_id: targetRunId,
          });
          if (!ctx.signal.aborted && reqSeq === inspectSeq && selectedRunId === targetRunId) {
            inspectedRun = detail;
            detailError = null;
          }
        } catch (err) {
          if (!ctx.signal.aborted && reqSeq === inspectSeq && selectedRunId === targetRunId) {
            detailError = formatError(err);
          }
        }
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
  void mountPanel(mountWorkflowPanel).catch((err) => {
    renderStandaloneFallback("Workflows", err);
  });
}
