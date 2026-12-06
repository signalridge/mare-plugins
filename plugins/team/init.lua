local function fail_result(msg, code)
	return { content = require("team.board").clean_error(msg), is_error = true, error_code = code }
end

local function ok_result(val)
	return { content = mare.json.encode(val, { pretty = true }), details = val }
end

local COUNTS_SCHEMA = {
	type = "object",
	additionalProperties = false,
	required = { "total", "pending", "ready", "blocked", "in_progress", "completed", "cancelled" },
	properties = {
		total = { type = "integer" },
		pending = { type = "integer" },
		ready = { type = "integer" },
		blocked = { type = "integer" },
		in_progress = { type = "integer" },
		completed = { type = "integer" },
		cancelled = { type = "integer" },
	},
}

local TASK_VIEW_SCHEMA = {
	type = "object",
	additionalProperties = false,
	required = {
		"id",
		"seq",
		"title",
		"status",
		"priority",
		"blocked_by",
		"blocks",
		"unresolved_blockers",
		"ready",
		"blocked",
		"lease_active",
		"lease_stale",
		"revision",
		"notes",
		"created_at_ms",
		"updated_at_ms",
	},
	properties = {
		id = { type = "string" },
		seq = { type = "integer" },
		title = { type = "string" },
		description = { type = { "string", "null" } },
		status = { type = "string", enum = { "pending", "in_progress", "completed", "cancelled" } },
		priority = { type = "string", enum = { "low", "medium", "high" } },
		blocked_by = { type = "array", items = { type = "string" } },
		blocks = { type = "array", items = { type = "string" } },
		unresolved_blockers = { type = "array", items = { type = "string" } },
		ready = { type = "boolean" },
		blocked = { type = "boolean" },
		owner = { type = { "string", "null" } },
		lease_token = { type = { "string", "null" } },
		lease_expires_at_ms = { type = { "integer", "null" } },
		lease_active = { type = "boolean" },
		lease_stale = { type = "boolean" },
		revision = { type = "integer" },
		notes = { type = "array", items = { type = "object" } },
		result = { type = { "string", "null" } },
		created_at_ms = { type = "integer" },
		updated_at_ms = { type = "integer" },
		completed_at_ms = { type = { "integer", "null" } },
	},
}

local RELEASE_LEASE_RECEIPT_SCHEMA = {
	type = "object",
	additionalProperties = false,
	required = { "id", "status", "revision", "updated_at_ms" },
	properties = {
		id = { type = "string" },
		status = { type = "string", enum = { "pending", "in_progress", "completed", "cancelled" } },
		revision = { type = "integer" },
		updated_at_ms = { type = "integer" },
	},
}

local LIST_RESULT_SCHEMA = {
	type = "object",
	additionalProperties = false,
	required = { "tasks", "counts" },
	properties = {
		tasks = { type = "array", items = TASK_VIEW_SCHEMA },
		counts = COUNTS_SCHEMA,
	},
}

local MEMBER_VIEW_SCHEMA = {
	type = "object",
	additionalProperties = false,
	required = { "owner", "active_count", "stale_count", "completed_count", "task_ids" },
	properties = {
		key = { type = "string" },
		owner = { type = "string" },
		active_count = { type = "integer" },
		stale_count = { type = "integer" },
		completed_count = { type = "integer" },
		task_ids = { type = "array", items = { type = "string" } },
		next_lease_expires_at_ms = { type = { "integer", "null" } },
	},
}

local SNAPSHOT_RESULT_SCHEMA = {
	type = "object",
	additionalProperties = false,
	required = { "tasks", "counts", "members", "now_ms" },
	properties = {
		tasks = { type = "array", items = TASK_VIEW_SCHEMA },
		counts = COUNTS_SCHEMA,
		members = { type = "array", items = MEMBER_VIEW_SCHEMA },
		now_ms = { type = "integer" },
		truncated = { type = "boolean" },
	},
}

local COMPLETE_RESULT_SCHEMA = {
	type = "object",
	additionalProperties = false,
	required = { "task", "unblocked" },
	properties = {
		task = TASK_VIEW_SCHEMA,
		unblocked = { type = "array", items = { type = "string" } },
	},
}

