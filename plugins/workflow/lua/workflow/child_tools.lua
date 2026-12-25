-- Tool ceiling of the calling turn and the tool policy each workflow child inherits from it.
local policy = require("workflow.policy")

local copy_value = policy.copy_value
local to_json_array = policy.to_json_array

local M = {}

function M.new(ctx, svc)
	local DISALLOWED_CHILD_TOOLS = {
		subagent = true,
		subagent_wait = true,
		subagent_steer = true,
		subagent_cancel = true,
		subagent_list = true,
		subagent_resume = true,
	}

	local function to_string_set(list)
		if type(list) ~= "table" then
			return nil
		end
		local set = {}
		for _, v in ipairs(list) do
			if type(v) == "string" then
				set[v] = true
			end
		end
		return set
	end

	local function resolve_tool_ceiling(tctx)
		local declared_list = nil
		local declared_set = nil
		if tctx and type(tctx.declared_tools) == "table" then
			declared_list = {}
			declared_set = {}
			for _, tname in ipairs(tctx.declared_tools) do
				if type(tname) == "string" and not declared_set[tname] then
					declared_set[tname] = true
					declared_list[#declared_list + 1] = tname
				end
			end
		end

		local llm = svc and svc.llm or nil
		local tc_model = tctx and tctx.model or nil
		local parent_model = (
			type(tc_model) == "table"
			and type(tc_model.ref) == "string"
			and llm
			and type(llm.resolve) == "function"
			and llm:resolve(tc_model.ref)
		)
			or (llm and type(llm.current) == "function" and llm:current())
			or (type(tc_model) == "table" and tc_model or nil)

		local cli_agent = nil
		local cli_name = mare.args.agent
		if
			type(cli_name) == "string"
			and cli_name ~= ""
			and svc.subagent
			and type(svc.subagent.list_types) == "function"
		then
			local ok_defs, defs = pcall(svc.subagent.list_types, svc.subagent)
			local list = ok_defs and type(defs) == "table" and type(defs.data) == "table" and defs.data or nil
			if list then
				for _, def in ipairs(list) do
					if type(def) == "table" and def.name == cli_name then
						cli_agent = def
						break
					end
				end
			end
		end

		local function collect_tool_names(defs)
			local list, set = {}, {}
			for _, td in ipairs(defs or {}) do
				if type(td) == "table" and type(td.name) == "string" and not set[td.name] then
					set[td.name] = true
					list[#list + 1] = td.name
				end
			end
			return list, set
		end

		if declared_list == nil and ctx and ctx.tools and type(ctx.tools.definitions) == "function" then
			local model = parent_model
			if llm and type(llm.constrain_request) == "function" then
				local defs = ctx.tools:definitions(model)
				local request = llm:constrain_request({
					model = model,
					messages = {},
					tools = defs,
					purpose = "agent",
					session_id = svc.session and type(svc.session.info) == "function" and svc.session:info().session_id
						or nil,
				})
				declared_list, declared_set = collect_tool_names(request and request.tools)
			elseif cli_agent and cli_agent.tools == nil and cli_agent.disallowed_tools ~= nil then
				local ok_tools, defs = pcall(ctx.tools.definitions, ctx.tools, model)
				if ok_tools and type(defs) == "table" then
					declared_list, declared_set = collect_tool_names(defs)
				end
			end
		end

		-- Mirror `subagent.lua`: on non-native parent models that invoke deferred tools via
		-- `call_tool`, expand available deferred tools from `ctx.tools:list()` into the declared
		-- candidate pool so `opts.tools` / `type_def.tools` / `disallowed_tools` apply accurately.
		if
			declared_list ~= nil
			and declared_set
			and declared_set.call_tool
			and ctx
			and ctx.tools
			and type(ctx.tools.list) == "function"
		then
			local is_disabled_fn = type(ctx.tools.is_disabled) == "function" and ctx.tools.is_disabled or nil
			for _, td in ipairs(ctx.tools:list()) do
				local td_name = type(td) == "table" and td.name or nil
				if
					type(td) == "table"
					and td.exposure == "deferred"
					and type(td_name) == "string"
					and not declared_set[td_name]
					and not (is_disabled_fn and is_disabled_fn(ctx.tools, td_name))
				then
					declared_set[td_name] = true
					declared_list[#declared_list + 1] = td_name
				end
			end
		end

		return {
			declared_list = declared_list,
			declared_set = declared_set,
			cli_agent = cli_agent,
			parent_model = parent_model,
		}
	end

	local function resolve_child_tool_policy(tools_list, workflow_tool_name, ceiling, type_def)
		ceiling = ceiling or {}
		local declared_set = ceiling.declared_set
		local declared_list = ceiling.declared_list
		local cli_agent = ceiling.cli_agent
		local wanted = type(tools_list) == "table" and tools_list or nil
		local type_tools = type_def and type(type_def.tools) == "table" and type_def.tools or nil
		local cli_tools = mare
				and mare.config
				and type(mare.config.tools_enabled) == "table"
				and mare.config.tools_enabled
			or nil
		local cli_tools_allow = cli_tools and to_string_set(cli_tools) or nil
		local cli_allow = cli_agent and type(cli_agent.tools) == "table" and to_string_set(cli_agent.tools) or nil
		local type_allow = type_tools and to_string_set(type_tools) or nil
		local wanted_allow = wanted and to_string_set(wanted) or nil

		local denied = {}
		local denied_list = {}
		local function add_denied(list)
			if type(list) ~= "table" then
				return
			end
			for _, name in ipairs(list) do
				if type(name) == "string" and name ~= "" and not denied[name] then
					denied[name] = true
					denied_list[#denied_list + 1] = name
				end
			end
		end
		add_denied(cli_agent and cli_agent.disallowed_tools)
		add_denied(type_def and type_def.disallowed_tools)

		local candidate = wanted
		if candidate == nil and declared_list == nil then
			if type_tools ~= nil then
				candidate = type_tools
			elseif cli_agent and type(cli_agent.tools) == "table" then
				candidate = cli_agent.tools
			elseif cli_tools ~= nil then
				candidate = cli_tools
			end
		elseif declared_list ~= nil then
			candidate = declared_list
		end

		local allow = nil
		local allow_set = {}
		if type(candidate) == "table" then
			allow = {}
			for _, tname in ipairs(candidate) do
				if
					type(tname) == "string"
					and not allow_set[tname]
					and not DISALLOWED_CHILD_TOOLS[tname]
					and tname ~= workflow_tool_name
					and not denied[tname]
					and (declared_set == nil or declared_set[tname])
					and (wanted_allow == nil or wanted_allow[tname])
					and (cli_allow == nil or cli_allow[tname])
					and (type_allow == nil or type_allow[tname])
					and (cli_tools_allow == nil or cli_tools_allow[tname])
				then
					allow_set[tname] = true
					allow[#allow + 1] = tname
				end
			end
		end

		local candidates = wanted
			or type_tools
			or (cli_agent and type(cli_agent.tools) == "table" and cli_agent.tools or nil)
			or cli_tools
		local parent_is_native = ceiling.parent_model ~= nil and ceiling.parent_model.tool_update == "addition_only"
		local needs_call_proxy = false
		local discovery_sources = nil
		local discovery_names = nil
		local tools_api = ctx and ctx.tools or nil
		local is_disabled_fn = tools_api and type(tools_api.is_disabled) == "function" and tools_api.is_disabled or nil
		local get_tool_fn = tools_api and type(tools_api.get) == "function" and tools_api.get or nil
		local list_tools_fn = tools_api and type(tools_api.list) == "function" and tools_api.list or nil

		if allow ~= nil and allow_set.tool_search and tools_api and type(tools_api.discovery_sources) == "function" then
			local sources = tools_api:discovery_sources()
			if type(sources) == "table" and #sources > 0 then
				discovery_sources = to_json_array(copy_value(sources))
				if candidates then
					discovery_names = {}
					local discovery_seen = {}
					for _, name in ipairs(candidates) do
						local registered = type(name) == "string" and get_tool_fn and get_tool_fn(tools_api, name)
							or nil
						if
							type(name) == "string"
							and name:match("^mcp__")
							and not discovery_seen[name]
							and not denied[name]
							and not (is_disabled_fn and is_disabled_fn(tools_api, name))
							and (wanted_allow == nil or wanted_allow[name])
							and (cli_tools_allow == nil or cli_tools_allow[name])
							and (type_allow == nil or type_allow[name])
							and (cli_allow == nil or cli_allow[name])
							and (not registered or (registered.exposure == "deferred" and allow_set[name] == true))
						then
							discovery_seen[name] = true
							discovery_names[#discovery_names + 1] = name
							if not registered and not allow_set[name] then
								needs_call_proxy = true
								allow[#allow + 1] = name
								allow_set[name] = true
							elseif not registered then
								needs_call_proxy = true
							end
						end
					end
					discovery_names = to_json_array(discovery_names)
				else
					needs_call_proxy = true
				end
				if list_tools_fn then
					for _, td in ipairs(list_tools_fn(tools_api)) do
						local td_name = type(td) == "table" and td.name or nil
						if
							type(td) == "table"
							and td.exposure == "deferred"
							and type(td_name) == "string"
							and not allow_set[td_name]
							and not denied[td_name]
						then
							denied[td_name] = true
							denied_list[#denied_list + 1] = td_name
						end
					end
				end
			end
		end

		if
			allow ~= nil
			and parent_is_native
			and needs_call_proxy
			and not denied.call_tool
			and not (is_disabled_fn and is_disabled_fn(tools_api, "call_tool"))
			and (cli_tools_allow == nil or cli_tools_allow.call_tool)
			and mare.subagent.tool_allowed("call_tool")
			and get_tool_fn
			and get_tool_fn(tools_api, "call_tool") ~= nil
			and not allow_set.call_tool
		then
			allow[#allow + 1] = "call_tool"
			allow_set.call_tool = true
		end

		local explicit_declarations = nil
		if allow ~= nil and get_tool_fn then
			local decls = {}
			if candidates ~= nil then
				for _, name in ipairs(allow) do
					local td = get_tool_fn(tools_api, name)
					if type(td) == "table" and td.exposure == "deferred" then
						decls[#decls + 1] = name
					end
				end
			end
			explicit_declarations = to_json_array(decls)
		end

		return {
			tools = allow and to_json_array(allow) or nil,
			tool_discovery_sources = discovery_sources,
			tool_discovery_names = discovery_names,
			tool_explicit_declarations = explicit_declarations,
			tool_ceiling_denied = #denied_list > 0 and to_json_array(denied_list) or nil,
		}
	end

	return {
		resolve_tool_ceiling = resolve_tool_ceiling,
		resolve_child_tool_policy = resolve_child_tool_policy,
	}
end

return M
