-- Game times in words for the prompt: "the evening of 16 Last Seed", "2 days ago". Times are game seconds
-- (core.getGameTime()).

local calendar = require('openmw_aux.calendar')

local M = {}

local DAY = 24 * 3600

function M.partOfDay(hour)
    if hour < 5 then
        return 'night'
    elseif hour < 12 then
        return 'morning'
    elseif hour < 17 then
        return 'afternoon'
    elseif hour < 21 then
        return 'evening'
    end
    return 'night'
end

-- "the evening of 16 Last Seed"
function M.day(time)
    local t = calendar.formatGameTime('*t', time)
    return string.format('the %s of %d %s', M.partOfDay(t.hour), t.day, calendar.monthName(t.month))
end

-- How long before `now` `time` was: "less than an hour ago", "3 hours ago", "yesterday", "5 days ago",
-- "2 weeks ago", "3 months ago". Days are counted by the calendar, so last night is "yesterday".
function M.ago(time, now)
    local days = math.floor(now / DAY) - math.floor(time / DAY)
    if days <= 0 then
        local hours = math.floor((now - time) / 3600)
        if hours < 1 then
            return 'less than an hour ago'
        end
        return hours == 1 and 'an hour ago' or (hours .. ' hours ago')
    elseif days == 1 then
        return 'yesterday'
    elseif days < 14 then
        return days .. ' days ago'
    elseif days < 60 then
        return math.floor(days / 7) .. ' weeks ago'
    end
    local months = math.floor(days / 30)
    return months == 1 and 'a month ago' or (months .. ' months ago')
end

-- The heading of a conversation that started at `time`, for the history: "A later conversation, the evening of
-- 16 Last Seed"
function M.conversationHeading(time)
    return 'A later conversation, ' .. M.day(time)
end

return M
