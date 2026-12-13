local mp = require("mp")
local utils = require("mp.utils")
local pending
local error_property = "user-data/orchestrion-queue-error"

local function report_missing()
	mp.set_property(error_property, "Pick unavailable. Current recording repeated.")
end

local function restore_loop()
	if pending then
		mp.set_property("loop-file", pending.loop)
		pending = nil
	end
end

local function cancel()
	if not pending or mp.get_property("path") ~= pending.from then
		return
	end
	local playlist = mp.get_property_native("playlist") or {}
	for index, entry in ipairs(playlist) do
		if entry.id == pending.id and not entry.current and not entry.playing then
			mp.commandv("playlist-remove", index - 1)
			break
		end
	end
	restore_loop()
end

local function enqueue(target)
	if pending then
		cancel()
	end
	local current = mp.get_property("path")
	local playlist = mp.get_property_native("playlist") or {}
	if not current or target == current or #playlist ~= 1 then
		return
	end
	if not utils.file_info(target) then
		report_missing()
		return
	end
	mp.set_property(error_property, "")
	mp.commandv("loadfile", target, "append")
	playlist = mp.get_property_native("playlist") or {}
	if #playlist ~= 2 then
		return
	end
	pending = { from = current, target = target, id = playlist[2].id, loop = mp.get_property("loop-file") }
	mp.set_property("loop-file", "no")
end

mp.register_script_message("enqueue", enqueue)
mp.register_script_message("cancel", cancel)
mp.add_periodic_timer(0.25, function()
	if pending and mp.get_property("path") == pending.from and not utils.file_info(pending.target) then
		cancel()
		report_missing()
	end
end)
mp.register_event("file-loaded", function()
	if pending and mp.get_property("path") == pending.target then
		mp.commandv("playlist-clear")
		restore_loop()
	end
end)
mp.register_event("end-file", function(event)
	if pending and event.reason == "error" and event.playlist_entry_id == pending.id then
		local fallback = pending.from
		restore_loop()
		report_missing()
		mp.commandv("loadfile", fallback, "replace")
	end
end)
