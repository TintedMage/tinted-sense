--!nolint FunctionUnused

-- Keeps keyboard lighting in sync with Noctalia's current primary palette color.
local ENABLED_KEY = "theme_keyboard_sync:enabled"
local LIGHTNESS_KEY = "theme_keyboard_sync:lightness"
local COLOR_KEY = "theme_keyboard_sync:color"
local KEYBOARD_SETTINGS_KEY = "theme_keyboard_sync:keyboard_settings"
local KEYBOARD_ROOT = "/sys/module/linuwu_sense/drivers/platform:acer-wmi/acer-wmi/four_zoned_kb"
local EFFECT_PATH = KEYBOARD_ROOT .. "/four_zone_mode"
local ZONES_PATH = KEYBOARD_ROOT .. "/per_zone_mode"

local enabled = false
local lightness = 50
local syncBusy = false
local syncAgain = false
local dataPath
local lightnessPath
local keyboardSettingsPath
local keyboardSettings
local keyboardSettingsJson
local keyboardSettingsSaveBusy = false
local keyboardSettingsSavePending
local syncThemeColor

local function trim(value)
	return (value or ""):match("^%s*(.-)%s*$")
end

local function splitCsv(value)
	local parts = {}
	for part in string.gmatch(value or "", "[^,]+") do
		table.insert(parts, trim(part))
	end
	return parts
end

local function parseColor(color)
	local hex = type(color) == "string" and color:match("^#?(%x%x%x%x%x%x)$")
	if not hex then
		return nil
	end
	return hex:upper(),
		tonumber(hex:sub(1, 2), 16),
		tonumber(hex:sub(3, 4), 16),
		tonumber(hex:sub(5, 6), 16)
end

local function normalizeColor(color, targetLightness)
	local hex, red, green, blue = parseColor(color)
	if not hex then
		return nil
	end
	if red == green and green == blue then
		return hex, red, green, blue
	end

	local r, g, b = red / 255, green / 255, blue / 255
	local maximum = math.max(r, g, b)
	local minimum = math.min(r, g, b)
	local delta = maximum - minimum
	local hue
	if maximum == r then
		hue = ((g - b) / delta) % 6
	elseif maximum == g then
		hue = (b - r) / delta + 2
	else
		hue = (r - g) / delta + 4
	end
	hue = (hue * 60) % 360

	local light = math.max(0, math.min(targetLightness, 100)) / 100
	local chroma = 1 - math.abs(2 * light - 1)
	local secondary = chroma * (1 - math.abs((hue / 60) % 2 - 1))
	local sectorRed, sectorGreen, sectorBlue
	if hue < 60 then
		sectorRed, sectorGreen, sectorBlue = chroma, secondary, 0
	elseif hue < 120 then
		sectorRed, sectorGreen, sectorBlue = secondary, chroma, 0
	elseif hue < 180 then
		sectorRed, sectorGreen, sectorBlue = 0, chroma, secondary
	elseif hue < 240 then
		sectorRed, sectorGreen, sectorBlue = 0, secondary, chroma
	elseif hue < 300 then
		sectorRed, sectorGreen, sectorBlue = secondary, 0, chroma
	else
		sectorRed, sectorGreen, sectorBlue = chroma, 0, secondary
	end
	local offset = light - chroma / 2
	red = math.floor((sectorRed + offset) * 255 + 0.5)
	green = math.floor((sectorGreen + offset) * 255 + 0.5)
	blue = math.floor((sectorBlue + offset) * 255 + 0.5)
	return string.format("%02X%02X%02X", red, green, blue), red, green, blue
end

local function parseEffect(value)
	local parts = splitCsv(value)
	if #parts ~= 7 then
		return nil
	end
	local values = {}
	for index, part in ipairs(parts) do
		values[index] = tonumber(part)
	end
	if not values[1] or values[1] < 0 or values[1] > 7
		or not values[2] or values[2] < 0 or values[2] > 9
		or not values[3] or values[3] < 0 or values[3] > 100
		or not values[4] or (values[4] ~= 0 and values[4] ~= 1 and values[4] ~= 2)
		or not values[5] or values[5] < 0 or values[5] > 255
		or not values[6] or values[6] < 0 or values[6] > 255
		or not values[7] or values[7] < 0 or values[7] > 255 then
		return nil
	end
	return values
end

