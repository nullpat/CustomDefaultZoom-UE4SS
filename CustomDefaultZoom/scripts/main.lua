local TAG = "[CustomDefaultZoom] "
local REF_HALF_W, REF_HALF_H = 960, 540
local PLAYER_PAGE_MAP = 3
local PAGE_LOCAL, PAGE_WORLD = 0, 1

local HOOK_WIDGET_FOCUS = "/Game/UI/Original/GameMenuLayer/Map/WBP_Modern_MapWidget.WBP_Modern_MapWidget_C:OnFocus"
local HOOK_MENU_ACTIVATED = "/Game/UI/Original/GameMenuLayer/Map/WBP_Modern_MapQuestMenu.WBP_Modern_MapQuestMenu_C:BP_OnActivated"
local HOOK_FADE_TO_GAME = "/Script/Altar.VLevelChangeData:OnFadeToGameBeginEventReceived"

local config = require("config")
local TARGET_ZOOM = math.max(0.5, math.min(1.5, config.mapZoom))
local DEFAULT_LOCAL = (TARGET_ZOOM >= 1.5)
local LONG_PRESS_MS = math.max(150, math.min(1500, config.longPressMs))
local DEBUG = (config.debug == 1 or config.debug == true)

local hooked = false
local defaultDragX, defaultDragY
local shouldApplyZoom = false
local zoomSeq = 0

local cachedPC = nil
local cachedPM = nil
local cachedVM = nil
local activeMenu = nil
local pendingPage = nil
local heldKey = nil

local function log(msg)
    if not DEBUG then return end
    print(TAG .. tostring(msg) .. "\n")
end

local function isValid(obj)
    if obj == nil then return false end
    local ok, res = pcall(obj.IsValid, obj)
    return ok and res == true
end

local function unwrap(val)
    if val == nil then return nil end
    local kind
    pcall(function() kind = val:type() end)
    if kind == "RemoteUnrealParam" or kind == "LocalUnrealParam" then
        local ok, res = pcall(function() return val:get() end)
        if ok then return res end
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
    shouldApplyZoom = false
    zoomSeq = zoomSeq + 1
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

local function unbindAllMapKeys(reason)
    local imc = findByFullName("InputMappingContext", "IMC_Game_Default")
    local ia = findByFullName("InputAction", "IA_Game_Default_OpenMapMenu")
    local subsys = FindFirstOf("EnhancedInputLocalPlayerSubsystem")
    if not (isValid(imc) and isValid(ia) and isValid(subsys)) then
        print((TAG .. "%s unbind FAILED: missing imc/ia/subsys\n"):format(reason))
        return false
    end

    local iaFull = safeFullName(ia)
    local toUnmap = {}
    local seen = {}

    pcall(function()
        imc.Mappings:ForEach(function(_, elem)
            local mapping = elem:get()
            local action = mapping.Action
            if isValid(action) and safeFullName(action) == iaFull then
                local kName = mapping.Key.KeyName:ToString()
                if kName and kName ~= "" and kName ~= "None" and not seen[kName] then
                    seen[kName] = true
                    table.insert(toUnmap, kName)
                end
            end
        end)
    end)

    local results = {}
    local unmapped = 0
    for _, kName in ipairs(toUnmap) do
        local okUnmap = callFn(imc, "UnmapKey", ia, { KeyName = FName(kName, 1) })
        if okUnmap then unmapped = unmapped + 1 end
        table.insert(results, ("%s=%s"):format(kName, tostring(okUnmap)))
    end

    local okRebuild, errRebuild = callFn(subsys, "RequestRebuildControlMappings", {}, 1)
    print((TAG .. "%s unbind %s [%s] rebuild=%s%s\n"):format(
        reason, unmapped > 0 and "ok" or "FAILED (no key unmapped)", table.concat(results, ", "),
        tostring(okRebuild), okRebuild and "" or (" " .. tostring(errRebuild))))
    return unmapped > 0
end

