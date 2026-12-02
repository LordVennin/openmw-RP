-- Directions between towns: when the player asks the way to a place outside the area ("how do I get to Ald'ruhn?",
-- "how far is Balmora?"), the note says where it lies from here (compass and a rough distance, as the crow flies)
-- and how to get there by the travel services that really exist: silt striders, boats, guild guides.
--
-- - Places are the named exterior cells, grouped by the name before the comma ("Vivec, Foreign Quarter" is
--   Vivec), gathered by the global script from the cell records (so mods' towns count) and sent once per session.
-- - Routes come from llm/travel/*.json (generated from the ESMs by tests/llm/tools/esmtravel.py; a mod adds its
--   own file) plus the travel NPCs in the loaded cells, read from their records, so local routes are exact.
-- - A journey is planned over the routes: up to three legs, ending at the stop nearest the place, and walking
--   when that is shorter.

local vfs = require('openmw.vfs')

local json = require('scripts.llm.json')

local M = {}

local CELL = 8192 -- game units per exterior cell
local MAX_PLACES = 2
local MAX_LEGS = 3

-- Names the game's cells spell differently from the dialogue
local DISPLAY = { ['ald-ruhn'] = "Ald'ruhn" }

local places = nil       -- list of { name, key, x, y, cells, interiors, region } (x, y in cells)
local placesByKey = {}
local routes = nil       -- list of { from = key, mode, by, to = { keys } }

-- Lowercase, without apostrophes or hyphens, so "Ald'ruhn", "Ald-ruhn" and "Aldruhn" are one name
function M.key(name)
    return (name or ''):lower():gsub("['%-]", ''):gsub('%s+', ' ')
end

-- The settlement part of a cell name: "Balmora, Guild of Mages" -> "Balmora"
function M.settlement(cellName)
    return ((cellName or ''):match('^([^,]+)') or ''):gsub('%s+$', '')
end

function M.display(name)
    return DISPLAY[(name or ''):lower()] or name
end

-- @param list from the global script: { name, x, y, cells, interiors, region }
function M.setPlaces(list)
    places, placesByKey = {}, {}
    for _, place in ipairs(list or {}) do
        local entry = { name = M.display(place.name), key = M.key(place.name), x = place.x, y = place.y,
            cells = place.cells or 1, interiors = place.interiors or 0, region = place.region }
        if entry.key ~= '' and not placesByKey[entry.key] then
            places[#places + 1] = entry
            placesByKey[entry.key] = entry
        end
    end
    -- Longest names first, so "Tel Mora" is found before "Mora" would be
    table.sort(places, function(a, b)
        if #a.key ~= #b.key then
            return #a.key > #b.key
        end
        return a.key < b.key
    end)
end

function M.hasPlaces()
    return places ~= nil
end

function M.place(name)
    return placesByKey[M.key(M.settlement(name))]
end

local function readFile(path)
    local file = vfs.open(path)
    if not file then
        return nil
    end
    local content = file:read('*a')
    file:close()
    return content
end

function M.loadRoutes()
    routes = {}
    for path in vfs.pathsWithPrefix('llm/travel') do
        if path:lower():match('%.json$') then
            local ok, data = pcall(json.decode, readFile(path) or '')
            if ok and type(data) == 'table' and type(data.routes) == 'table' then
                for _, route in ipairs(data.routes) do
                    M.addRoute(routes, route.from, route.mode, route.by, route.to)
                end
            else
                print('LLM: could not parse travel routes ' .. path .. ': ' .. tostring(data))
            end
        end
    end
    return routes
end

-- Adds a route by settlement, dropping trips within one town (Vivec's gondolas)
function M.addRoute(list, from, mode, by, to)
    if type(from) ~= 'string' or type(to) ~= 'table' then
        return
    end
    local fromKey = M.key(M.settlement(from))
    local dests, seen = {}, {}
    for _, dest in ipairs(to) do
        local key = type(dest) == 'string' and M.key(M.settlement(dest)) or ''
        if key ~= '' and key ~= fromKey and not seen[key] then
            dests[#dests + 1] = key
            seen[key] = true
        end
    end
    if #dests > 0 then
        list[#list + 1] = { from = fromKey, mode = mode or 'travel', by = by, to = dests }
    end
end

local function dist(a, b)
    local dx, dy = b.x - a.x, b.y - a.y
    return math.sqrt(dx * dx + dy * dy)
end

local compassNames = { 'north', 'north-east', 'east', 'south-east', 'south', 'south-west', 'west', 'north-west' }

function M.compass(dx, dy)
    local degrees = math.deg(math.atan2(dx, dy)) % 360
    return compassNames[math.floor((degrees + 22.5) / 45) % 8 + 1]
end

-- A rough distance on foot from a distance in cells
-- A rough time on foot from a distance in cells: a cell takes about half an hour at the game's time scale
function M.distanceWords(cells)
    if cells < 2.5 then
        return 'close by, an hour or so on foot'
    elseif cells < 6 then
        return "a few hours' walk"
    elseif cells < 12 then
        return "most of a day's walk"
    elseif cells < 20 then
        return "a long day's walk or more"
    end
    return "several days' journey on foot"
end

-- Places named in the line, longest names first; at most MAX_PLACES, skipping `except` (a key)
function M.named(line, except)
    if not places then
        return {}
    end
    local text = ' ' .. M.key(line):gsub('[^%w ]', ' ') .. ' '
    local found = {}
    for _, place in ipairs(places) do
        if place.key ~= except and text:find(' ' .. place.key:gsub('[^%w ]', ' ') .. ' ', 1, true) then
            found[#found + 1] = place
            -- Blank it out, so "Tel Mora" does not also count as a place called "Mora"
            text = text:gsub(' ' .. place.key:gsub('[^%w ]', ' '):gsub('%p', '%%%0') .. ' ', '  ')
            if #found >= MAX_PLACES then
                break
            end
        end
    end
    return found
end

-- Cost of one ride, in cells of walking it is worth (a short ride is not worth taking to save a few steps), plus a
-- little for its length, so of two ways with as many rides the one a local would name, by nearer towns, wins
local LEG_COST = 2.5
local LEG_DISTANCE_COST = 0.05
-- How far one would walk to a town with transport before riding on
local MAX_FIRST_WALK = 6

-- The journey from `from` ({ x, y }, in cells) and `originKey` (the place there, or nil) to `target` (a place), by
-- the routes: { first = place walked to first or nil, legs = { { mode, by, from, to } }, stop = the last place,
-- walk = cells from there }. Starts here or at a town with transport within a few hours' walk, takes at most three
-- rides, and ends at the stop nearest the target. nil when walking all the way is as good.
function M.plan(from, originKey, target, routeList)
    if not target then
        return nil
    end
    -- Where rides can start: here, and towns with transport close by (walked to first)
    local starts = {}
    if originKey and placesByKey[originKey] then
        starts[originKey] = 0
    end
    for _, route in ipairs(routeList) do
        local place = placesByKey[route.from]
        if place and route.from ~= originKey and not starts[route.from] then
            local walk = dist(from, place)
            if walk <= MAX_FIRST_WALK then
                starts[route.from] = walk
            end
        end
    end
    -- Cheapest way to every place, by rides (Bellman-Ford over at most MAX_LEGS rides; the graph is small)
    -- Visited in a fixed order, so equal ways always give the same answer
    local function sortedKeys(map)
        local keys = {}
        for key in pairs(map) do
            keys[#keys + 1] = key
        end
        table.sort(keys)
        return keys
    end
    local best = {}
    for key, walk in pairs(starts) do
        best[key] = { cost = walk, legs = {}, start = key }
    end
    for _ = 1, MAX_LEGS do
        local updates = {}
        for _, at in ipairs(sortedKeys(best)) do
            local found = best[at]
            if #found.legs < MAX_LEGS then
                for _, route in ipairs(routeList) do
                    if route.from == at then
                        for _, dest in ipairs(route.to) do
                            local cost = found.cost + LEG_COST
                                + LEG_DISTANCE_COST * (placesByKey[dest] and dist(placesByKey[at], placesByKey[dest]) or 0)
                            local current = updates[dest] or best[dest]
                            if placesByKey[dest] and (not current or cost < current.cost - 0.01) then
                                local legs = {}
                                for i, leg in ipairs(found.legs) do
                                    legs[i] = leg
                                end
                                legs[#legs + 1] = { mode = route.mode, by = route.by, from = at, to = dest }
                                updates[dest] = { cost = cost, legs = legs, start = found.start }
                            end
                        end
                    end
                end
            end
        end
        for key, found in pairs(updates) do
            best[key] = found
        end
    end
    -- The best place to get off: the ride's cost plus the walk from there
    local bestFound, bestCost = nil, dist(from, target)
    for _, key in ipairs(sortedKeys(best)) do
        local found = best[key]
        if #found.legs > 0 then
            local cost = found.cost + dist(placesByKey[key], target)
            if cost < bestCost - 0.5 then
                bestFound, bestCost = found, cost
            end
        end
    end
    if not bestFound then
        return nil
    end
    local stop = placesByKey[bestFound.legs[#bestFound.legs].to]
    return {
        first = bestFound.start ~= originKey and placesByKey[bestFound.start] or nil,
        legs = bestFound.legs,
        stop = stop,
        walk = dist(stop, target),
    }
end

local MODE_TEXT = {
    ['silt strider'] = 'the silt strider',
    boat = 'a boat',
    ['guild guide'] = "the Mages Guild's guide",
    gondola = 'a gondola',
}

local function legText(leg)
    local mode = MODE_TEXT[leg.mode] or leg.mode
    return string.format('%s from %s to %s', mode, placesByKey[leg.from].name, placesByKey[leg.to].name)
end

-- The routes leaving `originKey` right here, from the loaded routes plus `live` ones
local function servicesHere(originKey, routeList)
    local byMode, order = {}, {}
    for _, route in ipairs(routeList) do
        if route.from == originKey then
            if not byMode[route.mode] then
                byMode[route.mode] = {}
                order[#order + 1] = route.mode
            end
            for _, dest in ipairs(route.to) do
                if placesByKey[dest] and not byMode[route.mode][dest] then
                    byMode[route.mode][dest] = true
                    byMode[route.mode][#byMode[route.mode] + 1] = placesByKey[dest].name
                end
            end
        end
    end
    local parts = {}
    for _, mode in ipairs(order) do
        local list = byMode[mode]
        if #list > 0 then
            parts[#parts + 1] = (MODE_TEXT[mode] or mode) .. ' goes to ' .. table.concat(list, ', ')
        end
    end
    return parts
end

-- One place's line: where it lies and how to get there
function M.describe(from, originKey, target, routeList)
    local dx, dy = target.x - from.x, target.y - from.y
    local cells = math.sqrt(dx * dx + dy * dy)
    local line = '- ' .. target.name .. ': '
    if cells < 0.75 then
        line = line .. 'right here.'
    else
        line = line .. 'lies to the ' .. M.compass(dx, dy) .. ', ' .. M.distanceWords(cells)
            .. ' as the crow flies.'
    end
    local plan = M.plan(from, originKey, target, routeList)
    if plan then
        local steps = {}
        if plan.first then
            steps[#steps + 1] = 'walk ' .. M.compass(plan.first.x - from.x, plan.first.y - from.y) .. ' to '
                .. plan.first.name .. ' (' .. M.distanceWords(dist(from, plan.first)) .. ')'
        end
        for _, leg in ipairs(plan.legs) do
            steps[#steps + 1] = 'take ' .. legText(leg)
        end
        if plan.walk >= 0.75 then
            steps[#steps + 1] = 'walk ' .. M.compass(target.x - plan.stop.x, target.y - plan.stop.y) .. ' ('
                .. M.distanceWords(plan.walk) .. ')'
        end
        line = line .. ' The quickest way: ' .. table.concat(steps, ', then ') .. '.'
    elseif cells >= 2.5 then
        line = line .. ' No travel service goes closer; it is reached on foot.'
    end
    return line
end

-- Who offers travel in the loaded cells, from their records: routes from `originKey`
local function liveRoutes(originKey, actors, types)
    local list = {}
    for _, actor in ipairs(actors or {}) do
        local ok, record = pcall(function()
            if not (actor:isValid() and (types.NPC.objectIsInstance(actor) or types.Creature.objectIsInstance(actor)))
                or types.Actor.isDead(actor) then
                return nil
            end
            local recordOf = types.NPC.objectIsInstance(actor) and types.NPC.record or types.Creature.record
            return recordOf(actor)
        end)
        local dests = ok and record and record.travelDestinations
        if dests and #dests > 0 then
            local to = {}
            for _, dest in ipairs(dests) do
                local name
                local okCell, cellId = pcall(function() return dest.cellId end)
                -- Interior destinations carry the cell's name; exterior ones only a position
                if okCell and type(cellId) == 'string' and not cellId:find('^#') and not cellId:find(':') then
                    name = cellId
                end
                if not name and dest.position then
                    local at = M.nearest(dest.position.x / CELL, dest.position.y / CELL, 3.5)
                    name = at and at.name
                end
                if name then
                    to[#to + 1] = name
                end
            end
            local className = ''
            if types.NPC.objectIsInstance(actor) then
                local okClass, class = pcall(types.NPC.classes.record, record.class)
                className = okClass and class and class.name:lower() or ''
            end
            local mode = ({ caravaner = 'silt strider', shipmaster = 'boat', ['guild guide'] = 'guild guide',
                gondolier = 'gondola' })[className] or 'boat'
            M.addRoute(list, originKey, mode, record.name, to)
        end
    end
    return list
end

-- The nearest place to (x, y) in cells, within `radius` cells
function M.nearest(x, y, radius)
    local best, bestDistance = nil, radius or math.huge
    for _, place in ipairs(places or {}) do
        local d = dist(place, { x = x, y = y })
        if d < bestDistance then
            best, bestDistance = place, d
        end
    end
    return best
end

-- Where the NPC is on the map: { x, y } in cells and the settlement key, or nil when it can't be told (an
-- interior of no known town with no door out in the loaded cells)
function M.origin(npc, doors, types)
    local cell = npc.cell
    if not cell then
        return nil
    end
    if cell.isExterior then
        local x, y = npc.position.x / CELL, npc.position.y / CELL
        local place = M.place(cell.name)
        if not place then
            -- Unnamed wilderness: the nearest place close by, if any
            local near = M.nearest(x, y, 1.5)
            return { x = x, y = y, key = near and near.key }
        end
        return { x = x, y = y, key = place.key }
    end
    local place = M.place(cell.name)
    if place then
        return { x = place.x, y = place.y, key = place.key }
    end
    for _, door in ipairs(doors or {}) do
        local ok, out = pcall(function()
            if door:isValid() and types.Door.isTeleport(door) and types.Door.destCell(door).isExterior then
                return types.Door.destPosition(door)
            end
        end)
        if ok and out then
            local x, y = out.x / CELL, out.y / CELL
            local near = M.nearest(x, y, 1.5)
            return { x = x, y = y, key = near and near.key }
        end
    end
    return nil
end

-- Words that ask for a far place: the way, how far, or travel
local askPatterns = {
    '%f[%a]where%f[%A]', '%f[%a]how do i get%f[%A]', '%f[%a]how can i get%f[%A]', '%f[%a]how to get%f[%A]',
    '%f[%a]how would i get%f[%A]', '%f[%a]way to%f[%A]', '%f[%a]find%f[%A]', '%f[%a]direction', '%f[%a]how far%f[%A]',
    '%f[%a]far%f[%A]', '%f[%a]distance%f[%A]', '%f[%a]travel', '%f[%a]get to%f[%A]', '%f[%a]go to%f[%A]',
    '%f[%a]going to%f[%A]', '%f[%a]reach%f[%A]', '%f[%a]road%f[%A]', '%f[%a]route%f[%A]', '%f[%a]journey',
    '%f[%a]head to%f[%A]', '%f[%a]lead me%f[%A]', '%f[%a]take me%f[%A]', '%f[%a]strider%f[%A]', '%f[%a]boat%f[%A]',
    '%f[%a]ship%f[%A]', '%f[%a]how long%f[%A]',
}

function M.asksWay(line)
    local lower = (line or ''):lower()
    for _, pattern in ipairs(askPatterns) do
        if lower:find(pattern) then
            return true
        end
    end
    return false
end

-- @param origin from M.origin
-- @param line the player's line
-- @param extraRoutes routes read from the travel NPCs nearby
-- @return the "[Travel]" note, or nil
-- @param previous the player's line before, for follow-ups that don't name the place ("how long will it take?")
function M.note(origin, line, extraRoutes, previous)
    if not origin or not places or not M.asksWay(line) then
        return nil
    end
    local targets = M.named(line, origin.key)
    if #targets == 0 and previous then
        targets = M.named(previous, origin.key)
    end
    if #targets == 0 then
        return nil
    end
    if not routes then
        M.loadRoutes()
    end
    local routeList = {}
    for _, route in ipairs(extraRoutes or {}) do
        routeList[#routeList + 1] = route
    end
    -- The travel NPCs in the loaded cells replace the file's routes from here, so a dead or modded caravaner counts
    local live = {}
    for _, route in ipairs(extraRoutes or {}) do
        live[route.from .. '|' .. route.mode] = true
    end
    for _, route in ipairs(routes) do
        if not live[route.from .. '|' .. route.mode] then
            routeList[#routeList + 1] = route
        end
    end
    local here = origin.key and placesByKey[origin.key]
    local lines = { '[Travel]', 'Where the places the stranger asks about lie, from '
        .. (here and here.name or 'here') .. ':' }
    for _, target in ipairs(targets) do
        lines[#lines + 1] = M.describe(origin, origin.key, target, routeList)
    end
    if origin.key then
        local services = servicesHere(origin.key, routeList)
        if #services > 0 then
            lines[#lines + 1] = 'From ' .. here.name .. ': ' .. table.concat(services, '; ') .. '.'
        end
    end
    lines[#lines + 1] = 'Use only these directions and travel services; do not invent roads, landmarks or other '
        .. 'ways to travel.'
    return table.concat(lines, '\n')
end

-- @return the note for the NPC and the player's line, reading the NPCs and doors in the loaded cells
function M.build(npc, line, nearby, types, previous)
    if not places or not M.asksWay(line) then
        return nil
    end
    local origin = M.origin(npc, nearby.doors, types)
    if not origin then
        return nil
    end
    local extra = origin.key and liveRoutes(origin.key, nearby.actors, types) or {}
    return M.note(origin, line, extra, previous)
end

return M
