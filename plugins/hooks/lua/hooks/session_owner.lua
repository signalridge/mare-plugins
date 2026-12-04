return function(ctx)
	local sess = ctx and ctx.session
	if not sess then
		return nil, nil, nil
	end
	local id, epoch, token
	if require("mare_lib").callable(sess.info) then
		local ok, info = pcall(sess.info, sess)
		if ok and type(info) == "table" then
			id, epoch = info.session_id, info.session_epoch
		end
	end
	if require("mare_lib").callable(sess.identity) then
		local ok, owner = pcall(sess.identity, sess)
		if ok and type(owner) == "string" and owner ~= "" then
			token = owner
		end
	end
	return id, epoch, token
end
