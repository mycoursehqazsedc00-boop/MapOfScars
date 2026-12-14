--[[
	MapOfScars - a World of Warcraft (1.12.1) compass AddOn
	Original: Lanrutcon, backported by moh / yutsuku
	https://github.com/yutsuku/MapOfScars

	This revision adds *optional* integration with 1.12 client mods.
	Everything degrades gracefully if a mod isn't loaded - the addon still
	works like stock MapOfScars with none of them installed.

	  - ClassicAPI  https://github.com/brues-code/ClassicAPI
	                  * GetPlayerFacing() - native facing, replaces the old
	                    "hidden minimap + 0-scale player-arrow model" hack.
	                  * C_Map.GetPlayerMapPosition(uiMapID, unit, buf) - zero-alloc
	                    map-percent position for any visible/synced unit,
	                    independent of WorldMapFrame (with C_Map.GetMapInfo
	                    parent-zone fallback for subzones without a rect).
	                  * C_Map.GetMapWorldSize(uiMapID) - converts fixed POI /
	                    waypoint map-percent deltas into real yard distances.
	                  * C_Map.GetUserWaypointPositionForMap(uiMapID) +
	                    USER_WAYPOINT_UPDATED - automatically pins the player's
	                    map waypoint onto the compass.
	                  * UnitGUID(unit) + UnitTokenFromGUID(guid) - keeps unit
	                    POIs locked to the same mob across target switches
	                    via nameplates/focus/etc. even without SuperWoW.
	                  * UnitDistanceSquared(unit) - real yard distance for units.
	                  * UnitInLineOfSight(unit) - terrain+WMO line of sight
	                    (routes through UnitXP_SP3 when both are loaded).
	                  * C_Timer.NewTicker - throttles POI distance/LoS refresh
	                    to 5/sec instead of every frame.

	  - UnitXP_SP3  https://codeberg.org/konaka/UnitXP_SP3
	                Fallback for distance/LoS (UnitXP("distanceBetween" / "inSight"))
	                when ClassicAPI isn't installed.

	  - SuperWoW    https://github.com/balakethelock/SuperWoW
	                UnitExists(unit) returns a GUID as its 2nd value. Used to
	                key and query unit-tracked POIs by GUID so switching targets
	                cannot hijack an existing marker.

	  - Nampower    https://github.com/brues-code/nampower
	                GetUnitGUID(unit) fallback for direct GUID unit tracking
	                when SuperWoW is not installed.
]]

local Addon = CreateFrame('Frame')
local compass

local POITable = {}
local framePool = {}
local parentMapCache = {}
local mapWidthCache = {}
local mapHeightCache = {}

local pi = math.pi
local halfPi = pi / 2
local quarterPi = pi / 4
local threeHalfPi = 3 * pi / 2
local twoPi = 2 * pi
local fiveQuarterPi = 5 * pi / 4
local threeQuarterPi = 3 * pi / 4
local sevenQuarterPi = 7 * pi / 4

local floor = math.floor
local sqrt = math.sqrt
local arctan2 = math.atan2
local pairs = pairs
local next = next
local format = string.format

local StockGetPlayerMapPosition = GetPlayerMapPosition

local DEFAULT_UNIT_TEXTURE = [[Interface\TargetingFrame\UI-RaidTargetingIcon_1]]
local DEFAULT_WAYPOINT_TEXTURE = [[Interface\TargetingFrame\UI-RaidTargetingIcon_3]]
local DEFAULT_PING_TEXTURE = [[Interface\Minimap\Ping\ping2]]

local playerX, playerY = 0, 0
local playerAngle = 0
local compassEnabled = true

-- Reusable Vector2DMixin buffers for ClassicAPI's C_Map.GetPlayerMapPosition
local playerPosBuf
local unitPosBuf

local FADE_OUT = 0.3
local OPACITY_COMPASS = 0.7
local OPACITY_LABELS = 0.5

---------------------------------------------
-- Mod detection (refreshed at PLAYER_LOGIN)
---------------------------------------------

