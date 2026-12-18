local windowRules = require("modules.wm.window_rules")
local store = require("modules.wm.stacking_store")
local ui = require("modules.wm.stacking_ui")
local virtualScreens = require("modules.wm.virtual_screens")
local hotkeys = require("modules.wm.hotkeys")

local M = {
	screenOrder = {},
	screens = {},
	windowIndex = {},
	enabled = false,
	suspended = false,
	subscribers = {},
	layouts = {},
	mouseInteractionGeneration = 0,
	mouseInteractionActive = false,
	showUnavailableWorkspaces = false,
}

---@type table<string, fun()>
local workspaceHotkeyHandlers = {}

local function copyFrame(frame)
	return { x = frame.x, y = frame.y, w = frame.w, h = frame.h }
end

local function round(number)
	return math.floor(number + 0.5)
end

local function centerMouseInWindow(window)
	if
		not M.options.mouseFollowsFocus
		or M.mouseInteractionActive
		or not window
		or not hs.mouse
		or type(hs.mouse.absolutePosition) ~= "function"
	then
		return
	end

	local frame = window:frame()

	if frame then
		hs.mouse.absolutePosition({
			x = round(frame.x + frame.w / 2),
			y = round(frame.y + frame.h / 2),
		})
	end
end

function M.noteMouseInteraction(duration)
	M.mouseInteractionGeneration = M.mouseInteractionGeneration + 1
	local generation = M.mouseInteractionGeneration
	M.mouseInteractionActive = true
	hs.timer.doAfter(duration or 2, function()
		if generation == M.mouseInteractionGeneration then
			M.mouseInteractionActive = false
		end
	end)
end

local function focusWindow(window, shouldMoveMouse)
	if not windowRules.isEligible(window) then
		return false
	end

	window:focus()
	if shouldMoveMouse ~= false then
		centerMouseInWindow(window)
	end
	return true
end

local function focusDirectionalWindow(action)
	action()
	centerMouseInWindow(hs.window.focusedWindow())
end

local function clamp(number, minimum, maximum)
	return math.max(minimum, math.min(maximum, number))
end

local function setFrameIfChanged(window, target)
	if not windowRules.isEligible(window) then
		return false
	end

	local current = window:frame()
	local tolerance = 1
	local unchanged = math.abs(current.x - target.x) <= tolerance
		and math.abs(current.y - target.y) <= tolerance
		and math.abs(current.w - target.w) <= tolerance
		and math.abs(current.h - target.h) <= tolerance

	if unchanged then
		return false
	end

	window:setFrame(target, 0)
	return true
end

local function framesMatch(first, second)
	local tolerance = 2

	return math.abs(first.x - second.x) <= tolerance
		and math.abs(first.y - second.y) <= tolerance
		and math.abs(first.w - second.w) <= tolerance
		and math.abs(first.h - second.h) <= tolerance
end

local function getBundleID(window)
	local app = window and window:application()

	return app and app:bundleID() or nil
end

local function getApplicationName(window)
	local app = window and window:application()
	local name = app and app:name()

	return type(name) == "string" and name ~= "" and name or nil
end

local function getApplicationPID(window)
	local app = window and window:application()
	return app and app:pid() or nil
end

local function getWindowID(window)
	if not window then
		return nil
	end
	local ok, windowID = pcall(function()
		return window:id()
	end)
	return ok and windowID or nil
end

local function methodReturnsTrue(object, methodName)
	local found, method = pcall(function()
		return object and object[methodName]
	end)
	if not found or type(method) ~= "function" then
		return false
	end

	local ok, value = pcall(method, object)
	return ok and value == true
end


local function setMemberWindow(member, window)
	member.window = window
	member.windowID = getWindowID(window)
	member.pid = getApplicationPID(window)
	member.parked = nil
end

