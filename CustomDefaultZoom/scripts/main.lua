local TAG = "[CustomDefaultZoom] "
local SCREEN_CENTER_X, SCREEN_CENTER_Y = 960, 540
local PLAYER_PAGE_MAP = 3
local PAGE_LOCAL, PAGE_WORLD = 0, 1

local WORLD_TO_MAP_SCALE_X, WORLD_TO_MAP_OFFSET_X = -0.0435288686, 2113.867433
local WORLD_TO_MAP_SCALE_Y, WORLD_TO_MAP_OFFSET_Y = -0.0523509884, 1735.334568

local HOOK_WIDGET_FOCUS = "/Game/UI/Original/GameMenuLayer/Map/WBP_Modern_MapWidget.WBP_Modern_MapWidget_C:OnFocus"
local HOOK_MENU_ACTIVATED = "/Game/UI/Original/GameMenuLayer/Map/WBP_Modern_MapQuestMenu.WBP_Modern_MapQuestMenu_C:BP_OnActivated"
local HOOK_FADE_TO_GAME = "/Script/Altar.VLevelChangeData:OnFadeToGameBeginEventReceived"

local config = require("config")
local TARGET_ZOOM = math.max(0.5, math.min(1.5, config.TARGET_ZOOM))
local DEFAULT_LOCAL = (TARGET_ZOOM >= 1.5)
local LONG_PRESS_MS = math.max(50, math.min(1500, config.LONG_PRESS_MS))
local DEBUG = (config.DEBUG == 1 or config.DEBUG == true)

local isFocusHooked = false
local isMenuHooked = false
local isFadeHooked = false
local isWatcherStarted = false
local needsWorldPos = true

local defaultDragAllowanceX, defaultDragAllowanceY
local shouldApplyZoom = false
local zoomSeq = 0

local cachedPC = nil
local cachedPM = nil
local cachedVM = nil
local activeMenu = nil
local pendingPage = nil
local heldKey = nil
local ignoreUntilRelease = false

local modIMC = nil
local modMapIA = nil
local boundKeys = {}

local function log(msg)
    if not DEBUG then return end
    print(TAG .. tostring(msg) .. "\n")
end

local function isValid(obj)
    if obj == nil then return false end
    local ok, res = pcall(function() return obj:IsValid() end)
    return ok and res == true
end

local function unwrap(val)
    if val == nil then return nil end
    local ok, kind = pcall(function() return val:type() end)
    if ok and (kind == "RemoteUnrealParam" or kind == "LocalUnrealParam") then
        local ok2, res = pcall(function() return val:get() end)
        if ok2 then return res end
        return nil
    end
    return val
end

local function safeFullName(obj)
    if obj == nil then return nil end
    local ok, res = pcall(function() return obj:GetFullName() end)
    if ok and type(res) == "string" then return res end
    return nil
end

local function safeFName(obj)
    if obj == nil then return nil end
    local ok, res = pcall(function() return obj:GetFName():ToString() end)
    if ok and type(res) == "string" then return res end
    return nil
end

local function prop(obj, name)
    if obj == nil then return nil end
    local ok, v = pcall(function() return obj[name] end)
    if ok then return v end
    return nil
end

local function callFn(obj, name, ...)
    local args = { ... }
    local ok, res = pcall(function() return obj[name](obj, table.unpack(args)) end)
    return ok, res
end

local function resetState(clearPC)
    if clearPC then cachedPC = nil end
    cachedPM = nil
    cachedVM = nil
    activeMenu = nil
    pendingPage = nil
    heldKey = nil
    ignoreUntilRelease = false
    shouldApplyZoom = false
    zoomSeq = zoomSeq + 1
    needsWorldPos = true
end

local function getPC()
    if isValid(cachedPC) then return cachedPC end
    cachedPC = FindFirstOf("VEnhancedAltarPlayerController")
    return cachedPC
end

local function getPM()
    if isValid(cachedPM) then return cachedPM end
    cachedPM = FindFirstOf("VLegacyPlayerMenu")
    return cachedPM
end

local function getMapVM()
    if isValid(cachedVM) then return cachedVM end
    cachedVM = FindFirstOf("VMapMenuViewModel")
    return cachedVM
end

local function findByFullName(className, needle)
    local list = FindAllOf(className)
    if not list then return nil end
    for _, obj in ipairs(list) do
        if isValid(obj) then
            local full = safeFullName(obj)
            if full and full:find(needle, 1, true) then
                return obj
            end
        end
    end
    return nil