local function parseZones(value)
	local parts = splitCsv(value)
	local brightness = tonumber(parts[5])
	if #parts ~= 5 or not brightness or brightness < 0 or brightness > 100 then
		return nil
	end
	for index = 1, 4 do
		if not parts[index]:match("^%x%x%x%x%x%x$") then
			return nil
		end
		parts[index] = parts[index]:upper()
	end
	parts[5] = tostring(math.floor(brightness))
	return parts
end

local function decodeKeyboardSettings(encoded)
	if type(encoded) ~= "string" then
		return nil
	end
	local decoded, err = noctalia.json.decode(encoded)
	if type(decoded) ~= "table" or decoded.version ~= 1 then
		if err then
			noctalia.log("Could not decode keyboard lighting preferences: " .. tostring(err))
		end
		return nil
	end
	local mode = tonumber(decoded.mode)
	local static = decoded.static
	if not mode or mode < 0 or mode > 7 or type(static) ~= "table" then
		return nil
	end
	local staticColor = type(static.color) == "string" and parseColor(static.color)
	local brightness = tonumber(static.brightness)
	if not staticColor or not brightness or brightness < 0 or brightness > 100
		or type(static.separateZones) ~= "boolean" or type(static.zoneColors) ~= "table" then
		return nil
	end
	local zoneColors = {}
	for index = 1, 4 do
		local color = type(static.zoneColors[index]) == "string" and parseColor(static.zoneColors[index])
		if not color then
			return nil
		end
		zoneColors[index] = color
	end

	local effects = {}
	if type(decoded.effects) == "table" then
		for effectMode = 1, 7 do
			local profile = decoded.effects[tostring(effectMode)]
			if type(profile) == "table" then
				local color = type(profile.color) == "string" and parseColor(profile.color)
				local speed = tonumber(profile.speed)
				local effectBrightness = tonumber(profile.brightness)
				local direction = tonumber(profile.direction)
				if not color or not speed or speed < 0 or speed > 9
					or not effectBrightness or effectBrightness < 0 or effectBrightness > 100
					or not direction or (direction ~= 1 and direction ~= 2) then
					return nil
				end
				effects[tostring(effectMode)] = {
					color = "#" .. color,
					speed = math.floor(speed + 0.5),
					brightness = math.floor(effectBrightness + 0.5),
					direction = math.floor(direction + 0.5),
				}
			end
		end
	end
	if mode > 0 and not effects[tostring(mode)] then
		return nil
	end
	local selectedZone = tonumber(decoded.selectedZone)
	return {
		version = 1,
		mode = math.floor(mode + 0.5),
		selectedZone = selectedZone and math.floor(math.max(1, math.min(selectedZone, 4)) + 0.5) or 1,
		static = {
			color = "#" .. staticColor,
			brightness = math.floor(brightness + 0.5),
			separateZones = static.separateZones,
			zoneColors = zoneColors,
		},
		effects = effects,
	}
end

local function persistEnabled()
	if not dataPath then
		return
	end
	local ok, err = noctalia.writeFile(dataPath, enabled and "true" or "false")
	if not ok then
		noctalia.log("Could not save keyboard theme sync state: " .. tostring(err))
	end
end

local function persistKeyboardSettings(encoded)
	if not keyboardSettingsPath then
		return
	end
	keyboardSettingsSavePending = encoded
	if keyboardSettingsSaveBusy then
		return
	end
	keyboardSettingsSaveBusy = true
	local function saveLatest()
		local latest = keyboardSettingsSavePending
		keyboardSettingsSavePending = nil
		if not latest then
			keyboardSettingsSaveBusy = false
			return
		end
		local accepted = noctalia.runAsync({
			"sh",
			"-c",
			"tmp=\"$2.tmp.$$\"; printf '%s\\n' \"$1\" > \"$tmp\" && mv \"$tmp\" \"$2\"",
			"tinted-sense-keyboard-settings",
			latest,
			keyboardSettingsPath,
		}, function(result)
			if result.exitCode ~= 0 then
				noctalia.log("Could not persist keyboard settings: " .. trim(result.stderr))
			end
			saveLatest()
		end, 5000)
		if not accepted then
			noctalia.log("Could not start keyboard settings persistence.")
			saveLatest()
		end
	end
	saveLatest()
end

local function persistLightness()
	if not lightnessPath then
		return
	end
	local ok, err = noctalia.writeFile(lightnessPath, tostring(lightness))
	if not ok then
		noctalia.log("Could not save keyboard theme lightness: " .. tostring(err))
	end
