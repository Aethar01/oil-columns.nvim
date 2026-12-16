-- Image and PDF preview in oil's preview window via Neovim 0.13+'s vim.ui.img API.
local M = {}

local api = vim.api
local uv = vim.uv or vim.loop

local PNG_SIG = "\137PNG\r\n\26\n"
local MAX_RAW_PNG_BYTES = 512 * 1024
local MAX_THUMB_PX = 1024
local PDF_DPI = "120"
local CACHE_LIMIT = 24
local CELL_ASPECT = 0.5 -- typical terminal cell width / height ratio

local has_mutool = vim.fn.executable("mutool") == 1

local IMAGE_EXTS = {
	png = true,
	jpg = true,
	jpeg = true,
	webp = true,
	gif = true,
	bmp = true,
	tif = true,
	tiff = true,
	avif = true,
	ico = true,
	heic = true,
	heif = true,
}

local ns = api.nvim_create_namespace("oil-columns-image")

local ui_img
local checked_ui_img = false

local function get_ui_img()
	if not checked_ui_img then
		checked_ui_img = true
		local ok, mod = pcall(require, "vim.ui.img")
		if ok and type(mod) == "table" and type(mod.set) == "function" then
			ui_img = mod
		end
	end
	return ui_img
end

function M.available()
	return get_ui_img() ~= nil
end

local function is_pdf(path)
	local ext = path:match("%.([^./\\]+)$")
	return ext ~= nil and ext:lower() == "pdf"
end

function M.is_image(path)
	local ext = path:match("%.([^./\\]+)$")
	if not ext then
		return false
	end
	local lower = ext:lower()
	return IMAGE_EXTS[lower] == true or (has_mutool and lower == "pdf")
end

local function png_dimensions(data)
	if #data < 24 then
		return 1, 1
	end
	local w1, w2, w3, w4, h1, h2, h3, h4 = data:byte(17, 24)
	local w = ((w1 * 256 + w2) * 256 + w3) * 256 + w4
	local h = ((h1 * 256 + h2) * 256 + h3) * 256 + h4
	return math.max(w, 1), math.max(h, 1)
end

---@type table<string, { mtime: integer, size: integer, data: string, w: integer, h: integer }>
local cache = {}
---@type string[]
local cache_order = {}

local function cache_put(path, entry)
	if not cache[path] then
		table.insert(cache_order, path)
		if #cache_order > CACHE_LIMIT then
			local oldest = table.remove(cache_order, 1)
			cache[oldest] = nil
		end
	end
	cache[path] = entry
end

local function converter_cmd(path, downscale)
	if is_pdf(path) then
		if has_mutool then
			return { "mutool", "draw", "-q", "-F", "png", "-r", PDF_DPI, "-w", tostring(MAX_THUMB_PX), "-o", "-", path, "1" }
		end
		return nil
	end
	if vim.fn.executable("magick") == 1 then
		return {
			"magick",
			path .. "[0]",
			"-auto-orient",
			"-thumbnail",
			MAX_THUMB_PX .. "x" .. MAX_THUMB_PX .. ">",
			"png:-",
		}
	elseif vim.fn.executable("convert") == 1 then
		return {
			"convert",
			path .. "[0]",
			"-auto-orient",
			"-thumbnail",
			MAX_THUMB_PX .. "x" .. MAX_THUMB_PX .. ">",
			"png:-",
		}
	elseif vim.fn.executable("sips") == 1 then
		local out = vim.fn.tempname() .. ".png"
		if downscale then
			return { "sips", "-Z", tostring(MAX_THUMB_PX), "-s", "format", "png", path, "--out", out }, out
		end
		return { "sips", "-s", "format", "png", path, "--out", out }, out
	end
end

local function read_file_async(path, size, cb)
	uv.fs_open(path, "r", 438, function(open_err, fd)
		if open_err or not fd then
			return vim.schedule(function()
				cb(nil, open_err or ("cannot open " .. path))
			end)
		end
		uv.fs_read(fd, size, 0, function(read_err, data)
			uv.fs_close(fd, function() end)
			vim.schedule(function()
				if read_err or not data then
					cb(nil, read_err or ("cannot read " .. path))
				else
					cb(data)
				end
			end)
		end)
	end)
end

local function has_png_signature(path)
	local fd = uv.fs_open(path, "r", 438)
	if not fd then
		return false
	end
	local head = uv.fs_read(fd, 8, 0)
	uv.fs_close(fd)
	return head == PNG_SIG
end

local function load_png(st, path, cb)
	local stat = uv.fs_stat(path)
	if not stat or stat.type ~= "file" then
		return vim.schedule(function()
			cb(nil, "cannot read " .. path)
		end)
	end

	local mtime = stat.mtime and stat.mtime.sec or 0
	local cached = cache[path]
	if cached and cached.mtime == mtime and cached.size == stat.size then
		return vim.schedule(function()
			cb(cached)
		end)
	end

	local function finish(data, err)
		if not data or data:sub(1, 8) ~= PNG_SIG then
			return cb(nil, err or ("not a valid PNG: " .. path))
		end
		local w, h = png_dimensions(data)
		local entry = { mtime = mtime, size = stat.size, data = data, w = w, h = h }
		cache_put(path, entry)
		cb(entry)
	end

	local is_png = has_png_signature(path)
	local cmd, out = converter_cmd(path, stat.size > MAX_RAW_PNG_BYTES)

	if is_png and (stat.size <= MAX_RAW_PNG_BYTES or not cmd) then
		return read_file_async(path, stat.size, finish)
	end

	if not cmd then
		return vim.schedule(function()
			cb(nil, "install ImageMagick to preview non-PNG images")
		end)
	end

	st.img_proc = vim.system(cmd, { text = false }, vim.schedule_wrap(function(obj)
		st.img_proc = nil
		local data = obj.stdout
		if out then
			local out_stat = uv.fs_stat(out)
			data = out_stat and vim.fn.readblob(out) or nil
			uv.fs_unlink(out)
		end
		if obj.code ~= 0 or not data or data:sub(1, 8) ~= PNG_SIG then
			local detail = vim.trim(obj.stderr or "")
			return cb(nil, detail ~= "" and detail or ("failed to convert " .. vim.fs.basename(path)))
		end
		finish(data)
	end))
