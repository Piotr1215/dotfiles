-- Record the first meaningful listen for each file loaded by Side B.
local mp = require("mp")
local helper = os.getenv("SIDE_B_PLAYBACK_HELPER")
if not helper then
	return
end

local current = nil
local started_at = nil
local heard = 0
local submitted = false
local last_position = nil

-- Use wall time while audio is actually playing. Pauses and seeks add no time.
local function sample()
	local now = mp.get_time()
	local path = mp.get_property("path")
	if path ~= current then
		current, heard, submitted, started_at = path, 0, false, nil
		last_position = nil
	end
	if not current or submitted then
		return
	end
	local active = not mp.get_property_bool("pause", true)
		and not mp.get_property_bool("core-idle", true)
		and not mp.get_property_bool("seeking", false)
	if not active then
		started_at = nil
		return
	end
	if started_at then
		heard = heard + math.min(now - started_at, 0.4)
	end
	started_at = now
	local duration = mp.get_property_number("duration", 0)
	local position = mp.get_property_number("time-pos", 0)
	-- mpv can restart the loop while the output device is still draining.
	local wrapped = last_position and last_position >= duration - 0.75 and last_position - position >= 0.35
	local short_complete = duration > 0
		and duration < 30
		and (position >= duration - 0.25 or wrapped)
		and heard >= math.max(0.1, duration - 0.65)
	last_position = position
	if heard >= 30 or short_complete then
		submitted = true
		mp.command_native_async(
			{ name = "subprocess", playback_only = false, args = { "python3", helper, "--heard", current } },
			function() end
		)
	end
end

mp.add_periodic_timer(0.15, sample)
