import {
  callPanelMethod,
  createPanelShell,
  el,
  formatDurationMs,
  formatError,
  formatRelativeTimeMs,
  hasPanelMethod,
  mountPanel,
  renderStandaloneFallback,
  setupPanelLifecycle,
  type MarePanelContext,
} from "@mare-web/panel-sdk";

interface LoopTask {
  id: string;
  revision: number;
  mode: "fixed" | "adaptive";
  prompt: string;
  status: "active" | "paused" | "expired";
  next_due?: number | null;
  effective_delay: number;
  delay_reason: string;
  pending: boolean;
  owned_turn_id?: string | null;
  error?: string | null;
}

interface DurableSchedule {
  revision: number;
  record: {
    id: string;
    title: string;
    prompt: string;
    kind: string;
    scheduled_at: string;
  };
  timing?: {
    kind: string;
    cron?: string;
    rrule?: string;
    every_seconds?: number;
    after_seconds?: number;
  };
  target?: {
    kind: string;
    session_id?: string;
  };
  delivery_history?: {
    record_count?: number;
    earlier_records_unavailable?: boolean;
    earlier_records_pruned?: boolean;
    last_delivery?: DeliveryHistoryRecord | null;
  };
  last_delivery?: DeliveryHistoryRecord | null;
  status: "active" | "paused" | "ended";
  updated_at: string;
  last_error?: { code?: string; message?: string; at?: string } | string | null;
}

interface DeliveryHistoryRecord {
  message_id?: string;
  input_id?: string;
  target_session_id?: string;
  scheduled_at?: string;
  delivered_at?: string;
  prompt?: string;
}

interface ScheduleSnapshot {
  loop_tasks: LoopTask[];
  loop_total?: number;
  loop_truncated?: boolean;
  durable: {
    items: DurableSchedule[];
    total: number;
    shown?: number;
    truncated?: boolean;
  };
  limits: {
    minimum_seconds?: number;
    retention_days?: number;
    retention_records?: number;
  };
  now_ms: number;
  truncated?: boolean;
}

type ScheduleTab = "all" | "durable" | "loops";

function formatScheduleError(err: DurableSchedule["last_error"]): string | null {
  if (!err) return null;
  if (typeof err === "string") return err;
  const code = err.code ? `[${err.code}] ` : "";
  const msg = err.message ?? "Delivery failed";
  const at = err.at ? ` (${err.at})` : "";
  return `${code}${msg}${at}`;
}

function deliverySignature(item: DurableSchedule | undefined): string {
  if (!item) return "";
  const recordCount = item.delivery_history?.record_count ?? null;
  const last = item.delivery_history?.last_delivery ?? item.last_delivery ?? null;
  return JSON.stringify({
    record_count: recordCount,
    last_delivery: last
      ? {
          message_id: last.message_id ?? null,
          input_id: last.input_id ?? null,
          delivered_at: last.delivered_at ?? null,
          scheduled_at: last.scheduled_at ?? null,
        }
      : null,
  });
}

function canToggleDurableTarget(item: DurableSchedule, sessionId: string | undefined): boolean {
  return (
    item.target?.kind !== "session" ||
    (typeof sessionId === "string" && item.target.session_id === sessionId)
  );
}

function scheduleBadge(status: string): string {
  switch (status) {
    case "active":
      return "badge-accent";
    case "paused":
      return "badge-warning";
    case "ended":
    case "expired":
      return "";
    default:
      return "badge-info";
  }
}