local function mapOpenState()
    local pm = getPM()
    if not isValid(pm) then return false, nil end
    local okV, vm = callFn(pm, "GetViewModelRef")
    if not okV or not isValid(vm) then return false, pm end
    local okVis, vis = callFn(vm, "IsVisible")
    local okPg, page = callFn(vm, "GetCurrentPage")
    return (okVis and vis == true) and (okPg and page == PLAYER_PAGE_MAP), pm
end

local function getCurrentMapPage()
    local vm = getMapVM()
    if not isValid(vm) then return nil end
    local page = prop(vm, "CurrentPage")
    if type(page) == "number" then return page end
    return nil
end

local function switchPage(qm, page, reason)
    if page == PAGE_LOCAL then shouldApplyZoom = false end
    if not isValid(qm) then return end
    local cur = getCurrentMapPage()
    if cur == page and reason ~= "MenuActivated" then return end
    local ok, err = callFn(qm, "RequestSwitchPage", page)
    log(("%s: RequestSwitchPage(%d) from %s ok=%s%s"):format(
        reason, page, tostring(cur), tostring(ok), ok and "" or (" " .. tostring(err))))
end

local function openMap(page, reason)
    local pc = getPC()
    if not isValid(pc) then return end
    pendingPage = page
    local okOpen = callFn(pc, "OpenMapMenuInput_Pressed")
    if not okOpen then pendingPage = nil end
    log(("%s -> OpenMapMenuInput_Pressed ok=%s (targetPage=%d)"):format(reason, tostring(okOpen), page))
end

local function closeMap(reason, slot)
    shouldApplyZoom = false
    zoomSeq = zoomSeq + 1
    local pm = getPM()
    if not isValid(pm) then return end
    log(("%s (%s) CloseMenu start"):format(reason, slot.name))
    local ok = callFn(pm, "CloseMenu")
    log(("%s (%s) CloseMenu done ok=%s"):format(reason, slot.name, tostring(ok)))
end

local function scheduleRestoreDrag(widget, seq, restoreX, restoreY)
    local dispatched = false
    LoopAsync(100, function()
        if dispatched or seq ~= zoomSeq then return true end
        dispatched = true
        ExecuteInGameThread(function()
            if seq ~= zoomSeq or not isValid(widget) then return end
            pcall(function()
                widget.AdditionalDragOffset = { X = restoreX, Y = restoreY }
            end)
            if DEBUG then
                local okP, pos = pcall(function() return widget.CachedMapSlot:GetPosition() end)
                local okA, alg = pcall(function() return widget.CachedMapSlot:GetAlignment() end)
                local okZ, curZ = callFn(widget, "GetCurrentZoomValue")
                log(("[RESTORE +100ms] zoom=%.3f drag=(%.1f,%.1f) pos=(%.1f,%.1f) align=(%.4f,%.4f)"):format(
                    okZ and curZ or -1, restoreX, restoreY,
                    okP and pos and pos.X or -1, okP and pos and pos.Y or -1,
                    okA and alg and alg.X or -1, okA and alg and alg.Y or -1))
            end
        end)
        return true
    end)
end

local function writeCentering(widget, slider, slot, stage, dragX, dragY, alignX, alignY)
    local okApply, errApply = pcall(function()
        widget.AdditionalDragOffset = { X = dragX, Y = dragY }
        slider:SetValue(TARGET_ZOOM)
        slot:SetPosition({ X = 0, Y = 0 })
        slot:SetAlignment({ X = alignX, Y = alignY })
    end)
    if not okApply then
        log(("[CENTER %s] FAILED: %s"):format(stage, tostring(errApply)))
        return false
    end
    if DEBUG then
        local okSl, slV = callFn(slider, "GetValue")
        local okZ, curZ = callFn(widget, "GetCurrentZoomValue")
        log(("[CENTER %s] zoom=%.3f slider=%s drag=(%.1f,%.1f) align=(%.4f,%.4f)"):format(
            stage, okZ and curZ or -1, okSl and string.format("%.3f", slV) or "err",
            dragX, dragY, alignX, alignY))
    end
    return true
end

