local UI = nil

local houseMapData = nil
local houseMapKey = nil
local houseCatalog = nil
local houseCatalogVersion = nil
local nativeHouseCatalogVersion = nil
local housePositions = nil
local nativeHouseCatalog = nil
local loadNativeHouseCatalog
local defaultHouseCities
local refreshBidAvailability

local pendingHouseActions = {}

-- House assets are optional: a missing or unreadable file falls back instead of raising.
local function readOptionalFile(path)
    if not g_resources.fileExists(path) then return nil end
    local ok, data = pcall(g_resources.readFileContents, path)
    return ok and data or nil
end

local function houseText(_, fallback)
    return fallback
end

local function setupHouseRose()
    local rose = UI.LateralBase.HouseNavigation.rose
    rose.onClick = function(widget, pos)
        local origin = widget:getPosition()
        pos = pos or g_window.getMousePosition()
        local x, y = pos.x - origin.x, pos.y - origin.y
        local dx = x < 14 and -1 or (x > 29 and 1 or 0)
        local dy = y < 14 and -1 or (y > 29 and 1 or 0)
        local preview = UI.LateralBase.MapViewbase.houseImage
        if dx == 0 and dy == 0 then
            preview:centerPreview()
            Cyclopedia.updateHousePreviewNavigation()
        else
            preview:panPreviewPixels(dx, dy)
        end
    end
end

-- House dates in the native client use 10:00 Europe/Berlin. Keep the
-- conversion independent of the computer's local timezone.
local HOUSE_MAX_BID = 10000000000 -- TibiaStyle.houseMaxBid in the native QML

local function setHouseNotice(label, id, fallback)
    local text = houseText(id, fallback)
    label:setText((text:gsub("<br%s*/?>", "")))
end

local function houseDaysInMonth(year, month)
    local leap = year % 4 == 0 and (year % 100 ~= 0 or year % 400 == 0)
    return ({ 31, leap and 29 or 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31 })[month]
end

local function houseUtcTime(year, month, day, hour)
    if not year or not month or not day or year < 1970 or year > 2106 or
        year % 1 ~= 0 or month % 1 ~= 0 or day % 1 ~= 0 or
        month < 1 or month > 12 or day < 1 or day > houseDaysInMonth(year, month) then
        return nil
    end
    local days = 0
    for y = 1970, year - 1 do
        days = days + (houseDaysInMonth(y, 2) == 29 and 366 or 365)
    end
    for m = 1, month - 1 do days = days + houseDaysInMonth(year, m) end
    return (days + day - 1) * 86400 + (hour or 0) * 3600
end

local function houseBerlinOffset(timestamp)
    local utc = os.date("!*t", timestamp)
    if not utc then return 3600, "CET" end
    local function lastSundayAtOne(month)
        local last = houseDaysInMonth(utc.year, month)
        local midnight = houseUtcTime(utc.year, month, last, 0)
        local weekday = (math.floor(midnight / 86400) + 4) % 7
        return midnight - weekday * 86400 + 3600
    end
    -- EU summer time has ended on the last Sunday of October since 1996.
    local start = lastSundayAtOne(3)
    local finish = lastSundayAtOne(utc.year >= 1996 and 10 or 9)
    if utc.year >= 1981 and timestamp >= start and timestamp < finish then
        return 7200, "CEST"
    end
    return 3600, "CET"
end

local function formatHouseTime(format, timestamp, includeZone)
    timestamp = timestamp or os.time()
    local offset, zone = houseBerlinOffset(timestamp)
    local date = os.date("!" .. format, timestamp + offset)
    if includeZone and date then return date .. " " .. zone end
    return date
end

local function houseActionTimestamp(year, month, day)
    local localClock = houseUtcTime(year, month, day, 10)
    if not localClock then return nil end
    -- 10:00 is outside the daylight-saving transition hour.
    local offset = houseBerlinOffset(localClock - 3600)
    local timestamp = localClock - offset
    if timestamp < 0 or timestamp > 4294967295 then return nil end
    return timestamp
end

local function requestHouseList(townName)
    if not g_game.isOnline() then
        return
    end
    g_game.sendCyclopediaHouseAuction(0, 0, 0, 0, townName or "")
end

-- House actions may be ignored by servers with auctions disabled. Keep each
-- request pending until its response arrives, and never retry a financial action.
local function houseActionKey(action, houseId)
    return tostring(action) .. ":" .. tostring(houseId)
end

local function finishHouseAction(action, houseId)
    local key = houseActionKey(action, houseId)
    local pending = pendingHouseActions[key]
    if pending then
        pendingHouseActions[key] = nil
        if pending.event then removeEvent(pending.event) end
    end
end

local function sendHouseAction(action, houseId, timestamp, value, name)
    -- isOnline stays true while dead, when the sender drops the request without sending it.
    if not g_game.isOnline() or g_game.isDead() then return false end
    local key = houseActionKey(action, houseId)
    if pendingHouseActions[key] then return false end
    local pending = {}
    pendingHouseActions[key] = pending
    pending.event = scheduleEvent(function()
        if pendingHouseActions[key] ~= pending then return end
        pendingHouseActions[key] = nil
        if not UI or UI:isDestroyed() or not g_game.isOnline() then return end
        local box
        local function closeBox()
            if box then box:destroy() end
        end
        box = displayGeneralBox(tr("Summary"),
            tr("The server did not confirm the house action. Check the house status before trying again."),
            { { text = tr("Ok"), callback = closeBox }, anchor = AnchorHorizontalCenter }, closeBox, closeBox)
    end, 15000)
    g_game.sendCyclopediaHouseAuction(action, houseId, timestamp, value, name)
    return true
end


