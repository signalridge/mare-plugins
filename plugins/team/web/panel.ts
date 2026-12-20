import {
  callPanelMethod,
  createPanelShell,
  el,
  formatError,
  formatRelativeTimeMs,
  hasPanelMethod,
  mountPanel,
  renderStandaloneFallback,
  setupPanelLifecycle,
  type MarePanelContext,
} from "@mare-web/panel-sdk";

interface TeamNote {
  timestamp: number;
  author: string;
  text: string;
}

interface TeamTask {
  id: string;
  seq: number;
  title: string;
  description?: string | null;
  status: "pending" | "in_progress" | "completed" | "cancelled";
  priority: "low" | "medium" | "high";
  blocked_by: string[];
  blocks: string[];
  unresolved_blockers: string[];
  ready: boolean;
  blocked: boolean;
  owner?: string | null;
  lease_expires_at_ms?: number | null;
  lease_active: boolean;
  lease_stale: boolean;
  revision: number;
  notes: TeamNote[];
  result?: string | null;
}

interface TeamMember {
  key?: string;
  owner: string;
  active_count: number;
  stale_count: number;
  completed_count: number;
  task_ids: string[];
  next_lease_expires_at_ms?: number | null;
}

interface TeamBoardSnapshot {
  tasks: TeamTask[];
  counts: {
    total: number;
    pending: number;
    ready: number;
    blocked: number;
    in_progress: number;
    active?: number;
    stale?: number;
    completed: number;
    cancelled: number;
  };
  members: TeamMember[];
  now_ms: number;
  truncated?: boolean;
}

type FilterTab = "all" | "members" | "active" | "ready" | "blocked" | "done";

function taskBadge(task: TeamTask): { text: string; cls: string } {
  if (task.status === "completed") return { text: "completed", cls: "badge-success" };
  if (task.status === "cancelled") return { text: "cancelled", cls: "" };
  if (task.status === "in_progress") {
    return task.lease_stale
      ? { text: "stale lease", cls: "badge-warning" }
      : { text: "in_progress", cls: "badge-accent" };
  }
  if (task.blocked) return { text: "blocked", cls: "badge-warning" };
  return { text: "ready", cls: "badge-info" };
}

