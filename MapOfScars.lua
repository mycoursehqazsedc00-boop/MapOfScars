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
	                  * C_Map.GetPlayerMapPosition(uiMapID, unit) - map-percent
	                    position for any visible/synced unit (target, mouseover,
	                    nameplates, party/raid), independent of WorldMapFrame.
	                  * UnitDistanceSquared(unit) - real yard distance.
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
]]

local Addon = CreateFrame('Frame')
local compass

local POITable = {}
local framePool = {}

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
local DEFAULT_PING_TEXTURE = [[Interface\Minimap\Ping\ping2]]

local playerX, playerY = 0, 0
local playerAngle = 0
local compassEnabled = true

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
local HAS_UNITDISTSQ = false
local HAS_LOS = false
local HAS_CTIMER = false
local HAS_UNITXP3 = false
local HAS_SUPERWOW = false

local RawGetPlayerFacing

local function detectClientMods()
	if type(GetPlayerFacing) == 'function' and NativeGetPlayerFacing == nil then
		NativeGetPlayerFacing = GetPlayerFacing
	end
	HAS_CLASSICAPI = (type(NativeGetPlayerFacing) == 'function')
	HAS_CMAP = (type(C_Map) == 'table'
		and type(C_Map.GetPlayerMapPosition) == 'function'
		and type(C_Map.GetBestMapForUnit) == 'function')
	HAS_UNITDISTSQ = (type(UnitDistanceSquared) == 'function')
	HAS_LOS = (type(UnitInLineOfSight) == 'function')
	HAS_CTIMER = (type(C_Timer) == 'table' and type(C_Timer.NewTicker) == 'function')
	HAS_UNITXP3 = (type(UnitXP) == 'function') and pcall(UnitXP, 'nop', 'nop')
	HAS_SUPERWOW = (SUPERWOW_VERSION ~= nil)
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

-- Map-percent position of any unit. Prefers ClassicAPI's C_Map (works for
-- any visible/synced unit and is independent of WorldMapFrame).
local function getUnitMapPosition(unit)
	if HAS_CMAP then
		local uiMapID = C_Map.GetBestMapForUnit('player')
		if uiMapID then
			local ok, pos = pcall(C_Map.GetPlayerMapPosition, uiMapID, unit)
			if ok and pos then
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

-- Used to measure map-percent distance for raw x/y POI points (minimap pings)
local function getDistanceTo(x, y)
	local px = playerX or 0
	local py = playerY or 0
	return sqrt((x - px) ^ 2 + (y - py) ^ 2)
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
		dist = getDistanceTo(fallbackX or 0, fallbackY or 0)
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

-- Angle from player's facing to a target map coordinate (x, y)
local function getPlayerFacingAngle(x, y)
	local px = playerX or 0
	local py = playerY or 0
	local pAngle = playerAngle

	local angle = arctan2(x - px, y - py)
	if angle > halfPi then
		angle = angle - halfPi
	else
		angle = halfPi - angle
	end

	if px < x and py > y then
		angle = twoPi - angle
		if angle > threeHalfPi and pAngle < halfPi then
			angle = angle - twoPi
		end
	elseif px < x and py < y then
		if pAngle > threeHalfPi then
			pAngle = pAngle - twoPi
		end
	end

	return angle - pAngle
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
			if UnitExists(poi.unit) then
				local ux, uy = getUnitMapPosition(poi.unit)
				if ux and uy then
					poi.x, poi.y = ux, uy
				end
				poi.dist, poi.hiddenLOS, poi.isYards = getUnitDistanceAndLOS(poi.unit, poi.x, poi.y)
			else
				-- Tracked unit is gone (dead, out of range, or target cleared without SuperWoW)
				removePOI(index)
			end
		else
			poi.dist = getDistanceTo(poi.x, poi.y)
			poi.isYards = false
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
	poi.hiddenLOS = false
	poi.isYards = false
	poi.dist = getDistanceTo(x, y)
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

	local guid
	if HAS_SUPERWOW then
		local _, g = UnitExists(unit)
		guid = g
	end
	local index = guid or ('unit:' .. unit)
	local trackedToken = guid or unit

	if not POITable[index] then
		POITable[index] = {}
	end
	local poi = POITable[index]

	local ux, uy = getUnitMapPosition(trackedToken)
	poi.x = ux or playerX or 0
	poi.y = uy or playerY or 0
	poi.unit = trackedToken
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
		if HAS_CTIMER and not tickerStarted then
			C_Timer.NewTicker(0.2, updatePOIDistances)
			tickerStarted = true
		end
	elseif event == 'PLAYER_ENTERING_WORLD' then
		playerX, playerY = getPlayerPosition()
		playerAngle = getPlayerFacing()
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
	DEFAULT_CHAT_FRAME:AddMessage('|cffffd200MapOfScars|r mod status:')
	line('ClassicAPI', HAS_CLASSICAPI, HAS_CLASSICAPI and 'using native GetPlayerFacing()' or 'using hidden-model facing hack')
	line('  - C_Map', HAS_CMAP, HAS_CMAP and 'unit POIs track any unit token (target/mouseover/etc)' or 'unit POIs limited to stock GetPlayerMapPosition')
	line('  - UnitDistanceSquared', HAS_UNITDISTSQ, HAS_UNITDISTSQ and 'unit POI distance is real yards' or 'falls back to UnitXP_SP3 or map-percent')
	line('  - UnitInLineOfSight', HAS_LOS, HAS_LOS and 'unit POIs hide when occluded' or 'falls back to UnitXP_SP3 or disabled')
	line('  - C_Timer', HAS_CTIMER, HAS_CTIMER and 'POI distance/LoS refreshed 5x/sec via ticker' or 'refreshed every frame')
	line('UnitXP_SP3', HAS_UNITXP3, (HAS_UNITDISTSQ and HAS_LOS) and 'installed (ClassicAPI covers distance/LoS)' or 'used as distance/LoS fallback')
	line('SuperWoW', HAS_SUPERWOW, HAS_SUPERWOW and 'unit POIs keyed & queried by GUID' or 'unit POIs keyed by unit token')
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