local CLEAR_RESULT_SCHEMA = {
	type = "object",
	additionalProperties = false,
	required = { "cleared" },
	properties = {
		cleared = { type = "integer" },
	},
}

local CREATE_ARGS_SCHEMA = {
	type = "object",
	additionalProperties = false,
	required = { "title" },
	properties = {
		title = { type = "string", description = "Short imperative task title." },
		description = { type = "string", description = "Detailed instructions or acceptance criteria." },
		priority = { type = "string", enum = { "low", "medium", "high" } },
		blocked_by = {
			type = "array",
			items = { type = "string" },
			description = "Task IDs that must complete before this task becomes ready.",
		},
		owner = { type = "string", description = "Optional initial owner (starts in_progress)." },
		lease_ms = {
			type = "integer",
			description = "Optional lease duration in ms when assigned.",
		},
	},
}

local LIST_ARGS_SCHEMA = {
	type = "object",
	additionalProperties = false,
	properties = {
		status = { type = "string", enum = { "pending", "in_progress", "completed", "cancelled" } },
		owner = { type = "string" },
		ready_only = { type = "boolean" },
		include_completed = { type = "boolean" },
	},
}

local CLAIM_ARGS_SCHEMA = {
	type = "object",
	additionalProperties = false,
	properties = {
		id = { type = "string", description = "Task ID (optional; omits to claim next ready task)." },
		owner = { type = "string", description = "Owner identifier (defaults to agent id or main)." },
		lease_ms = {
			type = "integer",
			description = "Lease duration in milliseconds.",
		},
		force = { type = "boolean", description = "Force claim even if another active lease exists." },
	},
}

local UPDATE_ARGS_SCHEMA = {
	type = "object",
	additionalProperties = false,
	required = { "id" },
	properties = {
		id = { type = "string" },
		title = { type = "string" },
		description = { type = "string" },
		status = { type = "string", enum = { "pending", "in_progress", "completed", "cancelled" } },
		priority = { type = "string", enum = { "low", "medium", "high" } },
		owner = { type = "string", description = "Caller owner identity for stale-owner verification." },
		add_blocked_by = { type = "array", items = { type = "string" } },
		remove_blocked_by = { type = "array", items = { type = "string" } },
		note = { type = "string" },
		renew_lease = { type = "boolean" },
		lease_ms = { type = "integer" },
		expected_revision = { type = "integer" },
		lease_token = { type = "string" },
		force = { type = "boolean" },
	},
}

local COMPLETE_ARGS_SCHEMA = {
	type = "object",
	additionalProperties = false,
	required = { "id" },
	properties = {
		id = { type = "string" },
		owner = { type = "string" },
		result = { type = "string" },
		note = { type = "string" },
		expected_revision = { type = "integer" },
		lease_token = { type = "string" },
		force = { type = "boolean" },
	},
}

