--!nonstrict

-- Panel flow: probe optional sysfs controls, render the selected tab from local state,
-- then persist changes through the serialized async writer below.
local PROFILE_PATH = "/sys/firmware/acpi/platform_profile"
local PROFILE_CHOICES_PATH = "/sys/firmware/acpi/platform_profile_choices"
local MODULE_ROOTS = {
	"/sys/module/linuwu_sense/drivers/platform:acer-wmi/acer-wmi/predator_sense",
	"/sys/module/linuwu_sense/drivers/platform:acer-wmi/acer-wmi/nitro_sense",
}
local ACER_WMI_ROOT = "/sys/module/linuwu_sense/drivers/platform:acer-wmi/acer-wmi"
local KEYBOARD_ROOT = ACER_WMI_ROOT .. "/four_zoned_kb"
local TURBO_STATE_PATH = ACER_WMI_ROOT .. "/turbo_sense/turbo_state"
local DEFAULT_GPU_PCI_ADDRESS = "0000:01:00.0"
local LEGACY_GPU_STATUS_COMMAND = "cat /sys/bus/pci/devices/0000:01:00.0/power/runtime_status"
local DEFAULT_PRIME_RUN_COMMAND = "prime-run"
local BOOLEAN_ATTRIBUTES = {
	{
		key = "backlight_timeout",
		label = "Backlight timeout",
		description = "Switch keyboard lighting off after 30 seconds idle.",
	},
	{
		key = "battery_limiter",
		label = "Battery limiter",
		description = "Limit charging to help preserve battery health.",
	},
	{
		key = "boot_animation_sound",
		label = "Boot animation sound",
		description = "Enable or mute the custom boot animation sound.",
	},
	{ key = "lcd_override", label = "LCD override", description = "Reduce LCD latency and minimize ghosting." },
}
local USB_LIMITS = { 0, 10, 20, 30 }
local EFFECT_NAMES = { "Static", "Breathing", "Neon", "Wave", "Shifting", "Zoom", "Meteor", "Twinkling" }
local DIRECTIONS = { "Left to right", "Right to left" }
local ZONE_NAMES = { "Zone 1", "Zone 2", "Zone 3", "Zone 4" }

local paths = {}
local boolValues = {}
local boolAvailable = {}
local profileChoices = {}
local profileIndex = 0
local profileAvailable = false
local fanValues = { 0, 0 }
local fanAvailable = false
local fanWriteVersion = 0
local fanWriteBusy = false
local keyboardWriteVersion = 0
local keyboardWriteBusy = false
local keyboardSettingsJson = nil
local keyboardEffectProfiles = {}
local themeKeyboardSyncEnabled = false
local themeKeyboardLightness = 50
local themeKeyboardColor = nil
local activeTab = "power"
local showAllSettings = false
local calibrationRunning = false
local calibrationAvailable = false
local usbLimit = 0
local usbAvailable = false
local turboState = nil
local zoneColors = { "#FFFFFF", "#FFFFFF", "#FFFFFF", "#FFFFFF" }
local zoneBrightness = 100
local zoneAvailable = false
local separateZoneColors = false
local selectedZone = 1
local staticColor = "#FFFFFF"
local staticBrightness = 100
local effectColor = "#FFFFFF"
local effectMode = 0
local effectSpeed = 1
local effectBrightness = 100
local effectDirection = 2
local effectAvailable = false
local osdServiceState = "Not checked"
local osdServiceBusy = false
local loadGeneration = 0
local turboReadPending = false
local controlsLoaded = false
local panelOpen = false
local status = "Looking for Linuwu Sense controls..."
local statusIsError = false
local detectedCount = 0
local gpuPciAddress = DEFAULT_GPU_PCI_ADDRESS
local gpuStatusCommand = ""
local primeRunCommand = DEFAULT_PRIME_RUN_COMMAND
local gpuVendor = ""
local gpuModel = ""
local gpuNameGeneration = 0
local gpuRuntimeStatus = "Checking"
local gpuRuntimeDetail = ""
local gpuStatusPending = false
local primeRunApp = ""
local primeRunInputGeneration = 0
local primeRunBusy = false
local writeQueue = {}
local writeBusy = false
local render
local processWriteQueue
local updateGpuRuntimeStatus
local updateGpuName

-- Small pure helpers for normalizing and validating config/sysfs values.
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

local function clamp(value, minimum, maximum)
	return math.max(minimum, math.min(value, maximum))
end

local function isValidPciAddress(address)
	return type(address) == "string" and address:match("^%x%x%x%x:%x%x:%x%x%.%x$")
end

-- Parse quoted arguments into argv; never use a shell to interpret user-entered commands.
local function parseCommandLine(command)
	local arguments = {}
	local current = {}
	local quote = nil
	local escaping = false
	local started = false

	for index = 1, #command do
		local character = command:sub(index, index)
		if escaping then
			table.insert(current, character)
			escaping = false
			started = true
		elseif character == "\\" and quote ~= "'" then
			escaping = true
			started = true
		elseif quote then
			if character == quote then
				quote = nil
			else
				table.insert(current, character)
			end
		elseif character == "'" or character == '"' then
			quote = character
			started = true
		elseif character:match("%s") then
			if started then
				table.insert(arguments, table.concat(current))
				current = {}
				started = false
			end
		else
			table.insert(current, character)
			started = true
		end
	end

	if escaping or quote then
		return nil, "Finish the quoted or escaped argument."
	end
	if started then
		table.insert(arguments, table.concat(current))
	end
	if #arguments == 0 then
		return nil, "Enter a command."
	end
	return arguments
end

local function loadPluginSettings()
	local configuredGpuCommand = noctalia.getConfig("gpu_status_command")
	local configuredGpuAddress = noctalia.getConfig("gpu_pci_address")
	local configuredPrimeRun = noctalia.getConfig("prime_run_command")
	showAllSettings = noctalia.getConfig("show_all_settings") == true
	gpuPciAddress = type(configuredGpuAddress) == "string"
			and trim(configuredGpuAddress) ~= ""
			and string.lower(trim(configuredGpuAddress))
		or DEFAULT_GPU_PCI_ADDRESS
	gpuStatusCommand = type(configuredGpuCommand) == "string" and configuredGpuCommand or ""
	-- Treat the old hard-coded default as unset so the PCIe-address setting remains authoritative.
	if trim(gpuStatusCommand) == LEGACY_GPU_STATUS_COMMAND then
		gpuStatusCommand = ""
	end
	primeRunCommand = type(configuredPrimeRun) == "string" and configuredPrimeRun or DEFAULT_PRIME_RUN_COMMAND
end

local function setStatus(message, isError)
	status = message
	statusIsError = isError == true
end

local function writeAttribute(path, value, label, onSuccess, onFailure)
	table.insert(writeQueue, {
		path = path,
		value = value,
		label = label,
		onSuccess = onSuccess,
		onFailure = onFailure,
	})
	processWriteQueue()
end

