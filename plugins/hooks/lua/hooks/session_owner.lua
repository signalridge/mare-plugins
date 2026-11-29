return function(ctx)
	if not (ctx.session and require("mare_lib").callable(ctx.session.info)) then
		return nil, nil
	end
	local ok, info = pcall(ctx.session.info, ctx.session)
	if not ok or type(info) ~= "table" then
		return nil, nil
	end
	return info.session_id, info.session_epoch
end
