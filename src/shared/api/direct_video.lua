local Player = {}
Player.__index = Player

local AUDIO_RATE, AUDIO_BUFFERS = 24000, 10
local AUDIO_DRIFT_LIMIT, RECOVERY_TIME = 0.25, 0.8
local AUDIO_START, AUDIO_REFILL, AUDIO_GAP = 0.16, 0.24, 0.065
local VIDEO_UNDERRUN, VIDEO_REFILL_TIMEOUT = 0.18, 2.5
local VIDEO_REFILL_WINDOW, VIDEO_REFILL_BUDGET = 8, 2
local VIDEO_BUFFER_TIME, VIDEO_BUFFER_FRAMES = 0.65, 12
local VIDEO_BUFFER_BYTES = 10 * 1024 * 1024
local FRAME_DRAIN_LIMIT = 6
local sequence = 0
local SIGNAL = "direct-video-session"

function Player.worker(runtime)
    local worker = {commands = love.thread.newChannel(), audio_commands = love.thread.newChannel(),
        images = love.thread.newChannel(),
        sounds = love.thread.newChannel(), events = love.thread.newChannel()}
    worker.thread = love.thread.newThread("threads/direct_video.lua")
    worker.audio_thread = love.thread.newThread("threads/direct_video.lua")
    local signal = love.filesystem.getSaveDirectory() .. "/" .. SIGNAL
    worker.thread:start(worker.commands, worker.images, worker.sounds, worker.events, runtime,
        signal, "video", VIDEO_BUFFER_FRAMES, VIDEO_BUFFER_BYTES)
    worker.audio_thread:start(worker.audio_commands, worker.images, worker.sounds, worker.events, runtime,
        signal, "audio")
    return worker
end

function Player.worker_running(worker)
    return worker.thread:isRunning() and (not worker.audio_thread or worker.audio_thread:isRunning())
end

local function request(worker, job)
    if job.kind == "play" then
        if not love.filesystem.write(SIGNAL, tostring(job.id)) then return false end
    else
        love.filesystem.remove(SIGNAL)
    end
    worker.commands:clear()
    if worker.audio_commands then worker.audio_commands:clear() end
    worker.images:clear()
    worker.sounds:clear()
    worker.events:clear()
    worker.commands:push(job)
    if worker.audio_commands then worker.audio_commands:push(job) end
    return true
end

function Player.stop_worker(worker)
    if worker then request(worker, {kind = "quit"}) end
end

function Player.new(worker, path)
    local self = setmetatable({worker = worker, path = path, position = 0, dropped = 0, presented = 0}, Player)
    if not self:seek(0) then return end
    return self
end

function Player:release_audio()
    if self.source then
        self.source:stop()
        self.source:release()
        self.source = nil
    end
    self.audio_packets = {}
    self.source_started = nil
    self.pending_audio, self.audio_running, self.audio_paused = nil, nil, nil
    self.audio_end, self.underrun_at, self.underruns = nil, nil, 0
end

function Player:seek(position)
    local worker = self.worker
    sequence = sequence + 1
    assert(request(worker, {kind = "play", id = sequence, path = self.path, position = position}))
    if self.next_frame then self.next_frame.data:release() end
    self.id, self.position, self.next_frame = sequence, position, nil
    self.width, self.height = nil, nil
    self.ended, self.eof, self.wall_at, self.have_frame = false, false, nil, false
    self.audio_done, self.initial_buffered, self.buffering, self.audio_wait_at = nil, nil, nil, nil
    self.video_wait_at, self.video_refill_window, self.video_wait_total = nil, nil, 0
    self.progress_at, self.audio_sync_at, self.last_frame_time = love.timer.getTime(), nil, nil
    self.failure = nil
    self.seeking = true
    self:release_audio()
    return true
end

function Player:play()
    if not self.playing then self.audio_sync_at = nil end
    self.playing = true
end

function Player:pause()
    self.playing, self.wall_at = false, nil
    self.audio_wait_at, self.video_wait_at, self.buffering = nil, nil, nil
    if self.source then
        if self.source:isPlaying() then self.audio_paused = true end
        self.audio_running = false
        self.source:pause()
    end
end

function Player:isPlaying()
    return self.playing == true and not self.ended
end

function Player:tell()
    if self.duration and self.duration > 0 then return math.min(self.position, self.duration) end
    return self.position
end

function Player:release()
    request(self.worker, {kind = "stop"})
    self:release_audio()
    if self.next_frame then self.next_frame.data:release(); self.next_frame = nil end
    if self.image then self.image:release(); self.image = nil end
    if self.previous_image then self.previous_image:release(); self.previous_image = nil end