-- Sysfs writes are serialized to avoid overlapping updates; values and paths remain
-- separate argv entries rather than being interpolated into the shell script.
processWriteQueue = function()
	if writeBusy or #writeQueue == 0 then
		return
	end

	local request = table.remove(writeQueue, 1)
	writeBusy = true
	setStatus("Updating " .. request.label .. "...", false)
	if panelOpen then
		render()
	end

	local finished = false
	local function complete(result)
		if finished then
			return
		end
		finished = true
		writeBusy = false
		if result.exitCode ~= 0 then
			if request.onFailure then
				request.onFailure()
			end
			local detail = trim(result.stderr)
			if result.timedOut then
				detail = "command timed out"
			elseif detail == "" then
				detail = "write failed"
			end
			setStatus(
				"Couldn't update " .. request.label .. ": " .. detail .. ". Check your Linuwu Sense sysfs permissions.",
				true
			)
		else
			if request.onSuccess then
				request.onSuccess()
			else
				setStatus(request.label .. " updated.", false)
			end
		end
		if panelOpen then
			render()
		end
		processWriteQueue()
	end

	local accepted = noctalia.runAsync({
		"sh",
		"-c",
		'printf \'%s\\n\' "$1" > "$2"',
		"linuwu-sense-write",
		request.value,
		request.path,
	}, complete, 5000)
	if not accepted then
		complete({
			exitCode = 1,
			stderr = "could not start asynchronous sysfs writer",
			timedOut = false,
		})
	end
end

local function rgbToHex(red, green, blue)
	return string.format("#%02X%02X%02X", red, green, blue)
end

local function hexToRgb(color)
	local hex = (color or ""):match("^#?(%x%x%x%x%x%x)$")
	if not hex then
		return nil, nil, nil
	end
	return tonumber(hex:sub(1, 2), 16), tonumber(hex:sub(3, 4), 16), tonumber(hex:sub(5, 6), 16)
end

local function copyZoneColors(colors)
	local copied = {}
	for index = 1, 4 do
		copied[index] = colors[index]
	end
	return copied
end

local function saveCurrentEffectProfile()
	if effectMode == 0 then
		return
	end
	keyboardEffectProfiles[tostring(effectMode)] = {
		color = effectColor,
		speed = effectSpeed,
		brightness = effectBrightness,
		direction = effectDirection,
	}
end

local function currentKeyboardSettings()
	saveCurrentEffectProfile()
	return {
		version = 1,
		mode = effectMode,
		selectedZone = selectedZone,
		static = {
			color = staticColor,
			brightness = staticBrightness,
			separateZones = separateZoneColors,
			zoneColors = copyZoneColors(zoneColors),
		},
		effects = keyboardEffectProfiles,
	}
end

local function persistKeyboardSettings()
	local encoded, err = noctalia.json.encode(currentKeyboardSettings())
	if not encoded then
		noctalia.log("Could not encode keyboard lighting preferences: " .. tostring(err))
		return
	end
	keyboardSettingsJson = encoded
	noctalia.state.set("theme_keyboard_sync:keyboard_settings", encoded)
end

local function restoreKeyboardSettings(encoded)
	if type(encoded) ~= "string" then
		return false
	end
	local decoded, err = noctalia.json.decode(encoded)
	if type(decoded) ~= "table" or decoded.version ~= 1 then
		if err then
			noctalia.log("Could not decode saved keyboard lighting preferences: " .. tostring(err))
		end
		return false
	end

	local static = decoded.static
	if type(static) == "table" then
		if type(static.color) == "string" and hexToRgb(static.color) then
			staticColor = static.color
		end
		if tonumber(static.brightness) then
			staticBrightness = clamp(math.floor(tonumber(static.brightness) + 0.5), 0, 100)
			zoneBrightness = staticBrightness
		end
		separateZoneColors = static.separateZones == true
		if type(static.zoneColors) == "table" then
			for index = 1, 4 do
				local color = static.zoneColors[index]
				if type(color) == "string" and hexToRgb(color) then
					zoneColors[index] = color
				end
			end
		end
	end
	if tonumber(decoded.selectedZone) then
		selectedZone = clamp(math.floor(tonumber(decoded.selectedZone) + 0.5), 1, 4)
	end

	keyboardEffectProfiles = {}
	if type(decoded.effects) == "table" then
		for mode = 1, 7 do
			local profile = decoded.effects[tostring(mode)]
			if type(profile) == "table" then
				local validColor = type(profile.color) == "string" and hexToRgb(profile.color) ~= nil
				if validColor then
					keyboardEffectProfiles[tostring(mode)] = {
						color = profile.color,
						speed = clamp(math.floor((tonumber(profile.speed) or effectSpeed) + 0.5), 0, 9),
						brightness = clamp(math.floor((tonumber(profile.brightness) or effectBrightness) + 0.5), 0, 100),
						direction = clamp(math.floor((tonumber(profile.direction) or effectDirection) + 0.5), 1, 2),
					}
				end
			end
		end
	end

	local mode = tonumber(decoded.mode)
	if mode then
		effectMode = clamp(math.floor(mode + 0.5), 0, 7)
	end
	if effectMode > 0 then
		local profile = keyboardEffectProfiles[tostring(effectMode)]
		if profile then
			effectColor = profile.color
			effectSpeed = profile.speed
			effectBrightness = profile.brightness
			effectDirection = profile.direction
		end
	end
	return true
end

local function parseFan(value)
	local parts = splitCsv(value)
	if #parts ~= 2 then
		return nil, nil
	end
	local cpu = tonumber(parts[1])
	local gpu = tonumber(parts[2])
	if not cpu or not gpu or cpu < 0 or cpu > 100 or gpu < 0 or gpu > 100 then
		return nil, nil
	end
	return cpu, gpu
end