-- Captured BEFORE any local shadowing. On stock 1.12 this is nil.
local NativeGetPlayerFacing = GetPlayerFacing

local HAS_CLASSICAPI = false
local HAS_CMAP = false
local HAS_MAPINFO = false
local HAS_MAPWORLDSIZE = false
local HAS_USERWAYPOINT = false
local HAS_UNITGUID = false
local HAS_UNITTOKENFROMGUID = false
local HAS_UNITDISTSQ = false
local HAS_LOS = false
local HAS_CTIMER = false
local HAS_UNITXP3 = false
local HAS_SUPERWOW = false
local HAS_NAMPOWER = false

local unitxpTag
local nampowerVer

local RawGetPlayerFacing

local function detectClientMods()
	if type(GetPlayerFacing) == 'function' and NativeGetPlayerFacing == nil then
		NativeGetPlayerFacing = GetPlayerFacing
	end
	HAS_CLASSICAPI = (type(NativeGetPlayerFacing) == 'function')
	HAS_CMAP = (type(C_Map) == 'table'
		and type(C_Map.GetPlayerMapPosition) == 'function'
		and type(C_Map.GetBestMapForUnit) == 'function')
	HAS_MAPINFO = (type(C_Map) == 'table' and type(C_Map.GetMapInfo) == 'function')
	HAS_MAPWORLDSIZE = (type(C_Map) == 'table'
		and type(C_Map.GetMapWorldSize) == 'function')
	HAS_USERWAYPOINT = (type(C_Map) == 'table'
		and type(C_Map.HasUserWaypoint) == 'function'
		and type(C_Map.GetUserWaypointPositionForMap) == 'function')
	HAS_UNITGUID = (type(UnitGUID) == 'function')
	HAS_UNITTOKENFROMGUID = (type(UnitTokenFromGUID) == 'function')
	HAS_UNITDISTSQ = (type(UnitDistanceSquared) == 'function')
	HAS_LOS = (type(UnitInLineOfSight) == 'function')
	HAS_CTIMER = (type(C_Timer) == 'table' and type(C_Timer.NewTicker) == 'function')
	HAS_UNITXP3 = (type(UnitXP) == 'function') and pcall(UnitXP, 'nop', 'nop')
	if HAS_UNITXP3 then
		local ok, tag = pcall(UnitXP, 'version', 'tag')
		if ok and tag then unitxpTag = tag end
	end
	HAS_SUPERWOW = (SUPERWOW_VERSION ~= nil)
	HAS_NAMPOWER = (type(GetNampowerVersion) == 'function' and type(GetUnitGUID) == 'function')
	if HAS_NAMPOWER then
		local ok, maj, min, pat = pcall(GetNampowerVersion)
		if ok and maj then
			nampowerVer = format('%s.%s.%s', tostring(maj), tostring(min or 0), tostring(pat or 0))
		end
	end
end

---------------------------------------------
-- Useful functions
---------------------------------------------

local function round(num, idp)
	local mult = 10 ^ (idp or 0)
	return floor(num * mult + 0.5) / mult
end

local function createCardinalDirection(direction)
	local fontFrame = CreateFrame('Frame', 'MapOfScars' .. direction, compass)
	fontFrame:SetWidth(340)
	fontFrame:SetHeight(30)
	fontFrame:SetPoint('CENTER', compass)
	fontFrame.font = compass:CreateFontString('MapOfScars' .. direction .. 'Font', 'ARTWORK', 'GameFontNormal')
	fontFrame.font:SetFont([[Interface\AddOns\MapOfScars\Futura-Condensed-Normal.TTF]], 19)
	fontFrame.font:SetTextColor(0.8, 0.8, 0.8, OPACITY_LABELS)
	fontFrame.font:SetText(direction)
	fontFrame.font:SetPoint('CENTER', fontFrame, 'CENTER', 0, 0)
	return fontFrame
end