end

local function cursor_image_path(src_win)
	if not src_win or not api.nvim_win_is_valid(src_win) then
		return nil
	end
	local buf = api.nvim_win_get_buf(src_win)
	if vim.bo[buf].filetype ~= "oil" then
		return nil
	end
	local oil = require("oil")
	local dir = oil.get_current_dir(buf)
	if not dir then
		return nil
	end
	local lnum = api.nvim_win_get_cursor(src_win)[1]
	local entry = oil.get_entry_on_line(buf, lnum)
	if not entry or entry.type == "directory" then
		return nil
	end
	local path = dir:gsub("/$", "") .. "/" .. entry.name
	if not M.is_image(path) then
		return nil
	end
	return path
end

local function fit_in_pane(pw, img_w, img_h)
	local sp = vim.fn.screenpos(pw, 1, 1)
	if not sp or sp.row < 1 or sp.col < 1 then
		return nil
	end
	local info = vim.fn.getwininfo(pw)[1]
	local textoff = info and info.textoff or 0
	local max_w = api.nvim_win_get_width(pw) - textoff
	local max_h = api.nvim_win_get_height(pw)
	if max_w < 1 or max_h < 1 then
		return nil
	end

	local w_from_h = max_h * (img_w / img_h) / CELL_ASPECT
	local cols, rows
	if w_from_h <= max_w then
		cols = math.max(1, math.floor(w_from_h))
		rows = math.max(1, max_h)
	else
		cols = math.max(1, max_w)
		rows = math.max(1, math.floor(max_w * (img_h / img_w) * CELL_ASPECT))
	end

	local row = sp.row + math.floor((max_h - rows) / 2)
	local col = sp.col + math.floor((max_w - cols) / 2)
	return row, col, cols, rows
end

local function show_error(buf, err)
	if not api.nvim_buf_is_valid(buf) then
		return
	end
	api.nvim_buf_clear_namespace(buf, ns, 0, -1)
	api.nvim_buf_set_extmark(buf, ns, 0, 0, { virt_text = { { err, "ErrorMsg" } } })
end

---Clear any displayed image or in-flight conversion for {st}.
function M.clear(st)
	if not st then
		return
	end
	st.img_serial = (st.img_serial or 0) + 1
	if st.img_proc then
		pcall(st.img_proc.kill, st.img_proc, "sigterm")
		st.img_proc = nil
	end
	if st.img_id then
		local img = get_ui_img()
		if img then
			pcall(img.del, st.img_id)
		end
		st.img_id = nil
	end
	st.img_path = nil
	st.img_buf = nil
	st.img_w = nil
	st.img_h = nil
end

---Render or clear the preview image in {pw} based on {src_win}'s cursor entry.
function M.sync(st, src_win, pw)
	local img = get_ui_img()
	if not img or not st or not pw or not api.nvim_win_is_valid(pw) then
		return M.clear(st)
	end
	if api.nvim_get_current_tabpage() ~= api.nvim_win_get_tabpage(pw) then
		return M.clear(st)
	end

	local path = cursor_image_path(src_win)
	if not path then
		return M.clear(st)
	end

	-- Already showing this exact image: reposition in-place if pane size/pos changed.
	if st.img_id and st.img_path == path and st.img_buf and api.nvim_win_get_buf(pw) == st.img_buf then
		vim.cmd("redraw")
		local row, col, cols, rows = fit_in_pane(pw, st.img_w, st.img_h)
		if row then
			local cur = img.get(st.img_id)
			if not cur or cur.row ~= row or cur.col ~= col or cur.width ~= cols or cur.height ~= rows then
				img.set(st.img_id, { row = row, col = col, width = cols, height = rows, zindex = 1 })
			end
		end
		return
	end

	M.clear(st)
	local serial = st.img_serial

	local blank = api.nvim_create_buf(false, true)
	vim.bo[blank].bufhidden = "wipe"
	vim.bo[blank].buftype = "nofile"
	vim.bo[blank].swapfile = false
	vim.bo[blank].modifiable = false

	st.img_buf = blank
	st.img_path = path
	api.nvim_win_set_buf(pw, blank)

	load_png(st, path, function(entry, err)
		if st.img_serial ~= serial then
			return
		end
		if not api.nvim_win_is_valid(pw) or api.nvim_win_get_buf(pw) ~= blank then
			return
		end
		if api.nvim_get_current_tabpage() ~= api.nvim_win_get_tabpage(pw) then
			return
		end
		local cur_win = api.nvim_get_current_win()
		if cur_win ~= src_win and cur_win ~= st.main then
			return
		end
		if not entry then
			return show_error(blank, err or "failed to preview image")
		end

		vim.cmd("redraw")
		local row, col, cols, rows = fit_in_pane(pw, entry.w, entry.h)
		if not row then
			return
		end
		st.img_w = entry.w
		st.img_h = entry.h
		st.img_id = img.set(entry.data, {
			row = row,
			col = col,
			width = cols,
			height = rows,
			zindex = 1,
		})
	end)
end

return M