end

local function next_packet(channel, id)
    while true do
        local packet = channel:pop()
        if not packet or packet.id == id then return packet end
        if packet.data then packet.data:release() end
    end
end

function Player:queue_audio()
    local source = self.source
    if not source then return end
    local free = source:getFreeBufferCount()
    local queued = AUDIO_BUFFERS - free
    while #self.audio_packets > queued do table.remove(self.audio_packets, 1) end
    for _ = 1, free do
        local packet = self.pending_audio or next_packet(self.worker.sounds, self.id)
        if not packet then break end
        local tail = self.audio_packets[#self.audio_packets]
        local next_time = tail and tail.time + tail.length
        if next_time and packet.time > next_time + AUDIO_GAP then
            self.pending_audio = packet
            break
        end
        self.pending_audio = nil
        local samples = #packet.bytes / 4
        local buffer = love.sound.newSoundData(samples, AUDIO_RATE, 16, 2)
        self.ffi.copy(buffer:getFFIPointer(), packet.bytes, #packet.bytes)
        local accepted = source:queue(buffer)
        buffer:release()
        if not accepted then return false end
        self.audio_packets[#self.audio_packets + 1] = {time = next_time or packet.time, length = samples / AUDIO_RATE}
    end
    return true
end

function Player:audio_buffer_ready(minimum)
    local head, tail = self.audio_packets[1], self.audio_packets[#self.audio_packets]
    return self.audio_done or (head and (tail.time + tail.length - head.time >= minimum
        or self.pending_audio or #self.audio_packets == AUDIO_BUFFERS))
end

function Player:update_clock(now)
    local previous_position = self.position
    if not self.wall_at then self.wall_at, self.wall_start = now, self.position end
    self.position = self.wall_start + (now - self.wall_at)
    local source = self.source
    if source then
        local running = source:isPlaying()
        local head = self.audio_packets[1]
        if self.audio_running and not running and not self.audio_done then
            local next_time = head and head.time or (self.pending_audio and self.pending_audio.time)
            if not next_time or not self.audio_end or next_time <= self.audio_end + AUDIO_GAP then
                self.underruns = self.underruns + 1
                if self.underrun_at and now - self.underrun_at < 3 then
                    self.failure = "repeated audio underruns"
                    return false
                end
                self.underrun_at = now
                if self.worker.audio_commands then self.audio_wait_at = now end
            end
        end
        if self.audio_wait_at then
            if self:audio_buffer_ready(AUDIO_REFILL)
                or (head and self.audio_end and head.time > self.audio_end + AUDIO_GAP) then
                self.audio_wait_at, self.buffering = nil, nil
            elseif now - self.audio_wait_at >= 2.5 then
                self.failure = "audio could not refill"
                return false
            else
                self.position, self.wall_at = previous_position, nil
                self.audio_running, self.buffering = false, true
                return true
            end
        end
        if not running and head and (self.audio_paused or head.time <= self.position + 0.025) then
            local minimum = self.source_started and AUDIO_REFILL or AUDIO_START
            if self.audio_paused or self:audio_buffer_ready(minimum) then
                if source:play() == false then return false end
                self.source_started, self.audio_paused, self.audio_sync_at = true, nil, now
                running = source:isPlaying()
            elseif self.position - head.time >= RECOVERY_TIME then
                self.failure = "audio could not refill"
                return false
            end
        end
        self.audio_running = running
        if running and head then
            local tail = self.audio_packets[#self.audio_packets]
            self.audio_end = tail.time + tail.length
            self.audio_sync_at = self.audio_sync_at or now
            local time = source:tell("seconds")
            for _, packet in ipairs(self.audio_packets) do
                if time < packet.length then
                    if math.abs(self.position - (packet.time + time)) <= AUDIO_DRIFT_LIMIT then
                        self.audio_sync_at = now
                    end
                    break
                end
                time = time - packet.length
            end
            if now - self.audio_sync_at >= RECOVERY_TIME and self.position - self.audio_end > 0.12 then
                self.failure = "audio fell behind playback"
                return false
            end
        end
    end
    return true
end

function Player:poll(now)
    local events = self.worker.events
    while true do
        local event = next_packet(events, self.id)
        if not event then break end
        if event.kind == "error" then self.failure = event.failure; return false end
        if event.kind == "start" then
            self.width, self.height, self.duration = event.width, event.height, event.duration
            self.buffer_frames = math.min(VIDEO_BUFFER_FRAMES, math.floor(VIDEO_BUFFER_BYTES / (self.width * self.height * 4)))
            if event.container and event.codec then
                self.format = string.format("%s / %s + %s", event.container, event.codec, event.audio_codec or "none")
            end
            if event.audio then
                if not love.audio or not love.audio.newQueueableSource then return false end
                self.ffi = require("ffi")
                self.source = love.audio.newQueueableSource(AUDIO_RATE, 16, 2, AUDIO_BUFFERS)
                if not self.source then return false end
            end
        elseif event.kind == "end" then
            self.eof = true
            if not self.worker.audio_commands then self.audio_done = true end
        elseif event.kind == "audio-end" then
            self.audio_done = true
        end
    end
    if not Player.worker_running(self.worker) then self.failure = "playback worker exited"; return false end
    if not self.width then
        if now - self.progress_at < 5 then return true end
        self.failure = "decoder did not start"
        return false
    end
    if self.source and not self:queue_audio() then return false end
    local images = self.worker.images
    self.next_frame = self.next_frame or next_packet(images, self.id)
    local buffered_frames = (self.next_frame and 1 or 0) + images:getCount()
    if self.worker.audio_commands and not self.initial_buffered and self.have_frame then
        local audio_ready = not self.source or self:audio_buffer_ready(AUDIO_START)
        local video_ready = self.eof or buffered_frames >= self.buffer_frames
            or (self.next_frame and now - self.progress_at >= VIDEO_BUFFER_TIME)
        self.initial_buffered = audio_ready and video_ready
        self.buffering = not self.initial_buffered and self.playing
        if self.buffering and now - self.progress_at >= 2.5 then
            self.failure = audio_ready and "initial video buffer could not fill" or "initial audio buffer could not fill"
            return false
        end
    end
    if self.playing and self.have_frame and not self.ended then
        if self.video_wait_at then
            local waited = now - self.video_wait_at
            if self.eof or buffered_frames >= self.buffer_frames or (self.next_frame and waited >= VIDEO_BUFFER_TIME) then
                self.video_wait_total = self.video_wait_total + waited
                self.video_wait_at = nil
                self.buffering = self.audio_wait_at ~= nil
            elseif waited >= VIDEO_REFILL_TIMEOUT then
                self.failure = "video buffer did not refill"
                return false
            end
        elseif not self.next_frame and not self.eof and self.position - self.last_frame_time >= VIDEO_UNDERRUN then
            if not self.video_refill_window or now - self.video_refill_window >= VIDEO_REFILL_WINDOW then
                self.video_refill_window, self.video_wait_total = now, 0
            end
            if self.video_wait_total >= VIDEO_REFILL_BUDGET then
                self.failure = "video decoder could not sustain playback"
                return false
            end
            self.video_wait_at, self.wall_at, self.buffering = now, nil, true
            if self.source and self.source:isPlaying() then
                self.audio_paused, self.audio_running = true, false
                self.source:pause()
            end
        end
        if self.video_wait_at then return true end
    end
    if self.playing and not self.ended and (not self.worker.audio_commands or self.initial_buffered) then
        if not self:update_clock(now) then return false end
    end
    local frame
    local drained = 0
    while self.next_frame and (not self.have_frame or (self.playing and self.next_frame.time <= self.position + 0.012)) do
        if frame then
            frame.data:release()
            self.dropped = self.dropped + 1
        end
        frame = self.next_frame
        drained = drained + 1
        self.next_frame = next_packet(images, self.id)
        if not self.have_frame or drained >= FRAME_DRAIN_LIMIT then break end
    end
    if frame then
        local data = frame.data
        local texture = self.previous_image
        if texture and texture:getWidth() == self.width and texture:getHeight() == self.height then
            texture:replacePixels(data)
        else
            if texture then texture:release() end
            texture = love.graphics.newImage(data)
        end
        self.previous_image, self.image = self.image, texture
        data:release()
        self.presented = self.presented + 1
        self.last_frame_time = frame.time
        self.have_frame, self.seeking, self.progress_at = true, false, now
    end
    if self.eof and not self.next_frame and not self.have_frame then
        self.failure = "decoder produced no video frames"
        return false
    end
    if self.eof and (not self.source or self.audio_done) and not self.next_frame
        and #self.audio_packets == 0 and not self.pending_audio then
        self.ended = true
        if self.duration and self.duration > 0 then self.position = self.duration end
    elseif not self.have_frame and not self.next_frame and now - self.progress_at >= 5 then
        self.failure = "decoder did not deliver a first frame"
        return false
    end
    return true
end

return Player