export async function mountTeamPanel(ctx: MarePanelContext) {
  const root = document.getElementById("app") ?? document.body;
  let snapshot: TeamBoardSnapshot = {
    tasks: [],
    counts: { total: 0, pending: 0, ready: 0, blocked: 0, in_progress: 0, completed: 0, cancelled: 0 },
    members: [],
    now_ms: Date.now(),
  };
  let activeTab: FilterTab = "all";
  let refreshError: string | null = null;
  let actionError: string | null = null;
  let loading = false;
  let mutating = false;

  let refresh!: () => Promise<void>;
  const shell = createPanelShell(root, {
    title: "Team Board",
    onRefresh: () => void refresh(),
  });

  const canRelease = hasPanelMethod(ctx, "team.release_lease");

  const releaseLease = async (task: TeamTask): Promise<void> => {
    if (!canRelease || mutating) return;
    mutating = true;
    actionError = null;
    render();
    try {
      await callPanelMethod(ctx, "team.release_lease", {
        id: task.id,
        expected_revision: task.revision,
      });
    } catch (err) {
      if (!ctx.signal.aborted) {
        actionError = formatError(err);
      }
    } finally {
      mutating = false;
      if (!ctx.signal.aborted) await refresh();
    }
  };

  const renderHeader = (): void => {
    const c = snapshot.counts;
    const shownSuffix =
      snapshot.truncated && snapshot.tasks.length < c.total
        ? ` · showing ${snapshot.tasks.length}/${c.total} (truncated)`
        : snapshot.truncated
          ? " (truncated)"
          : "";
    // in_progress includes expired (stale) leases: report live and stale leases separately
    const stale = c.stale ?? 0;
    const staleLabel = stale > 0 ? ` · ${stale} stale` : "";
    const subtitle = `${c.total} tasks · ${c.active ?? 0} active${staleLabel} · ${c.ready} ready · ${c.blocked} blocked · ${c.completed} done${shownSuffix}`;
    shell.setHeader(subtitle, loading);
  };

  const render = (): void => {
    renderHeader();
    const c = snapshot.counts;
    const memberLeaseLabels = snapshot.members.map((m) =>
      m.next_lease_expires_at_ms != null
        ? formatRelativeTimeMs(m.next_lease_expires_at_ms, snapshot.now_ms)
        : null,
    );
    const taskLeaseLabels = snapshot.tasks.map((t) =>
      t.lease_expires_at_ms != null && t.status === "in_progress"
        ? formatRelativeTimeMs(t.lease_expires_at_ms, snapshot.now_ms)
        : null,
    );
    const bodyKey = JSON.stringify({
      activeTab,
      actionError,
      refreshError,
      mutating,
      counts: c,
      truncated: snapshot.truncated === true,
      members: snapshot.members.map((m, i) => ({
        ...m,
        leaseLabel: memberLeaseLabels[i],
      })),
      tasks: snapshot.tasks.map((t, i) => ({
        ...t,
        leaseLabel: taskLeaseLabels[i],
      })),
    });

    shell.renderBody(bodyKey, () => {
      const tabsBar = el("div", { key: "tabs", className: "tabs" }, [
        ...(
          [
            ["all", `All (${c.total})`],
            ["members", `Members (${snapshot.members.length})`],
            ["active", `Active (${c.in_progress})`],
            ["ready", `Ready (${c.ready})`],
            ["blocked", `Blocked (${c.blocked})`],
            ["done", `Done (${c.completed + c.cancelled})`],
          ] as Array<[FilterTab, string]>
        ).map(([tabKey, label]) =>
          el("button", {
            key: `tab:${tabKey}`,
            className: `tab${activeTab === tabKey ? " is-active" : ""}`,
            type: "button",
            text: label,
            onClick: () => {
              activeTab = tabKey;
              render();
            },
          }),
        ),
      ]);

      const bodyChildren: Array<Node | null> = [tabsBar];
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
      if (refreshError) {
        bodyChildren.push(el("div", { key: "refresh-error", className: "error-banner", text: refreshError }));
      }
      if (snapshot.truncated) {
        bodyChildren.push(
          el("div", {
            key: "truncated-notice",
            className: "card muted",
            text:
              snapshot.tasks.length < c.total
                ? `Showing ${snapshot.tasks.length} of ${c.total} tasks (truncated to fit panel budget).`
                : "Team board snapshot truncated to fit panel budget.",
          }),
        );
      }

      if (activeTab === "members") {
        if (snapshot.members.length === 0) {
          bodyChildren.push(
            el("div", { key: "empty-members", className: "empty-state", text: "No claimed or assigned team members yet." }),
          );
        } else {
          const seenMemberKeys = new Set<string>();
          snapshot.members.forEach((m, idx) => {
            const leaseLabel = memberLeaseLabels[idx];
            let memberKey = m.key ?? m.owner;
            while (seenMemberKeys.has(memberKey)) {
              memberKey = `${memberKey}#${idx}`;
            }
            seenMemberKeys.add(memberKey);
            bodyChildren.push(
              el("div", { key: `member:${memberKey}`, className: "card" }, [
                el("div", { className: "row" }, [
                  el("strong", { className: "mono", text: `@${m.owner}` }),
                  el("div", { className: "row-wrap" }, [
                    el("span", { className: "badge badge-accent tabular", text: `${m.active_count} active` }),
                    m.stale_count > 0 &&
                      el("span", { className: "badge badge-warning tabular", text: `${m.stale_count} stale` }),
                    el("span", { className: "badge badge-success tabular", text: `${m.completed_count} done` }),
                  ]),
                ]),
                el("div", { className: "row-wrap muted mono" }, [
                  el("span", { text: `tasks: ${m.task_ids.join(", ")}` }),
                  leaseLabel !== null &&
                    el("span", {
                      text: `next lease: ${leaseLabel}`,
                    }),
                ]),
              ]),
            );
          });
        }
      } else {
        const filtered = snapshot.tasks
          .map((task, idx) => ({ task, leaseLabel: taskLeaseLabels[idx] ?? null }))
          .filter(({ task: t }) => {
            if (activeTab === "active") return t.status === "in_progress";
            if (activeTab === "ready") return t.ready;
            if (activeTab === "blocked") return t.blocked;
            if (activeTab === "done") return t.status === "completed" || t.status === "cancelled";
            return true;
          });

        if (filtered.length === 0) {
          bodyChildren.push(
            el("div", {
              key: "empty-tasks",
              className: "empty-state",
              text: snapshot.tasks.length === 0 ? "Team task board is empty." : "No tasks in this filter.",
            }),
          );
        } else {
          for (const { task, leaseLabel } of filtered) {
            const st = taskBadge(task);
            bodyChildren.push(
              el("div", { key: `task:${task.id}`, className: `card${task.status === "in_progress" ? " is-selected" : ""}` }, [
                el("div", { className: "row" }, [
                  el("div", { className: "row-wrap" }, [
                    el("span", { className: "mono dim", text: task.id }),
                    el("strong", { text: task.title }),
                  ]),
                  el("div", { className: "row-wrap" }, [
                    el("span", { className: "badge", text: task.priority }),
                    el("span", { className: `badge ${st.cls}`, text: st.text }),
                  ]),
                ]),
                task.description
                  ? el("div", { key: `task-desc:${task.id}`, className: "muted", text: task.description })
                  : null,
                el("div", { key: `task-meta:${task.id}`, className: "row" }, [
                  el("div", { className: "row-wrap muted mono" }, [
                    task.owner && el("span", { text: `@${task.owner}` }),
                    leaseLabel !== null &&
                      el("span", {
                        text: `lease ${leaseLabel}`,
                      }),
                    task.unresolved_blockers.length > 0 &&
                      el("span", { text: `waiting: ${task.unresolved_blockers.join(", ")}` }),
                    task.blocks.length > 0 &&
                      el("span", { text: `unblocks: ${task.blocks.join(", ")}` }),
                  ]),
                  canRelease &&
                    task.status === "in_progress" &&
                    el("button", {
                      key: `release:${task.id}`,
                      className: "btn btn-sm",
                      type: "button",
                      disabled: mutating,
                      text: "Release lease",
                      onClick: () => void releaseLease(task),
                    }),
                ]),
                task.result &&
                  el("div", { className: "code-box", text: `Result: ${task.result}` }),
                task.notes.length > 0 &&
                  el(
                    "div",
                    { className: "muted" },
                    task.notes.slice(-3).map((n) =>
                      el("div", {
                        className: "mono",
                        text: `[${n.author}] ${n.text}`,
                      }),
                    ),
                  ),
              ]),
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
      const next = await callPanelMethod<TeamBoardSnapshot>(ctx, "team.snapshot", {});
      if (ctx.signal.aborted) return;
      snapshot = next;
      refreshError = null;
    } catch (err) {
      if (ctx.signal.aborted) return;
      refreshError = formatError(err);
    } finally {
      loading = false;
      if (!ctx.signal.aborted) render();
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
  void mountPanel(mountTeamPanel).catch((err) => {
    renderStandaloneFallback("Team Board", err);
  });
}