export async function mountSchedulePanel(ctx: MarePanelContext) {
  const root = document.getElementById("app") ?? document.body;
  let snapshot: ScheduleSnapshot = {
    loop_tasks: [],
    durable: { items: [], total: 0 },
    limits: {},
    now_ms: Date.now(),
  };
  let activeTab: ScheduleTab = "all";
  let expandedId: string | null = null;
  let expandedDeliverySig: string | null = null;
  let expandedHistory: DeliveryHistoryRecord[] = [];
  let historyTruncated = false;
  let historyNextBefore: string | null = null;
  let historyLoading = false;
  let historySeq = 0;
  let refreshError: string | null = null;
  let actionError: string | null = null;
  let loading = false;
  let mutating = false;

  let refresh!: () => Promise<void>;
  const shell = createPanelShell(root, {
    title: "Schedule",
    onRefresh: () => void refresh(),
  });

  const boundSessionId = ctx.binding.scope === "session" ? ctx.binding.session_id : undefined;
  const canControlLoop = hasPanelMethod(ctx, "schedule.control");
  const canToggleDurable = hasPanelMethod(ctx, "schedule.toggle_durable");
  const canHistory = hasPanelMethod(ctx, "schedule.history");

  const controlLoop = async (
    action: "pause" | "resume" | "stop",
    target: string,
  ): Promise<void> => {
    if (!canControlLoop || mutating) return;
    mutating = true;
    actionError = null;
    render();
    try {
      await callPanelMethod(ctx, "schedule.control", { action, target });
    } catch (err) {
      if (!ctx.signal.aborted) actionError = formatError(err);
    } finally {
      mutating = false;
      if (!ctx.signal.aborted) await refresh();
    }
  };

  const toggleDurable = async (item: DurableSchedule): Promise<void> => {
    if (!canToggleDurable || mutating || !canToggleDurableTarget(item, boundSessionId)) return;
    mutating = true;
    actionError = null;
    render();
    try {
      await callPanelMethod(ctx, "schedule.toggle_durable", {
        id: item.record.id,
        active: item.status !== "active",
        expected_updated_at: item.updated_at,
      });
    } catch (err) {
      if (!ctx.signal.aborted) actionError = formatError(err);
    } finally {
      mutating = false;
      if (!ctx.signal.aborted) await refresh();
    }
  };

  const loadFirstHistoryPage = async (
    id: string,
    opts?: { clearExisting?: boolean; clearActionError?: boolean },
  ): Promise<void> => {
    const reqSeq = ++historySeq;
    if (opts?.clearExisting) {
      expandedHistory = [];
    }
    historyTruncated = false;
    historyNextBefore = null;
    historyLoading = Boolean(canHistory);
    if (opts?.clearActionError) {
      actionError = null;
    }
    render();
    if (canHistory) {
      try {
        const res = await callPanelMethod<{
          records?: DeliveryHistoryRecord[];
          truncated?: boolean;
          next_before?: string | null;
        }>(ctx, "schedule.history", { request: { id, limit: 15 } });
        if (ctx.signal.aborted || expandedId !== id || reqSeq !== historySeq) {
          return;
        }
        expandedHistory = Array.isArray(res?.records) ? res.records : [];
        historyTruncated = res?.truncated === true;
        historyNextBefore = typeof res?.next_before === "string" ? res.next_before : null;
      } catch (err) {
        if (!ctx.signal.aborted && expandedId === id && reqSeq === historySeq) {
          actionError = formatError(err);
        }
      } finally {
        if (!ctx.signal.aborted && expandedId === id && reqSeq === historySeq) {
          historyLoading = false;
        }
      }
    }
    if (!ctx.signal.aborted && expandedId === id && reqSeq === historySeq) {
      render();
    }
  };

  const inspectDurable = async (id: string): Promise<void> => {
    if (expandedId === id) {
      historySeq += 1;
      expandedId = null;
      expandedDeliverySig = null;
      expandedHistory = [];
      historyTruncated = false;
      historyNextBefore = null;
      historyLoading = false;
      render();
      return;
    }
    expandedId = id;
    const item = (snapshot.durable?.items ?? []).find((i) => i.record.id === id);
    expandedDeliverySig = deliverySignature(item);
    await loadFirstHistoryPage(id, { clearExisting: true, clearActionError: true });
  };

  const loadOlderHistory = async (): Promise<void> => {
    const targetId = expandedId;
    const before = historyNextBefore;
    if (!canHistory || !targetId || !before || historyLoading) return;
    const reqSeq = ++historySeq;
    historyLoading = true;
    actionError = null;
    render();
    try {
      const res = await callPanelMethod<{
        records?: DeliveryHistoryRecord[];
        truncated?: boolean;
        next_before?: string | null;
      }>(ctx, "schedule.history", { request: { id: targetId, limit: 15, before } });
      if (ctx.signal.aborted || expandedId !== targetId || reqSeq !== historySeq) {
        return;
      }
      const nextRecords = Array.isArray(res?.records) ? res.records : [];
      expandedHistory = [...expandedHistory, ...nextRecords];
      historyTruncated = res?.truncated === true;
      historyNextBefore = typeof res?.next_before === "string" ? res.next_before : null;
    } catch (err) {
      if (!ctx.signal.aborted && expandedId === targetId && reqSeq === historySeq) {
        actionError = formatError(err);
      }
    } finally {
      if (!ctx.signal.aborted && expandedId === targetId && reqSeq === historySeq) {
        historyLoading = false;
      }
    }
    if (!ctx.signal.aborted && expandedId === targetId && reqSeq === historySeq) {
      render();
    }
  };

  const durableStats = () => {
    const durableItems = snapshot.durable?.items ?? [];
    const durableTotal =
      typeof snapshot.durable?.total === "number" ? snapshot.durable.total : durableItems.length;
    const isDurableTruncated =
      snapshot.durable?.truncated === true || durableTotal > durableItems.length;
    const loopItems = snapshot.loop_tasks ?? [];
    const loopTotal =
      typeof snapshot.loop_total === "number" ? snapshot.loop_total : loopItems.length;
    const isLoopTruncated =
      snapshot.loop_truncated === true || loopTotal > loopItems.length;
    return { durableItems, durableTotal, isDurableTruncated, loopItems, loopTotal, isLoopTruncated };
  };

  const renderHeader = (): void => {
    const { durableItems, durableTotal, isDurableTruncated, loopItems, loopTotal, isLoopTruncated } =
      durableStats();
    const durableLabel = isDurableTruncated
      ? `${durableItems.length}/${durableTotal} durable (truncated)`
      : `${durableTotal} durable`;
    const loopLabel = isLoopTruncated
      ? `${loopItems.length}/${loopTotal} session loops (truncated)`
      : `${loopTotal} session loop${loopTotal === 1 ? "" : "s"}`;
    const subtitle = `${durableLabel} · ${loopLabel}`;
    shell.setHeader(subtitle, loading);
  };

  const render = (): void => {
    renderHeader();
    const { durableItems, durableTotal, isDurableTruncated, loopItems, loopTotal, isLoopTruncated } =
      durableStats();
    const loopDueLabels = loopItems.map((t) =>
      t.next_due != null ? formatRelativeTimeMs(t.next_due, snapshot.now_ms) : null,
    );
    const bodyKey = JSON.stringify({
      activeTab,
      expandedId,
      expandedHistory,
      historyTruncated,
      historyNextBefore,
      historyLoading,
      refreshError,
      actionError,
      mutating,
      durableTotal,
      isDurableTruncated,
      loopTotal,
      isLoopTruncated,
      truncated: snapshot.truncated === true,
      durableItems,
      loopTasks: loopItems.map((t, i) => ({
        ...t,
        dueLabel: loopDueLabels[i],
      })),
    });

    shell.renderBody(bodyKey, () => {
      const tabs = el("div", { key: "tabs", className: "tabs" }, [
        ...(
          [
            ["all", `All (${durableTotal + loopTotal})`],
            ["durable", `Durable (${durableTotal})`],
            [
              "loops",
              isLoopTruncated ? `Loops (${loopItems.length}/${loopTotal})` : `Loops (${loopTotal})`,
            ],
          ] as Array<[ScheduleTab, string]>
        ).map(([key, label]) =>
          el("button", {
            key: `tab:${key}`,
            className: `tab${activeTab === key ? " is-active" : ""}`,
            type: "button",
            text: label,
            onClick: () => {
              activeTab = key;
              render();
            },
          }),
        ),
      ]);

      const bodyChildren: Array<Node | null> = [tabs];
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
      const showDurable = activeTab === "all" || activeTab === "durable";
      const showLoops = activeTab === "all" || activeTab === "loops";
      if (refreshError) {
        bodyChildren.push(el("div", { key: "refresh-error", className: "error-banner", text: refreshError }));
      }
      if (snapshot.truncated === true && !(showDurable && isDurableTruncated) && !(showLoops && isLoopTruncated)) {
        bodyChildren.push(
          el("div", {
            key: "snapshot-truncated",
            className: "card muted",
            text: "Schedule snapshot truncated to fit panel budget.",
          }),
        );
      }

      if (showDurable) {
        bodyChildren.push(el("div", { key: "durable-label", className: "section-label", text: "Durable Schedules" }));
        if (isDurableTruncated) {
          bodyChildren.push(
            el("div", {
              key: "durable-truncated",
              className: "card muted",
              text:
                durableTotal > durableItems.length
                  ? `Showing first ${durableItems.length} of ${durableTotal} durable schedules (truncated).`
                  : "Durable schedules snapshot truncated to fit panel budget.",
            }),
          );
        }
        if (durableItems.length === 0) {
          bodyChildren.push(
            el("div", { key: "empty-durable", className: "empty-state", text: "No durable schedules configured." }),
          );
        } else {
          for (const item of durableItems) {
            const isExpanded = expandedId === item.record.id;
            const lastErrorText = formatScheduleError(item.last_error);
            bodyChildren.push(
              el(
                "div",
                { key: `durable:${item.record.id}`, className: `card${isExpanded ? " is-selected" : ""}` },
                [
                  el("div", { className: "row" }, [
                    el("div", { className: "row-wrap" }, [
                      el("strong", { text: item.record.title }),
                      el("span", { className: "badge mono", text: item.record.kind }),
                    ]),
                    el("span", {
                      className: `badge ${scheduleBadge(item.status)}`,
                      text: item.status,
                    }),
                  ]),
                  el("div", { className: "muted", text: item.record.prompt }),
                  lastErrorText &&
                    el("div", {
                      key: `last-error:${item.record.id}`,
                      className: "error-banner",
                      text: lastErrorText,
                    }),
                  el("div", { className: "row" }, [
                    el("div", { className: "row-wrap muted mono" }, [
                      el("span", { text: `next: ${item.record.scheduled_at}` }),
                      item.target?.kind &&
                        el("span", {
                          text: item.target.session_id
                            ? `target: ${item.target.kind} (${item.target.session_id})`
                            : `target: ${item.target.kind}`,
                        }),
                    ]),
                    el("div", { className: "row-wrap" }, [
                      canHistory &&
                        el("button", {
                          key: `hist:${item.record.id}`,
                          className: "btn btn-sm",
                          type: "button",
                          text: isExpanded ? "Hide History" : "History",
                          onClick: () => void inspectDurable(item.record.id),
                        }),
                      canToggleDurable &&
                        item.status !== "ended" &&
                        canToggleDurableTarget(item, boundSessionId) &&
                        el("button", {
                          key: `toggle:${item.record.id}`,
                          className: "btn btn-sm btn-accent",
                          type: "button",
                          disabled: mutating,
                          text: item.status === "active" ? "Pause" : "Resume",
                          onClick: () => void toggleDurable(item),
                        }),
                    ]),
                  ]),
                  isExpanded &&
                    el("div", { key: `histbox:${item.record.id}`, className: "card" }, [
                      el("div", { className: "code-box" }, [
                        expandedHistory.length === 0
                          ? historyLoading
                            ? "Loading delivery records..."
                            : "No delivery records yet."
                          : expandedHistory
                              .map((h) => {
                                const ref = h.input_id ?? h.message_id ?? "enqueued";
                                const target = h.target_session_id ? ` → ${h.target_session_id}` : "";
                                return `${h.delivered_at ?? "?"} · ${ref}${target}`;
                              })
                              .join("\n"),
                      ]),
                      historyTruncated &&
                        el("div", {
                          key: `hist-trunc:${item.record.id}`,
                          className: "muted",
                          text: "History page truncated to fit panel payload budget.",
                        }),
                      historyNextBefore &&
                        el("button", {
                          key: `hist-older:${item.record.id}`,
                          className: "btn btn-sm",
                          type: "button",
                          disabled: historyLoading,
                          text: historyLoading ? "Loading..." : "Load older",
                          onClick: () => void loadOlderHistory(),
                        }),
                    ]),
                ],
              ),
            );
          }
        }
      }

      if (showLoops) {
        bodyChildren.push(el("div", { key: "loops-label", className: "section-label", text: "Session Loop Timers" }));
        if (isLoopTruncated) {
          bodyChildren.push(
            el("div", {
              key: "loops-truncated",
              className: "card muted",
              text:
                loopTotal > loopItems.length
                  ? `Showing first ${loopItems.length} of ${loopTotal} session loop timers (truncated).`
                  : "Session loop timers truncated to fit panel budget.",
            }),
          );
        }
        if (loopItems.length === 0) {
          bodyChildren.push(
            el("div", { key: "empty-loops", className: "empty-state", text: "No active /loop timers in this session." }),
          );
        } else {
          loopItems.forEach((t, idx) => {
            const dueLabel = loopDueLabels[idx];
            bodyChildren.push(
              el("div", { key: `loop:${t.id}`, className: "card" }, [
                el("div", { className: "row" }, [
                  el("div", { className: "row-wrap" }, [
                    el("span", { className: "mono dim", text: `#${t.id}` }),
                    el("span", { className: "badge mono", text: t.mode }),
                    el("span", {
                      className: "badge mono tabular",
                      text: formatDurationMs(t.effective_delay),
                    }),
                  ]),
                  el("span", {
                    className: `badge ${scheduleBadge(t.status)}`,
                    text: t.status,
                  }),
                ]),
                el("div", { text: t.prompt }),
                el("div", { className: "row" }, [
                  el("div", { className: "row-wrap muted mono" }, [
                    dueLabel !== null &&
                      el("span", {
                        text: `due ${dueLabel}`,
                      }),
                    el("span", { text: t.delay_reason }),
                  ]),
                  canControlLoop &&
                    t.status !== "expired" &&
                    el("div", { className: "row-wrap" }, [
                      el("button", {
                        key: `loop-toggle:${t.id}`,
                        className: "btn btn-sm",
                        type: "button",
                        disabled: mutating,
                        text: t.status === "active" ? "Pause" : "Resume",
                        onClick: () =>
                          void controlLoop(t.status === "active" ? "pause" : "resume", t.id),
                      }),
                      el("button", {
                        key: `loop-stop:${t.id}`,
                        className: "btn btn-sm btn-danger",
                        type: "button",
                        disabled: mutating,
                        text: "Stop",
                        onClick: () => void controlLoop("stop", t.id),
                      }),
                    ]),
                ]),
                t.error ? el("div", { className: "error-banner", text: t.error }) : null,
              ]),
            );
          });
        }
      }

      return bodyChildren;
    });
  };

  refresh = async (): Promise<void> => {
    if (ctx.signal.aborted || loading) return;
    loading = true;
    renderHeader();
    let reloadHistoryId: string | null = null;
    try {
      const next = await callPanelMethod<ScheduleSnapshot>(ctx, "schedule.snapshot", {});
      if (ctx.signal.aborted) return;
      snapshot = next;
      if (expandedId) {
        const nextExpanded = (next.durable?.items ?? []).find((i) => i.record.id === expandedId);
        if (!nextExpanded) {
          historySeq += 1;
          expandedId = null;
          expandedDeliverySig = null;
          expandedHistory = [];
          historyTruncated = false;
          historyNextBefore = null;
          historyLoading = false;
        } else if (canHistory) {
          const nextSig = deliverySignature(nextExpanded);
          if (expandedDeliverySig !== nextSig) {
            expandedDeliverySig = nextSig;
            reloadHistoryId = expandedId;
          }
        }
      }
      refreshError = null;
    } catch (err) {
      if (ctx.signal.aborted) return;
      refreshError = formatError(err);
    } finally {
      loading = false;
      if (!ctx.signal.aborted) render();
    }
    if (reloadHistoryId && !ctx.signal.aborted && expandedId === reloadHistoryId) {
      await loadFirstHistoryPage(reloadHistoryId, { clearExisting: false, clearActionError: false });
    }
  };

  const disposeLifecycle = setupPanelLifecycle(ctx, refresh, 2500);
  render();

  return () => {
    disposeLifecycle();
    shell.dispose();
  };
}

if (typeof document !== "undefined" && typeof window !== "undefined") {
  void mountPanel(mountSchedulePanel).catch((err) => {
    renderStandaloneFallback("Schedule", err);
  });
}