end

local function setupModIMC()
    local vanillaIMC = findByFullName("InputMappingContext", "IMC_Game_Default")
    local mapIA = findByFullName("InputAction", "IA_Game_Default_OpenMapMenu")
    local subsys = FindFirstOf("EnhancedInputLocalPlayerSubsystem")
    if not (isValid(vanillaIMC) and isValid(mapIA) and isValid(subsys)) then
        log("setupModIMC failed: missing IMC_Game_Default / IA_Game_Default_OpenMapMenu / subsystem")
        return false
    end

    local iaFull = safeFullName(mapIA)
    local discovered = {}
    local seen = {}
    pcall(function()
        vanillaIMC.Mappings:ForEach(function(_, elem)
            local mapping = elem:get()
            local action = mapping.Action
            if isValid(action) and safeFullName(action) == iaFull then
                local kName = mapping.Key.KeyName:ToString()
                if kName and kName ~= "" and kName ~= "None" and not seen[kName] then
                    seen[kName] = true
                    table.insert(discovered, kName)
                end
            end
        end)
    end)

    if #discovered == 0 then
        log("setupModIMC failed: no keys mapped to IA_Game_Default_OpenMapMenu")
        return false
    end

    local imcClass = StaticFindObject("/Script/EnhancedInput.InputMappingContext")
    local iaClass = StaticFindObject("/Script/EnhancedInput.InputAction")
    if not (isValid(imcClass) and isValid(iaClass)) then
        log("setupModIMC failed: EnhancedInput classes not found")
        return false
    end

    if not isValid(modMapIA) then
        modMapIA = StaticConstructObject(iaClass, subsys, FName("IA_CustomDefaultZoom_Map", 1))
    end
    if not isValid(modIMC) then
        modIMC = StaticConstructObject(imcClass, subsys, FName("IMC_CustomDefaultZoom", 1))
    else
        callFn(subsys, "RemoveMappingContext", modIMC)
        callFn(modIMC, "UnmapAll")
    end

    if not (isValid(modMapIA) and isValid(modIMC)) then
        log("setupModIMC failed: StaticConstructObject failed")
        return false
    end

    boundKeys = {}
    for _, kName in ipairs(discovered) do
        local fkey = { KeyName = FName(kName, 1) }
        callFn(modIMC, "MapKey", modMapIA, fkey)
        table.insert(boundKeys, { fkey = fkey, name = kName, prevDown = false })
    end
    log("Bound keys: " .. table.concat(discovered, ", "))

    callFn(subsys, "AddMappingContext", modIMC, 100, {
        bIgnoreAllPressedKeysUntilRelease = true,
    })
    callFn(subsys, "RequestRebuildControlMappings", {}, 1)
    return true
end

local function isKeyDown(pc, keyEntry)
    local okDown, isDown = pcall(pc.IsInputKeyDown, pc, keyEntry.fkey)
    return okDown and isDown == true
end

local function isAnyBoundKeyDown(pc)
    for i = 1, #boundKeys do
        if isKeyDown(pc, boundKeys[i]) then return true end
    end
    return false
end

local function isMapOpen()
    local pm = getPM()
    if not isValid(pm) then return false end
    local okV, vm = callFn(pm, "GetViewModelRef")
    if not okV or not isValid(vm) then return false end
    local okVis, vis = callFn(vm, "IsVisible")
    local okPg, page = callFn(vm, "GetCurrentPage")
    return (okVis and vis == true) and (okPg and page == PLAYER_PAGE_MAP)
end

local function getCurrentMapPage()
    local vm = getMapVM()
    if not isValid(vm) then return nil end
    local page = prop(vm, "CurrentPage")
    if type(page) == "number" then return page end
    return nil
end

local function switchPage(questMenu, page)
    if page == PAGE_LOCAL then shouldApplyZoom = false end
    if not isValid(questMenu) then return end
    local cur = getCurrentMapPage()
    if cur == page then return end
    local ok = callFn(questMenu, "RequestSwitchPage", page)
    if ok then
        log(("Switched page=%d"):format(page))
    end
end

local function openMap(page, reason)
    local pc = getPC()
    if not isValid(pc) then return end
    pendingPage = page
    local okOpen = callFn(pc, "OpenMapMenuInput_Pressed")
    if not okOpen then pendingPage = nil end
    log(reason)
end

local function closeMap()
    shouldApplyZoom = false
    zoomSeq = zoomSeq + 1
    local pm = getPM()
    if not isValid(pm) then return end
    log("TapClose")
    callFn(pm, "CloseMenu")