-- A control is available only after its current sysfs value passes validation. This keeps
-- unsupported attributes hidden on models that expose only part of the driver interface.
local function applyControls(results)
	paths = {}
	detectedCount = 0
	for _, attribute in ipairs({
		"fan_speed",
		"battery_calibration",
		"usb_charging",
		"backlight_timeout",
		"battery_limiter",
		"boot_animation_sound",
		"lcd_override",
	}) do
		paths[attribute] = nil
	end
	local choicesText = results.profile_choices
	local currentProfile = results.profile_current
	profileChoices = {}
	if choicesText then
		for choice in string.gmatch(choicesText, "%S+") do
			table.insert(profileChoices, choice)
		end
	end
	profileAvailable = currentProfile ~= nil and #profileChoices > 0
	profileIndex = 0
	if currentProfile then
		for index, choice in ipairs(profileChoices) do
			if choice == currentProfile then
				profileIndex = index - 1
				break
			end
		end
	end
	if profileAvailable then
		detectedCount = detectedCount + 1
	end

	fanAvailable = false
	for index, root in ipairs(MODULE_ROOTS) do
		local value = results["module" .. index .. ".fan_speed"]
		if value and not fanAvailable then
			local cpu, gpu = parseFan(value)
			if cpu and gpu then
				paths.fan_speed = root .. "/fan_speed"
				fanValues = { cpu, gpu }
				fanAvailable = true
				detectedCount = detectedCount + 1
			end
		end
	end

	for _, attribute in ipairs(BOOLEAN_ATTRIBUTES) do
		boolAvailable[attribute.key] = false
		for index, root in ipairs(MODULE_ROOTS) do
			local value = results["module" .. index .. "." .. attribute.key]
			if value == "0" or value == "1" then
				paths[attribute.key] = root .. "/" .. attribute.key
				boolValues[attribute.key] = value == "1"
				boolAvailable[attribute.key] = true
				detectedCount = detectedCount + 1
				break
			end
		end
	end

	calibrationAvailable = false
	for index, root in ipairs(MODULE_ROOTS) do
		local value = results["module" .. index .. ".battery_calibration"]
		if value == "0" or value == "1" then
			paths.battery_calibration = root .. "/battery_calibration"
			calibrationRunning = value == "1"
			calibrationAvailable = true
			detectedCount = detectedCount + 1
			break
		end
	end

	usbAvailable = false
	for index, root in ipairs(MODULE_ROOTS) do
		local value = tonumber(results["module" .. index .. ".usb_charging"])
		for _, limit in ipairs(USB_LIMITS) do
			if value == limit then
				paths.usb_charging = root .. "/usb_charging"
				usbLimit = limit
				usbAvailable = true
				detectedCount = detectedCount + 1
				break
			end
		end
		if usbAvailable then
			break
		end
	end

	zoneAvailable = false
	-- per_zone_mode is four six-digit RGB colors followed by a brightness percentage.
	local zoneValue = results.per_zone_mode
	if zoneValue then
		local parts = splitCsv(zoneValue)
		local valid = #parts == 5
			and parts[5] ~= nil
			and tonumber(parts[5]) ~= nil
			and tonumber(parts[5]) >= 0
			and tonumber(parts[5]) <= 100
		for index = 1, 4 do
			if not parts[index] or not parts[index]:match("^%x%x%x%x%x%x$") then
				valid = false
			end
		end
		if valid then
			paths.per_zone_mode = KEYBOARD_ROOT .. "/per_zone_mode"
			for index = 1, 4 do
				local color = parts[index]
				zoneColors[index] = "#" .. color:upper()
			end
			zoneBrightness = math.floor(tonumber(parts[5]))
			zoneAvailable = true
			detectedCount = detectedCount + 1
		end
	end

	effectAvailable = false
	-- four_zone_mode uses seven comma-separated fields: mode, speed, brightness,
	-- direction, then the red/green/blue channels.
	local effectValue = results.four_zone_mode
	if effectValue then
		local parts = splitCsv(effectValue)
		local values = {}
		if #parts == 7 then
			for index, part in ipairs(parts) do
				values[index] = tonumber(part)
			end
		end
		if
			#values == 7
			and values[1]
			and values[1] >= 0
			and values[1] <= 7
			and values[2]
			and values[2] >= 0
			and values[2] <= 9
			and values[3]
			and values[3] >= 0
			and values[3] <= 100
			and values[4]
			and (values[4] == 0 or values[4] == 1 or values[4] == 2)
			and values[5]
			and values[5] >= 0
			and values[5] <= 255
			and values[6]
			and values[6] >= 0
			and values[6] <= 255
			and values[7]
			and values[7] >= 0
			and values[7] <= 255
		then
			paths.four_zone_mode = KEYBOARD_ROOT .. "/four_zone_mode"
			effectMode = math.floor(values[1])
			effectSpeed = math.floor(values[2])
			effectBrightness = math.floor(values[3])
			-- 1 maps to left-to-right; 0 and 2 map to right-to-left in the UI.
			effectDirection = values[4] == 1 and 1 or 2
			effectColor = rgbToHex(math.floor(values[5]), math.floor(values[6]), math.floor(values[7]))
			effectAvailable = true
			detectedCount = detectedCount + 1
		end
	end

	local turboValue = results.turbo_state
	if turboValue == "0" then
		turboState = false
	elseif turboValue == "1" then
		turboState = true
	else
		turboState = nil
	end
	if turboState ~= nil then
		detectedCount = detectedCount + 1
	end
	if zoneAvailable then
		staticColor = zoneColors[1]
		staticBrightness = zoneBrightness
	elseif effectAvailable then
		staticColor = effectColor
		staticBrightness = effectBrightness
	end
	if keyboardSettingsJson then
		restoreKeyboardSettings(keyboardSettingsJson)
	elseif effectMode > 0 then
		saveCurrentEffectProfile()
	end

	if detectedCount > 0 then
		setStatus(
			"Detected " .. tostring(detectedCount) .. " available controls. Changes apply directly to sysfs.",
			false
		)
	else
		setStatus(
			"No valid sysfs values were read. Check the module paths and this user's read permissions, then refresh.",
			true
		)
	end
end

local function loadControls()
	loadGeneration = loadGeneration + 1
	local generation = loadGeneration
	local requests = {}
	local function addRequest(key, path)
		table.insert(requests, { key = key, path = path })
	end

	addRequest("profile_choices", PROFILE_CHOICES_PATH)
	addRequest("profile_current", PROFILE_PATH)
	for index, root in ipairs(MODULE_ROOTS) do
		for _, attribute in ipairs({
			"fan_speed",
			"battery_calibration",
			"usb_charging",
			"backlight_timeout",
			"battery_limiter",
			"boot_animation_sound",
			"lcd_override",
		}) do
			addRequest("module" .. index .. "." .. attribute, root .. "/" .. attribute)
		end
	end
	addRequest("per_zone_mode", KEYBOARD_ROOT .. "/per_zone_mode")
	addRequest("four_zone_mode", KEYBOARD_ROOT .. "/four_zone_mode")
	addRequest("turbo_state", TURBO_STATE_PATH)

	paths = {}
	detectedCount = 0
	controlsLoaded = false
	profileAvailable = false
	fanAvailable = false
	calibrationAvailable = false
	usbAvailable = false
	zoneAvailable = false
	effectAvailable = false
	for _, attribute in ipairs(BOOLEAN_ATTRIBUTES) do
		boolAvailable[attribute.key] = false
	end
	setStatus("Scanning hardware attributes asynchronously...", false)
	render()

	-- Read one path at a time; refresh generations prevent an older scan replacing newer state.
	local results = {}
	local function readAt(index)
		if generation ~= loadGeneration then
			return
		end
		local request = requests[index]
		if not request then
			applyControls(results)
			controlsLoaded = true
			if panelOpen then
				render()
			end
			return
		end

		local finished = false
		local function finish(contents)
			if finished then
				return
			end
			finished = true
			if generation ~= loadGeneration then
				return
			end
			results[request.key] = contents ~= nil and trim(contents) or nil
			readAt(index + 1)
		end
		local accepted = noctalia.readFileAsync(request.path, function(contents, _err)
			finish(contents)
		end)
		if not accepted then
			finish(nil)
		end
	end
	readAt(1)
end

local function card(title, subtitle, glyph, children, flexGrow)
	local header = {
		ui.row({ width = 34, height = 34, fill = "primary/0.14", radius = 11, align = "center", justify = "center" }, {
			ui.glyph({ name = glyph, size = 17, color = "primary" }),
		}),
		ui.column({ gap = 2, flexGrow = 1 }, {
			ui.label({ text = title, fontWeight = "semibold", color = "on_surface" }),
			ui.label({ text = subtitle, fontSize = 12, color = "on_surface_variant" }),
		}),
	}
	local content = {
		ui.row({ gap = 10, align = "center" }, header),
		ui.separator({ thickness = 1, color = "outline_variant/0.4", spacing = 2 }),
	}
	for _, child in ipairs(children) do
		table.insert(content, child)
	end
	return ui.column({
		gap = 12,
		align = "stretch",
		flexGrow = flexGrow,
		minWidth = 0,
		padding = 14,
		fill = "surface_container/0.55",
		radius = 16,
		border = "outline_variant/0.35",
		borderWidth = 1,
	}, content)
end

local function unavailable(text)
	return ui.row({ gap = 8, align = "center" }, {
		ui.glyph({ name = "info-circle", size = 15, color = "on_surface_variant" }),
		ui.label({ text = text, color = "on_surface_variant", flexGrow = 1, maxLines = 3 }),
	})
end

local function renderStatus()
	-- Routine updates stay out of the UI; this card is reserved for actionable errors.
	local detail = status
	return ui.column({
		gap = 8,
		padding = 14,
		fill = statusIsError and "error/0.12" or "primary/0.12",
		radius = 16,
		border = statusIsError and "error/0.28" or "primary/0.25",
		borderWidth = 1,
	}, {
		ui.row({ gap = 10, align = "center" }, {
			ui.glyph({
				name = statusIsError and "alert-triangle" or "device-laptop",
				size = 20,
				color = statusIsError and "error" or "primary",
			}),
			ui.label({
				text = "Hardware warning",
				fontWeight = "semibold",
				color = "error",
				flexGrow = 1,
			}),
		}),
		ui.label({ text = detail, color = "on_surface_variant", maxLines = 3 }),
	})
