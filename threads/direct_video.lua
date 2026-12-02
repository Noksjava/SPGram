require("love.timer")

local commands, images, sounds, events, runtime, signal, mode, frame_limit, frame_bytes = ...
local AUDIO_QUEUE = 18
local AUDIO_BYTES_PER_SECOND, AUDIO_BATCH_BYTES = 24000 * 4, 5760
if mode == "video" then require("love.image") end

local function quote(value)
    return "'" .. value:gsub("'", "'\\''") .. "'"
end

local function enqueue(channel, limit, item)
    while channel:getCount() >= limit and commands:getCount() == 0 do love.timer.sleep(0.006) end
    if commands:getCount() > 0 then return false end
    channel:push(item)
    return true
end

local function play(job)
    local command = "LC_ALL=C " .. quote(runtime) .. " " .. quote(job.path) .. " "
        .. string.format("%.6f", job.position):gsub(",", ".")
        .. " " .. quote(signal) .. " " .. job.id .. " " .. quote(mode) .. " 2>/dev/null"
    local pipe = io.popen(command, "r")
    if not pipe then events:push({id = job.id, kind = "error", failure = mode .. " decoder could not launch"}); return end
    local header = pipe:read("*l") or ""
    local w, h, audio, duration, container, codec, audio_codec =
        header:match("^S (%d+) (%d+) ([01]) ([%d.]+) ([%w_,]+) ([%w_]+) ([%w_]+)$")
    if not w then w, h, audio, duration = header:match("^S (%d+) (%d+) ([01]) ([%d.]+)$") end
    local failure = header:match("^X ([%w ]+)$")
    w, h, duration = tonumber(w), tonumber(h), tonumber(duration)
    local audio_only = mode == "audio"
    if w and h and duration and (audio_only and w == 0 and h == 0
        or not audio_only and w >= 2 and h >= 2 and w <= 640 and h <= 640) then
        local frame_queue
        if not audio_only then
            frame_queue = math.min(frame_limit, math.floor(frame_bytes / (w * h * 4)))
            events:push({id = job.id, kind = "start", width = w, height = h, audio = audio == "1", duration = duration,
                container = container, codec = codec, audio_codec = audio_codec})
        end
        local chunks, pending, audio_time = {}, 0, 0
        local function flush_audio()
            if pending == 0 then return true end
            local item = {id = job.id, time = audio_time, bytes = table.concat(chunks)}
            chunks, pending = {}, 0
            return enqueue(sounds, AUDIO_QUEUE, item)
        end
        while commands:getCount() == 0 do
            local line = pipe:read("*l")
            if line == "E" then
                if not flush_audio() then break end
                pipe:close()
                events:push({id = job.id, kind = audio_only and "audio-end" or "end"})
                return
            end
            failure = line and line:match("^X ([%w ]+)$")
            local kind, stamp, length
            if line then kind, stamp, length = line:match("^([VA]) ([%d.]+) (%d+)$") end
            stamp, length = tonumber(stamp), tonumber(length)
            if not stamp or not length or length <= 0 or (audio_only ~= (kind == "A"))
                or (kind == "V" and length ~= w * h * 4)
                or (kind == "A" and (length > 32768 or length % 4 ~= 0)) then break end
            local bytes = pipe:read(length)
            if not bytes or #bytes ~= length then break end
            if kind == "V" then
                local frame = love.image.newImageData(w, h, "rgba8", bytes)
                local queued = enqueue(images, frame_queue, {id = job.id, time = stamp, data = frame})
                frame:release()
                if not queued then break end
            else
                if pending > 0 and math.abs(stamp - audio_time - pending / AUDIO_BYTES_PER_SECOND) > 0.035
                    and not flush_audio() then break end
                if pending == 0 then audio_time = stamp end
                chunks[#chunks + 1], pending = bytes, pending + length
                if pending >= AUDIO_BATCH_BYTES and not flush_audio() then break end
            end
        end
    end
    pipe:close()
    if commands:getCount() == 0 then
        events:push({id = job.id, kind = "error", failure = failure or mode .. " decoder closed its output"})
    end
end

while true do
    local job = commands:demand()
    if job.kind == "quit" then break end
    if job.kind == "play" and commands:getCount() == 0 then play(job) end
end