end

local function getSliderZoom(slider)
    if not isValid(slider) then return nil end
    local inner = prop(slider, "Slider")
    if not isValid(inner) then return nil end
    local okSl, slVal = callFn(inner, "GetValue")
    if okSl and type(slVal) == "number" then return slVal end
    return nil
end

local function getSlotAlignment(mapSlot)
    if not isValid(mapSlot) then return nil, nil end
    local ax, ay
    pcall(function()
        local alg = mapSlot:GetAlignment()
        if alg and alg.X and alg.Y then
            ax, ay = alg.X, alg.Y
        end
    end)
    return ax, ay
end

local function snapshotState(widget, slider, mapSlot, includeDrag)
    if not DEBUG or not isValid(widget) then return nil end

    local slVal = getSliderZoom(slider)
    local zoomStr = slVal and ("%.2f"):format(slVal) or "?"

    local ax, ay = getSlotAlignment(mapSlot)
    local algStr = (ax and ay) and ("%.4f,%.4f"):format(ax, ay) or "?,?"

    if includeDrag then
        local dragStr = "?,?"
        local dragAllowance = prop(widget, "AdditionalDragOffset")
        if dragAllowance and dragAllowance.X and dragAllowance.Y then
            dragStr = ("%.2f,%.2f"):format(dragAllowance.X, dragAllowance.Y)
        end
        return ("zoom=%s alg=%s drag=%s"):format(zoomStr, algStr, dragStr)
    end
    return ("zoom=%s alg=%s"):format(zoomStr, algStr)
end

local function logCenterDiff(widget, stage, beforeStr, wroteStr, posSrc)
    if not DEBUG or not isValid(widget) then return end

    local iconStr = "?,?"
    local pIcon = prop(widget, "PlayerIcon")
    if isValid(pIcon) then
        pcall(function()
            local pos = pIcon.Position
            if pos and pos.X and pos.Y then
                iconStr = ("%.2f,%.2f"):format(pos.X, pos.Y)
            end
        end)
    end

    log(("[%s] src=%s icon=%s before=(%s) wrote=(%s)"):format(
        stage, tostring(posSrc or "?"), iconStr, tostring(beforeStr or "?"), wroteStr))
end

local function scheduleRestoreDrag(widget, slider, mapSlot, seq, restoreDragAllowanceX, restoreDragAllowanceY, posSrc)
    ExecuteWithDelay(100, function()
        if seq ~= zoomSeq or not isValid(widget) then return end
        local beforeStr = snapshotState(widget, slider, mapSlot, true)
        pcall(function()
            widget.AdditionalDragOffset = { X = restoreDragAllowanceX, Y = restoreDragAllowanceY }
        end)
        local wroteStr = ("drag=%.2f,%.2f"):format(restoreDragAllowanceX, restoreDragAllowanceY)
        logCenterDiff(widget, "RESTORE", beforeStr, wroteStr, posSrc)
    end)
end

local function applyZoomAndCenter(widget, slider, mapSlot, stage, dragAllowanceX, dragAllowanceY, alignX, alignY, px, py, posSrc)
    local beforeStr = snapshotState(widget, slider, mapSlot, false)
    local okApply, errApply = pcall(function()
        widget.AdditionalDragOffset = { X = dragAllowanceX, Y = dragAllowanceY }
        slider:SetValue(TARGET_ZOOM)
        mapSlot:SetPosition({ X = 0, Y = 0 })
        mapSlot:SetAlignment({ X = alignX, Y = alignY })
    end)
    if not okApply then
        log(("[CENTER %s] FAILED: %s"):format(stage, tostring(errApply)))
        return false
    end
    local wroteStr = ("zoom=%.2f alg=%.4f,%.4f pos=%.2f,%.2f"):format(
        TARGET_ZOOM, alignX, alignY, px, py)
    logCenterDiff(widget, "CENTER " .. stage, beforeStr, wroteStr, posSrc)
    return true
end

local function isWidgetReady(widget)
    local okV, v = callFn(widget, "GetIsPaintSpaceGeometryValid")
    return okV and v == true
end

local function wasOverwritten(slider, mapSlot, alignX, alignY)
    local slVal = getSliderZoom(slider)
    if slVal and math.abs(slVal - TARGET_ZOOM) > 0.005 then
        return true
    end
    local ax, ay = getSlotAlignment(mapSlot)
    if ax and ay and (math.abs(ax - alignX) > 0.001 or math.abs(ay - alignY) > 0.001) then
        return true
    end
    return false