local function acquirePOIIcon(ID, texture, width, height)
	local frame = framePool[ID]
	local icon = texture or DEFAULT_UNIT_TEXTURE
	local w = width or 32
	local h = height or 32

	if not frame then
		frame = CreateFrame('Frame', nil, compass)
		frame.ID = ID
		frame.texture = frame:CreateTexture(nil, 'OVERLAY')
		frame.texture:SetAllPoints(frame)
		frame.texture:SetBlendMode('BLEND')
		frame.texture:SetVertexColor(1, 1, 1, 1)
		frame.distText = frame:CreateFontString(nil, 'OVERLAY', 'GameFontNormalSmall')
		frame.distText:SetPoint('TOP', frame, 'BOTTOM', 0, -1)
		frame.distText:SetTextColor(1, 0.9, 0.5, 0.9)
		frame:SetFrameStrata('HIGH')
		framePool[ID] = frame
	end

	-- Cancel any active UIFrameFadeOut and reset alpha/dimensions
	if UIFrameFadeRemoveFrame then
		UIFrameFadeRemoveFrame(frame)
	end
	frame:SetAlpha(1.0)
	frame.width = w
	frame.height = h
	frame:SetWidth(w)
	frame:SetHeight(h)
	frame.texture:SetTexture(icon)
	frame.distText:SetText('')
	frame.distText:Hide()
	frame:SetPoint('CENTER', compass)
	frame:Hide()
	return frame
end

local function createCompass()
	if compass then return end
	compass = CreateFrame('Frame', 'MapOfScars', UIParent)
	compass:SetWidth(512)
	compass:SetHeight(64)
	compass:SetPoint('TOP', 0, -30)
	compass.texture = compass:CreateTexture('MapOfScarsBg')
	compass.texture:SetAllPoints(compass)
	compass.texture:SetTexture([[Interface\AddOns\MapOfScars\Compass-512]])
	compass.texture:SetBlendMode('BLEND')
	compass.texture:SetVertexColor(0.9, 0.9, 1, OPACITY_COMPASS)

	compass.north = createCardinalDirection('N')
	compass.south = createCardinalDirection('S')
	compass.west = createCardinalDirection('W')
	compass.east = createCardinalDirection('E')
end

-- Resolve a usable zone uiMapID, falling back to parentMapID if a subzone has no world rect.
local function getBestZoneMapID()
	if not HAS_CMAP then return nil end
	local uiMapID = C_Map.GetBestMapForUnit('player')
	if not uiMapID then return nil end

	local cached = parentMapCache[uiMapID]
	if cached then return cached end

	if HAS_MAPWORLDSIZE and HAS_MAPINFO then
		local w = C_Map.GetMapWorldSize(uiMapID)
		if not w then
			local info = C_Map.GetMapInfo(uiMapID)
			if info and info.parentMapID and info.parentMapID ~= 0 and info.parentMapID ~= 947 then
				parentMapCache[uiMapID] = info.parentMapID
				return info.parentMapID
			end
		end
	end
	parentMapCache[uiMapID] = uiMapID
	return uiMapID
end

local function getMapWorldSizeCached(uiMapID)
	if not HAS_MAPWORLDSIZE or not uiMapID then return nil, nil end
	local w = mapWidthCache[uiMapID]
	if w ~= nil then
		if w == false then return nil, nil end
		return w, mapHeightCache[uiMapID]
	end
	local rw, rh = C_Map.GetMapWorldSize(uiMapID)
	if rw and rh and rw > 0 and rh > 0 then
		mapWidthCache[uiMapID] = rw
		mapHeightCache[uiMapID] = rh
		return rw, rh
	end
	mapWidthCache[uiMapID] = false
	return nil, nil
end

-- Map-percent position of any unit. Prefers ClassicAPI's C_Map with a
-- reusable Vector2D buffer (zero per-frame table allocations).
local function getUnitMapPosition(unit)
	if HAS_CMAP then
		local uiMapID = getBestZoneMapID()
		if uiMapID then
			local buf = (unit == 'player') and playerPosBuf or unitPosBuf
			local ok, pos = pcall(C_Map.GetPlayerMapPosition, uiMapID, unit, buf)
			if ok and pos then
				if unit == 'player' then
					playerPosBuf = pos
				else
					unitPosBuf = pos
				end
				local ux, uy = pos:GetXY()
				if ux and uy then
					return round(ux * 100, 3), round(uy * 100, 3)
				end
			end
		end
		return nil
	end

	local ok, ux, uy = pcall(StockGetPlayerMapPosition, unit)
	if ok and ux and uy and (ux ~= 0 or uy ~= 0) then
		return round(ux * 100, 3), round(uy * 100, 3)
	end
	return nil
