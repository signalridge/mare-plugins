-- Opening a session does not by itself start unattended goal work. An active goal restored at a
-- cold start (`mare -c`) or when switching to another session (`/resume`) stays disarmed until
-- a human turn or `/goal resume` re-arms it. A full `/reload` applies into a ready app and then
-- reopens the session the process already had, so a running goal keeps going and a disarmed one
-- stays disarmed.
return function(M, store)
	-- applied before the app was ready: a cold start
	local cold = not mare.app.ready()
	-- in mare.g, which survives /reload: the session this process restored last, and the
	-- session and goal of an opening disarm no human turn or resume has lifted yet
	local LAST, DISARMED = "goal.session", "goal.disarmed"
	local restored_id
	local G = {}
	local function disarm(goal)
		if goal and goal.status == "active" and goal.id == restored_id and not M.stopped then
			M.stopped = true
			M.open_disarmed = true
			mare.g[DISARMED] = { session = store.owner().id, goal = goal.id }
		end
	end
	-- After every restore (`changed` is the session/changed event, nil for the apply-time one):
	-- disarm the goal on a switch to another session, and keep an opening disarm while the same
	-- session and goal are restored again, also by the new instance of a /reload.
	function G.restored(goal, changed)
		local session = store.owner().id
		local last, open = mare.g[LAST], mare.g[DISARMED]
		local switched = changed ~= nil and last ~= nil and session ~= last
		restored_id = goal and goal.id or nil
		local kept = open ~= nil and open.session == session and open.goal == restored_id
		M.open_disarmed = nil
		if changed ~= nil or cold then -- a /reload's apply-time restore sees a placeholder session
			mare.g[LAST] = session
			mare.g[DISARMED] = nil
		end
		if switched or kept then
			disarm(goal)
		end
	end
	-- app/ready (once at startup), before the first readiness kick. A human turn that already
	-- armed the runtime wins.
	function G.cold_start()
		if not M.ready then
			disarm(store.get())
		end
	end
	-- A human turn or an explicit resume arms goal continuation and lifts an opening disarm.
	function G.arm()
		M.stopped = false
		M.ready = true
		M.open_disarmed = nil
		mare.g[DISARMED] = nil
	end
	return G
end
