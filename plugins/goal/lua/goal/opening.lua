-- Opening a session does not by itself start unattended goal work. An active goal restored at a
-- cold start (`mare -c`) or when switching to another session (`/resume`) stays disarmed until
-- a human turn or `/goal resume` re-arms it. A full `/reload` applies into a ready app and then
-- reopens the session the process already had, so a running goal keeps going.
return function(M, store)
	-- applied before the app was ready: a cold start
	local cold = not mare.app.ready()
	local LAST = "goal.session" -- in mare.g: the session this process restored last, across /reload
	local restored_session, restored_id
	local G = {}
	local function disarm(goal)
		if goal and goal.status == "active" and goal.id == restored_id and not M.stopped then
			M.stopped = true
			M.open_disarmed = true
		end
	end
	-- After every restore (`changed` is the session/changed event, nil for the apply-time one):
	-- disarm the goal on a switch to another session, and keep an opening disarm while the same
	-- session and goal are restored again.
	function G.restored(goal, changed, was_stopped)
		local session = store.owner().id
		local goal_id = goal and goal.id or nil
		local last = mare.g[LAST]
		local switched = changed ~= nil and last ~= nil and session ~= last
		local kept = M.open_disarmed and was_stopped and session == restored_session and goal_id == restored_id
		M.open_disarmed = nil
		restored_session, restored_id = session, goal_id
		if changed ~= nil or cold then -- a /reload's apply-time restore sees a placeholder session
			mare.g[LAST] = session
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
	return G
end