end

local function getPlayerPosition()
	local px, py = getUnitMapPosition('player')
	if px and py then
		return px, py
	end
	local x, y = StockGetPlayerMapPosition('player')
	return round((x or 0) * 100, 3), round((y or 0) * 100, 3)
end

-- Distance for fixed x/y POIs (minimap pings, user waypoints).
-- Uses ClassicAPI's C_Map.GetMapWorldSize when available for real yard distance.
-- Returns: dist, isYards
local function getFixedDistance(x, y)
	local px = playerX or 0
	local py = playerY or 0
	local dx = x - px
	local dy = y - py
	if HAS_MAPWORLDSIZE and HAS_CMAP then
		local uiMapID = getBestZoneMapID()
		local w, h = getMapWorldSizeCached(uiMapID)
		if w and h then
			local dxYards = (dx / 100) * w
			local dyYards = (dy / 100) * h
			return sqrt(dxYards * dxYards + dyYards * dyYards), true
		end
	end
	return sqrt(dx * dx + dy * dy), false
end

-- Distance (yards when available) + line-of-sight for a tracked unit.
-- Returns: dist, hidden, isYards
local function getUnitDistanceAndLOS(unit, fallbackX, fallbackY)
	local dist, hidden
	local isYards = false

	if HAS_UNITDISTSQ then
		local ok, distSq, checked = pcall(UnitDistanceSquared, unit)
		if ok and checked and distSq then
			dist = sqrt(distSq)
			isYards = true
		end
	end
	if not dist and HAS_UNITXP3 then
		local ok, d = pcall(UnitXP, 'distanceBetween', 'player', unit)
		if ok and d then
			dist = d
			isYards = true
		end
	end
	if not dist then
		dist, isYards = getFixedDistance(fallbackX or 0, fallbackY or 0)
	end

	if HAS_LOS then
		local ok, visible = pcall(UnitInLineOfSight, unit)
		hidden = ok and (visible == false)
	elseif HAS_UNITXP3 then
		local ok, inSight = pcall(UnitXP, 'inSight', 'camera', unit)
		hidden = ok and (not inSight)
	else
		hidden = false
	end

	return dist, hidden, isYards
end

-- Resolve a unit's GUID and whether the client accepts raw GUIDs as unit tokens.
-- Returns: guidOrNil, directGuidSupported
local function getUnitGUID(unit)
	if HAS_SUPERWOW then
		local _, g = UnitExists(unit)
		if g then return g, true end
	elseif HAS_NAMPOWER then
		local ok, g = pcall(GetUnitGUID, unit)
		if ok and g then return g, true end
	elseif HAS_UNITGUID then
		local ok, g = pcall(UnitGUID, unit)
		if ok and g then return g, false end
	end
	return nil, false
end

---------------------------------------------
-- Facing: native when available, hack as fallback
---------------------------------------------

local playerModel
local function LegacyGetPlayerFacing()
	local map
	if not MapOfScarsGetPlayerFacing then
		map = CreateFrame('Minimap', 'MapOfScarsGetPlayerFacing', UIParent)
		map:SetWidth(0)
		map:SetHeight(0)
		map:SetPoint('TOPRIGHT', 0, 0)
		map:Show()
	else
		map = MapOfScarsGetPlayerFacing
	end

	if not playerModel then
		local children = { map:GetChildren() }
		for _, v in ipairs(children) do
			if v:GetFrameType() == 'Model' then
				local model = v
				if not model:GetName() then
					local modelPath = model:GetModel()
					if modelPath and strfind(modelPath, 'Minimap\\MinimapArrow') then
						playerModel = model
					end
					model:SetModelScale(0)
				end
			end
		end
	end

	if not playerModel then
		return 0
	end
	return playerModel:GetFacing()