end

local function applyZoom(widget, px, py, posSrc)
    if not defaultDragAllowanceX then
        local dragAllowance = prop(widget, "AdditionalDragOffset")
        if not dragAllowance or not dragAllowance.X or not dragAllowance.Y then return end
        defaultDragAllowanceX, defaultDragAllowanceY = dragAllowance.X, dragAllowance.Y
    end

    local ow, oh
    local okOrig, origSize = callFn(widget, "GetOriginalMapSize")
    if okOrig and origSize ~= nil then
        pcall(function()
            local unwrappedValue = unwrap(origSize)
            ow, oh = unwrappedValue.X, unwrappedValue.Y
        end)
    end
    if not (ow and oh and ow > 0 and oh > 0) then return end

    local slider = prop(widget, "ZoomSliderSmooth")
    local mapSlot = prop(widget, "CachedMapSlot")
    if not (isValid(slider) and isValid(mapSlot)) then return end

    local dragAllowanceX = SCREEN_CENTER_X - math.min(px * TARGET_ZOOM, (ow - px) * TARGET_ZOOM)
    local dragAllowanceY = SCREEN_CENTER_Y - math.min(py * TARGET_ZOOM, (oh - py) * TARGET_ZOOM)
    local restoreDragAllowanceX = math.max(defaultDragAllowanceX, dragAllowanceX)
    local restoreDragAllowanceY = math.max(defaultDragAllowanceY, dragAllowanceY)
    local alignX, alignY = px / ow, py / oh

    if not applyZoomAndCenter(widget, slider, mapSlot, "Immediate", dragAllowanceX, dragAllowanceY, alignX, alignY, px, py, posSrc) then return end
    shouldApplyZoom = false
    local seq = zoomSeq

    if isWidgetReady(widget) then
        scheduleRestoreDrag(widget, slider, mapSlot, seq, restoreDragAllowanceX, restoreDragAllowanceY, posSrc)
        return
    end

    local tries = 0
    local busy = false
    local geomDone = false
    LoopAsync(16, function()
        if geomDone or seq ~= zoomSeq then return true end
        if busy then return false end
        busy = true
        ExecuteInGameThread(function()
            if geomDone or seq ~= zoomSeq or not isValid(widget) then
                geomDone = true
                busy = false
                return
            end
            if isWidgetReady(widget) then
                geomDone = true
                scheduleRestoreDrag(widget, slider, mapSlot, seq, restoreDragAllowanceX, restoreDragAllowanceY, posSrc)
                busy = false
                return
            end
            if wasOverwritten(slider, mapSlot, alignX, alignY) then
                applyZoomAndCenter(widget, slider, mapSlot, "Override", dragAllowanceX, dragAllowanceY, alignX, alignY, px, py, posSrc)
            end
            tries = tries + 1
            if tries >= 180 then
                geomDone = true
                log("GeomValid timeout")
            end
            busy = false
        end)
        return geomDone
    end)
end

local function onMenuActivated(ctx)
    local questMenu = unwrap(ctx)
    if not isValid(questMenu) then return end
    activeMenu = questMenu
    zoomSeq = zoomSeq + 1
    local page = pendingPage
    pendingPage = nil
    local cur = getCurrentMapPage()
    if page == nil then
        shouldApplyZoom = (cur ~= PAGE_LOCAL)
        return
    end
    shouldApplyZoom = (page == PAGE_WORLD)
    switchPage(questMenu, page)
end

local function onMapFocus(context)
    local widget = unwrap(context)
    if not isValid(widget) then return end
    local full = safeFullName(widget)
    if not full or not full:find("WorldMapPage", 1, true) then return end

    if isValid(activeMenu) then
        local menuName = safeFName(activeMenu)
        if menuName and not full:find(menuName, 1, true) then return end
    end

    if not shouldApplyZoom then return end

    local px, py, posSrc
    if not needsWorldPos then
        local pIcon = prop(widget, "PlayerIcon")
        if isValid(pIcon) then
            pcall(function()
                local pos = pIcon.Position
                if pos and pos.X and pos.Y and (pos.X ~= 0 or pos.Y ~= 0) then
                    px, py = pos.X, pos.Y
                    posSrc = "icon"
                end
            end)
        end
    end

    if not (px and py) then
        local wx, wy
        pcall(function()
            local worldPos = unwrap(widget:GetPlayerPosition())
            wx, wy = worldPos.X, worldPos.Y
        end)

        if not (wx and wy and (wx ~= 0 or wy ~= 0)) then
            shouldApplyZoom = false
            log("OPEN aborted: GetPlayerPosition returned (0.0,0.0)")
            return
        end

        px = wx * WORLD_TO_MAP_SCALE_X + WORLD_TO_MAP_OFFSET_X
        py = wy * WORLD_TO_MAP_SCALE_Y + WORLD_TO_MAP_OFFSET_Y
        posSrc = "world"
    end

    needsWorldPos = false
    applyZoom(widget, px, py, posSrc)