end

local function writeSequence(updates, index, succeeded, onComplete)
	local update = updates[index]
	if not update then
		onComplete(succeeded)
		return
	end
	local accepted = noctalia.runAsync({
		"sh",
		"-c",
		"printf '%s\\n' \"$1\" > \"$2\"",
		"tinted-sense-keyboard-write",
		update.value,
		update.path,
	}, function(result)
		local writeSucceeded = result.exitCode == 0
		if not writeSucceeded then
			noctalia.log("Could not update keyboard lighting: " .. trim(result.stderr))
		end
		writeSequence(updates, index + 1, succeeded and writeSucceeded, onComplete)
	end, 5000)
	if not accepted then
		noctalia.log("Could not start a keyboard lighting write.")
		writeSequence(updates, index + 1, false, onComplete)
	end
end

local function finishSync()
	syncBusy = false
	if enabled and syncAgain then
		syncAgain = false
		syncThemeColor()
	end
end

local function writeThemeUpdates(updates, color)
	writeSequence(updates, 1, true, function(allSucceeded)
		if allSucceeded then
			noctalia.state.set(COLOR_KEY, color)
		end
		finishSync()
	end)
end

local function buildAndWriteUpdates(themeColor, targetLightness, effectText, zonesText)
	local hex, red, green, blue = normalizeColor(themeColor, targetLightness)
	if not hex then
		noctalia.log("No valid primary color is available from the active Noctalia palette.")
		finishSync()
		return
	end

	local effect = parseEffect(effectText)
	local zones = parseZones(zonesText)
	local updates = {}
	if effect then
		effect[5], effect[6], effect[7] = red, green, blue
		local effectValues = {}
		for index, value in ipairs(effect) do
			effectValues[index] = tostring(value)
		end
		table.insert(updates, { path = EFFECT_PATH, value = table.concat(effectValues, ",") })
	end
	if zones and (not effect or effect[1] == 0) then
		for index = 1, 4 do
			zones[index] = hex
		end
		table.insert(updates, { path = ZONES_PATH, value = table.concat(zones, ",") })
	end
	if #updates == 0 then
		noctalia.log("No readable keyboard lighting attributes are available for theme sync.")
		finishSync()
		return
	end

	writeThemeUpdates(updates, "#" .. hex)
end

local function applySavedKeyboardSettings(settings, onComplete)
	if not settings then
		if onComplete then
			onComplete(false)
		end
		return
	end

	local function buildUpdates(effectText, zonesText)
		local currentEffect = parseEffect(effectText)
		local currentZones = parseZones(zonesText)
		local updates = {}
		if currentEffect then
			local mode = settings.mode
			local color, speed, brightness, direction
			if mode == 0 then
				local hex = settings.static.separateZones
						and settings.static.zoneColors[1]
					or settings.static.color:sub(2)
				local _, red, green, blue = parseColor(hex)
				color = { red, green, blue }
				speed = currentEffect[2]
				brightness = settings.static.brightness
				direction = currentEffect[4] == 1 and 1 or 2
			else
				local profile = settings.effects[tostring(mode)]
				local _, red, green, blue = parseColor(profile.color)
				color = { red, green, blue }
				speed = profile.speed
				brightness = profile.brightness
				direction = profile.direction
			end
			local effectValue = table.concat({
				tostring(mode),
				tostring(speed),
				tostring(brightness),
				tostring(direction),
				tostring(color[1]),
				tostring(color[2]),
				tostring(color[3]),
			}, ",")
			table.insert(updates, { path = EFFECT_PATH, value = effectValue })
		end
		if settings.mode == 0 and currentZones then
			local colors = {}
			for index = 1, 4 do
				local hex = settings.static.separateZones
						and settings.static.zoneColors[index]
					or settings.static.color:sub(2)
				colors[index] = hex
			end
			colors[5] = tostring(settings.static.brightness)
			table.insert(updates, { path = ZONES_PATH, value = table.concat(colors, ",") })
		end
		if #updates == 0 then
			noctalia.log("Saved keyboard profile cannot be applied because its sysfs controls are unavailable.")
			if onComplete then
				onComplete(false)
			end
			return
		end
		writeSequence(updates, 1, true, function(success)
			if onComplete then
				onComplete(success)
			end
		end)
	end

	local accepted = noctalia.readFileAsync(EFFECT_PATH, function(effectText)
		local acceptedZones = noctalia.readFileAsync(ZONES_PATH, function(zonesText)
			buildUpdates(effectText, zonesText)
		end)
		if not acceptedZones then
			buildUpdates(effectText, nil)
		end
	end)
	if not accepted then
		local acceptedZones = noctalia.readFileAsync(ZONES_PATH, function(zonesText)
			buildUpdates(nil, zonesText)
		end)
		if not acceptedZones then
			buildUpdates(nil, nil)
		end
	end
