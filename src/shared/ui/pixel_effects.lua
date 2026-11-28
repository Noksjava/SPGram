local media_settings = require("src.shared.system.media_settings")

local effects = {}
local paths = {
    {7, -28, 3}, {22, -23, 4}, {37, -12, 4}, {42, 1, 3}, {28, 17, 3},
    {-7, 22, 3}, {-22, 16, 4}, {-37, 1, 3}, {-32, -15, 3}, {-14, -24, 4},
}

function effects.visible_age(event, now, created, freshness)
    if not media_settings.get("ui_motion") or now < created then return end
    if not event.effect_started then
        if now - created >= freshness then return end
        event.effect_started = now
    end
    return now - event.effect_started
end

local function pixel(x, y, w, h, color, opacity)
    love.graphics.setColor(color[1], color[2], color[3], opacity)
    love.graphics.rectangle("fill", math.floor(x), math.floor(y), w, h)
end

local function burst(x, y, progress, colors)
    local travel = 1 - (1 - progress) ^ 2
    local opacity = math.min(1, 1.6 * (1 - progress))
    for index, path in ipairs(paths) do
        local px = x + path[1] * travel
        local py = y + path[2] * travel + 6 * progress * progress
        local size = progress < 0.65 and path[3] or 1
        pixel(px, py, size, size, colors.accent, opacity)
        if index % 3 == 0 then
            pixel(px - 2, py + 1, 2, 2, colors.white, opacity)
        end
    end
end

local function corners(x, y, w, h, length, color, opacity)
    for _, edge in ipairs({x, x + w - length}) do
        pixel(edge, y, length, 3, color, opacity)
        pixel(edge, y + h - 3, length, 3, color, opacity)
    end
    for _, edge in ipairs({y, y + h - length}) do
        pixel(x, edge, 3, length, color, opacity)
        pixel(x + w - 3, edge, 3, length, color, opacity)
    end
end

function effects.message_launch(x, y, w, h, age, colors)
    if not age or age >= 0.95 or w < 24 or h < 12 then return end
    local progress = age / 0.95
    local fade = 1 - progress
    local spread = math.floor(12 * (1 - fade ^ 2))
    local length = math.floor(math.min(22, h / 2) * (0.6 + 0.4 * fade))
    corners(x - spread, y - spread, w + 2 * spread, h + 2 * spread, length, colors.accent, fade)
    local streak = math.floor(math.min(w - 10, 72) * (1 - fade ^ 3))
    if streak > 0 then
        pixel(x + w - 4 - streak, y + h - 2, streak, 3, colors.accent, fade)
    end
    burst(x + w - math.min(38, w / 2), y + 2, progress, colors)
end

function effects.notification_scan(x, y, w, age, colors)
    if not age or age >= 1.1 or w < 24 then return end
    local progress = age / 1.1
    local fade = 1 - progress
    local head = math.floor((w - 16) * (1 - fade ^ 2))
    local tail = math.min(head, 68)
    local spread = math.floor(10 * (1 - fade ^ 2))
    pixel(x + 4, y - spread, w - 8, 2, colors.accent, fade * 0.85)
    if tail > 0 then
        pixel(x + 8 + head - tail, y, tail, 4, colors.accent, fade)
    end
    pixel(x + 8 + head, y - 2, 5, 5, colors.white, fade)
    burst(x + 26, y - 2, progress, colors)
end

function effects.composer_trail(x, y, span, age, colors)
    if age < 0 or age >= 0.58 or not media_settings.get("ui_motion") then return end
    local progress = age / 0.58
    local head = x + span * (1 - (1 - progress) ^ 2)
    for index = 0, 5 do
        pixel(head - index * 7, y - (index % 2) * 4, index == 0 and 8 or 4, 3,
            colors.accent, (1 - progress) * (1 - index / 7))
    end
    love.graphics.setColor(1, 1, 1, 1)
end

return effects