end

local function updateFacingProvider()
	if HAS_CLASSICAPI then
		RawGetPlayerFacing = NativeGetPlayerFacing
	else
		RawGetPlayerFacing = LegacyGetPlayerFacing
	end
end

local function getPlayerFacing()
	if not RawGetPlayerFacing then return 0 end
	local angle = threeHalfPi - RawGetPlayerFacing()
	if angle < 0 then
		return angle + twoPi
	end
	return angle
end

-- Angle from player's facing to a target map coordinate (x, y), normalized to [-pi, pi].
-- Map coords: +x is East, +y is South; playerAngle: 0=East, pi/2=South, pi=West, 3pi/2=North.
local function getPlayerFacingAngle(x, y)
	local px = playerX or 0
	local py = playerY or 0
	local diff = arctan2(y - py, x - px) - playerAngle
	while diff > pi do
		diff = diff - twoPi
	end
	while diff < -pi do
		diff = diff + twoPi
	end
	return diff
end

local function hideOtherCardinals(cardinal)
	compass.north.font:Hide()
	compass.south.font:Hide()
	compass.west.font:Hide()
	compass.east.font:Hide()
	cardinal.font:Show()
end

local function setCardinalDirections()
	if playerAngle <= quarterPi then
		compass.east:SetPoint('CENTER', compass, 'CENTER', (-playerAngle) * 210, 0)
		hideOtherCardinals(compass.east)
	elseif playerAngle >= sevenQuarterPi then
		compass.east:SetPoint('CENTER', compass, 'CENTER', (twoPi - playerAngle) * 210, 0)
		hideOtherCardinals(compass.east)
	elseif playerAngle <= threeQuarterPi and playerAngle > quarterPi then
		compass.south:SetPoint('CENTER', compass, 'CENTER', (halfPi - playerAngle) * 210, 0)
		hideOtherCardinals(compass.south)
	elseif playerAngle <= fiveQuarterPi and playerAngle > threeQuarterPi then
		compass.west:SetPoint('CENTER', compass, 'CENTER', (pi - playerAngle) * 210, 0)
		hideOtherCardinals(compass.west)
	else
		compass.north:SetPoint('CENTER', compass, 'CENTER', (threeHalfPi - playerAngle) * 210, 0)
		hideOtherCardinals(compass.north)
	end
end

---------------------------------------------
-- POI handling
---------------------------------------------

local function removePOI(index)
	local poi = POITable[index]
	if not poi then return end
	if poi.frame then
		poi.frame:Hide()
	end
	POITable[index] = nil
end

local function setPOIIcons(elapsed)
	for index, poi in pairs(POITable) do
		local skip = false

		if poi.expire and poi.time then
			poi.time = poi.time + elapsed
			if poi.time > poi.expire then
				if poi.frame then
					UIFrameFadeOut(poi.frame, FADE_OUT, 1.0, 0.0)
				end
				POITable[index] = nil
				skip = true
			end
		end

		if poi.frame and not skip then
			if poi.hiddenLOS then
				poi.frame:Hide()
			else
				local angle = getPlayerFacingAngle(poi.x, poi.y)
				local visible = false
				if angle < quarterPi and angle > -quarterPi then
					visible = true
				elseif poi.sticky then
					if angle > quarterPi then
						angle = quarterPi
					elseif angle < -quarterPi then
						angle = -quarterPi
					end
					visible = true
				end

				if visible then
					poi.frame:SetPoint('CENTER', compass, 'CENTER', angle * 210, 0)
					local factor = poi.dist or 0
					if factor > 100 then factor = 100 end
					if factor < 0 then factor = 0 end
					local w = poi.frame.width - factor / 5
					local h = poi.frame.height - factor / 5
					if w < 8 then w = 8 end
					if h < 8 then h = 8 end
					poi.frame:SetWidth(w)
					poi.frame:SetHeight(h)

					if poi.isYards and poi.dist then
						poi.frame.distText:SetText(format('%dy', floor(poi.dist + 0.5)))
						poi.frame.distText:Show()
					else
						poi.frame.distText:Hide()
					end
					poi.frame:Show()
				else
					poi.frame:Hide()
				end
			end
		end
	end