local function applyZoom(widget, px, py)
    if not defaultDragX then
        local d = prop(widget, "AdditionalDragOffset")
        if not d or not d.X or not d.Y then return end
        defaultDragX, defaultDragY = d.X, d.Y
    end

    local ow, oh
    local okOrig, origSize = callFn(widget, "GetOriginalMapSize")
    if okOrig and origSize ~= nil then
        pcall(function()
            local u = unwrap(origSize)
            ow, oh = u.X, u.Y
        end)
    end
    if not (ow and oh and ow > 0 and oh > 0) then return end

    local sl = prop(widget, "ZoomSliderSmooth")
    local slider = prop(sl, "Slider")
    local slot = prop(widget, "CachedMapSlot")
    if not (isValid(sl) and isValid(slider) and isValid(slot)) then return end

    local dragX = REF_HALF_W - math.min(px * TARGET_ZOOM, (ow - px) * TARGET_ZOOM)
    local dragY = REF_HALF_H - math.min(py * TARGET_ZOOM, (oh - py) * TARGET_ZOOM)
    local restoreX = math.max(defaultDragX, dragX)
    local restoreY = math.max(defaultDragY, dragY)
    local alignX, alignY = px / ow, py / oh

    if not writeCentering(widget, slider, slot, "Immediate", dragX, dragY, alignX, alignY) then return end
    shouldApplyZoom = false
    local seq = zoomSeq

    local okValid, valid = callFn(widget, "GetIsPaintSpaceGeometryValid")
    if okValid and valid == true then
        scheduleRestoreDrag(widget, seq, restoreX, restoreY)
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
            local okV, v = callFn(widget, "GetIsPaintSpaceGeometryValid")
            if okV and v == true then
                geomDone = true
                writeCentering(widget, slider, slot, "GeomValid", dragX, dragY, alignX, alignY)
                scheduleRestoreDrag(widget, seq, restoreX, restoreY)
                busy = false
                return
            end
            tries = tries + 1
            if tries >= 180 then
                geomDone = true
                log("[CENTER GeomValid] FAILED: timeout")
            end
            busy = false
        end)
        return geomDone
    end)
end

local function onMenuActivated(ctx)
    local qm = unwrap(ctx)
    if not isValid(qm) then return end
    activeMenu = qm
    zoomSeq = zoomSeq + 1
    local page = pendingPage
    pendingPage = nil
    local cur = getCurrentMapPage()
    if page == nil then
        shouldApplyZoom = (cur ~= PAGE_LOCAL)
        log(("MenuActivated curPage=%s (not opened by map key, leaving unchanged)"):format(tostring(cur)))
        return
    end
    shouldApplyZoom = (page == PAGE_WORLD)
    log(("MenuActivated targetPage=%d curPage=%s"):format(page, tostring(cur)))
    switchPage(qm, page, "MenuActivated")
end

local function onMapFocus(context)
    local widget = unwrap(context)
    if not isValid(widget) then return end
    local full = safeFullName(widget)
    if not full or not full:find("WorldMapPage", 1, true) then return end

    if not shouldApplyZoom then
        log("WorldMapPage focused; skipping zoom because shouldApplyZoom is false")
        return
    end

    local px, py
    pcall(function()
        local p = widget.PlayerIcon.Position
        px, py = p.X, p.Y
    end)

    if px and py and (px ~= 0 or py ~= 0) then
        applyZoom(widget, px, py)
        return
    end

    log("WorldMapPage focused with P=(0.0,0.0); waiting for PlayerIcon")
    local seq = zoomSeq
    local tries = 0
    local busy = false
    local done = false
    LoopAsync(16, function()
        if done or seq ~= zoomSeq or not shouldApplyZoom then return true end
        if busy then return false end
        busy = true
        ExecuteInGameThread(function()
            if done or seq ~= zoomSeq or not shouldApplyZoom or not isValid(widget) or not mapOpenState() then
                done = true
                busy = false
                return
            end
            local wx, wy
            pcall(function()
                local p = widget.PlayerIcon.Position
                wx, wy = p.X, p.Y
            end)
            if wx and wy and (wx ~= 0 or wy ~= 0) then
                done = true
                applyZoom(widget, wx, wy)
                busy = false
                return
            end
            tries = tries + 1
            if tries >= 60 then
                done = true
                shouldApplyZoom = false
                log("OPEN aborted: PlayerIcon stayed (0.0,0.0)")
            end
            busy = false
        end)
        return done
    end)
