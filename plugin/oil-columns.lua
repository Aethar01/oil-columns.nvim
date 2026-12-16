if vim.g.loaded_oil_columns then
	return
end
vim.g.loaded_oil_columns = true

vim.api.nvim_create_user_command("OilColumns", function(opts)
	local cols = require("oil-columns")
	local action = opts.args ~= "" and opts.args or "toggle"
	if not vim.tbl_contains({ "enable", "disable", "toggle" }, action) then
		return vim.notify("OilColumns: expected enable, disable or toggle", vim.log.levels.ERROR)
	end
	cols[action]()
end, {
	nargs = "?",
	desc = "Enable, disable or toggle oil-columns",
	complete = function() return { "enable", "disable", "toggle" } end,
})