end

local function updatePOIDistances()
	if not compassEnabled or next(POITable) == nil then return end

	for index, poi in pairs(POITable) do
		if poi.unit then
			-- When tracking via ClassicAPI UnitGUID + UnitTokenFromGUID (without SuperWoW/Nampower),
			-- re-resolve the live token if the original token shifted or was cleared.
			if poi.guid and HAS_UNITGUID and HAS_UNITTOKENFROMGUID then
				if not (UnitExists(poi.unit) and UnitGUID(poi.unit) == poi.guid) then
					local resolved = UnitTokenFromGUID(poi.guid)
					if resolved then
						poi.unit = resolved
					else
						removePOI(index)
					end
				end
			end

			if POITable[index] then
				if UnitExists(poi.unit) then
					local ux, uy = getUnitMapPosition(poi.unit)
					if ux and uy then
						poi.x, poi.y = ux, uy
					end
					poi.dist, poi.hiddenLOS, poi.isYards = getUnitDistanceAndLOS(poi.unit, poi.x, poi.y)
				else
					-- Tracked unit is gone (dead, out of range, or target cleared)
					removePOI(index)
				end
			end
		else
			poi.dist, poi.isYards = getFixedDistance(poi.x, poi.y)
		end
	end
end

local function addPOI(index, x, y, texture, width, height, sticky, expire)
	if not compass then return end
	local idx = index or 1
	if not POITable[idx] then
		POITable[idx] = {}
	end
	local poi = POITable[idx]
	poi.x = x
	poi.y = y
	poi.unit = nil
	poi.guid = nil
	poi.hiddenLOS = false
	poi.dist, poi.isYards = getFixedDistance(x, y)
	poi.sticky = sticky and true or nil
	if expire then
		poi.time = 0
		poi.expire = expire
	else
		poi.time = nil
		poi.expire = nil
	end
	poi.frame = acquirePOIIcon(idx, texture or DEFAULT_UNIT_TEXTURE, width or 24, height or 24)
end

-- Track a live unit instead of a fixed point.
local function addPOIForUnit(unit, texture, width, height, sticky, expire)
	if not compass or not unit or not UnitExists(unit) then return false end

	local guid, directGuid = getUnitGUID(unit)
	local index = guid or ('unit:' .. unit)
	local trackedToken = (directGuid and guid) or unit

	if not POITable[index] then
		POITable[index] = {}
	end
	local poi = POITable[index]

	local ux, uy = getUnitMapPosition(trackedToken)
	poi.x = ux or playerX or 0
	poi.y = uy or playerY or 0
	poi.unit = trackedToken
	poi.guid = (not directGuid and guid) or nil
	poi.dist, poi.hiddenLOS, poi.isYards = getUnitDistanceAndLOS(trackedToken, poi.x, poi.y)
	poi.sticky = sticky and true or nil
	if expire then
		poi.time = 0
		poi.expire = expire
	else
		poi.time = nil
		poi.expire = nil
	end
	poi.frame = acquirePOIIcon(index, texture or DEFAULT_UNIT_TEXTURE, width or 24, height or 24)
	return true
end

local function syncUserWaypoint()
	if not HAS_USERWAYPOINT or not HAS_CMAP or not compass then return end
	if not C_Map.HasUserWaypoint() then
		removePOI('waypoint')
		return
	end
	local uiMapID = getBestZoneMapID()
	if not uiMapID then
		removePOI('waypoint')
		return
	end
	local pos = C_Map.GetUserWaypointPositionForMap(uiMapID)
	if pos then
		local wx, wy = pos:GetXY()
		if wx and wy then
			addPOI('waypoint', round(wx * 100, 3), round(wy * 100, 3), DEFAULT_WAYPOINT_TEXTURE, 22, 22, true, nil)
			return
		end
	end
	removePOI('waypoint')