end

local function toggleTile(title, icon, enabled, callback)
	local color = enabled and "primary" or "on_surface_variant"
	return ui.column({
		gap = 4,
		height = 82,
		flexGrow = 1,
		minWidth = 0,
		padding = 8,
		align = "center",
		justify = "center",
		fill = enabled and "primary/0.16" or "surface_container/0.7",
		radius = 12,
		border = enabled and "primary/0.5" or "outline_variant/0.45",
		borderWidth = 1,
		onClick = callback,
		tooltip = enabled and (title .. " is enabled") or (title .. " is disabled"),
	}, {
		ui.glyph({ name = icon, size = 17, color = color }),
		ui.label({
			text = title,
			fontSize = 11,
			fontWeight = "medium",
			color = "on_surface",
			textAlign = "center",
			maxLines = 1,
		}),
		ui.label({ text = enabled and "On" or "Off", fontSize = 10, color = color, textAlign = "center" }),
	})
end

local function powerTile(title, icon, key, callback)
	return toggleTile(title, icon, boolValues[key] == true, callback)
end

local function colorField(label, color, callback, enabled)
	return ui.column({ gap = 6, align = "stretch" }, {
		ui.label({ text = label, fontSize = 12, color = "on_surface_variant" }),
		ui.colorPicker({
			value = color,
			inputs = "hex",
			enabled = enabled ~= false,
			opacity = enabled == false and 0.45 or 1,
			onChange = callback,
		}),
	})
end

local function valueSlider(label, value, suffix, minimum, maximum, callback)
	return ui.column({ gap = 6, align = "stretch" }, {
		ui.row({ align = "center", justify = "space_between" }, {
			ui.label({ text = label, color = "on_surface", fontWeight = "medium" }),
			ui.label({ text = tostring(value) .. suffix, color = "primary", fontWeight = "semibold" }),
		}),
		ui.slider({ min = minimum, max = maximum, step = 1, value = value, onChange = callback }),
	})
end

-- Prefer flexible widths here so the GPU/launcher row can use the panel's available space.
local function gpuPrimeRunRow()
	local gpuStatusColor = gpuRuntimeStatus:lower() == "suspended" and "primary" or "tertiary"
	return ui.row({
		key = "gpu-prime-run-row",
		gap = 12,
		align = "center",
		justify = "start",
		minWidth = 0,
		paddingV = 22,
	}, {
		ui.column({ flexGrow = 1, minWidth = 0, gap = 1 }, {
			ui.label({ text = "GPU", color = "on_surface", fontWeight = "medium" }),
			ui.label({
				text = gpuVendor,
				fontSize = 10,
				color = "on_surface_variant",
				maxLines = 1,
				tooltip = gpuVendor,
			}),
			ui.label({ text = gpuModel, fontSize = 10, color = "on_surface_variant", maxLines = 1, tooltip = gpuModel }),
		}),
		ui.row({
			height = 52,
			gap = 7,
			align = "center",
			justify = "center",
			tooltip = gpuRuntimeDetail,
		}, {
			ui.box({ width = 8, height = 8, fill = gpuStatusColor, radius = 4 }),
			ui.label({ text = gpuRuntimeStatus, color = gpuStatusColor, fontWeight = "medium" }),
		}),
		ui.label({ text = "Prime-run:", color = "on_surface", fontWeight = "medium" }),
		ui.input({
			key = "prime-run-app-input-" .. tostring(primeRunInputGeneration),
			value = primeRunApp,
			width = 240,
			height = 52,
			flexGrow = 1,
			enabled = not primeRunBusy,
			onChange = "onPrimeRunAppChanged",
			onSubmit = "onPrimeRunAppSubmitted",
		}),
	})
end

