import {
  callPanelMethod,
  createPanelShell,
  el,
  formatError,
  mountPanel,
  renderStandaloneFallback,
  setupPanelLifecycle,
  type MarePanelContext,
} from "@mare-web/panel-sdk";

interface TodoItem {
  content: string;
  status: "pending" | "in_progress" | "completed";
}

interface TodoSnapshot {
  todos: TodoItem[] | null;
  explanation?: string | null;
  total?: number;
  truncated?: boolean;
}

function statusBadge(status: TodoItem["status"]): { text: string; cls: string; mark: string } {
  switch (status) {
    case "completed":
      return { text: "done", cls: "badge-success", mark: "✓" };
    case "in_progress":
      return { text: "active", cls: "badge-accent", mark: "◐" };
    default:
      return { text: "pending", cls: "", mark: "○" };
  }
}

export async function mountTodoPanel(ctx: MarePanelContext) {
  const root = document.getElementById("app") ?? document.body;
  let snapshot: TodoSnapshot = { todos: null, explanation: null };
  let errorMsg: string | null = null;
  let loading = false;

  let refresh!: () => Promise<void>;
  const shell = createPanelShell(root, {
    title: "Todos",
    onRefresh: () => void refresh(),
  });

  const renderHeader = (): void => {
    const items = snapshot.todos ?? [];
    const shown = items.length;
    const total = typeof snapshot.total === "number" ? snapshot.total : shown;
    const isTruncated = snapshot.truncated === true || total > shown;
    const completed = items.filter((t) => t.status === "completed").length;
    const pct = shown > 0 ? Math.round((completed / shown) * 100) : 0;
    const subtitle =
      snapshot.todos === null
        ? "No active checklist"
        : isTruncated && total > shown
          ? `${shown}/${total} items (truncated)`
          : isTruncated
            ? `${completed}/${shown} completed (truncated)`
            : `${completed}/${shown} completed (${pct}%)`;
    shell.setHeader(subtitle, loading);
  };

  const render = (): void => {
    renderHeader();
    const bodyKey = JSON.stringify({ snapshot, errorMsg });
    shell.renderBody(bodyKey, () => {
      const items = snapshot.todos ?? [];
      const total = items.length;
      const totalCount = typeof snapshot.total === "number" ? snapshot.total : total;
      const isTruncated = snapshot.truncated === true || totalCount > total;
      const completed = items.filter((t) => t.status === "completed").length;
      const inProgress = items.filter((t) => t.status === "in_progress").length;
      const pending = total - completed - inProgress;
      const pct = total > 0 ? Math.round((completed / total) * 100) : 0;

      const bodyChildren: Array<Node | null> = [];
      if (errorMsg) {
        bodyChildren.push(el("div", { key: "error-banner", className: "error-banner", text: errorMsg }));
      }
      if (isTruncated) {
        bodyChildren.push(
          el("div", {
            key: "truncated-notice",
            className: "card muted",
            text:
              totalCount > total
                ? `Showing first ${total} of ${totalCount} checklist items (truncated to fit panel budget).`
                : "Checklist snapshot truncated to fit panel budget.",
          }),
        );
      }

      if (snapshot.todos === null) {
        bodyChildren.push(
          el("div", {
            key: "empty-none",
            className: "empty-state",
            text: "No active checklist in this session.",
          }),
        );
      } else {
        bodyChildren.push(
          el("div", { key: "summary-card", className: "card" }, [
            el("div", { className: "row" }, [
              el("span", { className: "section-label", text: isTruncated ? "Visible Prefix" : "Progress" }),
              el("span", {
                className: "mono tabular",
                text: isTruncated ? `${completed}/${total} visible done` : `${pct}%`,
              }),
            ]),
            !isTruncated &&
              el("div", { className: "progress-track" }, [
                (() => {
                  const fill = el("div", {
                    className: `progress-fill${pct === 100 && total > 0 ? " is-done" : ""}`,
                  });
                  fill.style.width = `${pct}%`;
                  return fill;
                })(),
              ]),
            el("div", { className: "row-wrap" }, [
              el("span", { className: "badge badge-accent tabular", text: `${inProgress} active` }),
              el("span", { className: "badge tabular", text: `${pending} pending` }),
              el("span", { className: "badge badge-success tabular", text: `${completed} done` }),
            ]),
          ]),
        );

        if (snapshot.explanation) {
          bodyChildren.push(
            el("div", { key: "plan-note", className: "card" }, [
              el("span", { className: "section-label", text: "Plan Note" }),
              el("div", { className: "muted", text: snapshot.explanation }),
            ]),
          );
        }

        if (total === 0) {
          bodyChildren.push(
            el("div", { key: "empty-cleared", className: "empty-state", text: "Checklist cleared (0 items)." }),
          );
        } else {
          for (let i = 0; i < items.length; i += 1) {
            const item = items[i]!;
            const badge = statusBadge(item.status);
            bodyChildren.push(
              el(
                "div",
                {
                  key: `todo:${i}`,
                  className: `card${item.status === "in_progress" ? " is-selected" : ""}`,
                },
                [
                  el("div", { className: "row" }, [
                    el("div", { className: "row-wrap" }, [
                      el("span", { className: "mono dim", text: `${i + 1}.` }),
                      el("span", { className: "mono", text: badge.mark }),
                      el("span", { text: item.content }),
                    ]),
                    el("span", { className: `badge ${badge.cls}`, text: badge.text }),
                  ]),
                ],
              ),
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
      const next = await callPanelMethod<TodoSnapshot>(ctx, "todo.snapshot", {});
      if (ctx.signal.aborted) return;
      snapshot = {
        todos: Array.isArray(next?.todos) ? next.todos : null,
        explanation: typeof next?.explanation === "string" ? next.explanation : null,
        total: typeof next?.total === "number" ? next.total : undefined,
        truncated: next?.truncated === true,
      };
      errorMsg = null;
    } catch (err) {
      if (ctx.signal.aborted) return;
      errorMsg = formatError(err);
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
  void mountPanel(mountTodoPanel).catch((err) => {
    renderStandaloneFallback("Todos", err);
  });
}