end

local function onKeyDown(keyEntry)
    pendingPage = nil
    local openAtDown = isMapOpen()
    log(("KeyDown open=%s"):format(tostring(openAtDown)))

    if openAtDown and getCurrentMapPage() == PAGE_LOCAL then
        heldKey = nil
        ignoreUntilRelease = true
        closeMap()
        return
    end

    heldKey = { keyEntry = keyEntry, openAtDown = openAtDown, downTime = os.clock() }
end

local function onKeyUp()
    local state = heldKey
    heldKey = nil
    if not state then return end

    if state.openAtDown then
        closeMap()
    else
        local targetPage = DEFAULT_LOCAL and PAGE_LOCAL or PAGE_WORLD
        openMap(targetPage, "TapOpen")
    end
end

local function startKeyWatcher()
    local lastPC = nil
    LoopAsync(20, function()
        ExecuteInGameThread(function()
            local pc = getPC()
            if not isValid(pc) then return end

            if pc ~= lastPC then
                lastPC = pc
                resetState(false)
                setupModIMC()
                for i = 1, #boundKeys do
                    local keyEntry = boundKeys[i]
                    keyEntry.prevDown = isKeyDown(pc, keyEntry)
                end
                return
            end

            if ignoreUntilRelease then
                if not isAnyBoundKeyDown(pc) then
                    ignoreUntilRelease = false
                    for i = 1, #boundKeys do boundKeys[i].prevDown = false end
                end
                return
            end

            if heldKey then
                if not isKeyDown(pc, heldKey.keyEntry) then
                    heldKey.keyEntry.prevDown = false
                    onKeyUp()
                    return
                end
                if (os.clock() - heldKey.downTime) * 1000 >= LONG_PRESS_MS then
                    local openAtDown = heldKey.openAtDown
                    heldKey = nil
                    ignoreUntilRelease = true
                    if openAtDown and isValid(activeMenu) then
                        log("LongPress")
                        switchPage(activeMenu, PAGE_LOCAL)
                    else
                        openMap(PAGE_LOCAL, "LongPress")
                    end
                end
                return
            end

            for i = 1, #boundKeys do
                local keyEntry = boundKeys[i]
                local isDown = isKeyDown(pc, keyEntry)
                local wasDown = keyEntry.prevDown
                keyEntry.prevDown = isDown
                if isDown and not wasDown then
                    onKeyDown(keyEntry)
                    return
                end
            end
        end)
        return false
    end)
end

LoopAsync(500, function()
    if not isWatcherStarted then
        local page = FindFirstOf("WBP_Modern_MapPage_C")
        if not isValid(page) then return false end
        isWatcherStarted = true
        startKeyWatcher()
    end

    if not isFocusHooked and isValid(StaticFindObject(HOOK_WIDGET_FOCUS)) then
        local okFocus = pcall(RegisterHook, HOOK_WIDGET_FOCUS, function(ctx) onMapFocus(ctx) end)
        if okFocus then isFocusHooked = true end
    end
    if not isMenuHooked and isValid(StaticFindObject(HOOK_MENU_ACTIVATED)) then
        local okMenu = pcall(RegisterHook, HOOK_MENU_ACTIVATED, function(ctx) onMenuActivated(ctx) end)
        if okMenu then isMenuHooked = true end
    end
    if not isFadeHooked and isValid(StaticFindObject(HOOK_FADE_TO_GAME)) then
        local okFade = pcall(RegisterHook, HOOK_FADE_TO_GAME, function() resetState(true) end)
        if okFade then isFadeHooked = true end
    end

    if isFocusHooked and isMenuHooked and isFadeHooked then
        log(("loaded v1.02 (TARGET_ZOOM=%.2f, LONG_PRESS_MS=%dms)"):format(TARGET_ZOOM, LONG_PRESS_MS))
        return true
    end
    return false
end)