render = function()
	-- The tab selects which sections are built; the shared scroll view keeps long settings usable.
	local sections = {}
	local powerTiles = {}
	if boolAvailable.battery_limiter then
		table.insert(
			powerTiles,
			powerTile("Charge limit", "battery-charging", "battery_limiter", "onBatteryLimiterTileClicked")
		)
	end
	if boolAvailable.boot_animation_sound then
		table.insert(powerTiles, powerTile("Boot sound", "volume-2", "boot_animation_sound", "onBootSoundTileClicked"))
	end
	if boolAvailable.lcd_override then
		table.insert(
			powerTiles,
			powerTile("LCD override", "device-desktop", "lcd_override", "onLcdOverrideTileClicked")
		)
	end
	if activeTab == "power" then
		local powerSection = {
			gpuPrimeRunRow(),
		}
		if #powerTiles > 0 then
			table.insert(powerSection, ui.row({ gap = 10, align = "stretch", minWidth = 0 }, powerTiles))
		end
		table.insert(sections, ui.column({ gap = 10, align = "stretch" }, powerSection))
	end

	local performance = {}
	if activeTab == "power" and profileAvailable then
		table.insert(
			performance,
			card("Thermal profile", "System platform profile", "gauge", {
				ui.select({ options = profileChoices, selectedIndex = profileIndex, onChange = "onProfileSelected" }),
			}, 1)
		)
	end
	if activeTab == "power" and fanAvailable then
		table.insert(
			performance,
			card("Fan speeds", "CPU and GPU cooling", "wind", {
				valueSlider("CPU fan", fanValues[1], "%", 0, 100, "onCpuFanChanged"),
				valueSlider("GPU fan", fanValues[2], "%", 0, 100, "onGpuFanChanged"),
				ui.label({ text = "0 = automatic · 1–100 = manual", fontSize = 12, color = "on_surface_variant" }),
			}, 1)
		)
	end
	if #performance > 0 then
		table.insert(sections, ui.row({ gap = 12, align = "stretch", minWidth = 0 }, performance))
	end

	if activeTab == "keyboard" then
		local keyboardTiles = {}
		if boolAvailable.backlight_timeout then
			table.insert(
				keyboardTiles,
				powerTile("Backlight timeout", "keyboard", "backlight_timeout", "onBacklightTimeoutTileClicked")
			)
		end
		if zoneAvailable or effectAvailable then
			table.insert(
				keyboardTiles,
				toggleTile("Theme color sync", "palette", themeKeyboardSyncEnabled, "onThemeColorSyncTileClicked")
			)
			table.insert(
				keyboardTiles,
				ui.column({ flexGrow = 2, minWidth = 0, height = 82, padding = 8, gap = 5, justify = "center" }, {
					ui.row({ align = "center", justify = "space_between" }, {
						ui.label({ text = "Theme lightness", fontSize = 11, color = "on_surface_variant" }),
						ui.label({
							text = tostring(themeKeyboardLightness) .. "%",
							fontSize = 11,
							fontWeight = "semibold",
							color = "primary",
						}),
					}),
					ui.slider({
						min = 0,
						max = 100,
						step = 1,
						value = themeKeyboardLightness,
						onChange = "onThemeKeyboardLightnessChanged",
					}),
				})
			)
		end
		if #keyboardTiles > 0 then
			table.insert(sections, ui.row({ gap = 10, align = "stretch", minWidth = 0 }, keyboardTiles))
		end
	end

	if activeTab == "keyboard" and (zoneAvailable or effectAvailable) then
		local keyboardColors = {}
		local keyboardSettings = {}
		if effectAvailable then
			table.insert(
				keyboardSettings,
				ui.column({ gap = 3 }, {
					ui.label({ text = "Lighting mode", fontWeight = "semibold", color = "on_surface" }),
					ui.label({
						text = "Choose a static or animated effect.",
						fontSize = 12,
						color = "on_surface_variant",
					}),
				})
			)
			table.insert(
				keyboardSettings,
				ui.select({
					options = EFFECT_NAMES,
					selectedIndex = effectMode,
					onChange = "onEffectModeSelected",
				})
			)
		end

		local zoneCallbacks = {
			"onSelectZone1Clicked",
			"onSelectZone2Clicked",
			"onSelectZone3Clicked",
			"onSelectZone4Clicked",
		}
		table.insert(
			keyboardColors,
			ui.column({ gap = 3 }, {
				ui.label({ text = "Color", fontWeight = "semibold", color = "on_surface" }),
				ui.label({
					text = effectMode == 0
							and separateZoneColors
							and zoneAvailable
							and "Select a zone, then choose its color."
						or "Choose the color used by this lighting mode.",
					fontSize = 12,
					color = "on_surface_variant",
				}),
			})
		)
		if effectMode == 0 and separateZoneColors and zoneAvailable then
			local zoneButtons = {}
			for index, name in ipairs(ZONE_NAMES) do
				table.insert(
					zoneButtons,
					ui.column({
						flexGrow = 1,
						minWidth = 0,
						gap = 6,
						padding = 8,
						align = "center",
						fill = selectedZone == index and "primary/0.12" or "surface_container/0.55",
						radius = 11,
						border = selectedZone == index and "primary/0.55" or "outline_variant/0.35",
						borderWidth = 1,
						onClick = zoneCallbacks[index],
					}, {
						ui.box({ width = 28, height = 18, fill = zoneColors[index], radius = 6 }),
						ui.label({
							text = name,
							fontSize = 11,
							color = selectedZone == index and "primary" or "on_surface_variant",
						}),
					})
				)
			end
			table.insert(keyboardColors, ui.row({ gap = 6, align = "stretch", minWidth = 0 }, zoneButtons))
			table.insert(
				keyboardColors,
				colorField(
					ZONE_NAMES[selectedZone],
					themeKeyboardSyncEnabled and themeKeyboardColor or zoneColors[selectedZone],
					"onSelectedZoneColorChanged",
					not themeKeyboardSyncEnabled
				)
			)
		else
			local color = themeKeyboardSyncEnabled and themeKeyboardColor
				or (effectMode == 0 and staticColor or effectColor)
			local callback = effectMode == 0 and "onStaticColorChanged" or "onEffectColorChanged"
			local label = effectMode == 0 and "Color for all zones" or "Effect color"
			table.insert(keyboardColors, colorField(label, color, callback, not themeKeyboardSyncEnabled))
		end

		if effectMode == 0 then
			if zoneAvailable then
				table.insert(
					keyboardSettings,
					ui.row({ gap = 10, align = "center" }, {
						ui.column({ gap = 3, flexGrow = 1 }, {
							ui.label({ text = "Separate zone colors", color = "on_surface", fontWeight = "medium" }),
							ui.label({
								text = "Choose each zone independently.",
								color = "on_surface_variant",
								fontSize = 12,
							}),
						}),
						ui.toggle({ checked = separateZoneColors, onChange = "onSeparateZoneColorsChanged" }),
					})
				)
			end
			table.insert(
				keyboardSettings,
				valueSlider("Brightness", staticBrightness, "%", 0, 100, "onStaticBrightnessChanged")
			)
		else
			table.insert(keyboardSettings, valueSlider("Effect speed", effectSpeed, "", 0, 9, "onEffectSpeedChanged"))
			table.insert(
				keyboardSettings,
				valueSlider("Brightness", effectBrightness, "%", 0, 100, "onEffectBrightnessChanged")
			)
			if effectMode == 3 or effectMode == 4 then
				table.insert(
					keyboardSettings,
					ui.row({ gap = 10, align = "center" }, {
						ui.label({ text = "Direction", color = "on_surface", fontWeight = "medium", flexGrow = 1 }),
						ui.select({
							options = DIRECTIONS,
							selectedIndex = effectDirection - 1,
							onChange = "onEffectDirectionSelected",
						}),
					})
				)
			end
		end

		local keyboard = {
			ui.row({ gap = 14, align = "stretch", minWidth = 0 }, {
				ui.column({
					flexGrow = 1,
					minWidth = 0,
					padding = 12,
					gap = 8,
					align = "stretch",
					fill = "surface_container/0.35",
					radius = 14,
					border = "outline_variant/0.3",
					borderWidth = 1,
				}, keyboardColors),
				ui.column({
					flexGrow = 1,
					minWidth = 0,
					padding = 12,
					gap = 12,
					align = "stretch",
					fill = "surface_container/0.35",
					radius = 14,
					border = "outline_variant/0.3",
					borderWidth = 1,
				}, keyboardSettings),
			}),
		}
		table.insert(
			sections,
			card("Keyboard lighting", "Choose an effect, then tune only its relevant controls", "keyboard", keyboard)
		)
	end

	if activeTab == "power" and showAllSettings then
		local secondary = {}
		if calibrationAvailable then
			local calibrationLabel = calibrationRunning and "Calibration is running" or "Calibration is stopped"
			local calibrationVariant = calibrationRunning and "destructive" or "primary"
			table.insert(
				secondary,
				card("Battery calibration", "Keep AC connected throughout calibration", "battery-cog", {
					ui.label({
						text = "Charges to 100%, drains to 0%, then recharges to improve battery percentage accuracy.",
						color = "on_surface_variant",
						maxLines = 3,
					}),
					ui.row({ gap = 10, align = "center" }, {
						ui.label({ text = calibrationLabel, color = "on_surface_variant", flexGrow = 1 }),
						ui.button({
							text = calibrationRunning and "Stop" or "Start",
							variant = calibrationVariant,
							onClick = "onCalibrationClicked",
						}),
					}),
				}, 1)
			)
		end
		if usbAvailable then
			table.insert(
				secondary,
				card("USB charging", "Power the USB port while the laptop is off", "usb", {
					ui.label({
						text = "Choose the battery threshold at which USB power stops.",
						color = "on_surface_variant",
					}),
					ui.select({
						options = { "Off", "10%", "20%", "30%" },
						selectedIndex = math.floor(usbLimit / 10),
						onChange = "onUsbLimitSelected",
					}),
				}, 1)
			)
		end
		if #secondary > 0 then
			table.insert(sections, ui.row({ gap = 12, align = "stretch", minWidth = 0 }, secondary))
		end

		if turboState ~= nil then
			local turboLabel = turboState and "Turbo fan mode" or "Automatic fan mode"
			local turboColor = turboState and "tertiary" or "on_surface"
			table.insert(
				sections,
				card("Turbo & OSD", "Turbo state is controlled by the laptop hotkey", "wind", {
					ui.row({ gap = 10, align = "center" }, {
						ui.glyph({ name = turboState and "rocket" or "wind", size = 19, color = turboColor }),
						ui.label({ text = turboLabel, color = turboColor, fontWeight = "semibold", flexGrow = 1 }),
						ui.label({ text = "Read-only", fontSize = 11, color = "on_surface_variant" }),
					}),
					ui.row({ gap = 10, align = "center" }, {
						ui.column({ gap = 3, flexGrow = 1 }, {
							ui.label({ text = "Turbo OSD service", color = "on_surface", fontWeight = "medium" }),
							ui.label({ text = osdServiceState, color = "on_surface_variant", fontSize = 12 }),
						}),
						ui.button({
							text = osdServiceBusy and "Working..."
								or (osdServiceState == "Active" and "Stop" or "Start"),
							enabled = not osdServiceBusy,
							variant = osdServiceState == "Active" and "destructive" or "secondary",
							onClick = "onToggleOsdClicked",
						}),
						ui.button({
							glyph = "refresh",
							tooltip = "Check OSD service",
							variant = "ghost",
							onClick = "onRefreshOsdClicked",
						}),
					}),
				})
			)
		end
	end

	local headerActions = {}
	table.insert(
		headerActions,
		ui.button({
			glyph = "refresh",
			tooltip = "Refresh hardware state",
			variant = "ghost",
			onClick = "onRefreshClicked",
		})
	)
	table.insert(
		headerActions,
		ui.button({ glyph = "close", tooltip = "Close panel", variant = "ghost", onClick = "onCloseClicked" })
	)

	local panelChildren = {
		ui.row({ align = "center", gap = 10 }, {
			ui.column({ gap = 2, flexGrow = 1 }, {
				ui.label({ text = "Tinted Sense", fontSize = 20, fontWeight = "bold", color = "on_surface" }),
				ui.label({ text = "Predator · Nitro control center", fontSize = 12, color = "on_surface_variant" }),
			}),
			table.unpack(headerActions),
		}),
	}
	table.insert(
		panelChildren,
		ui.row({ gap = 8, align = "stretch" }, {
			ui.button({
				text = "Power & display",
				glyph = "bolt",
				flexGrow = 1,
				controlSize = "md",
				variant = activeTab == "power" and "primary" or "ghost",
				selected = activeTab == "power",
				onClick = "onPowerTabClicked",
			}),
			ui.button({
				text = "Keyboard",
				glyph = "keyboard",
				flexGrow = 1,
				controlSize = "md",
				variant = activeTab == "keyboard" and "primary" or "ghost",
				selected = activeTab == "keyboard",
				onClick = "onKeyboardTabClicked",
			}),
		})
	)
	if statusIsError then
		table.insert(panelChildren, renderStatus())
	end
	table.insert(panelChildren, ui.scroll({ flexGrow = 1, minHeight = 0, gap = 14, align = "stretch" }, sections))
	panel.render(ui.column({ flexGrow = 1, minHeight = 0, gap = 18, align = "stretch" }, panelChildren))