return {
	name = "team",
	tags = {},
	provide = { "team" },
	inject = { "tools", "task", "bus" },
	contracts = {
		team = {
			doc = "Shared multi-agent task board with dependencies, leases, and session persistence.",
			errors = {
				unknown_task = { doc = "no task exists with the given id" },
				invalid_task = { doc = "invalid task title, priority, status, or lease duration" },
				invalid_dependency = { doc = "cyclic or malformed task dependency" },
				task_blocked = { doc = "task cannot be claimed or completed while blockers remain incomplete" },
				lease_conflict = { doc = "task is currently leased by another active owner" },
				stale_owner = { doc = "caller does not own the active task lease" },
				stale_lease = { doc = "supplied lease_token does not match the current lease" },
				conflict = { doc = "supplied expected_revision does not match the current task revision" },
				no_ready_task = { doc = "no ready unclaimed task is available" },
				invalid_state = { doc = "task state does not permit this operation" },
			},
			events = {
				["task-created"] = {
					doc = "A team task was created.",
					mode = "emit",
					expose = "lua",
					data = {
						type = "object",
						properties = {
							task_id = { type = "string" },
							title = { type = "string" },
							status = { type = "string" },
						},
						required = { "task_id", "title", "status" },
					},
				},
				["task-claimed"] = {
					doc = "A team task was claimed with an owner lease.",
					mode = "emit",
					expose = "lua",
					data = {
						type = "object",
						properties = {
							task_id = { type = "string" },
							owner = { type = "string" },
							revision = { type = "integer" },
						},
						required = { "task_id", "owner", "revision" },
					},
				},
				["task-updated"] = {
					doc = "A team task was updated.",
					mode = "emit",
					expose = "lua",
					data = {
						type = "object",
						properties = {
							task_id = { type = "string" },
							status = { type = "string" },
							revision = { type = "integer" },
						},
						required = { "task_id", "status", "revision" },
					},
				},
				["task-completed"] = {
					doc = "A team task completed and may have unblocked downstream tasks.",
					mode = "emit",
					expose = "lua",
					data = {
						type = "object",
						properties = {
							task_id = { type = "string" },
							owner = { type = "string" },
							unblocked_count = { type = "integer" },
						},
						required = { "task_id", "unblocked_count" },
					},
				},
				["board-cleared"] = {
					doc = "All tasks were cleared from the team board.",
					mode = "emit",
					expose = "lua",
					data = {
						type = "object",
						properties = { cleared = { type = "integer" } },
						required = { "cleared" },
					},
				},
			},
			methods = {
				create = {
					doc = "Create a new task on the shared team board.",
					expose = "lua",
					scope = "session",
					params = {
						type = "object",
						properties = { args = CREATE_ARGS_SCHEMA },
						required = { "args" },
						additionalProperties = false,
					},
					lua = { options = "{ cancel?: mare.Token }?" },
					order = { "args", "options" },
					result = TASK_VIEW_SCHEMA,
					errors = { "invalid_task", "invalid_dependency", "unknown_task", "task_blocked" },
				},
				list = {
					doc = "List tasks and summary counts on the shared team board.",
					expose = "both",
					access = "peer",
					scope = "session",
					params = {
						type = "object",
						properties = {
							opts = {
								oneOf = { LIST_ARGS_SCHEMA, { type = "null" } },
							},
						},
						additionalProperties = false,
					},
					order = { "opts" },
					result = LIST_RESULT_SCHEMA,
					errors = {},
				},
				snapshot = {
					doc = "Return a detached read-only snapshot of team tasks, owner leases, and counts.",
					expose = "both",
					access = "peer",
					scope = "session",
					params = {
						type = "object",
						properties = {},
						additionalProperties = false,
					},
					order = {},
					result = SNAPSHOT_RESULT_SCHEMA,
					errors = {},
				},
				release_lease = {
					doc = "Release an active or stale task lease back to pending.",
					expose = "both",
					access = "primary",
					scope = "session",
					params = {
						type = "object",
						properties = {
							id = { type = "string" },
							expected_revision = { type = { "integer", "null" } },
						},
						required = { "id" },
						additionalProperties = false,
					},
					order = { "id", "expected_revision" },
					result = RELEASE_LEASE_RECEIPT_SCHEMA,
					errors = { "unknown_task", "invalid_state", "conflict", "invalid_task" },
				},
				claim = {
					doc = "Claim a specific or next ready task with an exclusive lease.",
					expose = "lua",
					scope = "session",
					params = {
						type = "object",
						properties = {
							args = {
								oneOf = { CLAIM_ARGS_SCHEMA, { type = "null" } },
							},
						},
						additionalProperties = false,
					},
					lua = { options = "{ cancel?: mare.Token }?" },
					order = { "args", "options" },
					result = TASK_VIEW_SCHEMA,
					errors = {
						"invalid_task",
						"unknown_task",
						"no_ready_task",
						"invalid_state",
						"task_blocked",
						"lease_conflict",
					},
				},
				update = {
					doc = "Update fields, dependencies, notes, or lease on an existing task.",
					expose = "lua",
					scope = "session",
					params = {
						type = "object",
						properties = { args = UPDATE_ARGS_SCHEMA },
						required = { "args" },
						additionalProperties = false,
					},
					lua = { options = "{ cancel?: mare.Token }?" },
					order = { "args", "options" },
					result = TASK_VIEW_SCHEMA,
					errors = {
						"unknown_task",
						"invalid_state",
						"conflict",
						"stale_lease",
						"stale_owner",
						"invalid_task",
						"invalid_dependency",
						"task_blocked",
					},
				},
				complete = {
					doc = "Complete a task and automatically unblock dependent tasks.",
					expose = "lua",
					scope = "session",
					params = {
						type = "object",
						properties = { args = COMPLETE_ARGS_SCHEMA },
						required = { "args" },
						additionalProperties = false,
					},
					lua = { options = "{ cancel?: mare.Token }?" },
					order = { "args", "options" },
					result = COMPLETE_RESULT_SCHEMA,
					errors = {
						"unknown_task",
						"invalid_state",
						"task_blocked",
						"conflict",
						"stale_lease",
						"stale_owner",
					},
				},
				clear = {
					doc = "Clear all tasks from the current session's team board.",
					expose = "lua",
					scope = "session",
					params = {
						type = "object",
						properties = {},
						additionalProperties = false,
					},
					lua = { options = "{ cancel?: mare.Token }?" },
					order = { "options" },
					result = CLEAR_RESULT_SCHEMA,
					errors = {},
				},
			},
		},
	},
	config_schema = {
		default_lease_ms = {
			type = "integer",
			default = 300000,
			min = 1000,
			max = 9007199254740991,
			unit = "ms",
			apply = "next_op",
			desc = "Default lease duration in milliseconds when claiming a task.",
		},
		release_on_agent_end = {
			type = "boolean",
			default = true,
			apply = "live",
			desc = "Automatically release active task leases held by a subagent when it finishes.",
		},
		widget = {
			type = "boolean",
			default = true,
			apply = "live",
			desc = "Show a compact summary widget above the editor when tasks exist.",
		},
		shared_file = {
			type = "boolean",
			default = true,
			apply = "next_op",
			desc = "Mirror team board state to a lock-guarded session file under state dir.",
		},
		session_id = {
			type = "string",
			desc = "Optional shared parent session identifier passed to child agents.",
		},
	},
	apply = function(ctx, cfg)
		local store_mod = require("team.store")
		local view_mod = require("team.view")
		local lib = require("mare_lib")
		local svc = lib.followers(ctx, { "session", "context", "ui", "commands" })
		local show_widget = cfg.widget ~= false

		local function on_change()
			if svc.context and type(svc.context.invalidate) == "function" then
				pcall(svc.context.invalidate, svc.context)
			end
			if svc.ui and type(svc.ui.invalidate) == "function" then
				pcall(svc.ui.invalidate, svc.ui, "team")
			end
		end

		local store = store_mod.create(ctx, cfg, svc, on_change)

		local function unwrap_or_fail(res, err, code)
			if not res then
				lib.fail(code or "team.invalid_task", require("team.board").clean_error(err))
			end
			return res
		end

		local function normalize_null(v)
			if mare and mare.json and v == mare.json.null then
				return nil
			end
			return v
		end

		lib.service(ctx, "team", {
			create = function(_, _, args, options)
				return unwrap_or_fail(store.create(args, options and options.cancel))
			end,
			list = function(_, _, opts)
				local snap = store.list(normalize_null(opts))
				return snap
			end,
			snapshot = function()
				local PANEL_MAX_PAYLOAD_BYTES = 512 * 1024
				local PANEL_MAX_TASKS = 200
				local PANEL_MAX_MEMBERS = 200
				local PANEL_MAX_NOTES = 10
				local PANEL_MAX_TEXT_BYTES = 4096
				local PANEL_MAX_NOTE_BYTES = 2048
				local PANEL_MAX_MEMBER_TASK_IDS = 100

				local function encoded_size(val)
					local ok_enc, encoded = pcall(mare.json.encode_strict, val)
					if ok_enc and type(encoded) == "string" then
						return #encoded
					end
					return PANEL_MAX_PAYLOAD_BYTES + 1
				end

				local function clip_str(s, max_bytes)
					if type(s) ~= "string" then
						return s, false
					end
					if type(lib.truncate_utf8) == "function" then
						return lib.truncate_utf8(s, { max_bytes = max_bytes, keep = "head" })
					end
					if #s <= max_bytes then
						return s, false
					end
					return s:sub(1, max_bytes), true
				end

				local snap = store.list({ include_completed = true })
				local now_ms = mare and mare.task and mare.task.now and math.floor(mare.task.now()) or 0
				local function member_key_for(raw_owner)
					if #raw_owner <= 128 then
						return "o:" .. raw_owner
					end
					if mare and mare.crypto and type(mare.crypto.sha256) == "function" then
						local ok_h, digest = pcall(mare.crypto.sha256, raw_owner)
						if ok_h and type(digest) == "string" and #digest >= 64 then
							return "h:" .. digest:sub(1, 64)
						end
					end
					local h1, h2 = 2166136261, 0x9e3779b9
					for i = 1, #raw_owner do
						local b = string.byte(raw_owner, i)
						h1 = ((h1 ~ b) * 16777619) & 0xffffffff
						h2 = ((h2 * 131) + b + i) & 0xffffffff
					end
					return "h:" .. string.format("%08x%08x", h1, h2)
				end
				local by_owner = {}
				local owner_names = {}
				local truncated = false
				for _, t in ipairs(snap.tasks or {}) do
					if type(t.owner) == "string" and t.owner ~= "" then
						local m = by_owner[t.owner]
						if not m then
							m = {
								key = member_key_for(t.owner),
								owner = t.owner,
								active_count = 0,
								stale_count = 0,
								completed_count = 0,
								task_ids = mare.json.array({}),
								next_lease_expires_at_ms = nil,
							}
							by_owner[t.owner] = m
							owner_names[#owner_names + 1] = t.owner
						end
						if #m.task_ids < PANEL_MAX_MEMBER_TASK_IDS then
							m.task_ids[#m.task_ids + 1] = t.id
						else
							truncated = true
						end
						if t.status == "in_progress" then
							if t.lease_stale then
								m.stale_count = m.stale_count + 1
							else
								m.active_count = m.active_count + 1
							end
							if
								type(t.lease_expires_at_ms) == "number"
								and (
									m.next_lease_expires_at_ms == nil
									or t.lease_expires_at_ms < m.next_lease_expires_at_ms
								)
							then
								m.next_lease_expires_at_ms = t.lease_expires_at_ms
							end
						elseif t.status == "completed" then
							m.completed_count = m.completed_count + 1
						end
					end
				end
				table.sort(owner_names)
				local members = mare.json.array({})
				for _, name in ipairs(owner_names) do
					if #members >= PANEL_MAX_MEMBERS then
						truncated = true
						break
					end
					members[#members + 1] = by_owner[name]
				end

				local all_tasks = snap.tasks or {}
				local env_bytes = encoded_size({
					tasks = mare.json.array({}),
					counts = snap.counts,
					members = members,
					now_ms = now_ms,
					truncated = true,
				})
				if env_bytes > PANEL_MAX_PAYLOAD_BYTES - 16384 and #members > 0 then
					truncated = true
					for _, m in ipairs(members) do
						m.task_ids = mare.json.array({})
					end
					env_bytes = encoded_size({
						tasks = mare.json.array({}),
						counts = snap.counts,
						members = members,
						now_ms = now_ms,
						truncated = true,
					})
					if env_bytes > PANEL_MAX_PAYLOAD_BYTES - 16384 then
						for _, m in ipairs(members) do
							if type(m.owner) == "string" and #m.owner > 128 then
								local clipped_owner = clip_str(m.owner, 128)
								m.owner = clipped_owner
							end
						end
						env_bytes = encoded_size({
							tasks = mare.json.array({}),
							counts = snap.counts,
							members = members,
							now_ms = now_ms,
							truncated = true,
						})
					end
					if env_bytes > PANEL_MAX_PAYLOAD_BYTES - 16384 then
						local base_members_bytes = encoded_size({
							tasks = mare.json.array({}),
							counts = snap.counts,
							members = mare.json.array({}),
							now_ms = now_ms,
							truncated = true,
						})
						local member_limit = math.max(0, (PANEL_MAX_PAYLOAD_BYTES - 16384) - base_members_bytes)
						local kept_members = mare.json.array({})
						local member_used = 0
						for _, m in ipairs(members) do
							local c = encoded_size(m) + 1
							if member_used + c <= member_limit then
								kept_members[#kept_members + 1] = m
								member_used = member_used + c
							else
								break
							end
						end
						members = kept_members
						env_bytes = encoded_size({
							tasks = mare.json.array({}),
							counts = snap.counts,
							members = members,
							now_ms = now_ms,
							truncated = true,
						})
					end
				end

				local function project_task(t)
					local desc, desc_clipped = clip_str(t.description, PANEL_MAX_TEXT_BYTES)
					local res, res_clipped = clip_str(t.result, PANEL_MAX_TEXT_BYTES)
					local raw_notes = type(t.notes) == "table" and t.notes or {}
					local note_start = math.max(1, #raw_notes - PANEL_MAX_NOTES + 1)
					local notes_out = mare.json.array({})
					local notes_clipped = note_start > 1
					for i = note_start, #raw_notes do
						local n = raw_notes[i]
						local nt, n_clipped = clip_str(n.text, PANEL_MAX_NOTE_BYTES)
						if n_clipped then
							notes_clipped = true
						end
						notes_out[#notes_out + 1] = {
							timestamp = n.timestamp,
							author = n.author,
							text = nt,
						}
					end
					if desc_clipped or res_clipped or notes_clipped then
						truncated = true
					end
					return {
						id = t.id,
						seq = t.seq,
						title = t.title,
						description = desc,
						status = t.status,
						priority = t.priority,
						blocked_by = t.blocked_by,
						blocks = t.blocks,
						unresolved_blockers = t.unresolved_blockers,
						ready = t.ready,
						blocked = t.blocked,
						owner = t.owner,
						lease_token = t.lease_token,
						lease_expires_at_ms = t.lease_expires_at_ms,
						lease_active = t.lease_active,
						lease_stale = t.lease_stale,
						revision = t.revision,
						notes = notes_out,
						result = res,
						created_at_ms = t.created_at_ms,
						updated_at_ms = t.updated_at_ms,
						completed_at_ms = t.completed_at_ms,
					}
				end

				local selected = {}
				local selected_count = 0
				local used_bytes = env_bytes

				local function try_select(idx, t)
					if selected_count >= PANEL_MAX_TASKS then
						truncated = true
						return false
					end
					local pt = project_task(t)
					local cost = encoded_size(pt) + 1
					if used_bytes + cost <= PANEL_MAX_PAYLOAD_BYTES then
						selected[idx] = pt
						selected_count = selected_count + 1
						used_bytes = used_bytes + cost
						return true
					end
					truncated = true
					return false
				end

				for idx, t in ipairs(all_tasks) do
					if t.status == "in_progress" or t.status == "pending" then
						try_select(idx, t)
					end
				end
				for idx = #all_tasks, 1, -1 do
					local t = all_tasks[idx]
					if t.status ~= "in_progress" and t.status ~= "pending" then
						if not try_select(idx, t) and used_bytes + 512 > PANEL_MAX_PAYLOAD_BYTES then
							break
						end
					end
				end

				local tasks_out = mare.json.array({})
				for idx = 1, #all_tasks do
					if selected[idx] ~= nil then
						tasks_out[#tasks_out + 1] = selected[idx]
					end
				end
				if #tasks_out < #all_tasks then
					truncated = true
				end

				local out = {
					tasks = tasks_out,
					counts = snap.counts,
					members = members,
					now_ms = now_ms,
				}
				if truncated then
					out.truncated = true
				end
				while encoded_size(out) > PANEL_MAX_PAYLOAD_BYTES do
					out.truncated = true
					if #tasks_out > 0 then
						local next_len = math.floor(#tasks_out / 2)
						local trimmed_tasks = mare.json.array({})
						for i = 1, next_len do
							trimmed_tasks[i] = tasks_out[i]
						end
						tasks_out = trimmed_tasks
						out.tasks = tasks_out
					elseif #members > 0 then
						local next_len = math.floor(#members / 2)
						local trimmed_members = mare.json.array({})
						for i = 1, next_len do
							trimmed_members[i] = members[i]
						end
						members = trimmed_members
						out.members = members
					else
						break
					end
				end
				return out
			end,
			release_lease = function(_, _, id, expected_revision)
				expected_revision = normalize_null(expected_revision)
				local snap = store.list({ include_completed = true })
				---@type table?
				local found = nil
				for _, t in ipairs(snap.tasks or {}) do
					if t.id == id then
						found = t
						break
					end
				end
				if not found then
					return lib.fail("team.unknown_task", "unknown task: " .. tostring(id))
				end
				if expected_revision ~= nil and found.revision ~= expected_revision then
					return lib.fail("team.conflict", "stale revision for " .. tostring(id))
				end
				if found.status ~= "in_progress" then
					return lib.fail("team.invalid_state", "task is not in_progress")
				end
				local updated = unwrap_or_fail(store.update({
					id = id,
					status = "pending",
					expected_revision = expected_revision or found.revision,
					force = true,
					disallow_reopen = true,
					require_in_progress = true,
					note = "lease released from web panel",
					note_author = "web_panel",
				}))
				return {
					id = updated.id,
					status = updated.status,
					revision = updated.revision,
					updated_at_ms = updated.updated_at_ms,
				}
			end,
			claim = function(_, _, args, options)
				return unwrap_or_fail(store.claim(args, options and options.cancel))
			end,
			update = function(_, _, args, options)
				return unwrap_or_fail(store.update(args, options and options.cancel))
			end,
			complete = function(_, _, args, options)
				return unwrap_or_fail(store.complete(args, options and options.cancel))
			end,
			clear = function(_, _, options)
				return unwrap_or_fail(store.clear(options and options.cancel))
			end,
		})

		local function run_tool(fn, args, tctx)
			local res, err, code = fn(args, tctx and tctx.cancel)
			if not res then
				return fail_result(err, code)
			end
			return ok_result(res)
		end

		ctx.tools:register("team_create", {
			snippet = "Create a task on the shared multi-agent team board",
			description = "Create a task with optional description, priority, blocked_by dependencies, and owner.",
			side_effect = "write",
			idempotent = false,
			parameters = CREATE_ARGS_SCHEMA,
			summary = function(a)
				return ("TeamCreate(%s)"):format(tostring(a and a.title or "?"))
			end,
			render = function(args, res, expanded)
				return view_mod.render_tool("create", args, res, expanded)
			end,
			execute = function(args, tctx)
				return run_tool(store.create, args, tctx)
			end,
		})

		ctx.tools:register("team_list", {
			snippet = "List tasks on the shared team board",
			description = "List tasks, readiness, blockers, owners, and summary counts.",
			side_effect = "read",
			idempotent = true,
			parameters = LIST_ARGS_SCHEMA,
			summary = function()
				return "TeamList"
			end,
			render = function(args, res, expanded)
				return view_mod.render_tool("list", args, res, expanded)
			end,
			execute = function(args)
				return ok_result(store.list(args))
			end,
		})

		ctx.tools:register("team_claim", {
			snippet = "Claim a ready task on the shared team board",
			description = "Claim a task by id (or omit id to claim the highest-priority ready unassigned task) with a lease.",
			side_effect = "write",
			idempotent = false,
			parameters = CLAIM_ARGS_SCHEMA,
			summary = function(a)
				return ("TeamClaim(%s)"):format(tostring(a and a.id or "next"))
			end,
			render = function(args, res, expanded)
				return view_mod.render_tool("claim", args, res, expanded)
			end,
			execute = function(args, tctx)
				return run_tool(store.claim, args, tctx)
			end,
		})

		ctx.tools:register("team_update", {
			snippet = "Update a task on the shared team board",
			description = "Update task fields, dependencies, notes, or renew its lease.",
			side_effect = "write",
			idempotent = false,
			parameters = UPDATE_ARGS_SCHEMA,
			summary = function(a)
				return ("TeamUpdate(%s)"):format(tostring(a and a.id or "?"))
			end,
			render = function(args, res, expanded)
				return view_mod.render_tool("update", args, res, expanded)
			end,
			execute = function(args, tctx)
				return run_tool(store.update, args, tctx)
			end,
		})

		ctx.tools:register("team_complete", {
			snippet = "Complete a task and unblock downstream tasks",
			description = "Mark a task completed and automatically unblock dependent tasks.",
			side_effect = "write",
			idempotent = false,
			parameters = COMPLETE_ARGS_SCHEMA,
			summary = function(a)
				return ("TeamComplete(%s)"):format(tostring(a and a.id or "?"))
			end,
			render = function(args, res, expanded)
				return view_mod.render_tool("complete", args, res, expanded)
			end,
			execute = function(args, tctx)
				return run_tool(store.complete, args, tctx)
			end,
		})

		ctx:inject({ "context" }, function(sub)
			sub.context:section({
				name = "team:board",
				order = 11050,
				interpolate = false,
				text = function()
					return view_mod.context_text(store)
				end,
			})
		end)

		ctx:inject({ "ui" }, function(sub)
			sub.ui:widget("team", {
				slot = "below-editor",
				order = 310,
				render = function(width)
					return view_mod.widget_node(store, width, show_widget)
				end,
			})
		end)

		ctx:inject({ "commands" }, function(sub)
			sub.commands:register("team", {
				description = "Inspect the shared team task board (/team [status|clear|widget on|off])",
				args = "[status|clear|widget on|off]",
				complete = function()
					return { "status", "clear", "widget on", "widget off" }
				end,
				run = function(arg)
					local trimmed = tostring(arg or ""):match("^%s*(.-)%s*$"):lower()
					if trimmed == "" then
						local snap = store.list()
						if snap.counts.total == 0 then
							if mare and mare.ui and mare.ui.notify then
								pcall(mare.ui.notify, "Team board is empty.", "info")
							end
							return
						end
						ctx:spawn(function()
							view_mod.open_inspector(store)
						end)
					elseif trimmed == "status" then
						local c = store.list().counts
						local active_count = c.active ~= nil and c.active or c.in_progress
						local stale_count = c.stale or 0
						local stale_part = stale_count > 0 and (", %d stale"):format(stale_count) or ""
						local msg = ("Team: %d total (%d active%s, %d ready, %d blocked, %d completed)"):format(
							c.total,
							active_count,
							stale_part,
							c.ready,
							c.blocked,
							c.completed
						)
						if mare and mare.ui and mare.ui.notify then
							pcall(mare.ui.notify, msg, "info")
						end
					elseif trimmed == "clear" then
						ctx:spawn(function()
							local res, err = store.clear()
							if mare and mare.ui and mare.ui.notify then
								if res then
									pcall(mare.ui.notify, ("Cleared %d team tasks."):format(res.cleared), "info")
								else
									pcall(mare.ui.notify, "Failed to clear team board: " .. tostring(err), "error")
								end
							end
						end)
					elseif trimmed == "widget on" or trimmed == "widget off" then
						show_widget = trimmed == "widget on"
						on_change()
					else
						if mare and mare.ui and mare.ui.notify then
							pcall(mare.ui.notify, "Usage: /team [status|clear|widget on|off]", "warning")
						end
					end
				end,
			})
		end)

		ctx:on("session/loaded", function()
			store.restore()
		end)
		ctx:on("session/changed", function()
			store.restore()
		end)
		ctx:on("option/changed", function(ev)
			if type(ev) == "table" and ev.name == "plugins.team.widget" then
				show_widget = ev.value ~= false
				on_change()
			end
		end)
		ctx:on("subagent/completed", function(ev)
			if not cfg.release_on_agent_end or type(ev) ~= "table" then
				return
			end
			local seen = {}
			local owners = {}
			for _, key in ipairs({ "subagent_id", "child_session_id", "agent_id" }) do
				local id = ev[key]
				if type(id) == "string" and id ~= "" and not seen[id] then
					seen[id] = true
					owners[#owners + 1] = id
				end
			end
			if #owners == 0 then
				return
			end
			local expected_parent = {
				session_id = ev.parent_session_id,
				session_epoch = ev.parent_session_epoch,
			}
			store.release_owners(owners, "released when subagent " .. owners[1] .. " ended", expected_parent)
		end)

		store.restore()
	end,
}