end

local function onKeyDown(slot)
    pendingPage = nil
    local openAtDown = mapOpenState()

    if openAtDown and getCurrentMapPage() == PAGE_LOCAL then
        heldKey = { slot = slot, openAtDown = true, longFired = true }
        closeMap("KeyDown", slot)
        return
    end

    heldKey = { slot = slot, openAtDown = openAtDown, longFired = false, downTime = os.clock() }
    log(("KeyDown (%s) open=%s"):format(slot.name, tostring(openAtDown)))
end

local function onKeyUp(slot)
    local state = heldKey
    heldKey = nil
    if not state or state.longFired then
        log(("KeyUp (%s) after long/immediate"):format(slot.name))
        return
    end

    if state.openAtDown then
        closeMap("KeyUp", slot)
    else
        local targetPage = DEFAULT_LOCAL and PAGE_LOCAL or PAGE_WORLD
        log(("KeyUp (%s) tap from game -> page %d"):format(slot.name, targetPage))
        openMap(targetPage, "TapOpen")
    end
end

local function startKeyPolling()
    local slots = {}
    local names = {}
    local lastPC = nil
    for _, fkey in ipairs(config.mapKeybinds) do
        local name = fkey.KeyName:ToString()
        table.insert(slots, { fkey = fkey, name = name, prevDown = false })
        table.insert(names, name)
    end
    log("Watching config.mapKeybinds: " .. table.concat(names, ", "))

    LoopAsync(20, function()
        ExecuteInGameThread(function()
            local pc = getPC()
            if not isValid(pc) then return end

            if pc ~= lastPC then
                lastPC = pc
                resetState(false)
                for i = 1, #slots do
                    local slot = slots[i]
                    local okDown, down = pcall(pc.IsInputKeyDown, pc, slot.fkey)
                    slot.prevDown = (okDown and down == true)
                end
                return
            end

            if heldKey then
                local slot = heldKey.slot
                local okDown, down = pcall(pc.IsInputKeyDown, pc, slot.fkey)
                if not (okDown and down == true) then
                    slot.prevDown = false
                    onKeyUp(slot)
                    return
                end
                if not heldKey.longFired and (os.clock() - heldKey.downTime) * 1000 >= LONG_PRESS_MS then
                    heldKey.longFired = true
                    log(("LongPress (%s %dms) open=%s -> LocalMap"):format(slot.name, LONG_PRESS_MS, tostring(heldKey.openAtDown)))
                    if heldKey.openAtDown and isValid(activeMenu) then
                        switchPage(activeMenu, PAGE_LOCAL, "LongPress")
                    else
                        openMap(PAGE_LOCAL, "LongPress")
                    end
                end
                return
            end

            for i = 1, #slots do
                local slot = slots[i]
                local okDown, down = pcall(pc.IsInputKeyDown, pc, slot.fkey)
                local isDown = (okDown and down == true)
                local wasDown = slot.prevDown
                slot.prevDown = isDown
                if isDown and not wasDown then
                    onKeyDown(slot)
                    return
                end
            end
        end)
        return false
    end)
end

LoopAsync(500, function()
    local page = FindFirstOf("WBP_Modern_MapPage_C")
    if not isValid(page) then return false end

    if not hooked then
        hooked = true
        local okFocus = pcall(RegisterHook, HOOK_WIDGET_FOCUS, function(ctx) onMapFocus(ctx) end)
        pcall(RegisterHook, HOOK_MENU_ACTIVATED, function(ctx) onMenuActivated(ctx) end)
        pcall(RegisterHook, HOOK_FADE_TO_GAME, function() resetState(true) end)
        unbindAllMapKeys("v1.01")
        startKeyPolling()
        log(okFocus and ("loaded (zoom=%.2f, longPress=%dms)"):format(TARGET_ZOOM, LONG_PRESS_MS) or "FAILED OnFocus hook")
    end
    return true
end)