local function getHouseTownList()
    local names, seen = {}, {}
    for _, house in pairs(loadNativeHouseCatalog()) do
        if type(house.town) == "string" and house.town ~= "" and not seen[house.town] then
            seen[house.town] = true
            names[#names + 1] = house.town
        end
    end
    if #names == 0 then return nil end
    table.sort(names)
    local towns = { [0] = { Title = "Own Houses" } }
    for index, name in ipairs(names) do towns[index] = { Title = name } end
    return towns
end

local function getHouseDefinition(houseId)
    local catalog = loadNativeHouseCatalog()
    return catalog[houseId] or (type(HOUSE) == "table" and HOUSE[houseId]) or nil
end

local function readProtoVarint(data, position)
    local value, multiplier = 0, 1
    for index = 1, 10 do
        local byte = data:byte(position)
        if not byte or (index == 10 and byte > 1) then return nil, position end
        position = position + 1
        value = value + (byte % 128) * multiplier
        if byte < 128 then return value, position end
        multiplier = multiplier * 128
    end
    return nil, position
end

local function nextProtoField(data, position)
    if position > #data then
        return nil, position
    end

    local key
    key, position = readProtoVarint(data, position)
    if not key then
        return nil, #data + 1
    end

    local field, wire = math.floor(key / 8), key % 8
    if field == 0 or field > 0x1fffffff then
        return nil, #data + 1
    end
    if wire == 0 then
        local value
        value, position = readProtoVarint(data, position)
        if value == nil then return nil, #data + 1 end
        return field, wire, value, position
    elseif wire == 2 then
        local length
        length, position = readProtoVarint(data, position)
        if not length or length < 0 or position + length - 1 > #data then
            return nil, #data + 1
        end
        local value = data:sub(position, position + length - 1)
        return field, wire, value, position + length
    elseif wire == 1 or wire == 5 then
        local length = wire == 1 and 8 or 4
        if position + length - 1 > #data then return nil, #data + 1 end
        return field, wire, nil, position + length
    end

    return nil, #data + 1
end

local function isValidProto(data)
    local position = 1
    while position <= #data do
        local field, _, _, nextPosition = nextProtoField(data, position)
        if not field or nextPosition <= position then return false end
        position = nextPosition
    end
    return true
end

local function findProtoValue(data, wantedField)
    local position = 1
    while position <= #data do
        local field, wire, value, nextPosition = nextProtoField(data, position)
        if not field or nextPosition <= position then
            break
        end
        if field == wantedField and wire == 2 then
            return value
        end
        position = nextPosition
    end
end

local function findProtoInteger(data, wantedField)
    local position = 1
    while position <= #data do
        local field, wire, value, nextPosition = nextProtoField(data, position)
        if not field or nextPosition <= position then
            break
        end
        if field == wantedField and wire == 0 then
            return value
        end
        position = nextPosition
    end
end

local function parseHouseTile(tileData)
    if not isValidProto(tileData) then return nil end
    local itemIds, subTypes, subTypeKinds = {}, {}, {}
    local position = 1
    while position <= #tileData do
        local field, wire, itemData, nextPosition = nextProtoField(tileData, position)
        if not field or nextPosition <= position then
            return nil
        end
        if field == 1 and wire == 2 then
            if not isValidProto(itemData) then return nil end
            local itemId = findProtoInteger(itemData, 1)
            if itemId and itemId > 0 and itemId <= 65535 then
                local subtypeData = findProtoValue(itemData, 101)
                local subtypeKind = 101
                if not subtypeData then
                    subtypeData = findProtoValue(itemData, 102)
                    subtypeKind = 102
                end
                if subtypeData and not isValidProto(subtypeData) then return nil end
                local subtype = subtypeData and findProtoInteger(subtypeData, 2) or -1
                if subtype < 0 or subtype > 255 then subtype = -1 end
                itemIds[#itemIds + 1] = itemId
                subTypes[#subTypes + 1] = subtype
                subTypeKinds[#subTypeKinds + 1] = subtypeData and subtypeKind or 0
            end
        end
        position = nextPosition
    end
    return { ids = itemIds, subTypes = subTypes, subTypeKinds = subTypeKinds }
end

local function parseHouseArea(areaData)
    if not isValidProto(areaData) then return nil end
    local worldPosition = findProtoValue(areaData, 1)
    local dimensions = findProtoValue(areaData, 2)
    local structure = findProtoValue(areaData, 3)
    if not worldPosition or not dimensions or not structure or
        not isValidProto(worldPosition) or not isValidProto(dimensions) or not isValidProto(structure) then
        return nil
    end

    local worldX = findProtoInteger(worldPosition, 1)
    local worldY = findProtoInteger(worldPosition, 2)
    local worldZ = findProtoInteger(worldPosition, 3)

    local width = findProtoInteger(dimensions, 1)
    local height = findProtoInteger(dimensions, 2)
    local floors = findProtoInteger(dimensions, 3) or 1
    if not worldX or not worldY or not worldZ or worldX > 65535 or worldY > 65535 or worldZ > 15 or
        not width or not height or width < 1 or height < 1 or floors < 1 or
        width > 65535 or height > 65535 or floors > 16 or
        worldX + width > 65536 or worldY + height > 65536 or worldZ + floors > 16 or
        width * height * floors > 2147483647 then
        return nil
    end

    local tileSequence = findProtoValue(structure, 2)
    if not tileSequence then
        return nil
    end

    local tiles = {}
    local position, index = 1, 0
    local floorTileCount = width * height
    local totalTileCount = floorTileCount * floors
    while position <= #tileSequence do
        local field, wire, tileData, nextPosition = nextProtoField(tileSequence, position)
        if not field or nextPosition <= position then
            return nil
        end
        if field == 3 and wire == 2 then
            if index >= totalTileCount then return nil end
            -- The native materializer uses the current index for this field,
            -- then advances by the field's trailing empty-cell count plus one.
            local skippedTiles = findProtoInteger(tileData, 2) or 0
            if skippedTiles >= totalTileCount - index then return nil end
            local tile = parseHouseTile(tileData)
            if not tile then return nil end
            tiles[index] = tile
            index = index + skippedTiles + 1
        end
        position = nextPosition
    end

    -- A truncated sequence must not be displayed as a valid partial house.
    if index ~= totalTileCount then return nil end
    return { width = width, height = height, floors = floors, x = worldX, y = worldY, z = worldZ, tiles = tiles }
end

local function indexHouseMap(data)
    if not data or #data == 0 then return nil end
    local entries, position, count = {}, 1, 0
    while position <= #data do
        local field, wire, entry, nextPosition = nextProtoField(data, position)
        if not field or nextPosition <= position then return nil end
        if field == 1 then
            if wire ~= 2 or not isValidProto(entry) then return nil end
            local id = findProtoInteger(entry, 1)
            local area = findProtoValue(entry, 2)
            if not id or id < 1 or id > 0xffffffff or entries[id] or not area or #area == 0 then
                return nil
            end
            entries[id] = entry
            count = count + 1
        end
        position = nextPosition
    end
    return count > 0 and entries or nil
end

local function loadHouseMapData()
    local key = tostring(g_game.getClientVersion())
    if houseMapData and houseMapKey == key then return houseMapData end
    houseMapData, houseMapKey = nil, key
    local directory = string.format("/data/things/%d", g_game.getClientVersion())
    local function tryPath(path)
        local entries = indexHouseMap(readOptionalFile(path))
        if entries then
            houseMapData = { entries = entries }
            return true
        end
        return false
    end
    -- Publish only a complete index. If the preferred asset is damaged,
    -- continue to the version catalog and then the packaged files.
    local bases = { directory }
    for _, base in ipairs(bases) do
        local catalog = readOptionalFile(base .. "/catalog-content.json")
        local ok, entries = pcall(function() return json.decode(catalog or "") end)
        if ok and type(entries) == "table" then
            for _, entry in ipairs(entries) do
                if type(entry) == "table" and entry.type == "staticmapdata" and
                    type(entry.file) == "string" and entry.file:match("^staticmapdata[%w%-_]*%.dat$") and
                    tryPath(base .. "/" .. entry.file) then
                    return houseMapData
                end
            end
        end
    end
    local paths = g_resources.listDirectoryFiles(directory, true, false, false)
    table.sort(paths)
    for _, path in ipairs(paths) do
        if path:match("staticmapdata%-.*%.dat$") and tryPath(path) then return houseMapData end
    end
    houseMapData = {}
    return houseMapData
end

-- Decode the same staticdata records that supply the camera positions.
-- Both consumers share one index keyed by the native house ID.
loadNativeHouseCatalog = function()
    local version = g_game.getClientVersion()
    if nativeHouseCatalog and nativeHouseCatalogVersion == version then return nativeHouseCatalog end
    nativeHouseCatalog, housePositions, nativeHouseCatalogVersion = {}, {}, version
    local versionDirectory = string.format("/data/things/%d", version)
    local directories = { versionDirectory }
    for _, directory in ipairs(directories) do
        local catalog = readOptionalFile(directory .. "/catalog-content.json")
        local ok, entries = pcall(function() return json.decode(catalog or "") end)
        if ok and type(entries) == "table" then
            for _, entry in ipairs(entries) do
                if type(entry) == "table" and entry.type == "staticdata" and type(entry.file) == "string" and
                    entry.file:match("^staticdata[%w%-_]*%.dat$") then
                    local data = readOptionalFile(directory .. "/" .. entry.file)
                    if data and #data > 0 then
                        local candidate, positions = {}, {}
                        local position, valid = 1, true
                        while position <= #data do
                            local field, wire, record, nextPosition = nextProtoField(data, position)
                            if not field or field == 0 or nextPosition <= position or nextPosition > #data + 1 or
                                (wire == 0 and record == nil) then
                                valid = false
                                break
                            end
                            if field == 3 and wire == 2 then
                                local id = findProtoInteger(record, 1)
                                if not isValidProto(record) or not id or candidate[id] then
                                    valid = false
                                    break
                                end
                                if id then
                                    local coordinate = findProtoValue(record, 6)
                                    candidate[id] = {
                                        houseId = id, id = id,
                                        name = findProtoValue(record, 2) or "",
                                        description = findProtoValue(record, 3) or "",
                                        rent = findProtoInteger(record, 4) or 0,
                                        beds = findProtoInteger(record, 5) or 0,
                                        sqm = findProtoInteger(record, 7) or 0,
                                        gh = (findProtoInteger(record, 8) or 0) ~= 0,
                                        town = findProtoValue(record, 9) or "",
                                        shop = (findProtoInteger(record, 10) or 0) ~= 0
                                    }
                                    if coordinate and isValidProto(coordinate) then
                                        local x = findProtoInteger(coordinate, 1)
                                        local y = findProtoInteger(coordinate, 2)
                                        local z = findProtoInteger(coordinate, 3) or 0
                                        if x and y then positions[id] = { x = x, y = y, z = z } end
                                    end
                                end
                            end
                            position = nextPosition
                        end
                        -- Never publish a partially decoded catalog. A corrupt
                        -- asset can fall back to the version catalog or JSON.
                        if valid and next(candidate) then
                            nativeHouseCatalog, housePositions = candidate, positions
                            return nativeHouseCatalog
                        end
                    end
                end
            end
        end
    end
    return nativeHouseCatalog
end

local function getHousePositions()
    loadNativeHouseCatalog()
    return housePositions
end

local function renderHousePreview(houseId)
    local preview = UI.LateralBase.MapViewbase.houseImage
    if not preview or type(preview.clearPreview) ~= "function" or
        type(preview.setPreviewSize) ~= "function" or type(preview.setPreviewMapPosition) ~= "function" or
        type(preview.setPreviewCameraPosition) ~= "function" or type(preview.addPreviewTile) ~= "function" then
        return false
    end

    local cache = loadHouseMapData()
    local entry = cache.entries and cache.entries[houseId]
    local areaData = entry and findProtoValue(entry, 2)
    local area = areaData and parseHouseArea(areaData)
    if not area or not area.x or not area.y or not area.z then
        preview:clearPreview()
        return false
    end

    preview:setPreviewSize(area.width, area.height, area.floors)
    preview:setPreviewMapPosition(area.x, area.y, area.z)
    local camera = getHousePositions()[houseId]
    if camera then preview:setPreviewCameraPosition(camera.x, camera.y, camera.z) end
    if area.z <= 7 then
        g_satelliteMap.loadFloors(string.format("/data/things/%d", g_game.getClientVersion()), 0, 7)
    end

    local floorTileCount = area.width * area.height
    local drawn = false
    for index, tile in pairs(area.tiles) do
        local floorIndex = math.floor(index / floorTileCount)
        local floor = area.z + floorIndex
        if preview:addPreviewTile(index, tile.ids, tile.subTypes, tile.subTypeKinds, floor) then drawn = true end
    end
    if not drawn then
        preview:clearPreview()
        return false
    end
    preview:fitPreview()
    return true
end

local function updateHouseNavigation()
    if not UI then return end
    local preview = UI.LateralBase.MapViewbase.houseImage
    local floor = preview:getPreviewFloor()
    if floor > 7 then
        g_satelliteMap.loadFloors(string.format("/data/things/%d", g_game.getClientVersion()), floor, floor)
    end
    local indicator = UI.LateralBase.HouseNavigation.floor
    indicator:setImageClip(string.format("%d 0 14 67", floor * 14))
    indicator.mark:setMarginTop((floor + 1) * 4 - 3)
end

-- Use the same world anchor as the preview when opening the map.
local function getHouseMapPosition(houseId)
    return getHousePositions()[houseId]
end

-- Character data must not leak into the next session's first render
function Cyclopedia.resetHouseSession()
    Cyclopedia.House.Data = {}
    Cyclopedia.House.lastSelectedHouse = nil
    Cyclopedia.House.lastSelectedId = nil
    Cyclopedia.House.bankBalanceKnown = false
    for key, pending in pairs(pendingHouseActions) do
        if pending.event then removeEvent(pending.event) end
        pendingHouseActions[key] = nil
    end
end

function Cyclopedia.showHouseOnMap()
    local selected = Cyclopedia.House.lastSelectedHouse
    if not selected or not selected.data then return end
    local position = getHouseMapPosition(selected.data.id)
    if position and Cyclopedia.openTab("map") then
        Cyclopedia.centerMapOnHouse(position)
    end
end

function Cyclopedia.updateHousePreviewNavigation()
    updateHouseNavigation()
end

function Cyclopedia.panHousePreview(x, y)
    if UI then UI.LateralBase.MapViewbase.houseImage:panPreview(x, y) end
end

function Cyclopedia.zoomHousePreview(steps)
    if UI then UI.LateralBase.MapViewbase.houseImage:changePreviewZoom(steps) end
end

function Cyclopedia.changeHouseFloor(delta)
    if not UI then return end
    local preview = UI.LateralBase.MapViewbase.houseImage
    preview:setPreviewFloor(preview:getPreviewFloor() + delta)
    updateHouseNavigation()
end

local function setupHouseLayerInput()
    local input = UI.LateralBase.HouseNavigation.floor.layerInput
    local function floorAt(pos)
        return math.max(0, math.min(15, math.floor((pos.y - input:getY() - 3) / 4)))
    end
    local function selectFloor(floor)
        local preview = UI.LateralBase.MapViewbase.houseImage
        preview:setPreviewFloor(floor)
        updateHouseNavigation()
    end
    input.onMousePress = function(widget, pos, button)
        if button ~= MouseLeftButton then return false end
        widget.layerPressY = pos.y
        widget.layerDragging = false
        widget:grabMouse()
        return true
    end
    input.onMouseMove = function(widget, pos)
        if not widget.layerPressY then return false end
        if math.abs(pos.y - widget.layerPressY) > 3 then widget.layerDragging = true end
        if widget.layerDragging then selectFloor(floorAt(pos)) end
        return true
    end
    input.onMouseRelease = function(widget, pos, button)
        if button ~= MouseLeftButton or not widget.layerPressY then return false end
        if not widget.layerDragging then
            local current = UI.LateralBase.MapViewbase.houseImage:getPreviewFloor()
            local target = floorAt(pos)
            if target ~= current then selectFloor(current + (target < current and -1 or 1)) end
        end
        widget.layerPressY = nil
        widget.layerDragging = false
        widget:ungrabMouse()
        return true
    end
    input.onMouseWheel = function(_, _, direction)
        if direction == MouseWheelUp then Cyclopedia.changeHouseFloor(-1)
        elseif direction == MouseWheelDown then Cyclopedia.changeHouseFloor(1)
        else return false end
        return true
    end
end

function Cyclopedia.resetHousePreview()
    if not UI then return end
    UI.LateralBase.MapViewbase.houseImage:centerPreview()
    updateHouseNavigation()
end

function Cyclopedia.clearHousePreview()
    for key, pending in pairs(pendingHouseActions) do
        if pending.event then removeEvent(pending.event) end
        pendingHouseActions[key] = nil
    end
    refreshBidAvailability = nil
    if UI and not UI:isDestroyed() then
        UI.LateralBase.MapViewbase.houseImage:clearPreview()
    end
    UI = nil
    Cyclopedia.House.lastSelectedHouse = nil
end

function Cyclopedia.loadHousesInfo(houseClientId, accountHouseCount, houseClientIds)
    Cyclopedia.House.accountInfo = {
        houseClientId = houseClientId,
        count = accountHouseCount,
        houseIds = houseClientIds
    }
end

-- Match the native list's Up/Down selection without intercepting keys in
-- the bid and transfer forms or in the rest of Cyclopedia.
local function bindHouseListNavigation()
    local list = UI.ListBase.AuctionList
    local function moveSelection(direction)
        if not UI or UI:isDestroyed() or not UI.ListBase:isVisible() or not list:isVisible() then return false end
        local count = list:getChildCount()
        if count == 0 then return false end
        local selected = Cyclopedia.House.lastSelectedHouse
        local index = 0
        for i = 1, count do
            if list:getChildByIndex(i) == selected then index = i; break end
        end
        local nextIndex = index == 0 and (direction > 0 and 1 or count) or math.max(1, math.min(count, index + direction))
        local child = list:getChildByIndex(nextIndex)
        if child and child.data and child ~= selected then
            list:focusChild(child, KeyboardFocusReason)
            list:ensureChildVisible(child)
            Cyclopedia.selectHouse(child)
        end
        return true
    end
    g_keyboard.bindKeyPress('Up', function() return moveSelection(-1) end, UI.ListBase)
    g_keyboard.bindKeyPress('Down', function() return moveSelection(1) end, UI.ListBase)
end

function showHouse()
    UI = g_ui.loadUI("house", contentContainer)
    UI:show()
    setupHouseRose()
    setupHouseLayerInput()
    bindHouseListNavigation()

    controllerCyclopedia.ui.CharmsBase:setVisible(false)
    controllerCyclopedia.ui.GoldBase:setVisible(true)
    controllerCyclopedia.ui.BestiaryTrackerButton:setVisible(false)
    if g_game.getClientVersion() >= 1410 then
        controllerCyclopedia.ui.CharmsBase1410:setVisible(false)
    end
    -- Cyclopedia.House.Data = json_data

    Cyclopedia.House.suppressTownRequest = true
    Cyclopedia.House.lastSelectedHouse = nil
    for i = 1, #Cyclopedia.StateList do
        UI.TopBase.StatesOption:addOption(Cyclopedia.StateList[i].Title, i)
        UI.TopBase.StatesOption.onOptionChange = Cyclopedia.houseChangeState
    end

    Cyclopedia.CityList = getHouseTownList() or defaultHouseCities
    for i = 0, #Cyclopedia.CityList do
        UI.TopBase.CityOption:addOption(Cyclopedia.CityList[i].Title, i)
        UI.TopBase.CityOption.onOptionChange = Cyclopedia.selectTown
    end

    for i = 1, #Cyclopedia.SortList do
        UI.TopBase.SortOption:addOption(Cyclopedia.SortList[i].Title, i)
        UI.TopBase.SortOption.onOptionChange = Cyclopedia.houseSort
    end

    Cyclopedia.houseFilter(UI.TopBase.HousesCheck)

    UI.bidArea:setVisible(false)
    UI.ListBase:setVisible(true)
    Cyclopedia.selectTown({
        data = 0
    })
    UI.TopBase.StatesOption:setOption("All States", true)
    UI.TopBase.CityOption:setOption("Own Houses", true)
    UI.TopBase.SortOption:setOption("Sort by name", true)
    Cyclopedia.House.suppressTownRequest = false
    Cyclopedia.House.lastTown = ""
    requestHouseList(Cyclopedia.House.lastTown)
end

Cyclopedia.House = {}
Cyclopedia.StateList = {
    { Title = "All States" },
    { Title = "Auctioned" },
    { Title = "Rented" }
}

defaultHouseCities = {
    [0] = { Title = "Own Houses" },
    { Title = "Ab'Dendriel" },
    { Title = "Ankrahmun" },
    { Title = "Carlin" },
    { Title = "Candia" },
    { Title = "Darashia" },
    { Title = "Edron" },
    { Title = "Farmine" },
    { Title = "Gray Beach" },
    { Title = "Issavi" },
    { Title = "Kazordoon" },
    { Title = "Liberty Bay" },
    { Title = "Moonfall" },
    { Title = "Port Hope" },
    { Title = "Rathleton" },
    { Title = "Silvertides" },
    { Title = "Svargrond" },
    { Title = "Thais" },
    { Title = "Venore" },
    { Title = "Yalahar" }
}

Cyclopedia.CityList = defaultHouseCities

Cyclopedia.SortList = {
    { Title = "Sort by name" },
    { Title = "Sort by size" },
    { Title = "Sort by rent" },
    { Title = "Sort by bid" },
    { Title = "Sort by auction end" }
}

local function resetButtons()
    if UI.LateralBase:getChildById("bidButton") then
        UI.LateralBase:getChildById("bidButton"):destroy()
    end

    if UI.LateralBase:getChildById("transferButton") then
        UI.LateralBase:getChildById("transferButton"):destroy()
    end

    if UI.LateralBase:getChildById("moveOutButton") then
        UI.LateralBase:getChildById("moveOutButton"):destroy()
    end

    local cancelMoveOut = UI.LateralBase:getChildById("cancelMoveOut")
    if cancelMoveOut then cancelMoveOut:destroy() end

    if UI.LateralBase:getChildById("cancelTransfer") then
        UI.LateralBase:getChildById("cancelTransfer"):destroy()
    end

    if UI.LateralBase:getChildById("acceptTransfer") then
        UI.LateralBase:getChildById("acceptTransfer"):destroy()
    end

    if UI.LateralBase:getChildById("rejectTransfer") then
        UI.LateralBase:getChildById("rejectTransfer"):destroy()
    end
end

local function resetSelectedInfo()
    UI.LateralBase.HouseNavigation:setVisible(false)
    UI.LateralBase.yourLimitBidGold:setVisible(false)
    UI.LateralBase.yourLimitBid:setVisible(false)
    UI.LateralBase.yourLimitLabel:setVisible(false)
    UI.LateralBase.highestBid:setVisible(false)
    UI.LateralBase.highestBidGold:setVisible(false)
    UI.LateralBase.subAuctionLabel:setText(tr("Pending Transfer"))
    UI.LateralBase.subAuctionLabel:setVisible(false)
    UI.LateralBase.subAuctionText:setVisible(false)
    UI.LateralBase.transferLabel:setVisible(false)
    UI.LateralBase.transferValue:setVisible(false)
    UI.LateralBase.transferGold:setVisible(false)
end

local function applyHouseFilters()
    if not UI or UI:isDestroyed() or not Cyclopedia.House.Data then return end
    local guildhalls = UI.TopBase.GuildhallsCheck:isChecked()
    local option = UI.TopBase.StatesOption:getCurrentOption()
    local state = option and option.data or 1
    for _, house in ipairs(Cyclopedia.House.Data) do
        local rented = house.rented or house.inTransfer or house.inMoveOut
        local matchesState = state == 1 or (state == 2 and house.state == 0 and house.isAvailable ~= false) or (state == 3 and rented)
        house.visible = house.gh == guildhalls and matchesState
    end
    Cyclopedia.reloadHouseList()
end

function Cyclopedia.houseChangeState(widget)
    applyHouseFilters()
end

-- Result codes used by the Cyclopedia house actions.
local houseBidErrors = {
    [3] = "Characters in Rookgaard cannot bid on houses.",
    [5] = "A Premium Account is required to bid on this house.",
    [6] = "You do not have permission to bid on this guildhall.",
    [7] = "Your account already has an active house bid.",
    [11] = "Your account already has an active house bid.",
    [17] = "Your bank balance is too low to cover the bid and first month's rent.",
    [21] = "The guild bank balance is too low for this bid.",
    [24] = "The house bid could not be processed."
}
local houseTransferErrors = {
    [2] = "You are not the owner of this house.",
    [4] = "A character with this name does not exist.",
    [7] = "The new owner needs a Premium Account.",
    [16] = "The new owner cannot be in Rookgaard.",
    [19] = "This character already owns the house.",
    [25] = "The new owner's account already has an active house bid.",
    [32] = "The house action could not be processed."
}
local houseAcceptErrors = {
    [2] = "You are not the proposed new owner.",
    [3] = "Your account already has an active house bid.",
    [7] = "This transfer has already been accepted.",
    [8] = "Characters in Rookgaard cannot accept a house transfer.",
    [9] = "A Premium Account is required to accept this transfer.",
    [15] = "Your bank balance is too low for this transfer and the rent.",
    [19] = "The house transfer could not be processed."
}

local function houseActionReason(action, code)
    if action == 1 then return houseBidErrors[code] end
    if action == 6 then return houseAcceptErrors[code] end
    return houseTransferErrors[code]
end

function Cyclopedia.houseMessage(houseId, action, result, hasBidResult)
    finishHouseAction(action, houseId)
    local success = {
        [1] = "Your bid was successful.",
        [2] = "Your move out has been scheduled.",
        [3] = "Your house transfer has been scheduled.",
        [4] = "Your move out has been cancelled.",
        [5] = "Your house transfer has been cancelled.",
        [6] = "You have accepted the house transfer.",
        [7] = "You have rejected the house transfer."
    }
    local message
    if result == 0 then
        message = tr(success[action] or "House action completed.")
    elseif action == 1 and result == 1 and hasBidResult ~= false then
        message = tr("Your bid was below the current highest bid.")
    else
        local reason = houseActionReason(action, result)
        message = reason and tr(reason) or string.format("House action failed (code %d).", result)
    end

    -- A late reply for another house must not discard the form the player is filling in
    local selectedId = Cyclopedia.House.lastSelectedId
    local formIsThisHouse = selectedId == nil or selectedId == houseId
    if UI and not UI:isDestroyed() and not formIsThisHouse then
        if result == 0 or (action == 1 and result == 1 and hasBidResult ~= false) then requestHouseList(Cyclopedia.House.lastTown) end
    elseif UI and not UI:isDestroyed() then
        UI.bidArea:setVisible(false)
        UI.moveOutArea:setVisible(false)
        UI.transferArea:setVisible(false)
        UI.cancelHouseTransferArea:setVisible(false)
        UI.acceptTransferHouse:setVisible(false)
        UI.rejectTransferHouse:setVisible(false)
        UI.ListBase:setVisible(true)
        if result == 0 or (action == 1 and result == 1 and hasBidResult ~= false) then requestHouseList(Cyclopedia.House.lastTown) end
    end

    local box
    local function closeBox()
        if box then box:destroy() end
    end
    box = displayGeneralBox(tr("Summary"), message, {
        { text = tr("Ok"), callback = closeBox },
        anchor = AnchorHorizontalCenter
    }, closeBox, closeBox)
end

function Cyclopedia.rejectTransfer()
    setHouseNotice(UI.rejectTransferHouse.rejectNotice, "houses_action_dialog_reject_transfer_information", "Reject the transfer if you do not want the house transferred to you.")
    UI.ListBase:setVisible(false)
    UI.rejectTransferHouse:setVisible(true)

    local house = Cyclopedia.House.lastSelectedHouse.data
    local time = formatHouseTime("%Y-%m-%d, %H:%M", house.paidUntil, true)
    local transferTime = formatHouseTime("%Y-%m-%d, %H:%M", house.transferTime, true)

    function UI.rejectTransferHouse.cancel.onClick()
        UI.rejectTransferHouse:setVisible(false)
        UI.ListBase:setVisible(true)
    end

    function UI.rejectTransferHouse.transfer:onClick()
        local confirmWindow
        local function yesCallback()
            if confirmWindow then
                confirmWindow:destroy()
                confirmWindow = nil
            end

            sendHouseAction(7, house.id, 0, 0, "")

            UI.TopBase.StatesOption:setOption("All States", true)
            UI.TopBase.SortOption:setOption("Sort by name", true)
        end

        local function noCallback()
            if confirmWindow then
                confirmWindow:destroy()
                confirmWindow = nil
            end
        end

        if not confirmWindow then
            confirmWindow = displayGeneralBox(tr("Confirm House Action"), tr(
                "Do you really want to reject the transfer for the house '%s' offered by %s?\nYou will not get the house. %s will keep the house and can set up a new transfer anytime.",
                house.name, house.owner, house.owner), {
                {
                    text = tr("Yes"),
                    callback = yesCallback
                },
                {
                    text = tr("No"),
                    callback = noCallback
                },
                anchor = AnchorHorizontalCenter
            }, yesCallback, noCallback)

        end
    end

    UI.rejectTransferHouse.name:setText(house.name)
    UI.rejectTransferHouse.size:setText(house.sqm .. " sqm")
    UI.rejectTransferHouse.beds:setText(house.beds)
    UI.rejectTransferHouse.rent:setText((house.rent))
    UI.rejectTransferHouse.paid:setText(time)
    UI.rejectTransferHouse.owner:setText(house.transferName)
    UI.rejectTransferHouse.transferDate:setText(transferTime)
    UI.rejectTransferHouse.transferPrice:setText(comma_value(house.transferValue))
end

function Cyclopedia.acceptTransfer()
    setHouseNotice(UI.acceptTransferHouse.acceptNotice, "houses_action_dialog_accept_transfer_information", "Make sure to have enough gold in your bank account to pay the costs for this house transfer and the next rent.\nRemember to edit the door rights as only the guest list will be reset after the transfer!")
    UI.ListBase:setVisible(false)
    UI.acceptTransferHouse:setVisible(true)

    local house = Cyclopedia.House.lastSelectedHouse.data
    local time = formatHouseTime("%Y-%m-%d, %H:%M", house.paidUntil, true)
    local transferTime = formatHouseTime("%Y-%m-%d, %H:%M", house.transferTime, true)

    function UI.acceptTransferHouse.cancel.onClick()
        UI.acceptTransferHouse:setVisible(false)
        UI.ListBase:setVisible(true)
    end

    function UI.acceptTransferHouse.transfer:onClick()
        local confirmWindow

        local function yesCallback()
            if confirmWindow then
                confirmWindow:destroy()
                confirmWindow = nil
            end

            sendHouseAction(6, house.id, 0, 0, "")

            UI.TopBase.StatesOption:setOption("All States", true)
            UI.TopBase.SortOption:setOption("Sort by name", true)
        end

        local function noCallback()
            if confirmWindow then
                confirmWindow:destroy()
                confirmWindow = nil
            end
        end

        if not confirmWindow then
            confirmWindow = displayGeneralBox(tr("Confirm House Action"), tr(
                "Do you want to accept the house transfer offered by %s for the property '%s'?\nThe transfer is scheduled for %s.\nThe transfer price was set to %s.\n\nMake sure to have enough gold in your bank account to pay the costs for this house transfer and the next rent.\nRemember to edit the door rights as only the guest list will be reset after the transfer!",
                house.owner, house.name, transferTime, comma_value(house.transferValue)), {
                {
                    text = tr("Yes"),
                    callback = yesCallback
                },
                {
                    text = tr("No"),
                    callback = noCallback
                },
                anchor = AnchorHorizontalCenter
            }, yesCallback, noCallback)

        end
    end

    UI.acceptTransferHouse.name:setText(house.name)
    UI.acceptTransferHouse.size:setText(house.sqm .. " sqm")
    UI.acceptTransferHouse.beds:setText(house.beds)
    UI.acceptTransferHouse.rent:setText((house.rent))
    UI.acceptTransferHouse.paid:setText(time)
    UI.acceptTransferHouse.owner:setText(house.transferName)
    UI.acceptTransferHouse.transferDate:setText(transferTime)
    UI.acceptTransferHouse.transferPrice:setText(comma_value(house.transferValue))
end

function Cyclopedia.cancelTransfer()
    UI.ListBase:setVisible(false)
    UI.cancelHouseTransferArea:setVisible(true)

    local house = Cyclopedia.House.lastSelectedHouse.data
    local time = formatHouseTime("%Y-%m-%d, %H:%M", house.paidUntil, true)
    local transferTime = formatHouseTime("%Y-%m-%d, %H:%M", house.transferTime, true)

    function UI.cancelHouseTransferArea.cancel.onClick()
        UI.cancelHouseTransferArea:setVisible(false)
        UI.ListBase:setVisible(true)
    end

    function UI.cancelHouseTransferArea.transfer:onClick()
        local confirmWindow

        local function yesCallback()
            if confirmWindow then
                confirmWindow:destroy()
                confirmWindow = nil
            end

            sendHouseAction(5, house.id, 0, 0, "")

            UI.TopBase.StatesOption:setOption("All States", true)
            UI.TopBase.SortOption:setOption("Sort by name", true)
        end

        local function noCallback()
            if confirmWindow then
                confirmWindow:destroy()
                confirmWindow = nil
            end
        end

        if not confirmWindow then
            confirmWindow = displayGeneralBox(tr("Confirm House Action"),
                tr("Do you really want to keep your house '%s'?\nYou will no longer transfer the house to %s on %s.",
                    house.name, house.transferName, transferTime), {
                    {
                        text = tr("Yes"),
                        callback = yesCallback
                    },
                    {
                        text = tr("No"),
                        callback = noCallback
                    },
                    anchor = AnchorHorizontalCenter
                }, yesCallback, noCallback)

        end
    end

    UI.cancelHouseTransferArea.name:setText(house.name)
    UI.cancelHouseTransferArea.size:setText(house.sqm .. " sqm")
    UI.cancelHouseTransferArea.beds:setText(house.beds)
    UI.cancelHouseTransferArea.rent:setText((house.rent))
    UI.cancelHouseTransferArea.paid:setText(time)
    UI.cancelHouseTransferArea.owner:setText(house.transferName)
    UI.cancelHouseTransferArea.transferDate:setText(transferTime)
    UI.cancelHouseTransferArea.transferPrice:setText(comma_value(house.transferValue))
end

local function getHouseActionDate(area)
    if not area or not area.year or not area.month or not area.day then
        return nil
    end

    local yearOption = area.year:getCurrentOption()
    local monthOption = area.month:getCurrentOption()
    local dayOption = area.day:getCurrentOption()
    if not yearOption or not monthOption or not dayOption then
        return nil
    end

    local year = tonumber(yearOption.text)
    local month = tonumber(monthOption.text)
    local day = tonumber(dayOption.text)
    if not year or not month or not day then
        return nil
    end

    return houseActionTimestamp(year, month, day)
end

-- The native transfer form accepts dates through the thirtieth server save.
local function getHouseTransferDeadline(now)
    now = now or os.time()
    local localDate = os.date("!*t", now + houseBerlinOffset(now))
    if not localDate then return nil end
    local todaySave = houseActionTimestamp(localDate.year, localDate.month, localDate.day)
    if not todaySave then return nil end
    local midnight = houseUtcTime(localDate.year, localDate.month, localDate.day, 0)
    local lastSaveDay = midnight - (todaySave > now and 86400 or 0)
    local deadlineDay = os.date("!*t", lastSaveDay + 30 * 86400)
    return deadlineDay and houseActionTimestamp(deadlineDay.year, deadlineDay.month, deadlineDay.day) or nil
end

local function configureHouseActionDate(area, onChange)
    local now = os.time()
    local offset = houseBerlinOffset(now)
    local today = os.date("!*t", now + offset)
    local tomorrow = os.date("!*t", houseUtcTime(today.year, today.month, today.day, 0) + 86400)

    area.year.onOptionChange = nil
    area.month.onOptionChange = nil
    area.day.onOptionChange = nil
    area.year:clearOptions()
    area.month:clearOptions()
    area.day:clearOptions()
    for year = today.year, today.year + 1 do area.year:addOption(year, year) end
    for month = 1, 12 do area.month:addOption(month, month) end
    area.year:setOption(tomorrow.year, true)
    area.month:setOption(tomorrow.month, true)

    local function refreshDays(preferredDay)
        local year = tonumber(area.year:getCurrentOption().text)
        local month = tonumber(area.month:getCurrentOption().text)
        local lastDay = houseDaysInMonth(year, month)
        local dayChanged = area.day.onOptionChange
        area.day.onOptionChange = nil
        area.day:clearOptions()
        for day = 1, lastDay do area.day:addOption(day, day) end
        area.day:setOption(math.min(preferredDay or 1, lastDay), true)
        area.day.onOptionChange = dayChanged
    end

    refreshDays(tomorrow.day)
    local function changeMonthOrYear()
        local day = area.day:getCurrentOption()
        refreshDays(day and tonumber(day.text) or 1)
        onChange()
    end
    area.year.onOptionChange = changeMonthOrYear
    area.month.onOptionChange = changeMonthOrYear
    area.day.onOptionChange = onChange
end

function Cyclopedia.transferHouse()
    setHouseNotice(UI.transferArea.transferNotice, "houses_action_dialog_transfer_information", "Please remember to take your personal belongings out of the house before you move out. Items remaining in the house become the property of the new owner after the transfer.\nThe only exception are items which have been purchased in the Store. They will be sent to your inbox.")
    if UI.moveOutArea:isVisible() then
        UI.moveOutArea:setVisible(false)
    end

    local house = Cyclopedia.House.lastSelectedHouse.data
    local time = formatHouseTime("%Y-%m-%d, %H:%M", house.paidUntil, true)

    local function verify(widget, text, type)
        local timestemp = getHouseActionDate(UI.transferArea)
        if not timestemp then
            UI.transferArea.transfer:setEnabled(false)
            UI.transferArea.error:setVisible(true)
            return
        end

        local hasName = UI.transferArea.owner:getText():match("%S") ~= nil
        local price = UI.transferArea.price:getText()
        local validPrice = price:match("^%d+$") and #price <= 11 and tonumber(price) and tonumber(price) <= 99999999999
        local deadline = getHouseTransferDeadline()
        local validDate = timestemp > os.time() and deadline and timestemp <= deadline
        local confirmed = not house.gh or UI.transferArea.guildHallConfirmed:isChecked()
        UI.transferArea.transfer:setEnabled(not not (validDate and hasName and validPrice and confirmed))
        UI.transferArea.error:setVisible(not validDate)
        if not validDate then
            UI.transferArea.error:setTooltip(tr("Select a future date within the next 30 days."))
        end
    end

    local function verifyName(widget, text, oldText)
        local hasName = text:match("%S") ~= nil
        UI.transferArea.errorName:setVisible(not hasName)
        verify()
    end

    UI.ListBase:setVisible(false)
    UI.transferArea:setVisible(true)

    function UI.transferArea.cancel.onClick()
        UI.transferArea:setVisible(false)
        UI.ListBase:setVisible(true)
    end

    function UI.transferArea.transfer:onClick()
        local confirmWindow
        local transfer = UI.transferArea.owner:getText()
        local value = UI.transferArea.price:getText()
        local timestemp = getHouseActionDate(UI.transferArea)
        local deadline = getHouseTransferDeadline()
        if not timestemp or not deadline or timestemp <= os.time() or timestemp > deadline or
            (house.gh and not UI.transferArea.guildHallConfirmed:isChecked()) or not transfer:match("%S") or
            not value:match("^%d+$") or #value > 11 or not tonumber(value) or tonumber(value) > 99999999999 then
            return
        end

        local function yesCallback()
            if confirmWindow then
                confirmWindow:destroy()
                confirmWindow = nil
            end

            -- The server save may have passed while the confirmation was open
            local currentDeadline = getHouseTransferDeadline()
            if timestemp <= os.time() or not currentDeadline or timestemp > currentDeadline then
                displayErrorBox(tr("Transfer House"), tr("The selected date has expired. Please choose another date."))
                return
            end

            sendHouseAction(3, house.id, timestemp, tonumber(value), transfer)

            UI.TopBase.StatesOption:setOption("All States", true)
            UI.TopBase.SortOption:setOption("Sort by name", true)
        end

        local function noCallback()
            if confirmWindow then
                confirmWindow:destroy()
                confirmWindow = nil
            end
        end

        if not confirmWindow then
            confirmWindow = displayGeneralBox(tr("Confirm House Action"), tr(
                "Do you really want to transfer your house '%s', to %s?\nThe transfer is scheduled for %s.\nYou have set the transfer price to %s.\n\nThe transfer will only take place if %s accepts it!.\n\nPlease take all your personal belongings out of the house before the daily server save on the day you move\nout. Everything that remains in the house becomes the property of the new owner after the transfer. The only\nexception are items which have been purchased in the Store. They will be wrapped back up and sent to your\ninbox.",
                house.name, transfer, formatHouseTime("%Y-%m-%d, %H:%M", timestemp, true), comma_value(value), transfer), {
                {
                    text = tr("Yes"),
                    callback = yesCallback
                },
                {
                    text = tr("No"),
                    callback = noCallback
                },
                anchor = AnchorHorizontalCenter
            }, yesCallback, noCallback)

        end
    end

    UI.transferArea.name:setText(house.name)
    UI.transferArea.size:setText(house.sqm .. " sqm")
    UI.transferArea.beds:setText(house.beds)
    UI.transferArea.rent:setText((house.rent))
    UI.transferArea.paid:setText(time)
    UI.transferArea.guildHallConfirmed:setVisible(house.gh == true)
    UI.transferArea.guildHallConfirmed:setText(houseText(
        "houses_action_dialog_guhildhall_info_read_information", "Guildhall transfer information read"))
    UI.transferArea.guildHallConfirmed:setTooltip(houseText(
        "houses_action_dialog_guildhall_additional_information_hover_text",
        "Do not disband the guild until the other guild leader has received the guildhall. Otherwise the transfer will fail and the guildhall is put up for auction."))
    UI.transferArea.guildHallConfirmed:setChecked(false)
    UI.transferArea.guildHallConfirmed.onCheckChange = verify
    UI.transferArea.owner.onTextChange = verifyName
    UI.transferArea.owner:setText("")
    UI.transferArea.price:setText(0)
    configureHouseActionDate(UI.transferArea, verify)
    verifyName(UI.transferArea.owner, "", "")

    function UI.transferArea.price:onTextChange(text, oldText)
        verify()
    end
end

function Cyclopedia.moveOutHouse()
    setHouseNotice(UI.moveOutArea.moveOutNotice, "houses_action_dialog_move_empties_house", "All items you have left in the house will be automatically sent to your inbox.")
    if UI.transferArea:isVisible() then
        UI.transferArea:setVisible(false)
    end

    local house = Cyclopedia.House.lastSelectedHouse.data
    local time = formatHouseTime("%Y-%m-%d, %H:%M", house.paidUntil, true)

    local function verify(widget, text, type)
        local timestemp = getHouseActionDate(UI.moveOutArea)
        local deadline = getHouseTransferDeadline()
        local valid = timestemp and deadline and timestemp > os.time() and timestemp <= deadline
        UI.moveOutArea.move:setEnabled(not not valid)
        UI.moveOutArea.error:setVisible(not valid)
        if not valid then
            UI.moveOutArea.error:setTooltip(timestemp and deadline and timestemp > deadline and
                "Please select a date within the next 30 days." or "Select a date in the future!")
        end
    end

    UI.ListBase:setVisible(false)
    UI.moveOutArea:setVisible(true)

    function UI.moveOutArea.cancel.onClick()
        UI.moveOutArea:setVisible(false)
        UI.ListBase:setVisible(true)
    end

    function UI.moveOutArea.move:onClick()
        local confirmWindow
        local timestemp = getHouseActionDate(UI.moveOutArea)
        local deadline = getHouseTransferDeadline()
        if not timestemp or not deadline or timestemp <= os.time() or timestemp > deadline then
            return
        end

        local function yesCallback()
            if confirmWindow then
                confirmWindow:destroy()
                confirmWindow = nil
            end

            -- The server save may have passed while the confirmation was open
            local currentDeadline = getHouseTransferDeadline()
            if timestemp <= os.time() or not currentDeadline or timestemp > currentDeadline then
                displayErrorBox(tr("Move Out"), tr("The selected date has expired. Please choose another date."))
                return
            end

            sendHouseAction(2, house.id, timestemp, 0, "")
        end

        local function noCallback()
            if confirmWindow then
                confirmWindow:destroy()
                confirmWindow = nil
            end
        end

        if not confirmWindow then
            confirmWindow = displayGeneralBox(tr("Confirm House Action"),
                tr("Do you really want to move out of the house '%s'?\nClick on 'Yes' to move out on %s.", house.name,
                    formatHouseTime("%Y-%m-%d, %H:%M", timestemp, true)), {
                    {
                        text = tr("Yes"),
                        callback = yesCallback
                    },
                    {
                        text = tr("No"),
                        callback = noCallback
                    },
                    anchor = AnchorHorizontalCenter
                }, yesCallback, noCallback)

        end
    end

    UI.moveOutArea.name:setText(house.name)
    UI.moveOutArea.size:setText(house.sqm .. " sqm")
    UI.moveOutArea.beds:setText(house.beds)
    UI.moveOutArea.rent:setText((house.rent))
    UI.moveOutArea.paid:setText(time)
    configureHouseActionDate(UI.moveOutArea, verify)
    verify()
end

function Cyclopedia.bidHouse(widget)
    if UI.transferArea:isVisible() then
        UI.transferArea:setVisible(false)
    end

    if UI.moveOutArea:isVisible() then
        UI.moveOutArea:setVisible(false)
    end

    local house = Cyclopedia.House.lastSelectedHouse.data
    local time = house.bidEnd and house.bidEnd > 0 and
        formatHouseTime("%Y-%m-%d, %H:%M", house.bidEnd, true) or "Unknown"

    UI.ListBase:setVisible(false)
    UI.bidArea:setVisible(true)
    UI.bidArea.name:setText(house.name)
    UI.bidArea.size:setText(house.sqm .. " sqm")
    UI.bidArea.beds:setText(house.beds)
    UI.bidArea.rent:setText((house.rent))

    local labels = {{
        id = "hightestBidder",
        name = "Highest Bidder: ",
        value = house.bidName
    }, {
        id = "endTime",
        name = "End Time: ",
        value = time
    }, {
        id = "highestBid",
        name = "Highest Bid: ",
        value = house.hightestBid
    }}

    for _, value in ipairs(labels) do
        local child = UI.bidArea:getChildById(value.id)
        if child then
            child:destroy()
            UI.bidArea:getChildById(value.id .. "_value"):destroy()

            if UI.bidArea:getChildById("highestBid_gold") then
                UI.bidArea:getChildById("highestBid_gold"):destroy()
            end
        end
    end

    if UI.bidArea:getChildById("yourLimit") then
        UI.bidArea:getChildById("yourLimit"):destroy()
        UI.bidArea:getChildById("yourLimit_value"):destroy()
        UI.bidArea:getChildById("yourLimit_gold"):destroy()
    end

    if house.hasBid then
        for index, data in ipairs(labels) do
            local label = g_ui.createWidget("Label", UI.bidArea)
            label:setId(data.id)
            label:setText(data.name)
            label:setColor("#909090")
            label:setWidth(90)
            label:setHeight(15)
            label:setTextAlign(AlignRight)
            label:setMarginTop(2)

            if index == 1 then
                label:addAnchor(AnchorTop, "prev", AnchorBottom)
                label:addAnchor(AnchorLeft, "parent", AnchorLeft)
            else
                label:addAnchor(AnchorTop, labels[index - 1].id, AnchorBottom)
                label:addAnchor(AnchorLeft, "parent", AnchorLeft)
            end

            label:setMarginLeft(4)

            local value = g_ui.createWidget("Label", UI.bidArea)
            value:setId(data.id .. "_value")
            value:setText(data.value)
            value:setColor("#C0C0C0")
            value:addAnchor(AnchorTop, "prev", AnchorTop)
            value:addAnchor(AnchorLeft, "prev", AnchorRight)
            value:setMarginLeft(5)

            if data.id == "highestBid" then
                value:setWidth(90)
                value:setHeight(15)
                value:setMarginLeft(7)
                value:setTextAlign(AlignRight)

                local gold = g_ui.createWidget("UIWidget", UI.bidArea)
                gold:setId("highestBid_gold")
                gold:setImageSource("/game_cyclopedia/images/icon_gold")
                gold:addAnchor(AnchorTop, "prev", AnchorTop)
                gold:addAnchor(AnchorLeft, "prev", AnchorRight)
                gold:setMarginTop(2)
                gold:setMarginLeft(9)
            end
        end

        if house.bidHolderLimit then
            local label = g_ui.createWidget("Label", UI.bidArea)
            label:setId("yourLimit")
            label:setText("Your Limit: ")
            label:setColor("#909090")
            label:setWidth(90)
            label:setHeight(15)
            label:setTextAlign(AlignRight)
            label:setMarginTop(2)
            label:addAnchor(AnchorTop, "highestBid", AnchorBottom)
            label:addAnchor(AnchorLeft, "parent", AnchorLeft)

            local value = g_ui.createWidget("Label", UI.bidArea)
            value:setWidth(90)
            value:setHeight(15)
            value:setId("yourLimit_value")
            value:setText(comma_value(house.bidHolderLimit))
            value:setColor("#C0C0C0")
            value:addAnchor(AnchorTop, "prev", AnchorTop)
            value:addAnchor(AnchorLeft, "prev", AnchorRight)
            value:setMarginLeft(13)
            value:setTextAlign(AlignRight)

            local gold = g_ui.createWidget("UIWidget", UI.bidArea)
            gold:setId("yourLimit_gold")
            gold:setImageSource("/game_cyclopedia/images/icon_gold")
            gold:addAnchor(AnchorTop, "prev", AnchorTop)
            gold:addAnchor(AnchorLeft, "prev", AnchorRight)
            gold:setMarginTop(2)
            gold:setMarginLeft(7)
        end
    else
        if UI.bidArea:getChildById("soFar") then
            UI.bidArea:getChildById("soFar"):destroy()
        end

        local label = g_ui.createWidget("Label", UI.bidArea)
        label:setId("soFar")
        label:setText("There is no bid so far.")
        label:setColor("#C0C0C0")
        label:addAnchor(AnchorTop, "prev", AnchorBottom)
        label:addAnchor(AnchorLeft, "parent", AnchorLeft)
        label:setMarginTop(2)
    end

    if UI.bidArea:getChildById("bidArea") then
        UI.bidArea:getChildById("bidArea"):destroy()
    end

    local bidArea = g_ui.createWidget("HouseBidArea", UI.bidArea)
    bidArea:setId("bidArea")
    bidArea:addAnchor(AnchorTop, "prev", AnchorBottom)
    bidArea:addAnchor(AnchorLeft, "parent", AnchorLeft)
    bidArea:addAnchor(AnchorRight, "parent", AnchorRight)
    bidArea:setMarginTop(5)

    -- The native client suggests the existing limit or the next bid.
    local highest = house.hasBid and (tonumber(house.hightestBid) or 0) or 0
    local ownLimit = tonumber(house.bidHolderLimit) or 0
    local initial = ownLimit > highest and ownLimit or (house.hasBid and highest + 1 or 0)
    local function validBid(text)
        local value = tonumber(text)
        return text:match("^%d+$") and #text <= 11 and value and value > 0 and value <= HOUSE_MAX_BID
    end
    local function canAffordBid(text)
        local value = tonumber(text)
        if not value then return false end
        -- The guild bank balance is not exposed by every server. The server
        -- remains authoritative for guildhalls and for the first month's rent.
        if house.gh or not g_game.getLocalPlayer or not ResourceTypes or not ResourceTypes.BANK_BALANCE then
            return true
        end
        local player = g_game.getLocalPlayer()
        if not player then return true end
        if not Cyclopedia.House.bankBalanceKnown then return true end
        local balance = player:getResourceBalance(ResourceTypes.BANK_BALANCE)
        return balance == nil or value <= balance + ownLimit
    end
    local function updateBid(text)
        local affordable = canAffordBid(text)
        UI.bidArea.bid:setEnabled(not not (validBid(text) and affordable))
        local tooltip = ""
        local value = tonumber(text) or 0
        local color = "#C0C0C0"
        if text == "" then
            color = "#FF5555"
            tooltip = houseText("houses_action_dialog_empty_field_not_allowed_hover_text", "Enter a bid limit.")
        elseif value > HOUSE_MAX_BID then
            color = "#FF5555"
            tooltip = houseText("houses_action_dialog_bid_to_high_hover_text", "Possible maximum bid: %1")
            tooltip = tooltip:gsub("<img[^>]*>", " gold")
            tooltip = tooltip:gsub("%%1", function() return comma_value(HOUSE_MAX_BID) end)
        elseif validBid(text) and not affordable then
            color = "#FF5555"
            tooltip = houseText("houses_action_dialog_not_enough_gold_balance_hover_text",
                "Your account balance is too low to pay the bid and the rent for the first month.")
        elseif value > 0 and value <= highest then
            color = "#FFAA33"
            tooltip = houseText("houses_action_dialog_bid_less_than_current_hover_text",
                "Your bid limit must be higher than the current highest bid.")
        end
        bidArea.textEdit:setColor(color)
        bidArea.bidHelp:setVisible(tooltip ~= "")
        bidArea.bidHelp:setTooltip(tooltip)
        UI.bidArea.bid:setTooltip(tooltip)
    end
    function bidArea.textEdit:onTextChange(text, oldText)
        updateBid(text)
    end
    refreshBidAvailability = function()
        if UI and not UI:isDestroyed() and UI.bidArea:isVisible() and not bidArea:isDestroyed() then
            updateBid(bidArea.textEdit:getText())
        end
    end
    bidArea.textEdit:setText(tostring(initial))
    updateBid(tostring(initial))

    local when = house.hasBid and (" at " .. time) or ""
    local information = houseText("houses_action_dialog_winning_bid_information",
        "When the auction ends%1, the winning bid plus the rent for the first month (%2 gold) will be debited to your bank account.")
    information = information:gsub("<img[^>]*>", " gold")
    information = information:gsub("%%1", function() return when end)
    information = information:gsub("%%2", function() return comma_value(house.rent) end)
    bidArea.information:setText(information)

    function UI.bidArea.cancel.onClick()
        refreshBidAvailability = nil
        UI.bidArea:setVisible(false)
        UI.ListBase:setVisible(true)
    end

    function UI.bidArea.bid:onClick()
        local text = bidArea.textEdit:getText()
        local value = tonumber(text)
        if not validBid(text) or not canAffordBid(text) then
            return
        end

        local confirmWindow
        local function yesCallback()
            if confirmWindow then
                confirmWindow:destroy()
                confirmWindow = nil
            end

            sendHouseAction(1, house.id, 0, value, "")
        end

        local function noCallback()
            if confirmWindow then
                confirmWindow:destroy()
                confirmWindow = nil
            end
        end

        if not confirmWindow then
            confirmWindow = displayGeneralBox(tr("Confirm House Action"), tr(
                "Do you really want to bid on the house '%s'?\nYour have set your bid limit to %s.\nWhen the auction ends, the winning bid plus the rent of %sfor the first month will be debited from your\nbank account.",
                house.name, comma_value(value), (house.rent)), {
                {
                    text = tr("Yes"),
                    callback = yesCallback
                },
                {
                    text = tr("No"),
                    callback = noCallback
                },
                anchor = AnchorHorizontalCenter
            }, yesCallback, noCallback)

        end
    end
end

function Cyclopedia.refreshHouseBidAvailability()
    if refreshBidAvailability then refreshBidAvailability() end
end

function Cyclopedia.houseRefresh()
    if Cyclopedia.House.lastTown ~= nil then
        requestHouseList(Cyclopedia.House.lastTown)
    end
end

-- Qt's house model sorts names case-insensitively with numeric ordering.
-- Compare digit runs without converting them to floating-point numbers.
local function houseNameLess(left, right)
    local a, b = tostring(left or ""):lower(), tostring(right or ""):lower()
    local i, j = 1, 1
    while i <= #a and j <= #b do
        local ac, bc = a:sub(i, i), b:sub(j, j)
        if ac:match("%d") and bc:match("%d") then
            local an = a:match("^(%d+)", i)
            local bn = b:match("^(%d+)", j)
            local av, bv = an:gsub("^0+", ""), bn:gsub("^0+", "")
            if #av ~= #bv then return #av < #bv end
            if av ~= bv then return av < bv end
            i, j = i + #an, j + #bn
        else
            if ac ~= bc then return ac < bc end
            i, j = i + 1, j + 1
        end
    end
    if i <= #a or j <= #b then return i > #a end
    return tostring(left or "") < tostring(right or "")
end

local function sortHouseList(houses, sortType)
    table.sort(houses, function(a, b)
        local av, bv
        if sortType == 2 then
            av, bv = a.sqm or 0, b.sqm or 0
        elseif sortType == 3 then
            av, bv = a.rent or 0, b.rent or 0
        elseif sortType == 4 then
            av, bv = a.hightestBid or 0, b.hightestBid or 0
        elseif sortType == 5 then
            av, bv = a.bidEnd or math.huge, b.bidEnd or math.huge
        end
        if av and bv and av ~= bv then return av < bv end
        return houseNameLess(a.name, b.name)
    end)
end

function Cyclopedia.houseSort(widget, text, sortType)
    local houses = Cyclopedia.House.Data
    if not houses then return end
    sortHouseList(houses, sortType)
    Cyclopedia.reloadHouseList()
end

function Cyclopedia.houseFilter(widget)
    local other = widget:getId() == "HousesCheck" and UI.TopBase.GuildhallsCheck or UI.TopBase.HousesCheck
    other:setChecked(false)
    widget:setChecked(true)
    applyHouseFilters()
end

local function populateHouseIcons(parent, house)
    local function addIcon(name, textId, fallback)
        local icon = g_ui.createWidget("HouseIcon", parent)
        icon:setWidth(13)
        icon:setHeight(13)
        icon:setImageSource("/game_cyclopedia/images/icon-map-house-status")
        icon:setTooltip(houseText(textId, fallback))
    end
    if house.isYourOwner then
        addIcon("own", "houses_your_house_tooltip", "You rent this house")
    end
    if house.inTransfer and house.isYourOwner then
        addIcon("outgoing", "houses_outgoing_transfer_tooltip",
            "You are about to transfer this house to another character")
    end
    if house.inTransfer and house.isTransferOwner then
        addIcon("incoming", "houses_incoming_transfer_tooltip",
            "Another character wants to transfer this house to you")
    end
    if house.shop then
        addIcon("shop", "houses_house_is_shop_tooltip", "This house is a shop")
    end
    if house.isAvailable == false then
        addIcon("renovation", "houses_scheduled_for_renovation_toolitp", "Scheduled for renovation")
    end
end

function Cyclopedia.reloadHouseList()
    -- A nonempty response may still contain no houses matching the filters.
    local hasVisibleHouse = false
    for _, house in ipairs(Cyclopedia.House.Data or {}) do
        if house.visible then
            hasVisibleHouse = true
            break
        end
    end
    -- The list owns the selected widget and destroys it when rebuilt.
    Cyclopedia.House.lastSelectedHouse = nil
    if hasVisibleHouse then
        UI.LateralBase.MapViewbase.noHouse:setVisible(false)
        UI.LateralBase.MapViewbase.houseImage:setVisible(false)
        UI.LateralBase.MapViewbase.reload:setVisible(true)
        UI.LateralBase.AuctionLabel:setVisible(true)
        UI.LateralBase.AuctionText:setVisible(true)
        UI.ListBase.AuctionList:destroyChildren()

        for _, data in ipairs(Cyclopedia.House.Data) do
            if data.visible then
                local widget = g_ui.createWidget("House", UI.ListBase.AuctionList)
                widget.data = data
                widget:setId(data.id)
                widget:setText(data.name)
                widget.size:setColoredText("{Size:     , #909090}" .. data.sqm .. " sqm")
                widget.beds:setColoredText("{Max. Beds: ,#909090} " .. data.beds)
                widget.rent:setColoredText(data.rent)

                if data.description and data.description ~= "" then
                    widget:setTooltip(data.description)
                end

                if data.state == 0 and not data.isAvailable then
                    widget.status:setColoredText("{Status:  , #909090}Scheduled for renovation")
                elseif data.state == 0 then
                    if data.hasBid then
                        local function format(timestamp)
                            if not timestamp or timestamp <= 0 then return "Unknown" end
                            local difference = math.max(0, timestamp - os.time())
                            local hour = math.floor(difference / 3600)
                            local minutes = math.floor(difference % 3600 / 60)
                            return string.format("%02dh %02dmin", hour, minutes)
                        end

                        widget.status:setColoredText("{Status:  , #909090}{auctioned, #00F000} (Bid: " ..
                                                         data.hightestBid .. " Ends in: " .. format(data.bidEnd) .. ")")
                    else
                        widget.status:setColoredText("{Status:  , #909090}{auctioned, #00F000} (no bid yet)")
                    end
                elseif data.state == 1 then
                    widget.status:setColoredText("{Status:  , #909090}Unrentable")
                elseif data.state == 2 or data.state == 3 or data.state == 4 then
                    widget.status:setColoredText("{Status:  , #909090}rented by " .. data.owner)
                end

                widget.onClick = Cyclopedia.selectHouse

                populateHouseIcons(widget.icons, data)
            end
        end

        if Cyclopedia.House.lastSelectedId then
            local last = UI.ListBase.AuctionList:getChildById(Cyclopedia.House.lastSelectedId)
            last = last or UI.ListBase.AuctionList:getChildByIndex(1)
            Cyclopedia.selectHouse(last)
        else
            Cyclopedia.selectHouse(UI.ListBase.AuctionList:getChildByIndex(1))
        end
    else
        UI.ListBase.AuctionList:destroyChildren()
        Cyclopedia.House.lastSelectedId = nil
        UI.LateralBase.HouseNavigation:setVisible(false)
        local preview = UI.LateralBase.MapViewbase.houseImage
        if type(preview.clearPreview) == "function" then preview:clearPreview() end
        UI.LateralBase.MapViewbase.noHouse.message:setText(tr("No house selected"))
        UI.LateralBase.MapViewbase.noHouse:setVisible(true)
        UI.LateralBase.MapViewbase.reload:setVisible(false)
        UI.LateralBase.MapViewbase.houseImage:setVisible(false)
        UI.LateralBase.AuctionLabel:setVisible(false)
        UI.LateralBase.AuctionText:setVisible(false)
        UI.LateralBase.icons:destroyChildren()
        UI.LateralBase.yourLimitBidGold:setVisible(false)
        UI.LateralBase.yourLimitBid:setVisible(false)
        UI.LateralBase.yourLimitLabel:setVisible(false)
        UI.LateralBase.highestBid:setVisible(false)
        UI.LateralBase.highestBidGold:setVisible(false)
        UI.LateralBase.subAuctionLabel:setVisible(false)
        UI.LateralBase.subAuctionText:setVisible(false)
        UI.LateralBase.transferLabel:setVisible(false)
        UI.LateralBase.transferValue:setVisible(false)
        UI.LateralBase.transferGold:setVisible(false)
        resetButtons()
    end
end

function Cyclopedia.loadHouseList(data, other)
    if not UI or UI:isDestroyed() then return end
    local houses = {}

    if type(data) == "table" and not table.empty(data) then
        for i, value in ipairs(data) do
            local house = getHouseDefinition(value.houseId)
            if house then
                local extra = type(other) == "table" and other[i] or nil
                local isGuildHall = house.GH == true or (tonumber(house.GH) or 0) > 0 or house.gh == true
                local isShop = house.shop == true or (tonumber(house.shop) or 0) > 0
                local owner = value.owner or (extra and extra.owner) or "?"
                local data_t = {
                    id = value.houseId,
                    name = house.name,
                    description = house.description,
                    rent = house.rent,
                    beds = house.beds or house.maxBeds,
                    sqm = house.sqm or house.size,
                    gh = isGuildHall,
                    shop = isShop,
                    visible = not isGuildHall,
                    state = value.state,
                    isAvailable = value.isAvailable ~= false,
                    protocol = value,
                    owner = owner,
                    isYourBid = value.isYourBid or (value.bidHolderLimit and value.bidHolderLimit > 0) or false,
                    -- The protocol includes bid details when the bidder name is nonempty.
                    hasBid = type(value.bidName) == "string" and value.bidName ~= "",
                    bidEnd = value.bidEnd,
                    hightestBid = value.highestBid,
                    bidName = value.bidName or (extra and extra.bidName),
                    bidHolderLimit = value.bidHolderLimit,
                    canBid = value.canBid,
                    rented = value.state == 2,
                    paidUntil = value.paidUntil,
                    isYourOwner = value.isYourOwner == true,
                    moveOutActionCode = value.rentedActionCode1 or value.ownerActionCode1 or 0,
                    transferActionCode = value.rentedActionCode2 or value.ownerActionCode2 or 0,
                    inTransfer = value.state == 3,
                    inMoveOut = value.state == 4,
                    moveOutTime = value.moveOutTime,
                    transferName = value.transferName or (extra and extra.transferPlayer),
                    transferTime = value.transferTime or value.time or 0,
                    transferValue = value.transferValue or 0,
                    isTransferOwner = value.isTransferOwner or value.hasTransferOwner == true,
                    canAcceptTransfer = value.canAcceptTransfer or 0,
                    rejectTransferError = value.rejectTransferError or 0,
                    cancelTransferError = value.cancelTransferError or 0,
                    cancelMoveOutError = value.cancelMoveOutError or 0
                }

                table.insert(houses, data_t)
            end
        end
    else
        UI.ListBase.AuctionList:destroyChildren()
    end

    -- Refreshes must retain the sort selected in the current panel.
    local sortOption = UI.TopBase.SortOption:getCurrentOption()
    sortHouseList(houses, sortOption and sortOption.data or 1)

    Cyclopedia.House.Data = houses
    applyHouseFilters()
end

function Cyclopedia.selectTown(widget, text, type)
    local name = text or ""
    if type == 0 or name == "Own Houses" then
        name = ""
    end
    Cyclopedia.House.lastTown = name
    if not Cyclopedia.House.suppressTownRequest then
        -- Rows of the previous town must not stay usable while the new list loads
        Cyclopedia.House.Data = {}
        if UI and not UI:isDestroyed() then UI.ListBase.AuctionList:destroyChildren() end
        requestHouseList(name)
    end
end

function Cyclopedia.selectHouse(widget)
    -- Selecting the current house is a no-op in the native controller.
    -- Preserve the camera, zoom and action form when its row is clicked again.
    if not widget or widget == Cyclopedia.House.lastSelectedHouse then
        return
    end

    local parent = widget:getParent()
    for i = 1, parent:getChildCount() do
        local child = parent:getChildByIndex(i)
        child:setChecked(false)
    end

    UI.LateralBase.icons:destroyChildren()

    populateHouseIcons(UI.LateralBase.icons, widget.data)

    resetButtons()
    resetSelectedInfo()

    if widget.data.state == 1 then
        UI.LateralBase.AuctionLabel:setText(houseText("houses_state_empty_caption", "Unrentable"))
        UI.LateralBase.AuctionText:setText(houseText("houses_details_unoccupied",
            "The house is currently not rentable. It will either be regularly put up to auction at the next server save or it will be manually assigned to a renter by the CipSoft Team."))
    elseif widget.data.state == 0 and widget.data.isAvailable == false then
        UI.LateralBase.AuctionLabel:setText("House")
        UI.LateralBase.AuctionText:setText("Scheduled for renovation.")
    elseif widget.data.state ~= 0 and widget.data.state ~= 2 and widget.data.state ~= 3 and widget.data.state ~= 4 then
        UI.LateralBase.AuctionLabel:setText(houseText("houses_state_updating_caption", "Updating"))
        local message = houseText("houses_details_updating",
            'No house information available.\nYou might need to use the "%1" button to fix this.')
        UI.LateralBase.AuctionText:setText((message:gsub("%%1", houseText("refresh", "Refresh"))))
    elseif widget.data.state == 0 and widget.data.hasBid then
        UI.LateralBase.AuctionLabel:setText(houseText("houses_state_auction_caption", "Auction"))

        local formattedDate = widget.data.bidEnd and widget.data.bidEnd > 0 and
            formatHouseTime("%b %d, %H:%M", widget.data.bidEnd, true) or "Unknown"
        local date = formattedDate

        UI.LateralBase.AuctionText:setColoredText("{Highest Bidder: , #909090}" .. widget.data.bidName ..
                                                      "\n{      End Time: , #909090}" .. date ..
                                                      "\n{   Highest Bid: , #909090}")
        UI.LateralBase.highestBid:setVisible(true)
        UI.LateralBase.highestBidGold:setVisible(true)
        UI.LateralBase.highestBid:setText(comma_value(widget.data.hightestBid))

        if widget.data.isYourBid then
            UI.LateralBase.yourLimitLabel:setVisible(true)
            UI.LateralBase.yourLimitBid:setVisible(true)
            UI.LateralBase.yourLimitBid:setText(comma_value(widget.data.bidHolderLimit))
            UI.LateralBase.yourLimitBidGold:setVisible(true)
        end
    elseif widget.data.rented or widget.data.inTransfer or widget.data.inMoveOut then
        local formattedDate = formatHouseTime("%b %d, %H:%M", widget.data.paidUntil, true)
        local date = formattedDate

        UI.LateralBase.AuctionLabel:setText("Rental Details")
        UI.LateralBase.AuctionText:setColoredText("{            Tenant: , #909090}" .. widget.data.owner ..
                                                      "\n{         Paid Until: , #909090}" .. date)

        if widget.data.inMoveOut and widget.data.moveOutTime then
            UI.LateralBase.subAuctionLabel:setVisible(true)
            UI.LateralBase.subAuctionLabel:setText("Move out scheduled")
            UI.LateralBase.subAuctionText:setVisible(true)
            UI.LateralBase.subAuctionText:setText(formatHouseTime("%b %d, %H:%M", widget.data.moveOutTime, true))
        end
        if widget.data.inTransfer then
            formattedDate = formatHouseTime("%b %d, %H:%M", widget.data.transferTime, true)
            date = formattedDate

            UI.LateralBase.subAuctionLabel:setVisible(true)
            UI.LateralBase.subAuctionText:setVisible(true)
            UI.LateralBase.subAuctionText:setColoredText("{      New Owner:  , #909090}" .. widget.data.transferName ..
                                                             "\n{                Date:  , #909090}" .. date)
            UI.LateralBase.transferLabel:setVisible(true)
            UI.LateralBase.transferValue:setVisible(true)
            UI.LateralBase.transferGold:setVisible(true)
            UI.LateralBase.transferValue:setText(comma_value(widget.data.transferValue))
        end
    else
        UI.LateralBase.AuctionLabel:setText("Auction")
        UI.LateralBase.AuctionText:setText(houseText("houses_details_auction_no_bids",
            "There is no bid so far.\nBe the first to bid on this house."))
    end

    if widget.data.rented then
        if widget.data.isYourOwner then
            local button = g_ui.createWidget("Button", UI.LateralBase)
            button:setId("transferButton")
            button:setText("Transfer")
            button:setColor("#C0C0C0")
            -- button:setFont("verdana-bold-8px-antialiased")
            button:setWidth(64)
            button:setHeight(20)
            button:addAnchor(AnchorBottom, "parent", AnchorBottom)
            button:addAnchor(AnchorRight, "parent", AnchorRight)
            button:setMarginRight(7)
            button:setMarginBottom(7)
            button.onClick = Cyclopedia.transferHouse
            if (widget.data.transferActionCode or 0) ~= 0 then
                button:setEnabled(false)
                local reason = houseActionReason(3, widget.data.transferActionCode)
                button:setTooltip(reason and tr(reason) or string.format("House action unavailable (code %d).", widget.data.transferActionCode))
            end
            button = g_ui.createWidget("Button", UI.LateralBase)
            button:setId("moveOutButton")
            button:setText("Move Out")
            button:setColor("#C0C0C0")
            -- button:setFont("verdana-bold-8px-antialiased")
            button:setWidth(64)
            button:setHeight(20)
            button:addAnchor(AnchorTop, "prev", AnchorTop)
            button:addAnchor(AnchorRight, "prev", AnchorLeft)
            button:setMarginRight(5)
            button.onClick = Cyclopedia.moveOutHouse
            if (widget.data.moveOutActionCode or 0) ~= 0 then
                button:setEnabled(false)
                local reason = houseActionReason(2, widget.data.moveOutActionCode)
                button:setTooltip(reason and tr(reason) or string.format("House action unavailable (code %d).", widget.data.moveOutActionCode))
            end
        end
    elseif widget.data.inMoveOut and widget.data.isYourOwner then
        local button = g_ui.createWidget("Button", UI.LateralBase)
        button:setId("cancelMoveOut")
        button:setText(houseText("houses_action_name_cancel_move_out", "Keep House"))
        button:setWidth(100)
        button:setHeight(20)
        button:addAnchor(AnchorBottom, "parent", AnchorBottom)
        button:addAnchor(AnchorRight, "parent", AnchorRight)
        button:setMarginRight(7)
        button:setMarginBottom(7)
        button.onClick = function()
            local houseId = widget.data.id
            local box
            local function close()
                if box then box:destroy() end
            end
            local function confirm()
                close()
                sendHouseAction(4, houseId, 0, 0, "")
            end
            box = displayGeneralBox(tr("Confirm House Action"), tr("Cancel the scheduled move out?"), {
                { text = tr("Yes"), callback = confirm },
                { text = tr("No"), callback = close },
                anchor = AnchorHorizontalCenter
            }, confirm, close)
        end
        if (widget.data.cancelMoveOutError or 0) ~= 0 then
            button:setEnabled(false)
            local reason = houseActionReason(4, widget.data.cancelMoveOutError)
                button:setTooltip(reason and tr(reason) or string.format("House action unavailable (code %d).", widget.data.cancelMoveOutError))
        end
    elseif widget.data.inTransfer and widget.data.isYourOwner and not widget.data.isTransferOwner then
        local button = g_ui.createWidget("Button", UI.LateralBase)
        button:setId("cancelTransfer")
        button:setText("Cancel Transfer")
        button:setColor("#C0C0C0")
        -- button:setFont("verdana-bold-8px-antialiased")
        button:setWidth(86)
        button:setHeight(20)
        button:addAnchor(AnchorBottom, "parent", AnchorBottom)
        button:addAnchor(AnchorRight, "parent", AnchorRight)
        button:setMarginRight(7)
        button:setMarginBottom(7)
        button.onClick = Cyclopedia.cancelTransfer
        if (widget.data.cancelTransferError or 0) ~= 0 then
            button:setEnabled(false)
            local reason = houseActionReason(5, widget.data.cancelTransferError)
                button:setTooltip(reason and tr(reason) or string.format("House action unavailable (code %d).", widget.data.cancelTransferError))
        end
    elseif widget.data.isTransferOwner then
        local button = g_ui.createWidget("Button", UI.LateralBase)
        button:setId("rejectTransfer")
        button:setText("Reject Transfer")
        button:setColor("#C0C0C0")
        -- button:setFont("verdana-bold-8px-antialiased")
        button:setWidth(86)
        button:setHeight(20)
        button:addAnchor(AnchorBottom, "parent", AnchorBottom)
        button:addAnchor(AnchorRight, "parent", AnchorRight)
        button:setMarginRight(7)
        button:setMarginBottom(7)
        button:setTextOffset(topoint(0 .. " " .. 0))
        button.onClick = Cyclopedia.rejectTransfer
        if (widget.data.rejectTransferError or 0) ~= 0 then
            button:setEnabled(false)
            local reason = houseActionReason(7, widget.data.rejectTransferError)
            button:setTooltip(reason and tr(reason) or string.format("House action unavailable (code %d).", widget.data.rejectTransferError))
        end

        local transferButton = g_ui.createWidget("Button", UI.LateralBase)
        transferButton:setId("acceptTransfer")
        transferButton:setText("Accept Transfer")
        transferButton:setColor("#C0C0C0")
        -- transferButton:setFont("verdana-bold-8px-antialiased")
        transferButton:setWidth(86)
        transferButton:setHeight(20)
        transferButton:addAnchor(AnchorTop, "prev", AnchorTop)
        transferButton:addAnchor(AnchorRight, "prev", AnchorLeft)
        transferButton:setMarginRight(5)
        transferButton:setTextOffset(topoint(0 .. " " .. 0))
        transferButton.onClick = Cyclopedia.acceptTransfer

        if widget.data.canAcceptTransfer ~= 0 then
            transferButton:setEnabled(false)
            local reason = houseActionReason(6, widget.data.canAcceptTransfer)
            transferButton:setTooltip(reason and tr(reason) or
                string.format("House action unavailable (code %d).", widget.data.canAcceptTransfer))
        else
            transferButton:setEnabled(true)
        end
    elseif widget.data.state == 0 then
        local button = g_ui.createWidget("Button", UI.LateralBase)
        button:setId("bidButton")
        button:setText("Bid")
        button:setColor("#C0C0C0")
        -- button:setFont("verdana-bold-8px-antialiased")
        button:setWidth(64)
        button:setHeight(20)
        button:addAnchor(AnchorBottom, "parent", AnchorBottom)
        button:addAnchor(AnchorRight, "parent", AnchorRight)
        button:setMarginRight(7)
        button:setMarginBottom(7)
        button.onClick = Cyclopedia.bidHouse

        if widget.data.isAvailable == false then
            button:setEnabled(false)
            button:setTooltip("Scheduled for renovation.")
        elseif widget.data.canBid == 0 then
            button:setEnabled(true)
            button:setTooltip("")
        else
            button:setEnabled(false)
            local reason = houseActionReason(1, widget.data.canBid)
            button:setTooltip(reason and tr(reason) or "")
            button:setTooltipAlign(AlignTopLeft)
        end
    end

    widget:setChecked(true)
    UI.LateralBase.MapViewbase.reload:setVisible(false)
    local hasPreview = renderHousePreview(widget.data.id)
    UI.LateralBase.MapViewbase.houseImage:setVisible(hasPreview)
    UI.LateralBase.MapViewbase.noHouse:setVisible(not hasPreview)
    UI.LateralBase.HouseNavigation:setVisible(hasPreview)
    if hasPreview then updateHouseNavigation() end
    if not hasPreview then
        UI.LateralBase.MapViewbase.noHouse.message:setText(tr("No preview image available"))
    end

    Cyclopedia.House.lastSelectedHouse = widget
    Cyclopedia.House.lastSelectedId = widget.data.id
end