end

local function updateTurboState()
	if not controlsLoaded or turboReadPending then
		return
	end
	turboReadPending = true
	local accepted = noctalia.readFileAsync(TURBO_STATE_PATH, function(contents, _err)
		turboReadPending = false
		local nextState = nil
		local value = contents and trim(contents) or nil
		if value == "0" then
			nextState = false
		elseif value == "1" then
			nextState = true
		end
		if nextState ~= turboState then
			turboState = nextState
			if panelOpen then
				render()
			end
		end
	end)
	if not accepted then
		turboReadPending = false
	end
end

-- Run one status command per update tick; polling here avoids a long-lived `watch` process.
updateGpuRuntimeStatus = function()
	if not panelOpen or gpuStatusPending then
		return
	end

	local function showStatus(value, detail)
		if gpuRuntimeStatus ~= value or gpuRuntimeDetail ~= detail then
			gpuRuntimeStatus = value
			gpuRuntimeDetail = detail
			if panelOpen then
				render()
			end
		end
	end

	local command
	if trim(gpuStatusCommand) == "" then
		if not isValidPciAddress(gpuPciAddress) then
			showStatus("Invalid address", "Check the configured PCIe address.")
			return
		end
		command = { "cat", "/sys/bus/pci/devices/" .. gpuPciAddress .. "/power/runtime_status" }
	else
		local parseError
		command, parseError = parseCommandLine(gpuStatusCommand)
		if not command then
			showStatus("Unavailable", parseError)
			return
		end
	end
	if command[1] == "watch" then
		showStatus("Invalid command", "Use a one-shot command; the panel polls it once per second.")
		return
	end

	gpuStatusPending = true
	local accepted = noctalia.runAsync(command, function(result)
		gpuStatusPending = false
		if result.exitCode == 0 then
			local value = trim(result.stdout)
			if value == "" then
				showStatus("Unknown", "The status command returned no output.")
			else
				value = value:sub(1, 1):upper() .. value:sub(2):lower()
				showStatus(value, "Updated every second while this panel is open.")
			end
		else
			local detail = trim(result.stderr)
			if result.timedOut then
				detail = "The status command timed out."
			elseif detail == "" then
				detail = "The status command exited with code " .. tostring(result.exitCode) .. "."
			end
			showStatus("Unavailable", detail)
		end
	end, 1500)
	if not accepted then
		gpuStatusPending = false
		showStatus("Unavailable", "Could not start the GPU status command.")
	end
end

updateGpuName = function()
	gpuNameGeneration = gpuNameGeneration + 1
	local generation = gpuNameGeneration
	if not isValidPciAddress(gpuPciAddress) then
		gpuVendor = "Invalid PCIe address"
		gpuModel = ""
		if panelOpen then
			render()
		end
		return
	end

	gpuVendor = ""
	gpuModel = ""
	if not noctalia.commandExists("udevadm") then
		gpuVendor = "PCIe device"
		gpuModel = gpuPciAddress
		if panelOpen then
			render()
		end
		return
	end

	-- udevadm reads the PCI device's database properties without probing it with lspci.
	local accepted = noctalia.runAsync({
		"udevadm",
		"info",
		"--query=property",
		"--path=/sys/bus/pci/devices/" .. gpuPciAddress,
	}, function(result)
		if generation ~= gpuNameGeneration then
			return
		end
		if result.exitCode == 0 then
			for line in string.gmatch(result.stdout or "", "[^\r\n]+") do
				local vendor = line:match("^ID_VENDOR_FROM_DATABASE=(.*)$")
				local model = line:match("^ID_MODEL_FROM_DATABASE=(.*)$")
				if vendor then
					gpuVendor = trim(vendor)
				elseif model then
					gpuModel = trim(model)
				end
			end
		end
		if gpuVendor == "" and gpuModel == "" then
			gpuVendor = "PCIe device"
			gpuModel = gpuPciAddress
		end
		if panelOpen then
			render()
		end
	end, 3000)
	if not accepted then
		gpuVendor = "PCIe device"
		gpuModel = gpuPciAddress
		if panelOpen then
			render()
		end
	end
end

local function refreshOsdServiceState()
	if not noctalia.commandExists("systemctl") then
		osdServiceState = "systemctl is unavailable"
		render()
		return
	end
	osdServiceState = "Checking service..."
	render()
	local accepted = noctalia.runAsync(
		{ "systemctl", "--user", "is-active", "linuwu-turbo-osd.service" },
		function(result)
			if result.exitCode == 0 then
				osdServiceState = "Active"
			elseif trim(result.stdout) == "inactive" then
				osdServiceState = "Inactive"
			else
				local detail = trim(result.stderr)
				osdServiceState = detail ~= "" and ("Unavailable: " .. detail) or "Inactive or unit not installed"
			end
			if panelOpen then
				render()
			end
		end,
		5000
	)
	if not accepted then
		osdServiceState = "Could not check the user service"
		if panelOpen then
			render()
		end
	end
end

