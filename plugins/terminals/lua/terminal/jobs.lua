-- Public jobs adapter for a single send operation; shell lifetime stays in the registry.
-- jobs_of(): the optional jobs service or nil, followed by the plugin.
return function(_, jobs_of)
	return function(r, operation)
		local svc = assert(jobs_of(), "Background send requires the jobs service")
		local job = svc:track({
			kind = "terminal",
			description = r.name or "Terminal send",
			handle = operation,
			owner = r.owner,
			background = true,
		})
		local job_id = job.job_id or job.id
		if job.over_limit then
			operation:kill()
			if type(svc.cancel) == "function" and job_id then
				pcall(svc.cancel, svc, job_id, "Background job limit reached")
			end
			error("Background job limit reached", 0)
		end
		operation.job_id = job_id
		operation.jobs_of = jobs_of
		return job
	end
end