end

syncThemeColor = function()
	if not enabled then
		return
	end
	if syncBusy then
		syncAgain = true
		return
	end
	syncBusy = true
	local sourceColor = noctalia.getColor("primary")
	if not sourceColor then
		noctalia.log("Could not read the primary color from the active Noctalia palette.")
		finishSync()
		return
	end
	local targetLightness = lightness

	local accepted = noctalia.readFileAsync(EFFECT_PATH, function(effectText)
		local acceptedZones = noctalia.readFileAsync(ZONES_PATH, function(zonesText)
			buildAndWriteUpdates(sourceColor, targetLightness, effectText, zonesText)
		end)
		if not acceptedZones then
			buildAndWriteUpdates(sourceColor, targetLightness, effectText, nil)
		end
	end)
	if not accepted then
		local acceptedZones = noctalia.readFileAsync(ZONES_PATH, function(zonesText)
			buildAndWriteUpdates(sourceColor, targetLightness, nil, zonesText)
		end)
		if not acceptedZones then
			buildAndWriteUpdates(sourceColor, targetLightness, nil, nil)
		end
	end
end

local dataDir, dataDirError = noctalia.pluginDataDir()
if dataDir then
	dataPath = dataDir .. "/keyboard-theme-sync-enabled"
	lightnessPath = dataDir .. "/keyboard-theme-sync-lightness"
	keyboardSettingsPath = dataDir .. "/keyboard-lighting-settings.json"
	local savedState = noctalia.readFile(dataPath)
	enabled = trim(savedState) == "true"
	local savedLightnessText = noctalia.readFile(lightnessPath)
	local savedLightness = tonumber(trim(savedLightnessText))
	if savedLightness then
		lightness = math.floor(math.max(0, math.min(savedLightness, 100)) + 0.5)
	end
	keyboardSettingsJson = noctalia.readFile(keyboardSettingsPath)
	keyboardSettings = decodeKeyboardSettings(keyboardSettingsJson)
	if not keyboardSettings then
		keyboardSettingsJson = nil
	end
elseif dataDirError then
	noctalia.log("Could not locate plugin data directory: " .. tostring(dataDirError))
end
noctalia.state.set(ENABLED_KEY, enabled)
noctalia.state.set(LIGHTNESS_KEY, lightness)
if keyboardSettingsJson then
	noctalia.state.set(KEYBOARD_SETTINGS_KEY, keyboardSettingsJson)
end

noctalia.state.watch(ENABLED_KEY, function(value)
	if type(value) ~= "boolean" or value == enabled then
		return
	end
	enabled = value
	persistEnabled()
	if enabled then
		syncThemeColor()
	else
		applySavedKeyboardSettings(keyboardSettings)
	end
end)

noctalia.state.watch(LIGHTNESS_KEY, function(value)
	local nextLightness = tonumber(value)
	if not nextLightness then
		return
	end
	nextLightness = math.floor(math.max(0, math.min(nextLightness, 100)) + 0.5)
	if nextLightness == lightness then
		return
	end
	lightness = nextLightness
	persistLightness()
	if enabled then
		syncThemeColor()
	end
end)

noctalia.state.watch(KEYBOARD_SETTINGS_KEY, function(value)
	if type(value) ~= "string" or value == keyboardSettingsJson then
		return
	end
	local decoded = decodeKeyboardSettings(value)
	if not decoded then
		noctalia.log("Ignoring invalid keyboard lighting preferences.")
		return
	end
	keyboardSettings = decoded
	keyboardSettingsJson = value
	persistKeyboardSettings(value)
end)

if keyboardSettings then
	applySavedKeyboardSettings(keyboardSettings, function()
		if enabled then
			syncThemeColor()
		end
	end)
elseif enabled then
	syncThemeColor()
end

-- Noctalia resolves this global callback by entry convention.
function onIpc(event)
	if event == "sync" then
		syncThemeColor()
	end
end