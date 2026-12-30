---@meta
-- Public LuaLS type annotations for the `workflow` plugin.

---@class mare.Ctx
---@field workflows? mare.WorkflowService

---@class mare.WorkflowService
local Workflow = {}

--- Return the currently registered workflow orchestration tool name.
---@return string
function Workflow:tool_name() end

---@class mare.WorkflowRunCounts
---@field total integer
---@field running integer
---@field queued integer
---@field completed integer
---@field failed integer
---@field cancelled integer
---@field interrupted integer

---@class mare.WorkflowPhaseSnapshot
---@field title string
---@field detail? string
---@field model? string
---@field total integer
---@field running integer
---@field queued integer
---@field completed integer
---@field failed integer
---@field cancelled integer
---@field interrupted integer
---@field status string

---@class mare.WorkflowAgentSnapshot
---@field seq integer
---@field label string
---@field phase? string
---@field status string
---@field model? string
---@field duration_ms? integer
---@field started_at_ms? integer
---@field ended_at_ms? integer
---@field tool_calls integer
---@field summary? string
---@field error? string
---@field usage? table

---@class mare.WorkflowRunSnapshot
---@field run_id string
---@field name string
---@field description string
---@field status string
---@field background boolean
---@field current_phase? string
---@field started_at_ms? integer
---@field ended_at_ms? integer
---@field duration_ms? integer
---@field error? string
---@field stop_unconfirmed boolean
---@field resumable? boolean
---@field resume_of? string
---@field reused? integer
---@field result_text? string Inspect only: read lazily from `workflow/run-result`.
---@field counts mare.WorkflowRunCounts
---@field phases mare.WorkflowPhaseSnapshot[]
---@field agents mare.WorkflowAgentSnapshot[]
---@field logs table[]
---@field truncated? boolean

---@class mare.WorkflowSnapshot
---@field enabled boolean
---@field tool_name string
---@field counts {total: integer, running: integer, completed: integer, failed: integer, cancelled: integer, interrupted: integer, paused?: integer}
---@field runs mare.WorkflowRunSnapshot[]
---@field truncated? boolean

--- Return a detached read-only snapshot of workflow runs in the current session.
---@return mare.WorkflowSnapshot
function Workflow:snapshot() end

---@class mare.SavedWorkflowEntry
---@field name string
---@field scope string
---@field description string
---@field when_to_use? string
---@field problem? string
---@field shadowed? boolean

--- Return a detached read-only inspection view for a single workflow run.
---@param run_id string
---@return mare.WorkflowRunSnapshot Raises structured error (`workflows.unknown_run`).
function Workflow:inspect(run_id) end

--- List saved workflows discovered in user, trusted project, and package directories.
---@return mare.SavedWorkflowEntry[]
function Workflow:list_saved() end

---@class mare.WorkflowConfig
---@field tool_enabled? boolean Whether workflow tool & prompt guidance are active (default false)
---@field tool_name? string Registered tool name (default "workflow")
---@field max_result_chars? integer Max formatted return text characters (default 50000)
---@field child_result_chars? integer Max characters retained per child agent result (default 12000)
---@field child_timeout_ms? integer Per-child agent timeout in ms (default 7200000)
---@field stop_grace_ms? integer Cooperative cancel grace period in ms (default 3000)
---@field max_concurrent_agents? integer Max concurrent subagents (0 = default 8)
---@field max_total_agents? integer Max total subagents per workflow run (default 1000)
---@field max_items_per_call? integer Max items per parallel/pipeline call (default 4096)
---@field sync_timeout_ms? integer Max synchronous Lua slice without host progress in ms (default 5000)

---@class mare.WorkflowPhaseMeta
---@field title string
---@field detail? string
---@field model? string

---@class mare.WorkflowMeta
---@field name string Short kebab-case workflow identifier
---@field description string One-line summary of what this run does
---@field when_to_use? string
---@field phases? mare.WorkflowPhaseMeta[]

---@class mare.WorkflowAgentOpts
---@field label? string
---@field type? string Subagent type (e.g. "general", "explore", "plan", or a custom registered type)
---@field phase? string
---@field model? string
---@field effort? string
---@field schema? table JSON Schema (object root)
---@field tools? string[]
---@field system? string
---@field cwd? string