local function nameFromBundleID(bundleID)
	if type(bundleID) ~= "string" or bundleID == "" then
		return nil
	end

	if hs.application and type(hs.application.nameForBundleID) == "function" then
		local ok, name = pcall(hs.application.nameForBundleID, bundleID)
		if ok and type(name) == "string" and name ~= "" then
			return name
		end
	end

	local parts = {}
	for part in bundleID:gmatch("[^.]+") do
		table.insert(parts, part)
	end
	local part = parts[#parts] or bundleID
	if #part > 18 and #parts > 1 then
		for index = #parts - 1, 1, -1 do
			if parts[index] ~= "app" then
				part = parts[index]
				break
			end
		end
	end

	part = part:gsub("[_%-]+", " "):gsub("(%l)(%u)", "%1 %2")
	return part:gsub("^%l", string.upper)
end

local function memberDisplayName(member)
	return getApplicationName(member and member.window)
		or (member and member.name)
		or nameFromBundleID(member and member.bundleID)
end

local function liveMemberCount(workspace)
	local count = 0

	for _, member in ipairs(workspace.members) do
		if member.window then
			count = count + 1
		end
	end

	return count
end

local function isWorkspaceNavigable(workspace)
	return workspace and (liveMemberCount(workspace) > 0 or M.showUnavailableWorkspaces == true)
end

local function hasLiveAuthoritativeMember(workspace)
	local authoritative = workspace and workspace.members and workspace.members[1]
	return authoritative and authoritative.window ~= nil
end

local function availableWorkspace(virtualScreen, preferredIndex)
	local preferred = virtualScreen and virtualScreen.workspaces[preferredIndex]
	if hasLiveAuthoritativeMember(preferred) then
		return preferred, preferredIndex
	end

	for index, workspace in ipairs(virtualScreen and virtualScreen.workspaces or {}) do
		if hasLiveAuthoritativeMember(workspace) then
			return workspace, index
		end
	end

	return nil, nil
end

local function physicalScreen()
	local screens = hs.screen.allScreens()
	local primary = hs.screen.primaryScreen()
	local configuredName = M.options and M.options.physicalScreenName
	local configuredUUID = M.options and M.options.physicalScreenUUID
	local configuredWidth = M.options and (M.options.ultrawideWidth or 5120) or 5120
	local configuredHeight = M.options and (M.options.ultrawideHeight or 1440) or 1440
	local minimumAspectRatio = M.options and (M.options.ultrawideMinAspectRatio or 2.3) or 2.3
	local widest
	local widestRatio = 0

	for _, screen in ipairs(screens) do
		local fullFrame = screen:fullFrame()
		local ratio = fullFrame.w / math.max(1, fullFrame.h)

		if
			(configuredUUID and screen:getUUID() == configuredUUID)
			or (configuredName and screen:name() == configuredName)
			or (fullFrame.w == configuredWidth and fullFrame.h == configuredHeight)
		then
			return screen
		end

		if ratio >= minimumAspectRatio and ratio > widestRatio then
			widest = screen
			widestRatio = ratio
		end
	end

	return widest or primary
end

local function managedPhysicalFrame(screen)
	if not screen then return nil end
	local fullFrame = screen:fullFrame()
	local profile = virtualScreens.resolve(fullFrame, M.options).profileName
	-- hs.screen:frame() already excludes the macOS menu-bar area. SketchyBar
	-- replaces that bar on the laptop, so adding laptopBarHeight to frame()
	-- reserves the native menu-bar height twice and leaves a visible gap.
	return profile == "laptop" and fullFrame or screen:frame()
end

local function emptyScreens()
	local screens = {}
	for _, screenName in ipairs(M.screenOrder) do
		screens[screenName] = { activeWorkspace = 1, workspaces = {} }
	end
	return screens
end

local function needsSplitRatioMigration(screens)
	for _, savedScreen in pairs(screens or {}) do
		for _, workspace in ipairs(savedScreen.workspaces or savedScreen.groups or {}) do
			if tonumber(workspace.leftWidth) and not tonumber(workspace.splitRatio) then
				return true
			end
		end
	end
	return false
end

local function normalizeDocument(state)
	if type(state.screens) == "table" then
		return {
			version = 5,
			screens = state.screens,
			layouts = type(state.layouts) == "table" and state.layouts or {},
		},
			state.version ~= 5 or needsSplitRatioMigration(state.screens)
	end

	if type(state.groups) == "table" then
		-- Version 3 wrapped the actual screen map in groups.screens even though
		-- groups never contained any other data. Flatten it during migration.
		return {
			version = 5,
			screens = type(state.groups.screens) == "table" and state.groups.screens or state.groups,
			layouts = type(state.layouts) == "table" and state.layouts or {},
		},
			true
	end

	if type(state.profiles) == "table" then
		-- Prefer the ultrawide snapshot because it already contains the stable
		-- left/center/right group identities. Fall back to the old single-screen
		-- profile when it is the only available state.
		local source = state.profiles.ultrawide or state.profiles.laptop or state.profiles.single
		if source and source.screens and source.screens.main and not source.screens.center then
			source.screens.center = source.screens.main
		end
		return {
			version = 5,
			screens = source and source.screens or {},
			layouts = {},
		}, true
	end

	-- Version 1 stored the ultrawide regions directly. Keep that snapshot
	-- intact and migrate it into the ultrawide virtual-screen profile.
	if type(state.regions) == "table" then
		return {
			version = 5,
			screens = state.regions,
			layouts = {},
		}, true
	end

	return { version = 5, screens = {}, layouts = {} }, true
end

-- Setup ----------------------------------------------------------------------

function M.setup(config)
	if M.restoreTimer then
		M.restoreTimer:stop()
		M.restoreTimer = nil
	end
	M.config = config or {}
	M.options = M.config.config or {}
	M.logger = hs.logger.new("stacking", M.options.logLevel or "info")
	M.stateFile = hs.configdir .. "/state/stacks.json"
	M.savedStateExists = store.exists(M.stateFile)
	M.loadedFromDisk = false

	local targetScreen = physicalScreen()
	local physicalFrame = managedPhysicalFrame(targetScreen)

	if not physicalFrame then
		M.logger.e("Unable to resolve the primary screen")
		return
	end

	local resolved = virtualScreens.resolve(physicalFrame, M.options)
	M.physicalFrame = copyFrame(physicalFrame)
	M.profileName = resolved.profileName
	M.screenOrder = resolved.order
	M.screens = resolved.screens
	M.collapsed = resolved.collapsed
	M.layouts[M.profileName] = { order = resolved.order, weights = resolved.weights }

	M.applyScreens(emptyScreens())
	M.enabled = true
	M.startWindowWatcher()
	M.startApplicationWatcher()
	M.startScreenWatcher()
	M.startMouseFocusWatcher()
	M.startWorkspaceScrollWatcher()
	M.startWorkspaceHoverWatcher()
	M.bindHotkeys(M.config.mapping or {})
	M.render()

	if M.savedStateExists then
		-- Let Hammerspoon finish loading the configuration before restoring
		-- and moving the managed windows. Retain the timer so garbage
		-- collection cannot cancel restoration during the remaining setup.
		M.restoreTimer = hs.timer.doAfter(M.options.restoreDelay or 0.1, function()
			M.loadStacks(false)
			M.restoreTimer = nil
		end)
	end
end

function M.bindHotkeys(mapping)
	for action, hotkey in pairs(mapping) do
		local handler = M[action] or workspaceHotkeyHandlers[action]

		if type(handler) ~= "function" then
			M.logger.e("Unknown stacking action: " .. tostring(action))
		else
			hotkeys.bind(hotkey[1], hotkey[2], handler)
		end
	end
end

function M.applyResolvedLayout()
	local targetScreen = physicalScreen()
	local physicalFrame = managedPhysicalFrame(targetScreen)

	if not physicalFrame then
		return false
	end

	local initial = virtualScreens.resolve(physicalFrame, M.options)
	-- Split geometry is profile-independent. Capture it before replacing the
	-- virtual-screen frames so an ultrawide pixel width never leaks into the
	-- laptop layout (or vice versa).
	for _, groupID in ipairs(M.screenOrder) do
		local previous = M.screens[groupID]
		for _, workspace in ipairs(previous and previous.workspaces or {}) do
			if #workspace.members == 2 and not workspace.splitRatio and workspace.leftWidth and previous.frame.w > 0 then
				workspace.splitRatio = clamp(workspace.leftWidth / previous.frame.w, 0, 1)
			end
		end
	end
	local resolved = virtualScreens.resolve(physicalFrame, M.options, M.layouts[initial.profileName])
	local previousScreens = M.screens

	for _, groupID in ipairs(resolved.order) do
		local previous = previousScreens[groupID]
		if previous then
			resolved.screens[groupID].workspaces = previous.workspaces or {}
			resolved.screens[groupID].activeWorkspace = previous.activeWorkspace or 1
		else
			resolved.screens[groupID].workspaces = {}
			resolved.screens[groupID].activeWorkspace = 1
		end
	end

	M.physicalFrame = copyFrame(physicalFrame)
	M.profileName = resolved.profileName
	M.screenOrder = resolved.order
	M.screens = resolved.screens
	M.collapsed = resolved.collapsed
	M.layouts[M.profileName] = { order = resolved.order, weights = resolved.weights }
	M.rebuildWindowIndex()
	return true
end

function M.reconfigureDisplay()
	if not M.applyResolvedLayout() then
		return
	end
	M.indicatorVersion = (M.indicatorVersion or 0) + 1
	if M.indicatorTimer then
		M.indicatorTimer:stop()
		M.indicatorTimer = nil
	end
	M.expandedIndicator = nil
	M.hoveredScreenName = nil
	M.mouseExpandedIndicator = nil

	if not M.suspended then
		-- On the laptop all virtual screens overlap. Relayout only the visible
		-- workspace; moving every inactive window through the same frame causes
		-- them to flash above one another during a display change.
		if not M.collapsed then
			M.layoutAllWorkspaces()
		end
		M.raiseActiveWorkspaces()
	end

	M.render()
end

function M.startScreenWatcher()
	M.screenWatcher = hs.screen.watcher.new(function()
		if M.screenChangeTimer then
			M.screenChangeTimer:stop()
		end

		M.screenChangeTimer = hs.timer.doAfter(M.options.screenChangeDelay or 0.75, function()
			M.reconfigureDisplay()
		end)
	end)
	M.screenWatcher:start()
end

function M.isSuspended()
	return M.suspended == true
end

function M.recoverSession()
	if not M.enabled or not M.applyResolvedLayout() then return end
	M.startWindowWatcher()
	M.startMouseFocusWatcher()
	M.startWorkspaceScrollWatcher()
	M.startWorkspaceHoverWatcher()
	if not M.suspended then M.restoreWindows(true) end
	-- Recreate the canvases even if the workspace model did not change.
	ui.clear()
	M.render()
end

function M.setSuspended(suspended)
	M.suspended = suspended == true

	if M.suspended then
		M.indicatorVersion = (M.indicatorVersion or 0) + 1
		if M.indicatorTimer then
			M.indicatorTimer:stop()
			M.indicatorTimer = nil
		end
		M.expandedIndicator = nil
		M.hoveredScreenName = nil
		M.mouseExpandedIndicator = nil
		ui.clear()
	else
		M.restoreWindows()
	end

	M.render()
end

-- Persisted model ------------------------------------------------------------

function M.applyScreens(savedScreens)
	savedScreens = type(savedScreens) == "table" and savedScreens or {}
	for _, screenName in ipairs(M.screenOrder) do
		local savedScreen = savedScreens[screenName]

		if type(savedScreen) ~= "table" then
			savedScreen = { activeWorkspace = 1, workspaces = {} }
		end

		-- Version 1 called these regions and groups. Read both names so an
		-- existing stacks.json can be migrated without changing its meaning.
		local savedWorkspaces = savedScreen.workspaces or savedScreen.groups or {}
		M.screens[screenName].workspaces = {}
		M.screens[screenName].activeWorkspace = tonumber(savedScreen.activeWorkspace or savedScreen.activeGroup) or 1

		for _, savedWorkspace in ipairs(savedWorkspaces) do
			local splitRatio = tonumber(savedWorkspace.splitRatio)
			local legacyLeftWidth = tonumber(savedWorkspace.leftWidth)
			if not splitRatio and legacyLeftWidth then
				local ultrawideLayout = M.layouts.ultrawide or {}
				local weight = tonumber(ultrawideLayout.weights and ultrawideLayout.weights[screenName])
					or tonumber(M.options.groupWeights and M.options.groupWeights[screenName])
					or (1 / math.max(1, #M.screenOrder))
				local legacyFrameWidth = (tonumber(M.options.ultrawideWidth) or 5120) * weight
				splitRatio = clamp(legacyLeftWidth / math.max(1, legacyFrameWidth), 0, 1)
			end
			local workspace = {
				members = {},
				leftWidth = legacyLeftWidth,
				splitRatio = splitRatio,
				focusedMember = tonumber(savedWorkspace.focusedMember) or 1,
				keepEmpty = savedWorkspace.keepEmpty == true or #(savedWorkspace.members or {}) == 0,
			}

			for _, savedMember in ipairs(savedWorkspace.members or {}) do
				if #workspace.members < 2 and type(savedMember.bundleID) == "string" then
					table.insert(workspace.members, {
						bundleID = savedMember.bundleID,
						name = type(savedMember.name) == "string" and savedMember.name
							or nameFromBundleID(savedMember.bundleID),
						minWidth = tonumber(savedMember.minWidth),
						window = nil,
					})
				end
			end

			-- Empty workspaces are intentional placeholders created by direct
			-- workspace selection, so keep them across save/load.
			table.insert(M.screens[screenName].workspaces, workspace)
		end

		local workspaceCount = #M.screens[screenName].workspaces
		M.screens[screenName].activeWorkspace =
			clamp(M.screens[screenName].activeWorkspace, 1, math.max(1, workspaceCount))
	end
end

function M.serializableScreens()
	local screens = emptyScreens()
	for _, screenName in ipairs(M.screenOrder) do
		local virtualScreen = M.screens[screenName]
		local savedScreen = screens[screenName]
		savedScreen.activeWorkspace = virtualScreen.activeWorkspace

		for _, workspace in ipairs(virtualScreen.workspaces) do
			local savedWorkspace = {
				members = {},
				focusedMember = workspace.focusedMember,
				keepEmpty = workspace.keepEmpty or nil,
			}

			if #workspace.members == 2 then
				savedWorkspace.leftWidth = workspace.leftWidth
				savedWorkspace.splitRatio = workspace.splitRatio
			end

			for _, member in ipairs(workspace.members) do
				member.name = memberDisplayName(member)
				table.insert(savedWorkspace.members, {
					bundleID = member.bundleID,
					name = member.name,
					minWidth = member.minWidth,
				})
			end

			table.insert(savedScreen.workspaces, savedWorkspace)
		end
	end

	return screens
end

function M.saveState()
	local document = {
		version = 5,
		screens = M.serializableScreens(),
		layouts = M.layouts,
	}

	if not store.save(M.stateFile, document) then
		M.logger.e("Unable to save stack state to " .. M.stateFile)
		return false
	end

	return true
end

function M.hasWorkspaces()
	for _, screenName in ipairs(M.screenOrder) do
		if #M.screens[screenName].workspaces > 0 then
			return true
		end
	end

	return false
end

function M.saveStacks()
	if M.savedStateExists and not M.loadedFromDisk and not M.hasWorkspaces() then
		hs.alert.show("No window stacks to save; load the saved stacks first")
		return
	end

	if M.saveState() then
		M.savedStateExists = true
		M.loadedFromDisk = true
		hs.alert.show("Window stacks saved")
	else
		hs.alert.show("Unable to save window stacks")
	end
end

function M.loadStacks(showAlert)
	local state = store.load(M.stateFile)

	if type(state) ~= "table" then
		if showAlert ~= false then
			hs.alert.show("No saved window stacks found")
		end
		return
	end

	local document, migrated = normalizeDocument(state)
	M.layouts = document.layouts or {}
	M.applyScreens(document.screens or emptyScreens())
	M.applyResolvedLayout()
	M.loadedFromDisk = true
	M.restoreWindows()
	M.render()

	if migrated and not store.save(M.stateFile, {
		version = 5,
		screens = M.serializableScreens(),
		layouts = M.layouts,
	}) then
		M.logger.w("Loaded legacy stack state but could not migrate " .. M.stateFile)
	end

	if showAlert ~= false then
		hs.alert.show("Window stacks loaded")
	end
end

function M.rebuildWindowIndex()
	M.windowIndex = {}

	for _, screenName in ipairs(M.screenOrder) do
		local virtualScreen = M.screens[screenName]

		for workspaceIndex, workspace in ipairs(virtualScreen.workspaces) do
			for memberIndex, member in ipairs(workspace.members) do
				local windowID = member.windowID or getWindowID(member.window)
				member.windowID = windowID
				if member.window and windowID then
					M.windowIndex[windowID] = {
						screenName = screenName,
						workspaceIndex = workspaceIndex,
						memberIndex = memberIndex,
					}
				end
			end
		end
	end
end

function M.isManaged(window)
	local windowID = getWindowID(window)
	return M.enabled and windowID and M.windowIndex[windowID] ~= nil and windowRules.isEligible(window, true)
end

function M.getWindowLocation(window)
	if not M.isManaged(window) then
		return nil
	end

	return M.windowIndex[getWindowID(window)]
end

function M.resolveScreenName(screenName)
	if M.screens[screenName] then
		return screenName
	end

	-- The existing left/center/right hotkeys remain useful on a laptop:
	-- all three names simply refer to its only virtual screen.
	if #M.screenOrder == 1 then
		return M.screenOrder[1]
	end

	return nil
end

function M.screenNameForWindow(window)
	local location = M.getWindowLocation(window)

	if location then
		return location.screenName
	end

	local windowFrame = window and window:frame()

	if windowFrame then
		local centerX = windowFrame.x + windowFrame.w / 2
		local centerY = windowFrame.y + windowFrame.h / 2

		for _, screenName in ipairs(M.screenOrder) do
			local frame = M.screens[screenName].frame

			if
				centerX >= frame.x
				and centerX < frame.x + frame.w
				and centerY >= frame.y
				and centerY < frame.y + frame.h
			then
				return screenName
			end
		end
	end

	return M.currentScreenName or M.screenOrder[1]
end

function M.selectedScreenName()
	local current = M.currentScreenName and M.screens[M.currentScreenName]
	local active = current and current.workspaces[current.activeWorkspace]

	-- Minimizing the last window in a virtual screen can make macOS focus a
	-- window elsewhere. Keep keyboard workspace actions on the empty screen
	-- until the user deliberately focuses another managed window.
	if active and liveMemberCount(active) == 0 then
		return M.currentScreenName
	end

	return M.screenNameForWindow(hs.window.focusedWindow())
end

function M.virtualScreenFrameForWindow(window)
	local screenName = M.screenNameForWindow(window)
	local virtualScreen = screenName and M.screens[screenName]
	return virtualScreen and copyFrame(virtualScreen.frame) or nil
end

function M.render()
	if M.enabled and not M.suspended then
		local expanded
		if M.stacklineExpanded then
			expanded = {
				allScreens = true,
				source = "pinned",
			}
		else
			expanded = M.expandedIndicator or M.mouseExpandedIndicator
		end
		if expanded and expanded.source == "mouse" and not M.collapsed then
			local group = M.screens[expanded.screenName]
			expanded.workspaceIndex = group and group.activeWorkspace or expanded.workspaceIndex
		end
		ui.render(M.screens, M.screenOrder, M.options.ui or {}, expanded, M.collapsed, M.showUnavailableWorkspaces, {
			onWorkspaceClick = function(screenName, workspaceIndex)
				hotkeys.runBeforeHandlers()
				M.noteMouseInteraction()
				if M.activateWorkspaceExplicitly(screenName, workspaceIndex, true, false) then
					M.flashWorkspaceIndicator(screenName, workspaceIndex)
				end
			end,
		})
	else
		ui.clear()
	end

	if M.notifyTimer then
		M.notifyTimer:stop()
	end

	M.notifyTimer = hs.timer.doAfter(M.options.publishDelay or 0.05, function()
		local snapshot = M.snapshot()
		for _, callback in ipairs(M.subscribers) do
			local ok, err = pcall(callback, snapshot)
			if not ok then
				M.logger.e("Workspace subscriber failed: " .. tostring(err))
			end
		end
	end)
end

function M.snapshot()
	local groups = {}
	local selectedGroup = M.selectedScreenName()

	for _, groupID in ipairs(M.screenOrder) do
		local group = M.screens[groupID]
		local workspaces = {}

		for index, workspace in ipairs(group.workspaces or {}) do
			local members = {}
			for _, member in ipairs(workspace.members or {}) do
				if member.window then
					table.insert(members, {
						name = memberDisplayName(member),
						bundleID = member.bundleID,
					})
				end
			end

			if #members > 0 or M.showUnavailableWorkspaces then
				-- Availability is workspace-wide, but its title/icon composition is
				-- the persisted workspace definition. Keep a temporarily missing
				-- member (for example Calendar beside live Reminders) represented.
				local displayMembers = {}
				for _, member in ipairs(workspace.members or {}) do
					local name = memberDisplayName(member)
					if name then
						table.insert(displayMembers, {
							name = name,
							bundleID = member.bundleID,
							available = member.window ~= nil,
						})
					end
				end
				table.insert(workspaces, {
					index = index,
					active = index == group.activeWorkspace,
					members = displayMembers,
					name = #displayMembers > 0 and (function()
						local names = {}
						for _, member in ipairs(displayMembers) do table.insert(names, member.name) end
						return table.concat(names, " + ")
					end)() or "Empty workspace",
					unavailable = #members == 0,
				})
			end
		end

		table.insert(groups, {
			id = groupID,
			label = group.label or groupID,
			active = groupID == selectedGroup,
			activeWorkspace = group.activeWorkspace,
			workspaces = workspaces,
		})
	end

	return {
		version = 1,
		profile = M.profileName,
		collapsed = M.collapsed == true,
		suspended = M.suspended == true,
		groups = groups,
	}
end

function M.toggleUnavailableWorkspaces()
	M.showUnavailableWorkspaces = not M.showUnavailableWorkspaces
	if not M.showUnavailableWorkspaces then
		M.raiseActiveWorkspaces()
	end
	M.render()
	hs.alert.show(M.showUnavailableWorkspaces and "Showing unavailable workspaces" or "Hiding unavailable workspaces")
	return M.showUnavailableWorkspaces
end

function M.subscribe(callback)
	table.insert(M.subscribers, callback)
	callback(M.snapshot())
end

function M.scheduleIndicatorCollapse()
	M.indicatorVersion = (M.indicatorVersion or 0) + 1
	local version = M.indicatorVersion
	if M.indicatorTimer then
		M.indicatorTimer:stop()
	end

	M.indicatorTimer = hs.timer.doAfter(M.options.indicatorDuration or 1.5, function()
		if M.indicatorVersion == version then
			local mouseExpansionEnabled = ((M.options.ui or {}).expandOnMouseMovement == true)
			M.stacklineHovered = mouseExpansionEnabled and ui.containsPoint(hs.mouse.absolutePosition())
			if M.stacklineHovered then
				M.scheduleIndicatorCollapse()
				return
			end
			M.expandedIndicator = nil
			M.mouseExpandedIndicator = nil
			M.indicatorTimer = nil
			M.render()
		end
	end)
end

local function stacklineExpansionEnabled(trigger)
	local options = M.options.ui or {}
	if trigger == "keyboardScreenNavigation" then
		return options.expandOnKeyboardScreenNavigation == true
	end
	if trigger == "mouse" then
		return options.expandOnMouseMovement == true
	end
	if trigger == "windowFocusChange" then
		return options.expandOnWindowFocusChange == true
	end
	-- Explicit workspace changes expand unless explicitly disabled.
	return options.expandOnWorkspaceChange ~= false
end

function M.toggleStacklineExpanded()
	M.stacklineExpanded = not M.stacklineExpanded
	M.indicatorVersion = (M.indicatorVersion or 0) + 1
	if M.indicatorTimer then
		M.indicatorTimer:stop()
	end
	M.indicatorTimer = nil
	M.expandedIndicator = nil
	M.mouseExpandedIndicator = nil
	M.hoveredScreenName = nil
	M.render()
end

function M.activateWorkspaceExplicitly(screenName, workspaceIndex, shouldFocus, shouldMoveMouse)
	local virtualScreen = M.screens[screenName]
	local workspace = virtualScreen and virtualScreen.workspaces[workspaceIndex]
	if not workspace then
		return false
	end

	return M.activateWorkspace(screenName, workspaceIndex, shouldFocus, shouldMoveMouse)
end

function M.flashWorkspaceIndicator(screenName, workspaceIndex, trigger)
	trigger = trigger or "workspaceChange"
	if M.stacklineExpanded or not stacklineExpansionEnabled(trigger) then
		return false
	end
	M.expandedIndicator = { screenName = screenName, workspaceIndex = workspaceIndex, source = "keyboard" }
	M.scheduleIndicatorCollapse()
	M.render()
	return true
end

function M.findWorkspace(screenName, wantedWorkspace)
	for index, workspace in ipairs(M.screens[screenName].workspaces) do
		if workspace == wantedWorkspace then
			return index
		end
	end

	return nil
end

function M.knownScreenForBundle(bundleID)
	for _, screenName in ipairs(M.screenOrder) do
		for _, workspace in ipairs(M.screens[screenName].workspaces) do
			for _, member in ipairs(workspace.members) do
				if member.bundleID == bundleID then
					return screenName
				end
			end
		end
	end

	return nil
end

function M.firstPendingMember(bundleID)
	for _, screenName in ipairs(M.screenOrder) do
		for workspaceIndex, workspace in ipairs(M.screens[screenName].workspaces) do
			for memberIndex, member in ipairs(workspace.members) do
				if member.bundleID == bundleID and not member.window then
					return screenName, workspaceIndex, memberIndex
				end
			end
		end
	end

	return nil
end

function M.findFinderTabReplacement(window)
	if getBundleID(window) ~= "com.apple.finder" then
		return nil
	end

	local newFrame = window:frame()

	for _, screenName in ipairs(M.screenOrder) do
		for workspaceIndex, workspace in ipairs(M.screens[screenName].workspaces) do
			for memberIndex, member in ipairs(workspace.members) do
				local existing = member.window

				if
					member.bundleID == "com.apple.finder"
					and existing
					and existing:id() ~= window:id()
					and not existing:isVisible()
					and framesMatch(existing:frame(), newFrame)
				then
					return screenName, workspaceIndex, memberIndex
				end
			end
		end
	end

	return nil
end

-- Layout ---------------------------------------------------------------------

local function layoutMember(member, frame)
	-- Reserve hidden members' split slots without resizing their hotkey windows.
	-- Parked windows still need to move back when their workspace is selected.
	if not member.parked and not methodReturnsTrue(member.window, "isVisible") then return false end
	local changed = setFrameIfChanged(member.window, frame)
	member.parked = false
	return changed
end

function M.layoutWorkspace(screenName, workspace, shouldVerify)
	local virtualScreen = M.screens[screenName]
	local liveMembers = {}

	for memberIndex, member in ipairs(workspace.members) do
		if member.window then
			if member.window:isFullScreen() then
				return
			end
			table.insert(liveMembers, { member = member, index = memberIndex })
		end
	end

	if #liveMembers == 0 then
		return
	end

	if #liveMembers == 1 then
		layoutMember(liveMembers[1].member, copyFrame(virtualScreen.frame))
		return
	end

	local defaultMinWidth = M.options.defaultMinWidth or 200
	local leftMin = workspace.members[1].minWidth or defaultMinWidth
	local rightMin = workspace.members[2].minWidth or defaultMinWidth

	if leftMin + rightMin > virtualScreen.frame.w then
		M.splitImpossibleWorkspace(screenName, workspace)
		return
	end

	local splitRatio = tonumber(workspace.splitRatio)
	if not splitRatio and workspace.leftWidth then
		splitRatio = workspace.leftWidth / math.max(1, virtualScreen.frame.w)
	end
	splitRatio = clamp(splitRatio or 0.5, 0, 1)
	workspace.splitRatio = splitRatio
	local requestedLeftWidth = round(virtualScreen.frame.w * splitRatio)
	requestedLeftWidth = clamp(requestedLeftWidth, leftMin, virtualScreen.frame.w - rightMin)
	workspace.leftWidth = requestedLeftWidth

	local leftFrame = copyFrame(virtualScreen.frame)
	leftFrame.w = requestedLeftWidth
	local rightFrame = copyFrame(virtualScreen.frame)
	rightFrame.x = virtualScreen.frame.x + requestedLeftWidth
	rightFrame.w = virtualScreen.frame.w - requestedLeftWidth

	local leftChanged = layoutMember(workspace.members[1], leftFrame)
	local rightChanged = layoutMember(workspace.members[2], rightFrame)

	if shouldVerify ~= false and (leftChanged or rightChanged) then
		if shouldVerify ~= "continue" then
			workspace.verifyPass = 0
		end

		workspace.resizeVersion = (workspace.resizeVersion or 0) + 1
		local version = workspace.resizeVersion

		hs.timer.doAfter(M.options.verifyDelay or 0.08, function()
			M.verifyWorkspaceLayout(screenName, workspace, requestedLeftWidth, version)
		end)
	end
end

function M.verifyWorkspaceLayout(screenName, workspace, requestedLeftWidth, version)
	if workspace.resizeVersion ~= version or not M.findWorkspace(screenName, workspace) then
		return
	end

	local left = workspace.members[1]
	local right = workspace.members[2]

	if
		not left
		or not right
		or not left.window
		or not right.window
		or left.window:isFullScreen()
		or right.window:isFullScreen()
		or not methodReturnsTrue(left.window, "isVisible")
		or not methodReturnsTrue(right.window, "isVisible")
	then
		return
	end

	local virtualScreen = M.screens[screenName]
	local tolerance = M.options.frameTolerance or 2
	local leftFrame = left.window:frame()
	local rightFrame = right.window:frame()
	local requestedRightWidth = virtualScreen.frame.w - requestedLeftWidth
	local learnedMinimum = false

	if leftFrame.w > requestedLeftWidth + tolerance then
		left.minWidth = math.max(left.minWidth or 0, round(leftFrame.w))
		learnedMinimum = true
	end

	if rightFrame.w > requestedRightWidth + tolerance then
		right.minWidth = math.max(right.minWidth or 0, round(rightFrame.w))
		learnedMinimum = true
	end

	local defaultMinWidth = M.options.defaultMinWidth or 200
	local leftMin = left.minWidth or defaultMinWidth
	local rightMin = right.minWidth or defaultMinWidth

	if leftMin + rightMin > virtualScreen.frame.w then
		M.splitImpossibleWorkspace(screenName, workspace)
		return
	end

	local correctedWidth = clamp(requestedLeftWidth, leftMin, virtualScreen.frame.w - rightMin)

	if learnedMinimum or correctedWidth ~= workspace.leftWidth then
		workspace.leftWidth = correctedWidth
		workspace.verifyPass = (workspace.verifyPass or 0) + 1
		M.layoutWorkspace(screenName, workspace, workspace.verifyPass < 2 and "continue" or false)
	end

	M.render()
end

function M.layoutAllWorkspaces()
	for _, screenName in ipairs(M.screenOrder) do
		for _, workspace in ipairs(M.screens[screenName].workspaces) do
			M.layoutWorkspace(screenName, workspace)
		end
	end
end

function M.raiseWorkspace(workspace, shouldFocus, shouldMoveMouse)
	local focusIndex = clamp(workspace.focusedMember or 1, 1, #workspace.members)

	for _, member in ipairs(workspace.members) do
		if windowRules.isEligible(member.window) and methodReturnsTrue(member.window, "isVisible") then
			member.window:raise()
		end
	end

	if shouldFocus then
		local focusedMember = workspace.members[focusIndex]

		if not focusedMember or not focusedMember.window then
			for index, member in ipairs(workspace.members) do
				if member.window then
					focusedMember = member
					workspace.focusedMember = index
					break
				end
			end
		end

		if focusedMember and focusedMember.window then
			focusWindow(focusedMember.window, shouldMoveMouse)
		end
	end
end

function M.parkWorkspace(workspace)
	local offset = M.options.parkingOffset or 1

	for _, member in ipairs(workspace.members) do
		local window = member.window

		if window and not window:isFullScreen() and not member.parked then
			local frame = window:frame()
			frame.x = M.physicalFrame.x + M.physicalFrame.w + offset
			frame.y = M.physicalFrame.y + M.physicalFrame.h + offset
			-- Mark it first: moving the window can synchronously produce a
			-- not-visible event on some applications.
			member.parked = true
			setFrameIfChanged(window, frame)
		end
	end
end

function M.parkAllWorkspaces(screenName)
	for _, workspace in ipairs(M.screens[screenName].workspaces) do
		if liveMemberCount(workspace) > 0 then
			M.parkWorkspace(workspace)
		end
	end
end

function M.parkAllGroups()
	for _, groupID in ipairs(M.screenOrder) do
		M.parkAllWorkspaces(groupID)
	end
end

function M.parkInactiveWorkspaces()
	if not M.enabled or M.suspended then
		return false
	end

	local screenName = M.selectedScreenName()
	local virtualScreen = screenName and M.screens[screenName]

	if not virtualScreen then
		return false
	end

	for _, groupID in ipairs(M.screenOrder) do
		-- Separate ultrawide groups do not overlap, so only clear the selected
		-- region. Collapsed laptop groups share a frame and must all be cleared.
		if M.collapsed or groupID == screenName then
			local group = M.screens[groupID]
			for workspaceIndex, workspace in ipairs(group.workspaces) do
				local isActive = groupID == screenName and workspaceIndex == virtualScreen.activeWorkspace
				if not isActive then
					M.parkWorkspace(workspace)
				end
			end
		end
	end

	local active = virtualScreen.workspaces[virtualScreen.activeWorkspace]
	if active and liveMemberCount(active) > 0 then
		M.raiseWorkspace(active, false)
	end

	return true
end

function M.activateWorkspace(screenName, workspaceIndex, shouldFocus, shouldMoveMouse)
	local virtualScreen = M.screens[screenName]
	if not virtualScreen then
		return false
	end
	local workspace = virtualScreen.workspaces[workspaceIndex]

	if not workspace then
		return false
	end

	M.currentScreenName = screenName
	virtualScreen.activeWorkspace = workspaceIndex

	if M.collapsed and liveMemberCount(workspace) == 0 then
		-- A non-empty target covers the previous workspace once raised. Parking
		-- every window first makes macOS redraw/clamp them one by one and causes
		-- the visible Finder/desktop flash seen on the built-in display.
		M.parkAllGroups()
	end

	if liveMemberCount(workspace) > 0 then
		M.layoutWorkspace(screenName, workspace)
		M.raiseWorkspace(workspace, shouldFocus ~= false, shouldMoveMouse)
	else
		-- Non-empty workspaces cover one another, so ordinary navigation only
		-- raises the target. Parking is needed solely to expose an empty one.
		M.parkAllWorkspaces(screenName)
	end

	M.render()

	return true
end

function M.raiseActiveWorkspaces()
	-- Background lifecycle events must not cover/dismiss an active launcher or
	-- dialog by raising its application's main window over it.
	local focused = hs.window.focusedWindow()
	if focused and not windowRules.isEligible(focused) then return end

	if M.collapsed then
		local screenName = M.currentScreenName or M.screenOrder[1]
		local virtualScreen = M.screens[screenName]
		local active = virtualScreen and virtualScreen.workspaces[virtualScreen.activeWorkspace]
		local activeIndex = virtualScreen and virtualScreen.activeWorkspace
		if not isWorkspaceNavigable(active) then
			active, activeIndex = virtualScreen and availableWorkspace(virtualScreen, virtualScreen.activeWorkspace)
		end

		if not active then
			for _, candidateName in ipairs(M.screenOrder) do
				local candidateScreen = M.screens[candidateName]
				local candidate, candidateIndex = availableWorkspace(candidateScreen, candidateScreen.activeWorkspace)
				if candidate then
					screenName = candidateName
					virtualScreen = candidateScreen
					active = candidate
					activeIndex = candidateIndex
					break
				end
			end
		end

		if active then
			M.currentScreenName = screenName
			virtualScreen.activeWorkspace = activeIndex
		end

		if active then
			M.layoutWorkspace(screenName, active)
			M.raiseWorkspace(active, false)
		else
			M.parkAllGroups()
		end
		return
	end

	for _, screenName in ipairs(M.screenOrder) do
		local virtualScreen = M.screens[screenName]
		local active = virtualScreen.workspaces[virtualScreen.activeWorkspace]

		if not isWorkspaceNavigable(active) then
			local available, availableIndex = availableWorkspace(virtualScreen, virtualScreen.activeWorkspace)
			if available then
				active = available
				virtualScreen.activeWorkspace = availableIndex
			end
		end

		if active and liveMemberCount(active) > 0 then
			M.raiseWorkspace(active, false)
		elseif active then
			M.parkAllWorkspaces(screenName)
		end
	end
end

function M.splitImpossibleWorkspace(screenName, workspace)
	local virtualScreen = M.screens[screenName]
	local workspaceIndex = M.findWorkspace(screenName, workspace)

	if not workspaceIndex or #workspace.members ~= 2 then
		return
	end

	local first = { members = { workspace.members[1] }, focusedMember = 1, keepEmpty = workspace.keepEmpty }
	local second = { members = { workspace.members[2] }, focusedMember = 1 }
	local secondWasFocused = workspace.focusedMember == 2

	virtualScreen.workspaces[workspaceIndex] = first
	table.insert(virtualScreen.workspaces, workspaceIndex + 1, second)

	if virtualScreen.activeWorkspace == workspaceIndex and secondWasFocused then
		virtualScreen.activeWorkspace = workspaceIndex + 1
	elseif virtualScreen.activeWorkspace > workspaceIndex then
		virtualScreen.activeWorkspace = virtualScreen.activeWorkspace + 1
	end

	M.rebuildWindowIndex()
	M.layoutWorkspace(screenName, first)
	M.layoutWorkspace(screenName, second)
	M.raiseActiveWorkspaces()
	M.render()
	hs.alert.show("Windows do not fit in one workspace; split into two workspaces")
end

-- Live window restoration ----------------------------------------------------

function M.restoreWindows(preserveExisting)
	-- Inactive workspaces are intentionally parked outside the physical frame.
	-- A visible-only window filter omits some of those windows, which makes an
	-- otherwise intact saved workspace look unavailable after a reload.
	local filter = hs.window.filter.new()
	-- The inherited default rejects invisible windows. Parked workspaces are
	-- intentionally invisible, so start from an unrestricted default before
	-- applying the standard-window/fullscreen constraints.
	filter:setDefaultFilter({})
	filter:setOverrideFilter({ fullscreen = false, allowRoles = "AXStandardWindow" })
	filter:setSortOrder(hs.window.filter.sortByCreated)
	local windows = {}
	for _, window in ipairs(filter:getWindows()) do
		if windowRules.isEligible(window) then table.insert(windows, window) end
	end
	local used = {}
	if preserveExisting then
		local byID = {}
		for _, window in ipairs(windows) do
			local id = window:id()
			if id then byID[id] = window end
		end
		-- Reserve surviving window IDs before matching missing members by app.
		-- Two windows of the same app must not swap workspaces after wake.
		for _, screenName in ipairs(M.screenOrder) do
			for _, workspace in ipairs(M.screens[screenName].workspaces) do
				for _, member in ipairs(workspace.members) do
					local window = member.windowID and byID[member.windowID]
					if window and not used[member.windowID] and getBundleID(window) == member.bundleID then
						setMemberWindow(member, window)
						used[member.windowID] = true
					else
						setMemberWindow(member, nil)
					end
				end
			end
		end
	end

	for _, screenName in ipairs(M.screenOrder) do
		for _, workspace in ipairs(M.screens[screenName].workspaces) do
			for _, member in ipairs(workspace.members) do
				if not (preserveExisting and member.window) then
					setMemberWindow(member, nil)

					for _, window in ipairs(windows) do
						local windowID = window:id()

						if windowID and not used[windowID] and getBundleID(window) == member.bundleID then
							setMemberWindow(member, window)
							member.name = getApplicationName(window) or member.name or nameFromBundleID(member.bundleID)
							used[windowID] = true
							break
						end
					end
				end
			end
		end
	end

	for _, window in ipairs(windows) do
		local windowID = window:id()
		local bundleID = getBundleID(window)

		if windowID and not used[windowID] and bundleID then
			local screenName = M.knownScreenForBundle(bundleID)

			if screenName then
				local virtualScreen = M.screens[screenName]
				table.insert(virtualScreen.workspaces, {
					members = {
						{
							bundleID = bundleID,
							name = getApplicationName(window) or nameFromBundleID(bundleID),
							pid = getApplicationPID(window),
							windowID = windowID,
							window = window,
						},
					},
					focusedMember = 1,
				})
				used[windowID] = true
			end
		end
	end

	M.rebuildWindowIndex()
	if M.collapsed then
		M.parkInactiveWorkspaces()
	else
		M.layoutAllWorkspaces()
	end
	M.raiseActiveWorkspaces()
end

function M.attachCreatedWindow(window)
	if
		not M.enabled
		or M.suspended
		or not window
		or not window:isVisible()
		or not windowRules.isEligible(window)
	then
		return
	end

	-- Some applications replace their window without delivering a usable
	-- destruction event. Reconcile stale IDs before assigning the replacement.
	M.reconcileWindows()
	local windowID = getWindowID(window)
	if not windowID or M.windowIndex[windowID] then
		return
	end

	local bundleID = getBundleID(window)

	if not bundleID then
		return
	end

	local screenName, workspaceIndex, memberIndex
	local launchTarget = M.launchTargets and M.launchTargets[bundleID]

	if launchTarget then
		screenName = launchTarget.screenName
		workspaceIndex = M.screens[screenName] and M.findWorkspace(screenName, launchTarget.workspace)
		if workspaceIndex then
			for index, member in ipairs(launchTarget.workspace.members) do
				if member == launchTarget.member and not member.window then
					memberIndex = index
					break
				end
			end
		end
		M.launchTargets[bundleID] = nil
	end

	if not memberIndex then
		screenName, workspaceIndex, memberIndex = M.firstPendingMember(bundleID)
	end

	if not screenName then
		screenName, workspaceIndex, memberIndex = M.findFinderTabReplacement(window)
	end

	if screenName then
		local workspace = M.screens[screenName].workspaces[workspaceIndex]
		local member = workspace.members[memberIndex]
		setMemberWindow(member, window)
		member.name = getApplicationName(window) or member.name or nameFromBundleID(bundleID)
		M.rebuildWindowIndex()
		M.layoutWorkspace(screenName, workspace)
		M.raiseActiveWorkspaces()
		M.render()
		return
	end

	screenName = M.knownScreenForBundle(bundleID)

	if screenName then
		local virtualScreen = M.screens[screenName]
		local workspace = {
			members = {
				{
					bundleID = bundleID,
					name = getApplicationName(window) or nameFromBundleID(bundleID),
					pid = getApplicationPID(window),
					windowID = windowID,
					window = window,
				},
			},
			focusedMember = 1,
		}

		table.insert(virtualScreen.workspaces, workspace)
		M.rebuildWindowIndex()
		M.activateWorkspace(screenName, #virtualScreen.workspaces)
	end
end

local function destroyedWindowLocation(window)
	if not window then
		return nil
	end

	-- The accessibility object can already be invalid by the time macOS
	-- reports its destruction, so window:id() is not a reliable sole lookup.
	local ok, windowID = pcall(function()
		return window:id()
	end)
	if ok and windowID and M.windowIndex[windowID] then
		return M.windowIndex[windowID]
	end

	for _, screenName in ipairs(M.screenOrder) do
		for workspaceIndex, workspace in ipairs(M.screens[screenName].workspaces) do
			for memberIndex, member in ipairs(workspace.members) do
				if member.window == window then
					return {
						screenName = screenName,
						workspaceIndex = workspaceIndex,
						memberIndex = memberIndex,
					}
				end
			end
		end
	end

	return nil
end

local function clearUnavailableIndicator(screenName, workspaceIndex)
	for _, field in ipairs({ "expandedIndicator", "mouseExpandedIndicator" }) do
		local indicator = M[field]
		if indicator and indicator.screenName == screenName and indicator.workspaceIndex == workspaceIndex then
			M[field] = nil
		end
	end

	if not M.expandedIndicator and not M.mouseExpandedIndicator then
		M.indicatorVersion = (M.indicatorVersion or 0) + 1
		if M.indicatorTimer then
			M.indicatorTimer:stop()
		end
		M.indicatorTimer = nil
	end
end

function M.windowDestroyed(window)
	local location = destroyedWindowLocation(window)

	if not location then
		return
	end

	local virtualScreen = M.screens[location.screenName]
	local workspace = virtualScreen.workspaces[location.workspaceIndex]
	local member = workspace.members[location.memberIndex]
	-- Clear the stale object before doing any other work. Its saved name and
	-- bundle ID remain available for UI labels and a later stack restore.
	setMemberWindow(member, nil)
	member.name = member.name or nameFromBundleID(member.bundleID)

	if liveMemberCount(workspace) == 0 then
		clearUnavailableIndicator(location.screenName, location.workspaceIndex)
	end

	M.rebuildWindowIndex()
	M.raiseActiveWorkspaces()
	M.render()
end

-- Visibility is not window lifetime: hotkey windows can disappear without
-- hiding their application or becoming minimized. Check the AX object itself.
local function windowUnavailable(window)
	if not getWindowID(window) then return true end
	local ok, application = pcall(function() return window:application() end)
	return not ok or not application
		or not methodReturnsTrue(application, "isRunning")
		or not windowRules.isEligible(window, true)
end

function M.windowNotVisible(window)
	-- Keep its membership and split geometry until destruction or app exit.
	-- Hidden windows must not participate in delayed minimum-width learning.
	local location = M.getWindowLocation(window)
	local group = location and M.screens[location.screenName]
	local workspace = group and group.workspaces[location.workspaceIndex]
	if workspace then workspace.resizeVersion = (workspace.resizeVersion or 0) + 1 end
end

function M.windowVisible(window)
	if not M.enabled or M.suspended or not windowRules.isEligible(window) then return end
	M.visibilityTimers = M.visibilityTimers or {}
	local windowID = getWindowID(window)
	if not windowID then return end
	if M.visibilityTimers[windowID] then M.visibilityTimers[windowID]:stop() end
	-- Let hotkey-window animations finish before restoring the split frame.
	M.visibilityTimers[windowID] = hs.timer.doAfter(M.options.visibilityDelay or 0.1, function()
		M.visibilityTimers[windowID] = nil
		if not M.enabled or M.suspended or not windowRules.isEligible(window) or not methodReturnsTrue(window, "isVisible") then return end
		local location = M.getWindowLocation(window)
		if not location then
			M.attachCreatedWindow(window)
			return
		end
		local group = M.screens[location.screenName]
		local workspace = group and group.workspaces[location.workspaceIndex]
		local member = workspace and workspace.members[location.memberIndex]
		if member and not member.parked then
			M.layoutWorkspace(location.screenName, workspace)
			M.render()
		end
	end)
end

function M.applicationTerminated(pid)
	if not pid then
		return
	end

	local changed = false
	for _, screenName in ipairs(M.screenOrder) do
		for workspaceIndex, workspace in ipairs(M.screens[screenName].workspaces) do
			local workspaceChanged = false
			for _, member in ipairs(workspace.members) do
				if member.window and member.pid == pid then
					setMemberWindow(member, nil)
					member.name = member.name or nameFromBundleID(member.bundleID)
					changed = true
					workspaceChanged = true
				end
			end

			if workspaceChanged and liveMemberCount(workspace) == 0 then
				clearUnavailableIndicator(screenName, workspaceIndex)
			end
		end
	end

	if changed then
		M.rebuildWindowIndex()
		M.raiseActiveWorkspaces()
		M.render()
	end
end

function M.applicationDeactivated(pid)
	if pid then M.reconcileWindows() end
end

function M.reconcileWindows()
	local changed = false

	for _, screenName in ipairs(M.screenOrder) do
		for workspaceIndex, workspace in ipairs(M.screens[screenName].workspaces) do
			local workspaceChanged = false
			for _, member in ipairs(workspace.members) do
				if member.window then
					local unavailable = windowUnavailable(member.window)

					if unavailable then
						setMemberWindow(member, nil)
						member.name = member.name or nameFromBundleID(member.bundleID)
						changed = true
						workspaceChanged = true
					end
				end
			end

			if workspaceChanged and liveMemberCount(workspace) == 0 then
				clearUnavailableIndicator(screenName, workspaceIndex)
			end
		end
	end

	if changed then
		M.rebuildWindowIndex()
		M.raiseActiveWorkspaces()
		M.render()
	end

	return changed
end

function M.windowFocused(window)
	if M.suspended then
		return
	end

	local location = M.getWindowLocation(window)

	if not location then
		return
	end

	local previousScreenName = M.currentScreenName
	local virtualScreen = M.screens[location.screenName]
	local workspace = virtualScreen.workspaces[location.workspaceIndex]
	workspace.focusedMember = location.memberIndex
	M.activateWorkspace(location.screenName, location.workspaceIndex, false)
	if previousScreenName and previousScreenName ~= location.screenName then
		local threshold = tonumber(M.options.mouseFocusDetectionWindow) or 0.5
		local mouseTriggered = M.lastMouseDownAt
			and hs.timer.secondsSinceEpoch() - M.lastMouseDownAt <= threshold
		M.flashWorkspaceIndicator(
			location.screenName,
			location.workspaceIndex,
			mouseTriggered and "mouse" or "windowFocusChange"
		)
	end
end

function M.startMouseFocusWatcher()
	if M.mouseFocusWatcher then
		M.mouseFocusWatcher:stop()
	end
	local eventTypes = hs.eventtap.event.types
	M.mouseFocusWatcher = hs.eventtap.new({
		eventTypes.leftMouseDown,
		eventTypes.rightMouseDown,
		eventTypes.otherMouseDown,
	}, function()
		M.lastMouseDownAt = hs.timer.secondsSinceEpoch()
		return false
	end)
	M.mouseFocusWatcher:start()
end

function M.startWindowWatcher()
	if M.windowFilter then M.windowFilter:unsubscribeAll() end
	M.windowFilter = hs.window.filter.new()
	-- Watch hidden windows too, so their eventual destruction is delivered.
	M.windowFilter:setDefaultFilter({})
	M.windowFilter:setOverrideFilter({ fullscreen = false, allowRoles = "AXStandardWindow" })
	M.windowFilter:subscribe(hs.window.filter.windowCreated, function(window)
		hs.timer.doAfter(0.5, function()
			M.attachCreatedWindow(window)
		end)
	end)
	M.windowFilter:subscribe(hs.window.filter.windowDestroyed, function(window)
		M.windowDestroyed(window)
	end)
	M.windowFilter:subscribe(hs.window.filter.windowNotVisible, function(window)
		M.windowNotVisible(window)
	end)
	M.windowFilter:subscribe(hs.window.filter.windowVisible, function(window)
		M.windowVisible(window)
	end)
	M.windowFilter:subscribe(hs.window.filter.windowRejected, function()
		M.reconcileWindows()
	end)
	M.windowFilter:subscribe(hs.window.filter.windowFocused, function(window)
		M.windowFocused(window)
	end)
end

function M.startApplicationWatcher()
	M.applicationWatcher = hs.application.watcher.new(function(_, eventType, application)
		if not application then
			return
		end
		local ok, pid = pcall(function()
			return application:pid()
		end)
		if not ok then
			return
		end

		if eventType == hs.application.watcher.deactivated then
			-- A normal application switch leaves its windows visible. Quit can
			-- instead leave a stale AX window without a destruction event.
			hs.timer.doAfter(0, function()
				M.applicationDeactivated(pid)
			end)
			return
		end

		if eventType ~= hs.application.watcher.terminated then
			return
		end
		M.applicationTerminated(pid)
	end)
	M.applicationWatcher:start()
end

function M.screenNameAtPoint(point)
	if not point then
		return nil
	end
	if M.collapsed then
		return M.selectedScreenName() or M.screenOrder[1]
	end

	for _, screenName in ipairs(M.screenOrder) do
		local frame = M.screens[screenName].frame
		if
			point.x >= frame.x
			and point.x < frame.x + frame.w
			and point.y >= frame.y
			and point.y < frame.y + frame.h
		then
			return screenName
		end
	end

	return nil
end

function M.startWorkspaceScrollWatcher()
	if M.workspaceScrollWatcher then
		M.workspaceScrollWatcher:stop()
	end

	local eventTypes = hs.eventtap.event.types
	local properties = hs.eventtap.event.properties
	M.workspaceScrollWatcher = hs.eventtap.new({ eventTypes.scrollWheel }, function(event)
		if not M.enabled or M.suspended then
			return false
		end

		local flags = event:getFlags()
		local point = hs.mouse.absolutePosition()
		local stacklineScreen, _, overStackline = ui.hitTest(point)
		local altOnly = flags.alt and not flags.cmd and not flags.ctrl and not flags.shift
		local unmodified = not flags.alt and not flags.cmd and not flags.ctrl and not flags.shift
		if not altOnly and not (unmodified and overStackline) then
			return false
		end

		local screenName = stacklineScreen or M.screenNameAtPoint(point)
		if not screenName then
			return false
		end

		local delta = event:getProperty(properties.scrollWheelEventDeltaAxis1) or 0
		if delta == 0 then
			return true
		end

		local now = hs.timer.secondsSinceEpoch()
		local throttle = tonumber(M.options.workspaceScrollThrottle) or 0.18
		if M.lastWorkspaceScrollAt and now - M.lastWorkspaceScrollAt < throttle then
			return true
		end
		M.lastWorkspaceScrollAt = now

		local direction = delta > 0 and 1 or -1
		if M.options.workspaceScrollDirection == "natural" then
			direction = -direction
		end

		hotkeys.runBeforeHandlers()
		M.noteMouseInteraction()
		if M.collapsed then
			M.cycleWorkspace(direction, false)
		else
			M.cycleWorkspaceInGroup(screenName, direction, false)
		end
		return true
	end)
	M.workspaceScrollWatcher:start()
end

function M.startWorkspaceHoverWatcher()
	if M.workspaceHoverWatcher then
		M.workspaceHoverWatcher:stop()
	end
	M.workspaceHoverWatcher = nil

	if not stacklineExpansionEnabled("mouse") then
		M.hoveredScreenName = nil
		M.mouseExpandedIndicator = nil
		M.stacklineHovered = false
		return
	end

	M.hoveredScreenName = nil
	M.workspaceHoverWatcher = hs.eventtap.new({ hs.eventtap.event.types.mouseMoved }, function()
		if not M.enabled or M.suspended then
			return false
		end

		local point = hs.mouse.absolutePosition()
		local stacklineScreen, stacklineWorkspace, overStackline = ui.hitTest(point)
		local screenName = stacklineScreen or M.screenNameAtPoint(point)
		local wasOverStackline = M.stacklineHovered
		M.stacklineHovered = overStackline

		-- Collapsed virtual screens all occupy the same physical display. Treat
		-- Stackline as one surface and follow its workspace rows directly instead
		-- of interpreting each row's group as a newly hovered screen.
		if M.collapsed then
			M.hoveredScreenName = nil
			local previous = M.mouseExpandedIndicator
			if overStackline and stacklineScreen then
				local changed = not previous
					or previous.screenName ~= stacklineScreen
					or previous.workspaceIndex ~= stacklineWorkspace
				M.mouseExpandedIndicator = {
					screenName = stacklineScreen,
					workspaceIndex = stacklineWorkspace or M.screens[stacklineScreen].activeWorkspace,
					source = "mouse",
				}
				if changed then
					M.scheduleIndicatorCollapse()
					M.render()
				end
			elseif previous or wasOverStackline then
				M.mouseExpandedIndicator = nil
				M.render()
			end
			return false
		end

		if screenName ~= M.hoveredScreenName then
			M.hoveredScreenName = screenName
			M.expandedIndicator = nil
			local group = screenName and M.screens[screenName]
			M.mouseExpandedIndicator = group
					and {
						screenName = screenName,
						workspaceIndex = (stacklineScreen == screenName and stacklineWorkspace)
							or group.activeWorkspace,
						source = "mouse",
					}
				or nil

			if M.mouseExpandedIndicator then
				M.scheduleIndicatorCollapse()
			else
				M.indicatorVersion = (M.indicatorVersion or 0) + 1
				if M.indicatorTimer then
					M.indicatorTimer:stop()
				end
				M.indicatorTimer = nil
			end

			M.render()
			return false
		end

		if overStackline and not wasOverStackline then
			local group = stacklineScreen and M.screens[stacklineScreen]
			M.mouseExpandedIndicator = group
					and {
						screenName = stacklineScreen,
						workspaceIndex = stacklineWorkspace or group.activeWorkspace,
						source = "mouse",
					}
				or nil
			if M.mouseExpandedIndicator then
				M.scheduleIndicatorCollapse()
			end
			M.render()
			return false
		end

		if wasOverStackline and not overStackline and M.mouseExpandedIndicator then
			M.mouseExpandedIndicator = nil
			M.render()
		end

		return false
	end)
	M.workspaceHoverWatcher:start()
end

-- Workspace membership -------------------------------------------------------

function M.detachWindow(window)
	local location = M.getWindowLocation(window)

	if not location then
		local bundleID = getBundleID(window)
		return {
			bundleID = bundleID,
			name = getApplicationName(window) or nameFromBundleID(bundleID),
			pid = getApplicationPID(window),
			windowID = getWindowID(window),
			window = window,
		}
	end

	local virtualScreen = M.screens[location.screenName]
	local workspace = virtualScreen.workspaces[location.workspaceIndex]
	local member = table.remove(workspace.members, location.memberIndex)
	member.name = getApplicationName(window) or member.name or nameFromBundleID(member.bundleID)
	member.pid = getApplicationPID(window) or member.pid
	member.windowID = getWindowID(window) or member.windowID

	if #workspace.members == 0 then
		if workspace.keepEmpty then
			workspace.leftWidth = nil
			workspace.splitRatio = nil
			workspace.focusedMember = 1
		else
			table.remove(virtualScreen.workspaces, location.workspaceIndex)
			virtualScreen.activeWorkspace =
				clamp(virtualScreen.activeWorkspace, 1, math.max(1, #virtualScreen.workspaces))
		end
	else
		workspace.leftWidth = nil
		workspace.splitRatio = nil
		workspace.focusedMember = 1
		M.layoutWorkspace(location.screenName, workspace)
	end

	M.rebuildWindowIndex()
	return member
end

function M.addWindowToWorkspace(screenName, workspace, window, allowEmptyWorkspace)
	local bundleID = getBundleID(window)

	if not windowRules.isEligible(window) or not bundleID then
		return false
	end

	local location = M.getWindowLocation(window)
	local workspaceIndex = M.findWorkspace(screenName, workspace)

	if not workspaceIndex then
		return false
	end

	if location and location.screenName == screenName and location.workspaceIndex == workspaceIndex then
		return true
	end

	if not hasLiveAuthoritativeMember(workspace) then
		if not allowEmptyWorkspace or liveMemberCount(workspace) > 0 then
			return false
		end

		-- An explicit move to a numbered workspace is allowed to reclaim a
		-- fully unavailable placeholder. The new window becomes authoritative.
		workspace.members = {}
		workspace.leftWidth = nil
		workspace.splitRatio = nil
		workspace.focusedMember = 1
	end

	-- A restored secondary member whose application is not running must not
	-- reserve the second live slot forever. Adding a new window replaces that
	-- unavailable membership; the authoritative first member remains stable.
	for memberIndex = #workspace.members, 2, -1 do
		if not workspace.members[memberIndex].window then
			table.remove(workspace.members, memberIndex)
		end
	end

	if liveMemberCount(workspace) >= 2 then
		hs.alert.show("This workspace already has two windows")
		return false
	end

	local virtualScreen = M.screens[screenName]
	local originalWidth = round(window:frame().w)
	local member = M.detachWindow(window)
	table.insert(workspace.members, member)

	if #workspace.members == 2 then
		local defaultMinWidth = M.options.defaultMinWidth or 200
		local leftMin = workspace.members[1].minWidth or defaultMinWidth
		local rightMin = workspace.members[2].minWidth or defaultMinWidth
		local rightWidth = clamp(originalWidth, rightMin, virtualScreen.frame.w - leftMin)
		workspace.leftWidth = virtualScreen.frame.w - rightWidth
		workspace.splitRatio = workspace.leftWidth / math.max(1, virtualScreen.frame.w)
		workspace.focusedMember = 2
	else
		workspace.focusedMember = 1
	end

	M.rebuildWindowIndex()
	M.activateWorkspace(screenName, M.findWorkspace(screenName, workspace))
	return true
end

function M.moveWindowToScreen(screenName, forceNewWorkspace)
	screenName = M.resolveScreenName(screenName)

	if not M.enabled or not screenName then
		return
	end

	local window = hs.window.focusedWindow()
	local bundleID = getBundleID(window)

	if not windowRules.isEligible(window) or not bundleID then
		return
	end

	local virtualScreen = M.screens[screenName]
	local active = virtualScreen.workspaces[virtualScreen.activeWorkspace]

	if not forceNewWorkspace and active and #active.members == 0 then
		M.addWindowToWorkspace(screenName, active, window, true)
		return
	end

	local member = M.detachWindow(window)
	local workspace = { members = { member }, focusedMember = 1 }

	table.insert(virtualScreen.workspaces, workspace)
	virtualScreen.activeWorkspace = #virtualScreen.workspaces
	M.rebuildWindowIndex()
	M.activateWorkspace(screenName, virtualScreen.activeWorkspace)
end

function M.moveWindowToLeft()
	M.moveWindowToScreen("left")
end

function M.moveWindowToCenter()
	M.moveWindowToScreen("center")
end

function M.moveWindowToRight()
	M.moveWindowToScreen("right")
end

function M.addWindowToActiveWorkspace(screenName)
	screenName = M.resolveScreenName(screenName)

	if not M.enabled or not screenName then
		return
	end

	local window = hs.window.focusedWindow()
	local virtualScreen = M.screens[screenName]
	local target, targetIndex = availableWorkspace(virtualScreen, virtualScreen.activeWorkspace)

	if not windowRules.isEligible(window) or not getBundleID(window) then
		return
	end

	if not target then
		-- An unavailable restored workspace is not a valid add target. Make the
		-- incoming window authoritative in a new, visible workspace instead.
		M.moveWindowToScreen(screenName, true)
		return
	end

	virtualScreen.activeWorkspace = targetIndex
	M.addWindowToWorkspace(screenName, target, window)
end

function M.addWindowToLeftWorkspace()
	M.addWindowToActiveWorkspace("left")
end

function M.addWindowToCenterWorkspace()
	M.addWindowToActiveWorkspace("center")
end

function M.addWindowToRightWorkspace()
	M.addWindowToActiveWorkspace("right")
end

function M.extractWindowFromWorkspace()
	local window = hs.window.focusedWindow()
	local location = M.getWindowLocation(window)

	if not location then
		return
	end

	local virtualScreen = M.screens[location.screenName]
	local workspace = virtualScreen.workspaces[location.workspaceIndex]

	if #workspace.members == 1 then
		M.detachWindow(window)
		M.render()
		return
	end

	local member = table.remove(workspace.members, location.memberIndex)
	workspace.leftWidth = nil
	workspace.splitRatio = nil
	workspace.focusedMember = 1
	local newWorkspace = { members = { member }, focusedMember = 1 }

	table.insert(virtualScreen.workspaces, location.workspaceIndex + 1, newWorkspace)
	virtualScreen.activeWorkspace = location.workspaceIndex + 1
	M.rebuildWindowIndex()
	M.layoutWorkspace(location.screenName, workspace)
	M.activateWorkspace(location.screenName, virtualScreen.activeWorkspace)
end

function M.forgetFocusedWindow()
	local window = hs.window.focusedWindow()

	if M.isManaged(window) then
		M.detachWindow(window)
		M.render()
	end
end

function M.forgetActiveWorkspace()
	return M.deleteActiveWorkspace()
end

-- Navigation -----------------------------------------------------------------

function M.ensureWorkspace(screenName, workspaceIndex)
	local virtualScreen = M.screens[screenName]

	while #virtualScreen.workspaces < workspaceIndex do
		table.insert(virtualScreen.workspaces, { members = {}, focusedMember = 1, keepEmpty = true })
	end

	return virtualScreen.workspaces[workspaceIndex]
end

function M.moveFocusedWindowToWorkspace(workspaceIndex)
	if not M.enabled or workspaceIndex < 1 then
		return false
	end

	local window = hs.window.focusedWindow()
	local screenName = M.screenNameForWindow(window)

	if not windowRules.isEligible(window) or not screenName then
		return false
	end

	local workspace = M.ensureWorkspace(screenName, workspaceIndex)
	workspace.keepEmpty = true
	return M.addWindowToWorkspace(screenName, workspace, window, true)
end

function M.deleteActiveWorkspace()
	if not M.enabled then
		return false
	end

	local screenName = M.selectedScreenName()
	local virtualScreen = screenName and M.screens[screenName]

	if not virtualScreen then
		return false
	end

	local workspaceIndex = virtualScreen.activeWorkspace
	local workspace = virtualScreen.workspaces[workspaceIndex]

	if not workspace then
		return false
	end

	-- Removing a non-empty workspace makes its windows floating again.
	if liveMemberCount(workspace) > 0 then
		M.layoutWorkspace(screenName, workspace)
	end
	table.remove(virtualScreen.workspaces, workspaceIndex)
	virtualScreen.activeWorkspace = clamp(workspaceIndex, 1, math.max(1, #virtualScreen.workspaces))
	M.rebuildWindowIndex()

	local nextWorkspace, nextIndex = availableWorkspace(virtualScreen, virtualScreen.activeWorkspace)
	if nextWorkspace then
		virtualScreen.activeWorkspace = nextIndex
	else
		nextWorkspace = virtualScreen.workspaces[virtualScreen.activeWorkspace]
	end

	if nextWorkspace then
		M.activateWorkspace(screenName, virtualScreen.activeWorkspace)
	else
		M.currentScreenName = screenName
		M.render()
	end

	return true
end

function M.moveActiveWorkspace(delta)
	local screenName = M.selectedScreenName()
	local virtualScreen = screenName and M.screens[screenName]

	if not virtualScreen then
		return false
	end

	local fromIndex = virtualScreen.activeWorkspace
	local toIndex = fromIndex + delta

	if not virtualScreen.workspaces[toIndex] then
		return false
	end

	virtualScreen.workspaces[fromIndex], virtualScreen.workspaces[toIndex] =
		virtualScreen.workspaces[toIndex], virtualScreen.workspaces[fromIndex]
	virtualScreen.activeWorkspace = toIndex
	M.rebuildWindowIndex()
	if not M.flashWorkspaceIndicator(screenName, toIndex) then
		M.render()
	end
	return true
end

function M.moveWorkspaceEarlier()
	return M.moveActiveWorkspace(-1)
end

function M.moveWorkspaceLater()
	return M.moveActiveWorkspace(1)
end

function M.moveGroup(delta)
	local groupID = M.selectedScreenName()
	local layout = M.layouts[M.profileName] or { order = M.screenOrder, weights = M.options.groupWeights or {} }
	local fromIndex

	for index, candidate in ipairs(layout.order) do
		if candidate == groupID then
			fromIndex = index
			break
		end
	end

	local toIndex = fromIndex and fromIndex + delta or nil
	if not toIndex or not layout.order[toIndex] then
		return false
	end

	layout.order[fromIndex], layout.order[toIndex] = layout.order[toIndex], layout.order[fromIndex]
	M.layouts[M.profileName] = layout
	for profileName, otherLayout in pairs(M.layouts) do
		if profileName ~= M.profileName then
			otherLayout.order = {}
			for _, id in ipairs(layout.order) do
				table.insert(otherLayout.order, id)
			end
		end
	end
	M.applyResolvedLayout()
	M.layoutAllWorkspaces()
	M.raiseActiveWorkspaces()
	M.render()
	return true
end

function M.moveGroupEarlier()
	return M.moveGroup(-1)
end

function M.moveGroupLater()
	return M.moveGroup(1)
end

function M.resizeGroup(delta)
	if M.collapsed then
		return false
	end

	local groupID = M.selectedScreenName()
	local layout = M.layouts.ultrawide or { order = M.screenOrder, weights = M.options.groupWeights or {} }
	local groupIndex

	for index, candidate in ipairs(layout.order) do
		if candidate == groupID then
			groupIndex = index
			break
		end
	end

	if not groupIndex then
		return false
	end

	local neighborIndex = groupIndex < #layout.order and groupIndex + 1 or groupIndex - 1
	local neighborID = layout.order[neighborIndex]
	if not neighborID then
		return false
	end

	layout.weights = layout.weights or {}
	local currentWeight = layout.weights[groupID] or 1 / #layout.order
	local neighborWeight = layout.weights[neighborID] or 1 / #layout.order
	local step = math.abs(delta) * (M.options.groupResizeStep or 0.025)
	local direction = delta < 0 and -1 or 1
	local nextWeight = currentWeight + direction * step
	local nextNeighborWeight = neighborWeight - direction * step
	local minimum = M.options.minimumGroupWeight or 0.10

	if nextWeight < minimum or nextNeighborWeight < minimum then
		return false
	end

	layout.weights[groupID] = nextWeight
	layout.weights[neighborID] = nextNeighborWeight
	M.layouts.ultrawide = layout
	M.applyResolvedLayout()
	M.layoutAllWorkspaces()
	M.raiseActiveWorkspaces()
	M.render()
	return true
end

function M.shrinkGroup()
	return M.resizeGroup(-1)
end

function M.growGroup()
	return M.resizeGroup(1)
end

function M.focusWorkspace(workspaceIndex)
	if not M.enabled or workspaceIndex < 1 then
		return false
	end

	local screenName = M.selectedScreenName()

	if not screenName then
		return false
	end

	local workspace = M.ensureWorkspace(screenName, workspaceIndex)
	workspace.keepEmpty = true
	M.rebuildWindowIndex()
	M.activateWorkspaceExplicitly(screenName, workspaceIndex)
	M.flashWorkspaceIndicator(screenName, workspaceIndex)
	return true
end

function M.restoreActiveWorkspace()
	if not M.enabled or M.suspended then
		return false
	end

	local screenName = M.selectedScreenName()
	local virtualScreen = screenName and M.screens[screenName]
	local workspace = virtualScreen and virtualScreen.workspaces[virtualScreen.activeWorkspace]

	if not workspace or liveMemberCount(workspace) > 0 then
		hs.alert.show("Focus an unavailable workspace first")
		return false
	end

	local attempted = 0
	local launched = 0
	local seen = {}

	M.launchTargets = M.launchTargets or {}
	for _, member in ipairs(workspace.members) do
		local bundleID = member.bundleID
		if type(bundleID) == "string" and bundleID ~= "" and not seen[bundleID] then
			seen[bundleID] = true
			attempted = attempted + 1
			M.launchTargets[bundleID] = {
				screenName = screenName,
				workspace = workspace,
				member = member,
			}
			local ok, result = pcall(hs.application.launchOrFocusByBundleID, bundleID)
			if ok and result then
				launched = launched + 1
			else
				M.launchTargets[bundleID] = nil
			end
		end
	end

	if attempted == 0 then
		hs.alert.show("This workspace has no saved applications")
		return false
	end

	if launched == 0 then
		hs.alert.show("Unable to restore workspace applications")
		return false
	elseif launched < attempted then
		hs.alert.show("Some workspace applications could not be opened")
	end

	return true
end

function M.cycleWorkspace(delta, shouldMoveMouse)
	local screenName = M.selectedScreenName()
	local virtualScreen = screenName and M.screens[screenName]

	if not virtualScreen then
		return false
	end

	local locations = {}
	local groups = M.collapsed and M.screenOrder or { screenName }

	for _, groupID in ipairs(groups) do
		for index, workspace in ipairs(M.screens[groupID].workspaces) do
			if isWorkspaceNavigable(workspace) then
				table.insert(locations, { screenName = groupID, workspaceIndex = index })
			end
		end
	end

	if #locations < 2 then
		return false
	end

	local current = 1
	for index, location in ipairs(locations) do
		if location.screenName == screenName and location.workspaceIndex == virtualScreen.activeWorkspace then
			current = index
			break
		end
	end

	local target = locations[((current - 1 + delta) % #locations) + 1]
	M.activateWorkspace(target.screenName, target.workspaceIndex, true, shouldMoveMouse)
	M.flashWorkspaceIndicator(target.screenName, target.workspaceIndex)
	return true
end

function M.cycleWorkspaceInGroup(screenName, delta, shouldMoveMouse)
	local virtualScreen = M.screens[screenName]
	if not M.enabled or M.suspended or not virtualScreen then
		return false
	end

	local workspaceIndices = {}
	for index, workspace in ipairs(virtualScreen.workspaces) do
		if isWorkspaceNavigable(workspace) then
			table.insert(workspaceIndices, index)
		end
	end
	if #workspaceIndices < 2 then
		return false
	end

	local current = 1
	for index, workspaceIndex in ipairs(workspaceIndices) do
		if workspaceIndex == virtualScreen.activeWorkspace then
			current = index
			break
		end
	end

	local targetIndex = workspaceIndices[((current - 1 + delta) % #workspaceIndices) + 1]
	M.activateWorkspace(screenName, targetIndex, true, shouldMoveMouse)
	M.flashWorkspaceIndicator(screenName, targetIndex)
	return true
end

function M.focusPreviousWorkspace()
	M.cycleWorkspace(-1)
end

function M.focusNextWorkspace()
	M.cycleWorkspace(1)
end

function M.focusNorth()
	if not M.cycleWorkspace(-1) then
		M.focusDirectionalNorth()
	end
end

function M.focusSouth()
	if not M.cycleWorkspace(1) then
		M.focusDirectionalSouth()
	end
end

function M.focusMember(memberIndex)
	local location = M.getWindowLocation(hs.window.focusedWindow())

	if not location then
		return false
	end

	local workspace = M.screens[location.screenName].workspaces[location.workspaceIndex]
	local member = workspace.members[memberIndex]

	if not member or not member.window then
		return false
	end

	workspace.focusedMember = memberIndex
	focusWindow(member.window)
	M.render()
	return true
end

function M.focusPreviousMember()
	M.focusMember(1)
end

function M.focusNextMember()
	M.focusMember(2)
end

function M.focusDirectionalNorth()
	focusDirectionalWindow(hs.window.filter.focusNorth)
end

function M.focusDirectionalSouth()
	focusDirectionalWindow(hs.window.filter.focusSouth)
end

function M.focusScreenInDirection(screenName, delta)
	local current = nil

	for index, name in ipairs(M.screenOrder) do
		if name == screenName then
			current = index
			break
		end
	end

	if not current then
		return false
	end

	local index = current + delta

	while M.screenOrder[index] do
		local targetName = M.screenOrder[index]
		local target = M.screens[targetName]
		local active = target.workspaces[target.activeWorkspace]

		if isWorkspaceNavigable(active) then
			if M.activateWorkspace(targetName, target.activeWorkspace) then
				M.flashWorkspaceIndicator(targetName, target.activeWorkspace, "keyboardScreenNavigation")
				return true
			end
		end

		for workspaceIndex, workspace in ipairs(target.workspaces) do
			if isWorkspaceNavigable(workspace) then
				if M.activateWorkspace(targetName, workspaceIndex) then
					M.flashWorkspaceIndicator(targetName, workspaceIndex, "keyboardScreenNavigation")
					return true
				end
			end
		end

		index = index + delta
	end

	return false
end

function M.focusWest()
	local window = hs.window.focusedWindow()
	local location = M.getWindowLocation(window)
	local screenName = M.selectedScreenName()

	if not screenName then
		focusDirectionalWindow(hs.window.filter.focusWest)
		return
	end

	if location and location.screenName == screenName and location.memberIndex == 2 and M.focusMember(1) then
		return
	end

	if not M.focusScreenInDirection(screenName, -1) then
		focusDirectionalWindow(hs.window.filter.focusWest)
	end
end

function M.focusEast()
	local window = hs.window.focusedWindow()
	local location = M.getWindowLocation(window)
	local screenName = M.selectedScreenName()

	if not screenName then
		focusDirectionalWindow(hs.window.filter.focusEast)
		return
	end

	if location and location.screenName == screenName and location.memberIndex == 1 and M.focusMember(2) then
		return
	end

	if not M.focusScreenInDirection(screenName, 1) then
		focusDirectionalWindow(hs.window.filter.focusEast)
	end
end

-- Member resizing ------------------------------------------------------------

function M.resizeFocusedMember(direction)
	local location = M.getWindowLocation(hs.window.focusedWindow())

	if not location then
		return
	end

	local virtualScreen = M.screens[location.screenName]
	local workspace = virtualScreen.workspaces[location.workspaceIndex]

	if #workspace.members ~= 2 or not workspace.members[1].window or not workspace.members[2].window then
		return
	end

	local amount = M.options.resizeStep or 80
	local change = location.memberIndex == 1 and direction * amount or -direction * amount
	workspace.leftWidth = round(virtualScreen.frame.w * (workspace.splitRatio or 0.5)) + change
	workspace.splitRatio = clamp(workspace.leftWidth / math.max(1, virtualScreen.frame.w), 0, 1)
	M.layoutWorkspace(location.screenName, workspace)
	M.render()
end

function M.growFocusedMember()
	M.resizeFocusedMember(1)
end

function M.shrinkFocusedMember()
	M.resizeFocusedMember(-1)
end

function M.resetWorkspaceSplit()
	local location = M.getWindowLocation(hs.window.focusedWindow())

	if not location then
		return
	end

	local virtualScreen = M.screens[location.screenName]
	local workspace = virtualScreen.workspaces[location.workspaceIndex]

	if #workspace.members == 2 then
		workspace.leftWidth = round(virtualScreen.frame.w / 2)
		workspace.splitRatio = 0.5
		M.layoutWorkspace(location.screenName, workspace)
	end
end

-- Named handlers keep declarative hotkey configuration simple.
for index = 1, 9 do
	local workspaceIndex = index
	workspaceHotkeyHandlers["focusWorkspace" .. workspaceIndex] = function()
		M.focusWorkspace(workspaceIndex)
	end
	workspaceHotkeyHandlers["moveFocusedWindowToWorkspace" .. workspaceIndex] = function()
		M.moveFocusedWindowToWorkspace(workspaceIndex)
	end
	local groupIndex = index
	workspaceHotkeyHandlers["moveWindowToGroup" .. groupIndex] = function()
		local groupID = M.screenOrder[groupIndex]
		if groupID then
			M.moveWindowToScreen(groupID)
		end
	end
	workspaceHotkeyHandlers["addWindowToGroup" .. groupIndex] = function()
		local groupID = M.screenOrder[groupIndex]
		if groupID then
			M.addWindowToActiveWorkspace(groupID)
		end
	end
end

-- Preserve direct access such as stacking.focusWorkspace3 without widening
-- the inferred type of the module table itself.
setmetatable(M, { __index = workspaceHotkeyHandlers })

return M