end

local function clearAllPOIs()
	for index in pairs(POITable) do
		removePOI(index)
	end
end

---------------------------------------------
-- Scripts & Events
---------------------------------------------

local tickerStarted = false

Addon:SetScript('OnUpdate', function()
	if not compass or not compassEnabled then return end
	playerAngle = getPlayerFacing()
	setCardinalDirections()

	if next(POITable) ~= nil then
		playerX, playerY = getPlayerPosition()
		if not HAS_CTIMER then
			updatePOIDistances()
		end
		setPOIIcons(arg1)
	end
end)

Addon:SetScript('OnEvent', function()
	if event == 'PLAYER_LOGIN' then
		detectClientMods()
		updateFacingProvider()
		createCompass()
		if HAS_USERWAYPOINT then
			Addon:RegisterEvent('USER_WAYPOINT_UPDATED')
			Addon:RegisterEvent('ZONE_CHANGED_NEW_AREA')
		end
		if HAS_CTIMER and not tickerStarted then
			C_Timer.NewTicker(0.2, updatePOIDistances)
			tickerStarted = true
		end
	elseif event == 'PLAYER_ENTERING_WORLD' then
		playerX, playerY = getPlayerPosition()
		playerAngle = getPlayerFacing()
		syncUserWaypoint()
	elseif event == 'USER_WAYPOINT_UPDATED' or event == 'ZONE_CHANGED_NEW_AREA' then
		syncUserWaypoint()
	elseif event == 'MINIMAP_PING' then
		if not compassEnabled then return end
		local x = arg2
		local y = arg3
		local pX, pY = getPlayerPosition()
		playerX, playerY = pX, pY
		x = pX + ((x * 100) / 2)
		y = pY + (-(y * 100) / 2)
		addPOI('ping', x, y, DEFAULT_PING_TEXTURE, 18, 18, true, 6)
	end
end)

Addon:RegisterEvent('PLAYER_LOGIN')
Addon:RegisterEvent('PLAYER_ENTERING_WORLD')
Addon:RegisterEvent('MINIMAP_PING')

---------------------------------------------
-- Slash commands & public API
---------------------------------------------

local function printStatus()
	local function line(name, has, note)
		local color = has and '|cff40ff40' or '|cffff4040'
		DEFAULT_CHAT_FRAME:AddMessage(color .. name .. ': ' .. (has and 'detected' or 'not detected') .. '|r' .. (note and ' - ' .. note or ''))
	end
	local capiVer = CLASSIC_API_VERSION and (' (v' .. tostring(CLASSIC_API_VERSION) .. ')') or ''
	local xpVer = unitxpTag and (' (' .. tostring(unitxpTag) .. ')') or ''
	local swowVer = SUPERWOW_VERSION and (' (' .. tostring(SUPERWOW_VERSION) .. ')') or ''
	local npVer = nampowerVer and (' (v' .. nampowerVer .. ')') or ''

	DEFAULT_CHAT_FRAME:AddMessage('|cffffd200MapOfScars|r mod status:')
	line('ClassicAPI' .. capiVer, HAS_CLASSICAPI, HAS_CLASSICAPI and 'using native GetPlayerFacing()' or 'using hidden-model facing hack')
	line('  - C_Map', HAS_CMAP, HAS_CMAP and 'unit POIs track any unit token (zero-alloc buffer)' or 'unit POIs limited to stock GetPlayerMapPosition')
	line('  - C_Map.GetMapWorldSize', HAS_MAPWORLDSIZE, HAS_MAPWORLDSIZE and 'fixed POIs/waypoints show real yard distance (cached)' or 'fixed POIs use map-percent distance')
	line('  - C_Map UserWaypoint', HAS_USERWAYPOINT, HAS_USERWAYPOINT and 'auto-pinning map waypoints on compass' or 'waypoint pinning disabled')
	line('  - UnitGUID / TokenFromGUID', HAS_UNITGUID and HAS_UNITTOKENFROMGUID, (HAS_UNITGUID and HAS_UNITTOKENFROMGUID) and 'GUID fallback via nameplates/focus when SuperWoW/Nampower absent' or 'unavailable')
	line('  - UnitDistanceSquared', HAS_UNITDISTSQ, HAS_UNITDISTSQ and 'unit POI distance is real yards' or 'falls back to UnitXP_SP3 or map-percent')
	line('  - UnitInLineOfSight', HAS_LOS, HAS_LOS and 'unit POIs hide when occluded' or 'falls back to UnitXP_SP3 or disabled')
	line('  - C_Timer', HAS_CTIMER, HAS_CTIMER and 'POI distance/LoS refreshed 5x/sec via ticker' or 'refreshed every frame')
	line('UnitXP_SP3' .. xpVer, HAS_UNITXP3, (HAS_UNITDISTSQ and HAS_LOS) and 'installed (ClassicAPI covers distance/LoS)' or 'used as distance/LoS fallback')
	line('SuperWoW' .. swowVer, HAS_SUPERWOW, HAS_SUPERWOW and 'unit POIs keyed & queried directly by GUID' or 'inactive')
	line('Nampower' .. npVer, HAS_NAMPOWER, HAS_NAMPOWER and (HAS_SUPERWOW and 'installed (SuperWoW handles GUIDs)' or 'used for direct GetUnitGUID tracking') or 'inactive')