-- Lifecycle entry points and named UI handlers must remain global for Noctalia to resolve them.
function onOpen(_context)
	panelOpen = true
	themeKeyboardSyncEnabled = noctalia.state.get("theme_keyboard_sync:enabled") == true
	themeKeyboardColor = noctalia.state.get("theme_keyboard_sync:color")
	restoreKeyboardSettings(noctalia.state.get("theme_keyboard_sync:keyboard_settings"))
	local savedLightness = tonumber(noctalia.state.get("theme_keyboard_sync:lightness"))
	if savedLightness then
		themeKeyboardLightness = clamp(math.floor(savedLightness + 0.5), 0, 100)
	end
	loadPluginSettings()
	loadControls()
	panel.setWantsSecondTicks(true)
	updateGpuName()
	updateGpuRuntimeStatus()
	refreshOsdServiceState()
end

function onClose()
	panelOpen = false
	panel.setWantsSecondTicks(false)
end

function update()
	updateTurboState()
	updateGpuRuntimeStatus()
end

local function launchPrimeRunApp(applicationCommand)
	if primeRunBusy then
		return
	end

	local prefix, prefixError = parseCommandLine(primeRunCommand)
	if not prefix then
		noctalia.notifyError("Tinted Sense", "Could not launch the app: " .. prefixError)
		return
	end
	local application, applicationError = parseCommandLine(applicationCommand)
	if not application then
		noctalia.notifyError("Tinted Sense", "Could not launch the app: " .. applicationError)
		return
	end

	-- Parse both configured prefix and user input into argv, then pass them positionally.
	local commandArguments = {}
	for _, argument in ipairs(prefix) do
		table.insert(commandArguments, argument)
	end
	for _, argument in ipairs(application) do
		table.insert(commandArguments, argument)
	end

	local launchCommand = {
		"sh",
		"-c",
		'"$@" </dev/null >/dev/null 2>&1 &',
		"tinted-sense-launch",
	}
	for _, argument in ipairs(commandArguments) do
		table.insert(launchCommand, argument)
	end

	primeRunBusy = true
	render()
	local accepted = noctalia.runAsync(launchCommand, function(result)
		primeRunBusy = false
		if result.exitCode ~= 0 then
			local detail = trim(result.stderr)
			if detail == "" then
				detail = "The launcher exited with code " .. tostring(result.exitCode) .. "."
			end
			noctalia.notifyError("Tinted Sense", "Could not launch the app: " .. detail)
		end
		if panelOpen then
			render()
		end
	end, 5000)
	if not accepted then
		primeRunBusy = false
		noctalia.notifyError("Tinted Sense", "Could not start the launcher command.")
		render()
	end
end

function onPrimeRunAppChanged(value)
	primeRunApp = value
	render()
end

function onPrimeRunAppSubmitted(value)
	primeRunApp = ""
	primeRunInputGeneration = primeRunInputGeneration + 1
	render()
	launchPrimeRunApp(value)
end

function onConfigChanged()
	loadPluginSettings()
	gpuRuntimeStatus = "Checking"
	gpuRuntimeDetail = ""
	if panelOpen then
		render()
	end
	updateGpuName()
	updateGpuRuntimeStatus()
end

function onRefreshClicked()
	loadControls()
	updateGpuName()
	updateGpuRuntimeStatus()
	refreshOsdServiceState()
end

function onCloseClicked()
	panel.close()
end

function onPowerTabClicked()
	activeTab = "power"
	render()
end

function onKeyboardTabClicked()
	activeTab = "keyboard"
	render()
end

function onRefreshOsdClicked()
	refreshOsdServiceState()
end

function onToggleOsdClicked()
	if osdServiceBusy then
		return
	end
	if not noctalia.commandExists("systemctl") then
		osdServiceState = "systemctl is unavailable"
		setStatus(osdServiceState, true)
		render()
		return
	end
	local action = osdServiceState == "Active" and "stop" or "start"
	osdServiceBusy = true
	osdServiceState = action == "start" and "Starting..." or "Stopping..."
	render()
	local accepted = noctalia.runAsync({ "systemctl", "--user", action, "linuwu-turbo-osd.service" }, function(result)
		osdServiceBusy = false
		if result.exitCode ~= 0 then
			local detail = trim(result.stderr)
			osdServiceState = detail ~= "" and ("Couldn't " .. action .. " service: " .. detail)
				or ("Couldn't " .. action .. " service.")
			setStatus(osdServiceState, true)
			if panelOpen then
				render()
			end
			return
		end
		refreshOsdServiceState()
	end, 10000)
	if not accepted then
		osdServiceBusy = false
		osdServiceState = "Could not run systemctl"
		setStatus(osdServiceState, true)
		if panelOpen then
			render()
		end
	end
end

function onProfileSelected(index)
	local nextIndex = tonumber(index)
	local profile = nextIndex and profileChoices[nextIndex + 1]
	if not profile then
		setStatus("Select one of the profiles reported by the system.", true)
		render()
		return
	end
	local previousIndex = profileIndex
	profileIndex = nextIndex
	writeAttribute(PROFILE_PATH, profile, "Thermal profile", function()
		setStatus("Thermal profile set to " .. profile .. ".", false)
	end, function()
		profileIndex = previousIndex
	end)
end

-- Slider callbacks can fire rapidly. Keep one write in flight, then write only the latest pair.
local function writeFanSpeeds()
	if not paths.fan_speed then
		return
	end
	fanWriteVersion = fanWriteVersion + 1
	if fanWriteBusy then
		return
	end

	fanWriteBusy = true
	local version = fanWriteVersion
	local cpu = fanValues[1]
	local gpu = fanValues[2]
	local function finish()
		fanWriteBusy = false
		if fanWriteVersion ~= version then
			writeFanSpeeds()
		end
	end
	writeAttribute(paths.fan_speed, tostring(cpu) .. "," .. tostring(gpu), "Fan speeds", function()
		setStatus("Fan speeds set: CPU " .. tostring(cpu) .. "%, GPU " .. tostring(gpu) .. "%.", false)
		finish()
	end, finish)
end

function onCpuFanChanged(value)
	fanValues[1] = clamp(math.floor((tonumber(value) or 0) + 0.5), 0, 100)
	writeFanSpeeds()
	render()
end

function onGpuFanChanged(value)
	fanValues[2] = clamp(math.floor((tonumber(value) or 0) + 0.5), 0, 100)
	writeFanSpeeds()
	render()
end

local function setBoolean(key, value)
	local enabled = value == "true"
	local path = paths[key]
	if path then
		local previous = boolValues[key]
		boolValues[key] = enabled
		writeAttribute(path, enabled and "1" or "0", key:gsub("_", " "), function()
			setStatus(key:gsub("_", " ") .. (enabled and " enabled." or " disabled."), false)
		end, function()
			boolValues[key] = previous
		end)
	else
		render()
	end
end

function onBatteryLimiterChanged(value)
	setBoolean("battery_limiter", value)
end

function onBootAnimationSoundChanged(value)
	setBoolean("boot_animation_sound", value)
end

function onLcdOverrideChanged(value)
	setBoolean("lcd_override", value)
end

function onBatteryLimiterTileClicked()
	setBoolean("battery_limiter", boolValues.battery_limiter and "false" or "true")
end

function onBacklightTimeoutTileClicked()
	setBoolean("backlight_timeout", boolValues.backlight_timeout and "false" or "true")
end

function onThemeColorSyncTileClicked()
	themeKeyboardSyncEnabled = not themeKeyboardSyncEnabled
	noctalia.state.set("theme_keyboard_sync:enabled", themeKeyboardSyncEnabled)
	if not themeKeyboardSyncEnabled then
		applyKeyboardLighting()
	end
	render()
end

function onThemeKeyboardLightnessChanged(value)
	themeKeyboardLightness = clamp(math.floor((tonumber(value) or 50) + 0.5), 0, 100)
	noctalia.state.set("theme_keyboard_sync:lightness", themeKeyboardLightness)
	render()
end

function onBootSoundTileClicked()
	setBoolean("boot_animation_sound", boolValues.boot_animation_sound and "false" or "true")
end

function onLcdOverrideTileClicked()
	setBoolean("lcd_override", boolValues.lcd_override and "false" or "true")
end

function onCalibrationClicked()
	local nextRunning = not calibrationRunning
	if paths.battery_calibration then
		local previous = calibrationRunning
		calibrationRunning = nextRunning
		writeAttribute(paths.battery_calibration, nextRunning and "1" or "0", "Battery calibration", function()
			setStatus(
				nextRunning and "Battery calibration started. Keep the laptop connected to AC power."
					or "Battery calibration stopped.",
				false
			)
		end, function()
			calibrationRunning = previous
		end)
	else
		render()
	end
end

function onUsbLimitSelected(index)
	local selected = USB_LIMITS[(tonumber(index) or 0) + 1]
	if selected ~= nil and paths.usb_charging then
		local previous = usbLimit
		usbLimit = selected
		writeAttribute(paths.usb_charging, tostring(selected), "USB charging threshold", function()
			setStatus(
				selected == 0 and "USB charging while powered off disabled."
					or ("USB charging enabled until the battery reaches " .. tostring(selected) .. "%."),
				false
			)
		end, function()
			usbLimit = previous
		end)
	else
		render()
	end
end

-- Static mode can update both keyboard attributes; animated modes only use four_zone_mode.
local function applyKeyboardLighting()
	local isStatic = effectMode == 0
	local colors = {}
	local syncedColor = themeKeyboardSyncEnabled and themeKeyboardColor or nil
	local sharedColor = syncedColor or (separateZoneColors and zoneAvailable and zoneColors[1] or staticColor)
	local firstRed, firstGreen, firstBlue = hexToRgb(isStatic and sharedColor or syncedColor or effectColor)
	if
		(isStatic and (zoneAvailable or effectAvailable) and not firstRed)
		or (not isStatic and effectAvailable and not firstRed)
	then
		setStatus("Choose a valid hex color before updating keyboard lighting.", true)
		render()
		return
	end

	if isStatic and zoneAvailable then
		for index = 1, 4 do
			local color = syncedColor or (separateZoneColors and zoneColors[index] or staticColor)
			local red, green, blue = hexToRgb(color)
			if not red then
				setStatus("Choose a valid hex color for each keyboard zone.", true)
				render()
				return
			end
			colors[index] = string.format("%02x%02x%02x", red, green, blue)
		end
		table.insert(colors, tostring(staticBrightness))
	end

	local updates = {}
	if effectAvailable then
		local brightness = isStatic and staticBrightness or effectBrightness
		local effectValue = table.concat({
			tostring(effectMode),
			tostring(effectSpeed),
			tostring(brightness),
			tostring(effectDirection),
			tostring(firstRed),
			tostring(firstGreen),
			tostring(firstBlue),
		}, ",")
		table.insert(updates, { path = paths.four_zone_mode, value = effectValue })
	end
	if isStatic and zoneAvailable then
		table.insert(updates, { path = paths.per_zone_mode, value = table.concat(colors, ",") })
	end
	if #updates == 0 then
		setStatus("No writable keyboard lighting controls were detected.", true)
		render()
		return
	end

	-- Color pickers and sliders update immediately; while a write is active, retain state
	-- and apply only the newest complete lighting configuration when the current batch ends.
	keyboardWriteVersion = keyboardWriteVersion + 1
	if keyboardWriteBusy then
		render()
		return
	end

	keyboardWriteBusy = true
	local version = keyboardWriteVersion
	local remaining = #updates
	local function finishWrite()
		remaining = remaining - 1
		if remaining == 0 then
			keyboardWriteBusy = false
			if keyboardWriteVersion ~= version then
				applyKeyboardLighting()
			end
		end
	end
	for _, update in ipairs(updates) do
		writeAttribute(update.path, update.value, "Keyboard lighting", finishWrite, finishWrite)
	end
end

function onSelectedZoneColorChanged(value)
	zoneColors[selectedZone] = value
	if selectedZone == 1 then
		staticColor = value
	end
	persistKeyboardSettings()
	applyKeyboardLighting()
end

function onSelectZone1Clicked()
	selectedZone = 1
	persistKeyboardSettings()
	render()
end

function onSelectZone2Clicked()
	selectedZone = 2
	persistKeyboardSettings()
	render()
end

function onSelectZone3Clicked()
	selectedZone = 3
	persistKeyboardSettings()
	render()
end

function onSelectZone4Clicked()
	selectedZone = 4
	persistKeyboardSettings()
	render()
end

function onEffectModeSelected(index)
	local nextMode = clamp(tonumber(index) or 0, 0, 7)
	if nextMode == effectMode then
		return
	end
	saveCurrentEffectProfile()
	effectMode = nextMode
	if effectMode > 0 then
		local profile = keyboardEffectProfiles[tostring(effectMode)]
		if profile then
			effectColor = profile.color
			effectSpeed = profile.speed
			effectBrightness = profile.brightness
			effectDirection = profile.direction
		else
			saveCurrentEffectProfile()
		end
	end
	persistKeyboardSettings()
	applyKeyboardLighting()
end

function onSeparateZoneColorsChanged(value)
	separateZoneColors = value == "true"
	persistKeyboardSettings()
	applyKeyboardLighting()
end

function onStaticColorChanged(value)
	staticColor = value
	if not separateZoneColors then
		for index = 1, 4 do
			zoneColors[index] = value
		end
	end
	persistKeyboardSettings()
	applyKeyboardLighting()
end

function onStaticBrightnessChanged(value)
	staticBrightness = clamp(math.floor((tonumber(value) or 0) + 0.5), 0, 100)
	zoneBrightness = staticBrightness
	persistKeyboardSettings()
	applyKeyboardLighting()
end

function onEffectSpeedChanged(value)
	effectSpeed = clamp(math.floor((tonumber(value) or 0) + 0.5), 0, 9)
	saveCurrentEffectProfile()
	persistKeyboardSettings()
	applyKeyboardLighting()
end

function onEffectBrightnessChanged(value)
	effectBrightness = clamp(math.floor((tonumber(value) or 0) + 0.5), 0, 100)
	saveCurrentEffectProfile()
	persistKeyboardSettings()
	applyKeyboardLighting()
end

function onEffectDirectionSelected(index)
	effectDirection = (tonumber(index) or 0) + 1
	saveCurrentEffectProfile()
	persistKeyboardSettings()
	applyKeyboardLighting()
end

function onEffectColorChanged(value)
	effectColor = value
	saveCurrentEffectProfile()
	persistKeyboardSettings()
	applyKeyboardLighting()
end

noctalia.state.watch("theme_keyboard_sync:enabled", function(value)
	themeKeyboardSyncEnabled = value == true
	if panelOpen then
		render()
	end
end)

noctalia.state.watch("theme_keyboard_sync:lightness", function(value)
	local nextLightness = tonumber(value)
	if not nextLightness then
		return
	end
	themeKeyboardLightness = clamp(math.floor(nextLightness + 0.5), 0, 100)
	if panelOpen then
		render()
	end
end)

noctalia.state.watch("theme_keyboard_sync:color", function(value)
	if type(value) ~= "string" or not value:match("^#%x%x%x%x%x%x$") then
		return
	end
	themeKeyboardColor = value
	if panelOpen then
		render()
	end
end)

noctalia.state.watch("theme_keyboard_sync:keyboard_settings", function(value)
	if restoreKeyboardSettings(value) and panelOpen then
		render()
	end
end)