end

SLASH_MAPOFSCARSSTATUS1 = '/mosstatus'
SlashCmdList['MAPOFSCARSSTATUS'] = printStatus

SLASH_MAPOFSCARS1 = '/mos'
SlashCmdList['MAPOFSCARS'] = function(msg)
	local cmd = strlower(msg or '')
	-- Trim leading/trailing spaces
	local _, _, trimmed = string.find(cmd, '^%s*(.-)%s*$')
	cmd = trimmed or ''

	if cmd == '' or cmd == 'help' then
		DEFAULT_CHAT_FRAME:AddMessage('|cffffd200MapOfScars|r commands:')
		DEFAULT_CHAT_FRAME:AddMessage('  /mos track [unit] - pin a marker to a unit (default: target)')
		DEFAULT_CHAT_FRAME:AddMessage('  /mos clear - remove all markers')
		DEFAULT_CHAT_FRAME:AddMessage('  /mos toggle - show/hide the compass')
		DEFAULT_CHAT_FRAME:AddMessage('  /mosstatus - print detected client mods')
	elseif cmd == 'status' then
		printStatus()
	elseif cmd == 'clear' then
		clearAllPOIs()
		DEFAULT_CHAT_FRAME:AddMessage('|cffffd200MapOfScars:|r cleared all markers.')
	elseif cmd == 'toggle' then
		compassEnabled = not compassEnabled
		if compass then
			if compassEnabled then
				compass:Show()
			else
				compass:Hide()
			end
		end
		DEFAULT_CHAT_FRAME:AddMessage('|cffffd200MapOfScars:|r compass ' .. (compassEnabled and 'shown' or 'hidden') .. '.')
	else
		local _, _, unitArg = string.find(cmd, '^track%s*(.*)$')
		if unitArg ~= nil then
			local unit = (unitArg ~= '' and unitArg) or 'target'
			if addPOIForUnit(unit, DEFAULT_UNIT_TEXTURE, 24, 24, true) then
				DEFAULT_CHAT_FRAME:AddMessage('|cffffd200MapOfScars:|r tracking |cff40ff40' .. unit .. '|r.')
			else
				DEFAULT_CHAT_FRAME:AddMessage('|cffffd200MapOfScars:|r unit |cffff4040' .. unit .. '|r not found.')
			end
		else
			DEFAULT_CHAT_FRAME:AddMessage('|cffffd200MapOfScars:|r unknown command. Type /mos help.')
		end
	end
end

-- Expose helpers for macros / other addons
MapOfScars_AddPOIForUnit = addPOIForUnit
MapOfScars_ClearPOIs = clearAllPOIs
