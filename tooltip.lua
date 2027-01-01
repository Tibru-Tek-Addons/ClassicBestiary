local _, CB = ...
local L = CB.L
local db = CB.db
-- Forever exposes the structured processor; Era only fires the legacy unit script.
local structuredTooltips = TooltipDataProcessor ~= nil
    and type(GameTooltip.GetPrimaryTooltipData) == "function"
local unitHideStatus

-- Only the native callback commits rows. The combat warmer prepares public data
-- and never owns tooltip layout or visibility.
local states = {}
local current
local carry
local warmFrame, warmJob, warmOwner, completedWarm
local skipWarmFrame
local instanceWarm, syncInstanceWarm
local spellUpdateSerial = 0

local function showWarmWork()
    if not warmFrame then return end
    if warmJob or (instanceWarm and instanceWarm.job) then warmFrame:Show()
    else warmFrame:Hide() end
end

local function stopCombatWarm()
    warmJob, warmOwner = nil, nil
    showWarmWork()
end

-- Native calls cannot be preempted, so a build is bounded.
local BUILD_STEPS = 32768
local MAX_ROWS, MAX_TEXT = 200, 2048
local ROW_LIMIT = {}

-- Live unit tooltip budget: native cap minus the tooltip's horizontal insets.
local WIDTH_LIMIT, TEXT_BUDGET, COLUMN_GAP = 420, 396, 12

-- Spell data settles before an expansion can replace the collapsed view.
local SPELL_DEADLINE = 0.5
local RECENT_SPELLS = 512
local WARM_STEPS, WARM_SECONDS = 48, 0.00025
local NO_SPELL_TEXT = {}

local function buildIsCurrent(state)
    if state.zone then return instanceWarm == state.zone end
    return states[state.tooltip] == (state.owner or state)
end

local function spellSlot(id, solo)
    local job = current
    if not job or not job.sliceDeadline then return end
    -- Check between native calls; a load dispatch gets its own frame.
    while (job.frameSpell ~= nil and (job.frameSpell ~= id or solo))
        or GetTimePreciseSec() >= job.sliceDeadline do
        coroutine.yield()
    end
    if not buildIsCurrent(job) then error(ROW_LIMIT, 0) end
    if solo then job.frameSpell = false else job.frameSpell = id end
end

local function checkpoint()
    local state = current
    if not buildIsCurrent(state) then error(ROW_LIMIT, 0) end
    state.steps = state.steps + 1
    if state.steps > BUILD_STEPS then error(ROW_LIMIT, 0) end
    if state.sliceEnd and (state.steps >= state.sliceEnd
        or (state.steps % 8 == 0 and GetTimePreciseSec() >= state.sliceDeadline)) then
        coroutine.yield()
    end
end

local traceFrame, traceEnabled, combatTrace
local traceSerial = 0

local TRACE_BUCKETS = { 10, 50, 100, 250, 500, 1000, 2000, 5000 }
local TRACE_SPELL_APIS = { "DoesSpellExist", "GetSpellInfo", "IsSpellDataCached",
    "GetSpellDescription", "RequestLoadSpellData" }

local function timing(withBuckets)
    local metric = { count = 0, total = 0, peak = 0 }
    if withBuckets then
        metric.buckets = {}
        for i = 1, #TRACE_BUCKETS + 1 do metric.buckets[i] = 0 end
    end
    return metric
end

local function addTiming(metric, started)
    local elapsed = (GetTimePreciseSec() - started) * 1000000
    metric.count = metric.count + 1
    metric.total = metric.total + elapsed
    if elapsed > metric.peak then metric.peak = elapsed end
    if metric.buckets then
        local rounded, bucket = math.floor(elapsed + 0.5), 1
        while TRACE_BUCKETS[bucket] and rounded >= TRACE_BUCKETS[bucket] do bucket = bucket + 1 end
        metric.buckets[bucket] = metric.buckets[bucket] + 1
    end
end

local function tracedSpellRead(method, metric)
    return function(id)
        local started = GetTimePreciseSec()
        local value = C_Spell[method](id)
        addTiming(metric, started)
        return value
    end
end

local function startCombatTrace()
    if not traceEnabled or combatTrace then return end
    traceSerial = traceSerial + 1
    local trace = { serial = traceSerial, started = GetTimePreciseSec(), mouseovers = 0, failed = 0,
        builds = timing(true), worker = timing(true), calls = {}, api = {}, results = timing() }
    for _, method in ipairs(TRACE_SPELL_APIS) do
        local metric = timing(true)
        trace.calls[method] = metric
        if method ~= "RequestLoadSpellData" then trace.api[method] = tracedSpellRead(method, metric) end
    end
    combatTrace = trace
    traceFrame:RegisterEvent("UPDATE_MOUSEOVER_UNIT")
end

local function stopCombatTrace()
    local trace = combatTrace
    if trace then
        combatTrace = nil
        traceFrame:UnregisterEvent("UPDATE_MOUSEOVER_UNIT")
    end
    return trace
end

local function printTiming(label, metric)
    print(string.format(L.TRACE_TIMING, label, metric.count, metric.total, metric.peak,
        table.concat(metric.buckets, "/")))
end

local function reportCombatTrace()
    local trace = stopCombatTrace()
    if not trace then return end
    print(string.format(L.TRACE_COMBAT, GetTimePreciseSec() - trace.started, trace.mouseovers))
    print(L.TRACE_BUCKETS)
    if trace.builds.count > 0 then printTiming(L.TRACE_BUILDS, trace.builds) end
    if trace.worker.count > 0 then printTiming(L.TRACE_WORKER, trace.worker) end
    local total = timing(true)
    for _, method in ipairs(TRACE_SPELL_APIS) do
        local metric = trace.calls[method]
        total.count = total.count + metric.count
        total.total = total.total + metric.total
        if metric.peak > total.peak then total.peak = metric.peak end
        for i, count in ipairs(metric.buckets) do total.buckets[i] = total.buckets[i] + count end
    end
    printTiming(L.TRACE_SPELL_TOTAL, total)
    for _, method in ipairs(TRACE_SPELL_APIS) do
        local metric = trace.calls[method]
        if metric.count > 0 then printTiming(method, metric) end
    end
    local results = trace.results
    print(string.format(L.TRACE_RESULTS, results.count, trace.calls.RequestLoadSpellData.count,
        trace.failed, results.count > 0 and results.total / results.count / 1000 or 0, results.peak / 1000))
end

function CB.ToggleCombatTrace()
    traceEnabled = not traceEnabled
    if not traceEnabled then stopCombatTrace() end
    print(traceEnabled and L.TRACE_ON or L.TRACE_OFF)
end

local function liveSpellTrace()
    if combatTrace and current and current.tooltip == GameTooltip then return combatTrace end
end

local function spellReadAPI()
    local trace = liveSpellTrace()
    return trace and trace.api or C_Spell
end

local function requestSpell(record, trace)
    if not trace then
        C_Spell.RequestLoadSpellData(record.id)
        return
    end
    -- Only two scalars on an existing cache record; no event history to retain.
    local started = GetTimePreciseSec()
    record.traceSerial, record.traceDispatch = trace.serial, started
    C_Spell.RequestLoadSpellData(record.id)
    addTiming(trace.calls.RequestLoadSpellData, started)
end

-- Session-local spell cache: a FIFO map of settled and pending records. The
-- active tooltip pins the records it consulted, so eviction cannot strand it.
local recent, recentSlots, recentHead, recentSize = {}, {}, 1, 0

local function sample(record)
    spellSlot(record.id)
    local info = spellReadAPI().GetSpellInfo(record.id)
    if info and (not record.info or info.name) then record.info = info end
    spellSlot(record.id)
    local cached = spellReadAPI().IsSpellDataCached(record.id)
    if cached then
        spellSlot(record.id)
        local text = spellReadAPI().GetSpellDescription(record.id)
        if text and text ~= "" then record.description = text end
    end
    return cached
end

local function complete(record)
    return record.info and record.info.name and record.description
end

local function settleRecord(record, now)
    local deadline, resample = record.deadline, record.resample
    local expired = deadline and now >= deadline
    if resample or expired then
        sample(record)
        if record.resample == resample then record.resample = nil end
        if record.deadline == deadline and (expired or complete(record)) then record.deadline = nil end
    end
end

local function remember(record)
    local id = record.id
    if recentSize < RECENT_SPELLS then
        recentSlots[(recentHead + recentSize - 1) % RECENT_SPELLS + 1] = id
        recentSize = recentSize + 1
    else
        recent[recentSlots[recentHead]] = nil
        recentSlots[recentHead] = id
        recentHead = recentHead % RECENT_SPELLS + 1
    end
    recent[id] = record
    return record
end

local function querySpell(record)
    local id = record.id
    spellSlot(id)
    if not record.namesOnly then return end
    local exists = spellReadAPI().DoesSpellExist(id) ~= false
    local cached
    if exists then
        cached = sample(record)
        if not cached then spellSlot(id, true) end
    end
    -- A preview or the other warm job may have finished the same record
    -- between calls. An interrupted query leaves the name-only record usable.
    if not record.namesOnly then return end
    record.namesOnly, record.resample = nil, nil
    record.paced = current.sliceDeadline ~= nil
    if exists and not complete(record) then record.deadline = GetTime() + SPELL_DEADLINE end
    if exists and not cached then requestSpell(record, liveSpellTrace()) end
end

local function improve(record, success)
    if record.namesOnly then
        if success then
            spellSlot(record.id)
            record.info = spellReadAPI().GetSpellInfo(record.id) or record.info
        end
        return
    end
    if success then
        sample(record)
        if not complete(record) then return end
    end
    record.deadline = nil
end

local function spellRecord(id)
    local state = current
    if state.discovery then
        if not state.discovery[id] then
            state.discovery[id] = true
            local ids = state.spellIDs
            ids[#ids + 1] = id
        end
        return NO_SPELL_TEXT
    end
    if state.preparing then return state.pins[id] or NO_SPELL_TEXT end
    local pass = state.pass
    local record = state.pins[id]
    if not record and carry and state.tooltip == carry.tooltip and state.identity == carry.identity then
        record = carry.pins[id]
    end
    record = record or (instanceWarm and instanceWarm.pins[id]) or recent[id]
    if not record then
        for _, other in pairs(states) do
            if other ~= state and other.pins then
                record = other.pins[id]
                if record then break end
            end
        end
    end
    if not record and state.zone and state.namesOnly then
        spellSlot(id)
        -- An early native hover can fill the cache while the zone worker yields.
        record = state.pins[id] or recent[id]
    end
    if not record then
        record = remember({ id = id, namesOnly = true })
        state.pins[id] = record
        if state.namesOnly then
            record.paced = state.zone ~= nil or state.secret ~= nil
            record.info = spellReadAPI().GetSpellInfo(id)
        else
            record.paced = state.sliceDeadline ~= nil
            querySpell(record)
        end
    elseif record.namesOnly and not state.namesOnly then
        state.pins[id] = record
        querySpell(record)
    end
    if state.zone and state.namesOnly and record.resample then
        if record.namesOnly then
            local resample = record.resample
            improve(record, true)
            if record.resample == resample then record.resample = nil end
        else
            settleRecord(record, GetTime())
        end
    end
    if not state.namesOnly and (record.deadline or record.resample) then settleRecord(record, GetTime()) end
    pass.records[id] = record
    state.pins[id] = record
    if record.deadline then pass.usedPending = true end
    return record
end

local function captureFont(fontString, compact)
    local face, size, flags = fontString:GetFont()
    local nonSpaceWrap
    if compact and fontString.CanNonSpaceWrap then nonSpaceWrap = fontString:CanNonSpaceWrap() end
    return {
        fontString = fontString,
        face = face,
        size = size,
        flags = flags,
        scale = fontString:GetTextScale(),
        spacing = fontString:GetSpacing(),
        nonSpaceWrap = nonSpaceWrap,
        fontObject = fontString.GetFontObject and fontString:GetFontObject() or nil,
    }
end

local function restoreFont(owned)
    local fontString = owned.fontString
    if owned.fontObject and fontString.SetFontObject then
        fontString:SetFontObject(owned.fontObject)
    else
        fontString:SetFont(owned.face, owned.size, owned.flags)
    end
    fontString:SetTextScale(owned.scale)
    fontString:SetSpacing(owned.spacing)
    if owned.nonSpaceWrap ~= nil then fontString:SetNonSpaceWrap(owned.nonSpaceWrap) end
end

local function publicMinimumWidth(tooltip)
    if not (tooltip.GetMinimumWidth and tooltip.SetMinimumWidth) then return end
    local minimum, forced = tooltip:GetMinimumWidth()
    if issecretvalue(minimum) or issecretvalue(forced) then return end
    if type(minimum) == "number" and type(forced) == "boolean" then return minimum, forced end
end

local function restoreWidth(state)
    if state.widthBefore == nil then return end
    local minimum, forced = publicMinimumWidth(state.tooltip)
    if minimum == WIDTH_LIMIT and forced then
        state.tooltip:SetMinimumWidth(state.widthBefore, state.widthBeforeForced)
    end
end

local function clear(tooltip)
    local state = states[tooltip]
    if not state then return end
    states[tooltip] = nil
    -- A natural native rebuild may replace the state before the next frame.
    if state == warmOwner then warmFrame:Show() end
    if tooltip.IsForbidden and tooltip:IsForbidden() then return end
    for _, owned in pairs(state.lines) do
        restoreFont(owned)
        if owned.rightOwned then restoreFont(owned.rightOwned) end
    end
    restoreWidth(state)
end

local function resolveFont(body)
    local face, size, flags = body:GetFont()
    local config = CB.config
    if not config then return face, size, flags end
    local selected = config.font
    if selected == "" then selected = nil end
    if selected == "default" then selected = nil end
    local preset = CB.fontStyles and CB.fontStyles[config.fontStyle or "default"]
    local defaults = type(selected) == "string" and CB.fontDefaults and CB.fontDefaults[selected]
    local override = false
    if defaults then
        face = defaults.face or face
        if not preset or preset.size == nil then
            size = defaults.height or size
            flags = defaults.flags or flags
        end
        override = true
    end
    if preset and preset.size ~= nil then
        size, flags = preset.size, preset.flags or ""
        override = true
    end
    if override then return face, size, flags end
    local fontObject = body == GameTooltipText and body or nil
    if not fontObject and body.GetFontObject then fontObject = body:GetFontObject() end
    if fontObject and not fontObject.GetFont then fontObject = nil end
    if fontObject then
        local objectFace, objectSize, objectFlags = fontObject:GetFont()
        if objectFace ~= face or objectSize ~= size or objectFlags ~= flags then fontObject = nil end
    end
    return face, size, flags, fontObject
end

local function styleFont(fontString, state)
    local body = state.body
    local face, size, flags, fontObject = resolveFont(body)
    if fontObject then
        fontString:SetFontObject(fontObject)
    else
        fontString:SetFont(face, size, flags)
    end
    fontString:SetTextScale(body == GameTooltipText and 1 or body:GetTextScale())
    fontString:SetSpacing(body:GetSpacing())
end

local function addOwned(state, fontString, compact)
    local owned = captureFont(fontString, compact)
    styleFont(fontString, state)
    if owned.nonSpaceWrap ~= nil then fontString:SetNonSpaceWrap(false) end
    return owned
end

local function addSeparator(state)
    local tooltip = state.tooltip
    local before = tooltip:NumLines()
    tooltip:AddLine(" ", 0.9, 0.9, 0.9, true)
    local index = tooltip:NumLines()
    if index <= before then return end
    local fontString = tooltip:GetLeftLine(index)
    if not fontString then return end
    state.lines[index] = addOwned(state, fontString, false)
end

local function addRow(state, row)
    local tooltip = state.tooltip
    local shade = row.muted and 0.65 or 0.9
    local before = tooltip:NumLines()
    if row.right then
        -- Same native wrap argument as GameTooltip_AddColoredDoubleLine.
        tooltip:AddDoubleLine(row.text, row.right, shade, shade, shade, shade, shade, shade, true)
    else
        tooltip:AddLine(row.text, shade, shade, shade, true)
    end
    local index = tooltip:NumLines()
    if index <= before then return end
    local left = tooltip:GetLeftLine(index)
    if not left then return end
    local owned = addOwned(state, left, row.compact)
    if row.right then
        local right = tooltip:GetRightLine(index)
        if right then owned.rightOwned = addOwned(state, right, false) end
    end
    state.lines[index] = owned
end

local function appendRows(state)
    local rows = state.rows
    if not rows or #rows == 0 then return false end
    addSeparator(state)
    for index = 1, #rows do addRow(state, rows[index]) end
    return true
end

local function boundedText(text)
    if #text <= MAX_TEXT then return text end
    local last = MAX_TEXT - 9
    -- Do not cut a localized UTF-8 character in half.
    for _ = 1, 3 do
        local byte = text:byte(last + 1)
        if byte < 128 or byte > 191 then break end
        last = last - 1
    end
    return text:sub(1, last) .. "...|w|r"
end

local function emit(text, muted, right, compact)
    if current.discovery then return end
    text = boundedText(text)
    if right then
        right = boundedText(right)
        if right == "" then right = nil end
    end
    local rows = current.pass.rows
    rows[#rows + 1] = { text = text, muted = muted, right = right, compact = compact }
end

local function charge()
    local pass = current.pass
    if pass.logical >= MAX_ROWS then error(ROW_LIMIT, 0) end
    pass.logical = pass.logical + 1
end

local function line(text, muted, right, compact)
    checkpoint()
    charge()
    emit(text, muted, right, compact)
end

-- One hidden FontString, styled like the rows, measures public text only.
local measurement

local function widthProbe(state)
    local tooltip = state.tooltip
    if tooltip ~= GameTooltip then return end
    local minimum, forced = publicMinimumWidth(tooltip)
    if not minimum or forced or minimum > WIDTH_LIMIT then return end
    if not measurement then
        local frame = CreateFrame("Frame", nil, UIParent)
        frame:Hide()
        measurement = frame:CreateFontString(nil, "ARTWORK")
        measurement:Hide()
    end
    if not measurement.GetUnboundedStringWidth then return end
    styleFont(measurement, state)
    return measurement
end

local function rowExceeds(probe, row)
    probe:SetText(row.text)
    local width = probe:GetUnboundedStringWidth()
    if issecretvalue(width) then return end
    if width > TEXT_BUDGET then return true end
    if row.right then
        width = width + COLUMN_GAP
        if width > TEXT_BUDGET then return true end
        probe:SetText(row.right)
        local right = probe:GetUnboundedStringWidth()
        if not issecretvalue(right) then return width + right > TEXT_BUDGET end
        return
    end
    return false
end

-- Zero for cells that impose no nonwrapping width; nil when it isn't public.
local function nativeCellWidth(cell)
    if not cell then return 0 end
    if not (cell.IsShown and cell.CanWordWrap and cell.GetUnboundedStringWidth) then return end
    local shown = cell:IsShown()
    if issecretvalue(shown) then return end
    if not shown then return 0 end
    local wrap = cell:CanWordWrap()
    if issecretvalue(wrap) then return end
    if wrap then return 0 end
    local width = cell:GetUnboundedStringWidth()
    if not issecretvalue(width) then return width end
end

local function nativeAllowsCap(tooltip)
    if not (tooltip.GetLeftLine and tooltip.GetRightLine) then return false end
    for index = 1, tooltip:NumLines() do
        local left = nativeCellWidth(tooltip:GetLeftLine(index))
        if not left or left > TEXT_BUDGET then return false end
        local right = nativeCellWidth(tooltip:GetRightLine(index))
        if not right or right > TEXT_BUDGET then return false end
        if left > 0 and right > 0 and left + COLUMN_GAP + right > TEXT_BUDGET then return false end
    end
    return true
end

local function applyLiveWidth(state)
    local tooltip = state.tooltip
    if tooltip ~= GameTooltip or not state.overflow then return end
    if tooltip.IsForbidden and tooltip:IsForbidden() then return end
    local minimum, forced = publicMinimumWidth(tooltip)
    if not minimum or forced or minimum > WIDTH_LIMIT then return end
    if not state.secret and not nativeAllowsCap(tooltip) then return end
    state.widthBefore, state.widthBeforeForced = minimum, forced
    tooltip:SetMinimumWidth(WIDTH_LIMIT, true)
end

local function finiteDuration(milliseconds)
    if milliseconds <= 99000 then return string.format(L.DURATION_FINITE, milliseconds / 1000) end
    local minutes = math.floor(milliseconds / 60000)
    local seconds = (milliseconds - minutes * 60000) / 1000
    if seconds == 0 then return string.format(L.DURATION_MINUTES, minutes) end
    return string.format(L.DURATION_MINUTES_SECONDS, minutes, seconds)
end

local function duration(record)
    if not record then return nil end
    local kind = db.k.d[record.k]
    if kind == "permanent" then return L.DURATION_PERMANENT end
    if kind == "finite" then return finiteDuration(record.v) end
    if kind == "range" then
        if record.h <= 99000 then return string.format(L.DURATION_RANGE, record.l / 1000, record.h / 1000) end
        if record.l > 99000 and record.l % 60000 == 0 and record.h % 60000 == 0 then
            return string.format(L.DURATION_MINUTE_RANGE, record.l / 60000, record.h / 60000)
        end
        return string.format(L.DURATION_MIXED_RANGE, finiteDuration(record.l), finiteDuration(record.h))
    end
    -- Unknown and not-applicable are not finite zero.
end

local function durationIdentity(record)
    if not record then return nil end
    local kind = db.k.d[record.k]
    if kind == "finite" then return string.format("finite:%.17g", record.v) end
    if kind == "range" then return string.format("range:%.17g:%.17g", record.l, record.h) end
    if kind == "permanent" then return kind end
end

local function displayedNPC(tooltip)
    if structuredTooltips then
        local data = tooltip:GetPrimaryTooltipData()
        if issecretvalue(data) or not data or issecretvalue(data.type) or data.type ~= Enum.TooltipDataType.Unit then
            return nil
        end
        local id = CB.API.ResolveGUID(data.guid)
        return id, data
    end
    local _, unit = tooltip:GetUnit()
    local id = CB.API.ResolveUnit(unit)
    return id, unit
end

local function liveEnabled()
    local config = CB.config
    return config and config.enabled
        and (config.enabledInInstances ~= false or not (IsInInstance and IsInInstance()))
end

local function liveRefreshCall(tooltip, primary)
    if not structuredTooltips then return tooltip.SetUnit, primary, unitHideStatus end
    if issecretvalue(primary) or not primary or issecretvalue(primary.guid) then return end
    if not (InCombatLockdown and InCombatLockdown()) then return tooltip.RefreshData end

    -- RefreshData re-runs the original getter and can hide or clear the tooltip
    -- in an addon context. Only GetUnit has a secure setter we can replay.
    local info = tooltip.GetPrimaryTooltipInfo and tooltip:GetPrimaryTooltipInfo()
    if issecretvalue(info) or not info or issecretvalue(info.getterName) or info.getterName ~= "GetUnit" then return end
    local args = info.getterArgs
    if issecretvalue(args) or not args then return end
    local token, hideStatus = args[1], args[2]
    if issecretvalue(token) or type(token) ~= "string" or issecretvalue(hideStatus) then return end
    local guid = UnitGUID(token)
    if issecretvalue(guid) or not guid or guid ~= primary.guid then return end
    return tooltip.SetUnit, token, hideStatus
end

local function refreshUnitTooltip()
    if GameTooltip.IsForbidden and GameTooltip:IsForbidden() then return end
    if not GameTooltip:IsShown() then return end
    local id, primary = displayedNPC(GameTooltip)
    local state = states[GameTooltip]
    if not issecretvalue(primary) and primary and (id or (state and state.secret)) and (state or liveEnabled()) then
        local refresh, unit, hideStatus = liveRefreshCall(GameTooltip, primary)
        if refresh then refresh(GameTooltip, unit, hideStatus) end
    end
end

function CB.RefreshTooltip()
    stopCombatWarm()
    completedWarm = nil
    syncInstanceWarm(true)
    refreshUnitTooltip()
    if CB.RefreshPreview then CB.RefreshPreview() end
end

local function spellIcon(info)
    if not info or not info.iconID then return "" end
    -- Zero dimensions track the final font, including later tooltip skin passes.
    return string.format("|T%d:0:0:0:0|t ", info.iconID)
end

local function debugSpellID(id, hideIDs)
    if CB.config.debugIDs and not hideIDs then return string.format(L.DEBUG_SPELL_ID, id) end
    return ""
end

local function spellName(id, hideIDs)
    local record = spellRecord(id)
    if record.info and record.info.name then
        return spellIcon(record.info) .. record.info.name .. debugSpellID(id, hideIDs)
    end
    if CB.config.debugDetails then
        -- Diagnostics never name a still-loading spell inside an expanded draft.
        if record.deadline and not current.pass.detailed then return string.format(L.SPELL_PENDING, id) end
        return string.format(L.SPELL_UNAVAILABLE, id)
    end
    return L.ABILITY_NAME .. debugSpellID(id, hideIDs)
end

local function description(id, indent, unverified)
    -- Put uncertainty in the indentation slot, never in the ability/effect name.
    local prefix = unverified and indent:sub(1, -3) .. L.UNVERIFIED_MARKER or indent
    local record = spellRecord(id)
    -- One logical row per considered description keeps the row bound independent
    -- of whether the client has text yet.
    checkpoint()
    charge()
    if record.description then
        emit(prefix .. record.description, true)
    elseif CB.config.debugDetails then
        emit(prefix .. L.DESCRIPTION_PENDING, true)
    elseif unverified then
        emit(prefix .. L.UNVERIFIED_VARIANT, true)
    end
end

local immunitySchools = { "physical", "holy", "fire", "nature", "frost", "shadow", "arcane" }
local function effectLabel(token, mask)
    if token == "school_immunity" and mask then
        if mask == 127 then return L.effect_immunity end
        if mask == 1 then return L.effect_physical_immunity end
        if mask == 126 then return L.effect_magic_immunity end
        local names, bit = {}, 1
        for _, school in ipairs(immunitySchools) do
            if mask % (bit * 2) >= bit then names[#names + 1] = L["school_" .. school] end
            bit = bit * 2
        end
        return string.format(L.SCHOOL_IMMUNITY, table.concat(names, "/"))
    end
    return rawget(L, "effect_" .. token) or token
end

local function effectParts(effect, detailed, omitDuration)
    local text = effectLabel(effect.token, effect.schoolMask)
    local tags = {}
    for _, tag in ipairs(effect.targeting or {}) do tags[tag] = true end
    local cleave = effect.token == "damage" and tags.cleave
    -- Colloquial maintained group aura, not the generic low-level aura scope.
    local aura = tags.group_aura and effect.areaAura and effect.durationKind == "permanent"
    if cleave then text = L.effect_cleave end
    if detailed and effect.token == "extra_attacks" and effect.value then
        text = string.format("%g %s", effect.value, text)
    end
    if effect.timing and not aura and not omitDuration then text = string.format(L.EFFECT_DURATION, text, effect.timing) end
    local qualifiers = {}
    if effect.ranged then qualifiers[#qualifiers + 1] = "ranged" end
    for _, tag in ipairs(effect.targeting or {}) do
        local redundant = (tag == "cleave" and cleave)
            or (tag == "aoe" and (tags.cone or tags.line or tags.rectangle or tags.cleave))
            or (tag == "chain" and tags.cleave)
            or (tag == "multi_target" and (tags.aoe or tags.cone or tags.line or tags.rectangle or tags.chain or tags.cleave))
        if not redundant then qualifiers[#qualifiers + 1] = (tag == "group_aura" and aura) and "aura" or tag end
    end
    return qualifiers, text, not aura and effect.timing or nil
end

local function qualified(qualifiers, text, pair)
    local words, aura = {}, false
    for _, tag in ipairs(qualifiers) do
        if tag == "aura" then aura = true
        else words[#words + 1] = rawget(L, "target_" .. tag) or tag end
    end
    if aura then text = string.format(pair and L.EFFECT_AURA_PAIR or L.EFFECT_AURA, text) end
    if #words == 0 then return text end
    return string.format(L.EFFECT_QUALIFIED, table.concat(words, " "), text)
end

local function effectText(effect, detailed)
    local qualifiers, text = effectParts(effect, detailed)
    return qualified(qualifiers, text)
end

local function effectKey(effect, ranged)
    if ranged == nil then ranged = effect.ranged end
    return effect.token .. (ranged and ":ranged:" or ":local:") .. effect.targetKey
        .. (effect.schoolMask and ":schools:" .. effect.schoolMask or "")
end

local function rangedEffect(spell, effect)
    local properties = spell.p
    local targets = effect.x and effect.x.t
    -- Qualify only an explicit enemy-target effect. Self/area/unknown targets
    -- do not inherit an unrelated hostile or friendly cast range.
    if not properties or properties.dt == 2 or not targets or targets[1] ~= 6
        or (targets[2] ~= 0 and targets[2] ~= 6) then return false end
    -- SpellRange flag 0x1 uses combat reach, not a fixed ranged cast distance.
    if properties.rf and properties.rf % 2 == 1 then return false end
    local maximum, minimum = properties.rh, properties.rl
    return maximum ~= nil and maximum > 5
        and (minimum == nil or (minimum >= 0 and minimum <= maximum))
end

-- Shared by ability profiles, effect summaries and expanded child siblings.
local priorities = { school_immunity = -1, interrupt = 0, stun = 1, knockback = 1, fear = 2, charm = 3, confuse = 4, silence = 5,
    pacify_silence = 6, pacify = 7, root = 8, disarm = 9, snare = 10, taunt = 11,
    attack_slow = 12, cast_slow = 13, armor_reduction = 14, damage_taken_increase = 15,
    healing_reduction = 16, extra_attacks = 29, damage = 30, periodic_damage = 31,
    heal = 20, periodic_heal = 21, armor_increase = 22, damage_taken_reduction = 23,
    healing_increase = 24, thorns = 24, attack_haste = 25, cast_haste = 26, movement_speed_increase = 27,
    summon = 28, instant_kill = 1, pull = 1, dispel = 12, dispel_mechanic = 12,
    remove_aura = 14, resource_drain = 17, resource_burn = 17, threat_change = 17,
    health_leech = 30, periodic_health_leech = 31, proc_damage = 30, attack = 30,
    force_cast = 28, leap = 27, jump = 27, charge = 27, teleport = 27,
    damage_absorb = 20, healing_absorb = 16, mana_shield = 20, spell_reflect = 20,
    effect_immunity = -1, aura_immunity = -1, damage_immunity = -1, dispel_immunity = -1,
    mechanic_immunity = -1, ability_only_casting = 5, prevents_fleeing = 8,
    feign_death = 11, force_deselect = 11, unattackable = -1, interrupt_regeneration = 16,
    periodic_resource_leech = 17, periodic_resource_burn = 17, resource_gain = 24,
    periodic_resource_gain = 24, resistance_reduction = 14, resistance_increase = 22,
    damage_done_reduction = 15, damage_done_increase = 24, stat_reduction = 15, stat_increase = 24,
    attack_power_reduction = 15, attack_power_increase = 24, max_health_reduction = 15,
    max_health_increase = 24, resource_cost_increase = 16, resource_cost_reduction = 24,
    threat_reduction = 17, threat_increase = 17, damage_split = 23, sanctuary = 23,
    stealth = 27, invisibility = 27, stealth_detection = 27, invisibility_detection = 27,
    transform = 27, shapeshift = 27 }
local auraScopes = { aura = true, persistent_area = true, party_area = true,
    raid_area = true, pet_area = true, friendly_area = true, enemy_area = true, owner_area = true }
local groupAuraScopes = { party_area = true, raid_area = true, pet_area = true,
    friendly_area = true, owner_area = true }

local function validSchoolMask(mask)
    return type(mask) == "number" and mask > 0 and mask <= 127 and mask % 1 == 0
end

local function immunityMask(spell, effect, lifetime)
    local mask = effect.x and effect.x.v and effect.x.v[1]
    if not validSchoolMask(mask) then return nil end
    local targets = effect.x.t
    local kind = lifetime and db.k.d[lifetime.k]
    if not targets or (kind ~= "finite" and kind ~= "permanent" and kind ~= "range") then return mask end
    -- Combine only schools declared by this spell for the same explicit targets,
    -- aura scope and known duration. Never union different abilities or children.
    for _, other in ipairs(spell.e) do
        checkpoint()
        if db.k.e[other.t] == "school_immunity" and other.s == effect.s then
            local details = other.x
            local otherTargets = details and details.t
            local otherMask = details and details.v and details.v[1]
            local otherLifetime = other.d or spell.d
            if validSchoolMask(otherMask) and otherTargets
                and targets[1] == otherTargets[1] and targets[2] == otherTargets[2]
                and otherLifetime and lifetime.k == otherLifetime.k
                and lifetime.v == otherLifetime.v and lifetime.l == otherLifetime.l and lifetime.h == otherLifetime.h then
                local bit = 1
                while bit <= 64 do
                    if otherMask % (bit * 2) >= bit and mask % (bit * 2) < bit then mask = mask + bit end
                    bit = bit * 2
                end
            end
        end
    end
    return mask
end

local function effectLess(a, b)
    local ap, bp = priorities[a.token] or 100, priorities[b.token] or 100
    if ap ~= bp then return ap < bp end
    if a.token ~= b.token then return a.token < b.token end
    if a.ranged ~= b.ranged then return not a.ranged end
    -- Special targeting precedes an otherwise identical ordinary effect.
    if a.targetKey == "" and b.targetKey ~= "" then return false end
    if b.targetKey == "" and a.targetKey ~= "" then return true end
    if a.targetKey ~= b.targetKey then return a.targetKey < b.targetKey end
    return (a.schoolMask or 0) < (b.schoolMask or 0)
end

local function sortedEffects(effects, compare)
    local result = {}
    for _, effect in pairs(effects) do result[#result + 1] = effect end
    table.sort(result, compare or effectLess)
    return result
end

local function mergeMechanic(effects, candidate, inherited, source)
    local ranged = candidate.ranged and not inherited
    local key = effectKey(candidate, ranged)
    local entry = effects[key]
    if not entry then
        entry = { token = candidate.token, timing = candidate.timing, timingKey = candidate.timingKey, durationKind = candidate.durationKind,
            value = candidate.value, schoolMask = candidate.schoolMask, ranged = ranged, areaAura = candidate.areaAura,
            targeting = candidate.targeting, targetKey = candidate.targetKey, spells = {} }
        effects[key] = entry
    else
        if entry.timingKey ~= candidate.timingKey then entry.timing, entry.timingKey = nil, nil end
        if entry.durationKind ~= candidate.durationKind then entry.durationKind = nil end
        if entry.value ~= candidate.value then entry.value = nil end
        entry.areaAura = entry.areaAura and candidate.areaAura
    end
    if source then entry.spells[source] = true else
        for id in pairs(candidate.spells) do checkpoint(); entry.spells[id] = true end
    end
end

local function ownMechanics(id)
    local cache = current.ownProfiles
    if cache[id] then return cache[id] end
    local effects = {}
    cache[id] = effects
    if CB.excludedSpells[id] then return effects end
    local spell = db.s[id]
    for _, effect in ipairs(spell and spell.e or {}) do
        checkpoint()
        local token = db.k.e[effect.t]
        if token and token ~= "unknown" and token ~= "trigger" then
            local scope = db.k.s[effect.s]
            -- Only the owning aura supplies an inherited duration.
            local lifetime = effect.d or (auraScopes[scope] and spell.d or nil)
            local targeting = CB.effectTargeting[id]
            targeting = targeting and targeting[effect.i]
            mergeMechanic(effects, { token = token, timing = duration(lifetime),
                durationKind = lifetime and db.k.d[lifetime.k], timingKey = durationIdentity(lifetime),
                value = token == "extra_attacks" and effect.x
                    and db.k.u[effect.x.u] == "attacks" and effect.v or nil,
                schoolMask = token == "school_immunity" and immunityMask(spell, effect, lifetime) or nil,
                ranged = rangedEffect(spell, effect), areaAura = groupAuraScopes[scope],
                targeting = targeting, targetKey = targeting and table.concat(targeting, ":") or "",
                spells = { [id] = true } })
        end
    end
    return effects
end

local function rowMechanics(id, related)
    local own = ownMechanics(id)
    if not related then return own end
    local cache = current.childOwnProfiles
    if cache[id] then return cache[id] end
    local ranged = false
    for _, effect in pairs(own) do checkpoint(); if effect.ranged then ranged = true; break end end
    if not ranged then cache[id] = own; return own end
    local effects = {}
    for _, effect in pairs(own) do checkpoint(); mergeMechanic(effects, effect, true) end
    cache[id] = effects
    return effects
end
local function mechanics(id)
    local cache = current.mechanics
    if cache[id] then return cache[id] end
    if CB.excludedSpells[id] then
        cache[id] = {}; current.children[cache[id]] = {}; return cache[id]
    end
    -- Iterative Kosaraju: a cycle shares one complete profile; acyclic children
    -- are computed once, bottom-up. Cached subgraphs are immutable boundaries.
    -- This avoids walking each descendant's whole closure again for its row.
    local visited, order, reverse = { [id] = true }, {}, {}
    local stack = { { id = id, index = 1 } }
    while #stack > 0 do
        checkpoint()
        local frame = stack[#stack]
        local spell = db.s[frame.id]
        local child = spell and spell.r and spell.r[frame.index]
        if child then
            frame.index = frame.index + 1
            if not CB.excludedSpells[child.s] and not cache[child.s] then
                local parents = reverse[child.s]
                if not parents then parents = {}; reverse[child.s] = parents end
                parents[#parents + 1] = frame.id
                if not visited[child.s] then
                    visited[child.s] = true
                    stack[#stack + 1] = { id = child.s, index = 1 }
                end
            end
        else
            order[#order + 1] = frame.id
            stack[#stack] = nil
        end
    end
    local components, componentOf = {}, {}
    for index = #order, 1, -1 do
        checkpoint()
        local root = order[index]
        if not componentOf[root] then
            local component = {}
            components[#components + 1], componentOf[root] = component, component
            stack = { root }
            while #stack > 0 do
                checkpoint()
                local node = table.remove(stack)
                component[#component + 1] = node
                for _, parent in ipairs(reverse[node] or {}) do
                    checkpoint()
                    if not componentOf[parent] then
                        componentOf[parent] = component
                        stack[#stack + 1] = parent
                    end
                end
            end
        end
    end
    for index = #components, 1, -1 do
        local component, effects, merged = components[index], {}, {}
        local children = {}
        current.children[effects] = children
        for _, spellID in ipairs(component) do
            checkpoint()
            local spell = db.s[spellID]
            for _, effect in pairs(ownMechanics(spellID)) do checkpoint(); mergeMechanic(effects, effect) end
            for _, child in ipairs(spell and spell.r or {}) do
                checkpoint()
                if not CB.excludedSpells[child.s] and componentOf[child.s] ~= component then
                    local childEffects = cache[child.s]
                    if childEffects then children[childEffects] = true end
                    if childEffects and not merged[childEffects] then
                        merged[childEffects] = true
                        for _, effect in pairs(childEffects) do checkpoint(); mergeMechanic(effects, effect) end
                    end
                end
            end
        end
        for _, node in ipairs(component) do checkpoint(); cache[node] = effects end
    end
    return cache[id]
end

-- Child cast range does not establish a trigger's delivery reach. Project each
-- source's role without mutating the cached component used for root ownership.
local function displayMechanics(id)
    local cache = current.directProfiles
    if cache[id] then return cache[id] end
    local base = mechanics(id)
    local changed = false
    for _, effect in pairs(base) do
        checkpoint()
        if effect.ranged then
            for source in pairs(effect.spells) do
                checkpoint()
                if source ~= id then changed = true; break end
            end
        end
        if changed then break end
    end
    if not changed then cache[id] = base; return base end
    local effects = {}
    for _, effect in pairs(base) do
        checkpoint()
        if effect.ranged then
            for source in pairs(effect.spells) do
                checkpoint()
                mergeMechanic(effects, effect, source ~= id, source)
            end
        else
            mergeMechanic(effects, effect)
        end
    end
    cache[id] = effects
    return effects
end

local function sortEntries(entries)
    for _, entry in ipairs(entries) do checkpoint(); entry.order = sortedEffects(entry.effects) end
    table.sort(entries, function(a, b)
        local ao, bo = a.order, b.order
        -- Unsupported/absent mechanics have no profile and always go last.
        if #ao == 0 and #bo > 0 then return false end
        if #bo == 0 and #ao > 0 then return true end
        for index = 1, math.min(#ao, #bo) do
            if effectLess(ao[index], bo[index]) then return true end
            if effectLess(bo[index], ao[index]) then return false end
        end
        if #ao ~= #bo then return #ao < #bo end
        for index = 1, math.min(#a.ids, #b.ids) do
            if a.ids[index] ~= b.ids[index] then return a.ids[index] < b.ids[index] end
        end
        if #a.ids ~= #b.ids then return #a.ids < #b.ids end
        -- Duplicate child IDs can still have distinct declared relationship rows.
        local ar, br = a.relation, b.relation
        if not ar or not br then return false end
        local ak, bk = db.k.r[ar.k], db.k.r[br.k]
        if ak ~= bk then return ak < bk end
        if ar.e ~= br.e then return (ar.e or 0) < (br.e or 0) end
        return (ar.c or "") < (br.c or "")
    end)
end

local function presentation(npcID, abilityIDs)
    local groups, result, emitted = {}, {}, {}
    for _, group in ipairs(CB.abilityGroups[npcID] or {}) do
        checkpoint()
        for _, id in ipairs(group.ids) do checkpoint(); groups[id] = group end
    end
    for _, id in ipairs(abilityIDs) do
        checkpoint()
        local group = groups[id]
        if not group then
            result[#result + 1] = { ids = { id }, effects = mechanics(id) }
        elseif not emitted[group] then
            result[#result + 1] = { ids = group.ids, selected = group.selected, alternatives = group.alternatives, effects = mechanics(group.selected) }
            emitted[group] = true
        end
    end
    for _, entry in ipairs(result) do
        checkpoint()
        entry.component = entry.effects
        entry.effects = displayMechanics(entry.selected or entry.ids[1])
    end
    sortEntries(result)
    -- The mechanic cache already collapses cycles. Walk its component DAG once:
    -- a displayed ancestor owns its declared children, including transitive ones.
    local representatives, seen, indegrees, nodes = {}, {}, {}, {}
    for _, entry in ipairs(result) do
        checkpoint()
        local effects = entry.component
        if not representatives[effects] then representatives[effects] = entry end
        if not seen[effects] then
            seen[effects], indegrees[effects] = true, 0
            nodes[#nodes + 1] = effects
        end
    end
    local index = 1
    while index <= #nodes do
        checkpoint()
        local effects = nodes[index]
        for child in pairs(current.children[effects]) do
            checkpoint()
            indegrees[child] = (indegrees[child] or 0) + 1
            if not seen[child] then seen[child] = true; nodes[#nodes + 1] = child end
        end
        index = index + 1
    end
    local ready, covered = {}, {}
    for _, effects in ipairs(nodes) do
        checkpoint()
        if indegrees[effects] == 0 then ready[#ready + 1] = effects end
    end
    index = 1
    while index <= #ready do
        checkpoint()
        local effects = ready[index]
        for child in pairs(current.children[effects]) do
            checkpoint()
            if covered[effects] or representatives[effects] then covered[child] = true end
            indegrees[child] = indegrees[child] - 1
            if indegrees[child] == 0 then ready[#ready + 1] = child end
        end
        index = index + 1
    end
    local roots = {}
    for _, entry in ipairs(result) do
        checkpoint()
        if not covered[entry.component] and representatives[entry.component] == entry then
            roots[#roots + 1] = entry
        end
    end
    return roots
end

local function debugIDs(ids)
    if not CB.config.debugIDs then return "" end
    return string.format(L.DEBUG_SPELL_IDS, table.concat(ids, ", "))
end

local function entryName(entry, hideIDs)
    local name = spellName(entry.selected or entry.ids[1], hideIDs)
    if not entry.selected or #entry.ids == 1 or hideIDs or not CB.config.debugIDs then return name end
    return name .. string.format(L.DEBUG_CANDIDATES, table.concat(entry.ids, ", "))
end

-- Share exact known lifetimes after adjacent effects, without parentheses.
-- Group duration first; qualifier subgroups retain their own source roles.
local function formattedParts(parts)
    local common = parts[1].qualifiers
    local timing, timingKey = parts[1].timing, parts[1].timingKey
    for index = 2, #parts do
        checkpoint()
        local tags, shared = {}, {}
        for _, tag in ipairs(parts[index].qualifiers) do tags[tag] = true end
        for _, tag in ipairs(common) do if tags[tag] then shared[#shared + 1] = tag end end
        common = shared
        if timingKey ~= parts[index].timingKey then timing, timingKey = nil, nil end
    end
    local shared, groups, order = {}, {}, {}
    for _, tag in ipairs(common) do shared[tag] = true end
    for _, part in ipairs(parts) do
        checkpoint()
        local qualifiers = {}
        for _, tag in ipairs(part.qualifiers) do
            if not shared[tag] then qualifiers[#qualifiers + 1] = tag end
        end
        local partTiming, partKey = part.timing, part.timingKey
        if timingKey then partTiming, partKey = nil, nil end
        local key = partKey and "d:" .. partKey
            or qualifiers[1] and "q:" .. qualifiers[1] or "t:" .. part.text
        if not groups[key] then groups[key] = {}; order[#order + 1] = key end
        local group = groups[key]
        group[#group + 1] = { qualifiers = qualifiers, text = part.text, timing = partTiming, timingKey = partKey }
    end
    local labels, count = {}, 0
    for _, key in ipairs(order) do
        checkpoint()
        local group, text, terms = groups[key], nil, 0
        if not group[1].qualifiers[1] and not group[1].timingKey then
            text, terms = group[1].text, 1
        else
            text, terms = formattedParts(group)
        end
        labels[#labels + 1], count = text, count + terms
    end
    local text = labels[1]
    for index = 2, #labels do text = string.format(L.EFFECT_PAIR, text, labels[index]) end
    text = qualified(common, text, count > 1)
    if timing then
        text = string.format(L.EFFECT_DURATION, text, timing)
    end
    return text, count
end

local function combinedEffectList(effects, detailed)
    local parts = {}
    for index, effect in ipairs(effects) do
        checkpoint()
        local qualifiers, text, timing = effectParts(effect, detailed, true)
        parts[index] = { qualifiers = qualifiers, text = text, timing = timing,
            timingKey = timing and effect.timingKey or nil }
    end
    if #parts == 0 then return "" end
    local text = formattedParts(parts)
    return text
end

local function combinedEffects(first, second, detailed)
    local text = combinedEffectList({ first, second }, detailed)
    return #text <= 36 and text or nil
end

local function salient(effects)
    local first
    for _, effect in ipairs(sortedEffects(effects)) do
        if first then return combinedEffects(first, effect, true) or effectText(first, true) end
        first = effect
    end
    return first and effectText(first, true) or ""
end

local function spellDetails(id, indent)
    local spell = db.s[id]
    if not spell then return end
    if CB.config.debugDetails then
        local lifetime = duration(spell.d)
        if lifetime then line(indent .. string.format(L.SPELL_DURATION, lifetime), true) end
        for _, effect in ipairs(spell.e or {}) do
            local token = db.k.e[effect.t]
            local scope = db.k.s[effect.s]
            local mask = effect.x and effect.x.v and effect.x.v[1]
            local text = effectLabel(token, mask) .. " (" .. (rawget(L, "scope_" .. scope) or scope) .. ")"
            local timing = duration(effect.d)
            if timing then text = text .. ": " .. timing end
            line(indent .. text, true)
        end
        if db.k.c[spell.c] ~= "classified" then line(indent .. L.MECHANICS_UNKNOWN, true) end
        if spell.p and spell.p.pc then line(indent .. string.format(L.CLIENT_PROC_CHANCE, spell.p.pc), true) end
    end
    for _, summon in ipairs(spell.u or {}) do
        -- No reliable localized creature-name API is assumed for an arbitrary ID.
        local text = string.format(L.SUMMON_CREATURE, summon.n)
        if summon.q then text = text .. string.format(L.SUMMON_QUANTITY, summon.q) end
        local timing = duration(summon.d)
        if timing then text = text .. string.format(L.SUMMON_LIFETIME, timing) end
        line(indent .. text, true)
    end
end

local function detailTree(id, depth, label, unverified)
    local stack = { { id = id, depth = depth or 0, label = label, unverified = unverified } }
    local visited = {}
    while #stack > 0 do
        checkpoint()
        local entry = table.remove(stack)
        local indent = string.rep("  ", math.min(entry.depth, 6))
        local relation = entry.relation
        if relation then
            local kind = db.k.r[relation.k]
            local relationLabel = rawget(L, "relationship_" .. kind) or kind
            if kind == "proc" and relation.c then relationLabel = relationLabel .. ": " .. relation.c end
            if CB.config.debugDetails then
                if relation.e then relationLabel = relationLabel .. string.format(L.RELATION_EFFECT, relation.e) end
                if entry.depth > 6 then relationLabel = relationLabel .. string.format(L.RELATION_DEPTH, entry.depth) end
            end
            line(indent .. relationLabel, true)
        end
        if visited[entry.id] then
            if CB.config.debugDetails then line(indent .. spellName(entry.id) .. L.RELATION_SEEN, true) end
        else
            visited[entry.id] = true
            line(indent .. (entry.label or spellName(entry.id)), false, salient(rowMechanics(entry.id, entry.depth > 0)))
            description(entry.id, indent .. "  ", entry.unverified)
            spellDetails(entry.id, indent .. "  ")
            local spell = db.s[entry.id]
            local children = {}
            for _, child in ipairs(spell and spell.r or {}) do
                checkpoint()
                if not CB.excludedSpells[child.s] then
                    children[#children + 1] = { ids = { child.s }, relation = child }
                end
            end
            if entry.depth >= 1 and not CB.config.debugDetails then
                if #children > 0 then line(indent .. "  " .. string.format(L.RELATED_LIMIT, #children), true) end
            else
                for _, child in ipairs(children) do checkpoint(); child.effects = rowMechanics(child.ids[1], true) end
                sortEntries(children)
                for index = #children, 1, -1 do
                    checkpoint()
                    local child = children[index]
                    stack[#stack + 1] = { id = child.ids[1], depth = entry.depth + 1, relation = child.relation }
                end
            end
        end
    end
end

local function expanded()
    local key = CB.config.expansion
    if key == "always" then return true end
    if key == "ctrl" then return IsControlKeyDown() and true or false end
    if key == "shift" then return IsShiftKeyDown() and true or false end
    if key == "alt" then return IsAltKeyDown() and true or false end
    return false
end

local function compactEntry(text, ids)
    -- Keep only the icon and first word together; the rest wraps at real spaces.
    local first, rest = text:match("^(|T.-|t %S+)(.*)$")
    if not first then first, rest = text:match("^(%S+)(.*)$") end
    return "|W" .. (first or text) .. "|w" .. (rest or "") .. debugIDs(ids) .. " "
end

local function summaryEffectLess(a, b)
    if effectLess(a, b) then return true end
    if effectLess(b, a) then return false end
    return (a.timing or "") < (b.timing or "")
end

local function summaryKey(effect)
    return effectKey(effect) .. ":" .. (effect.timingKey or "")
end

local function mergeSummaryEffect(combined, effect, entry)
    if not combined then
        combined = { token = effect.token, ranged = effect.ranged, targeting = effect.targeting,
            targetKey = effect.targetKey, durationKind = effect.durationKind, areaAura = effect.areaAura,
            timing = effect.timing, timingKey = effect.timingKey, schoolMask = effect.schoolMask, ids = {}, spells = {} }
    end
    if combined.durationKind ~= effect.durationKind then combined.durationKind = nil end
    combined.areaAura = combined.areaAura and effect.areaAura
    for _, id in ipairs(entry.ids) do checkpoint(); combined.ids[id] = true end
    for id in pairs(effect.spells) do checkpoint(); combined.ids[id] = true; combined.spells[id] = true end
    return combined
end

local function summary(entries)
    local groups, fallback = {}, {}
    for _, entry in ipairs(entries) do
        checkpoint()
        local effects = sortedEffects(entry.effects, summaryEffectLess)
        if #effects == 0 then fallback[#fallback + 1] = entry else
            local keys = {}
            for index, effect in ipairs(effects) do checkpoint(); keys[index] = summaryKey(effect) end
            local key = table.concat(keys, "/")
            local group = groups[key]
            if not group then group = { effects = {}, roots = {} }; groups[key] = group end
            group.roots[entry.selected or entry.ids[1]] = true
            for index, effect in ipairs(effects) do
                checkpoint()
                group.effects[index] = mergeSummaryEffect(group.effects[index], effect, entry)
            end
        end
    end
    local ordered = sortedEffects(groups, function(a, b)
        for index = 1, math.min(#a.effects, #b.effects) do
            if summaryEffectLess(a.effects[index], b.effects[index]) then return true end
            if summaryEffectLess(b.effects[index], a.effects[index]) then return false end
        end
        return #a.effects > #b.effects
    end)
    local compact = {}
    for _, group in ipairs(ordered) do
        checkpoint()
        local ids, spellIDs, allIDs = {}, {}, {}
        for _, effect in ipairs(group.effects) do
            for id in pairs(effect.ids) do checkpoint(); allIDs[id] = true end
        end
        for id in pairs(allIDs) do checkpoint(); ids[#ids + 1] = id end
        for id in pairs(group.roots) do checkpoint(); spellIDs[#spellIDs + 1] = id end
        table.sort(ids); table.sort(spellIDs)
        local spellID = spellIDs[1]
        local info = spellRecord(spellID).info
        local text = combinedEffectList(group.effects)
        if CB.config.mode == "effects" then
            line(spellIcon(info) .. text .. debugIDs(ids))
        else
            compact[#compact + 1] = compactEntry(spellIcon(info) .. text, ids)
        end
    end
    if #compact > 0 then line(table.concat(compact, " "), false, nil, true) end
    -- Grouping hints cover icon+label only; inline ID lists wrap independently.
    for _, entry in ipairs(fallback) do
        if CB.config.mode == "effects_compact" then
            line(compactEntry(entryName(entry, true), entry.ids), false, nil, true)
        else
            line(entryName(entry))
        end
    end
end

local function abilities(npcID, detailed, matchDiagnostic)
    if matchDiagnostic then line(matchDiagnostic, true) end
    local npc = db.n[npcID]
    if CB.config.debugIDs then line(string.format(L.DEBUG_NPC_ID, npcID), true) end
    if not npc then return end
    local ids, provisional, unresolved = {}, false, false
    -- Charge excluded rows too: filtering must not bypass the build ceiling.
    for _, ability in ipairs(npc.b) do
        checkpoint()
        if not CB.IsAbilityExcluded(npcID, ability) then
            local disposition = db.k.b[ability.d]
            ids[#ids + 1] = ability.s
            provisional = provisional or disposition == "provisional"
            unresolved = unresolved or disposition == "unresolved"
        end
    end
    if #ids == 0 then
        if CB.config.debugDetails and #npc.b == 0 then
            current.pass.canExpand = true
            if detailed then line(L.ABILITIES_UNKNOWN, true) end
        end
        return
    end
    current.pass.canExpand = true
    local entries = presentation(npcID, ids)
    if detailed then
        if CB.config.debugDetails then
            if provisional then line(L.ASSOCIATIONS_PROVISIONAL, true) end
            if unresolved then line(L.ASSOCIATIONS_UNRESOLVED, true) end
            if db.k.a[npc.a] ~= "ok" or db.k.t[npc.t] ~= "present" then line(L.COVERAGE_PARTIAL, true) end
        end
        for _, entry in ipairs(entries) do
            checkpoint()
            if not entry.selected then detailTree(entry.ids[1]) else
                detailTree(entry.selected, 0, entryName(entry), true)
                if CB.config.debugDetails and entry.alternatives > 0 then
                    line("  " .. string.format(L.ABILITY_CANDIDATES, entry.alternatives), true)
                end
            end
        end
    elseif CB.config.mode == "spells" then
        for _, entry in ipairs(entries) do line(entryName(entry)) end
    elseif CB.config.mode == "spells_compact" then
        local chunks = {}
        for _, entry in ipairs(entries) do
            checkpoint()
            chunks[#chunks + 1] = compactEntry(entryName(entry, true), entry.ids)
        end
        if #chunks > 0 then line(table.concat(chunks, " "), false, nil, true) end
    else
        summary(entries)
    end
    local modifier = rawget(L, "MODIFIER_" .. string.upper(CB.config.expansion))
    if CB.config.reminder and modifier and not detailed then line(string.format(L.DETAILS_HINT, modifier), true) end
end

local NAME_CACHE_SCHEMA = 1
local npcNames = {}
local namesComplete = false

local function usableName(name)
    return not issecretvalue(name) and type(name) == "string" and name ~= ""
        and name ~= UNKNOWNOBJECT and name ~= UNKNOWN and name ~= RETRIEVING_DATA
end

local function restoreInstanceNames()
    if not structuredTooltips or not CB.instanceNPCs then return end
    local _, build = GetBuildInfo()
    local locale = GetLocale()
    local saved = ClassicBestiaryNameCache
    if type(saved) == "table" and saved.schema == NAME_CACHE_SCHEMA
        and saved.project == WOW_PROJECT_ID and saved.build == build
        and saved.locale == locale and type(saved.names) == "table" then
        -- Keep only current roster IDs. An addon update can add or remove
        -- candidates without changing the client's localized names.
        namesComplete = true
        for _, candidates in pairs(CB.instanceNPCs) do
            for _, id in ipairs(candidates) do
                local name = saved.names[id]
                if usableName(name) then npcNames[id] = name
                else namesComplete = false end
            end
        end
    end
    -- The outdoor probe writes directly into the account-wide saved table.
    ClassicBestiaryNameCache = {
        schema = NAME_CACHE_SCHEMA, project = WOW_PROJECT_ID, build = build,
        locale = locale, names = npcNames,
    }
end

local function creatureName(npcID)
    local cached = npcNames[npcID]
    if cached then return cached end
    if not (C_TooltipInfo and C_TooltipInfo.GetHyperlink) or (IsInInstance and IsInInstance()) then
        return nil
    end
    local data = C_TooltipInfo.GetHyperlink(string.format("unit:Creature-0-0-0-0-%d-0000000000", npcID))
    if issecretvalue(data) or not data or issecretvalue(data.lines) or not data.lines then return end
    local first = data.lines[1]
    if issecretvalue(first) or not first or issecretvalue(first.leftText) then return end
    if first.leftText == nil and TooltipUtil and TooltipUtil.SurfaceArgs then
        pcall(TooltipUtil.SurfaceArgs, first)
    end
    local name = first.leftText
    if usableName(name) then
        npcNames[npcID] = name
        return name
    end
end

local function warmInstanceNames()
    if namesComplete or not (CB.instanceNPCs and C_TooltipInfo and C_TooltipInfo.GetHyperlink)
        or (IsInInstance and IsInInstance()) then
        return
    end
    local seen, queue = {}, {}
    for _, candidates in pairs(CB.instanceNPCs) do
        for _, npcID in ipairs(candidates) do
            if not npcNames[npcID] and not seen[npcID] then
                seen[npcID] = true
                queue[#queue + 1] = npcID
            end
        end
    end
    if #queue == 0 then return end
    table.sort(queue)
    local index, pass, missing = 1, 1, {}
    local function step()
        if IsInInstance and IsInInstance() then return end
        local stop = math.min(index + 49, #queue)
        for i = index, stop do
            local npcID = queue[i]
            if not creatureName(npcID) then missing[#missing + 1] = npcID end
        end
        index = stop + 1
        if index <= #queue then
            C_Timer.After(0.05, step)
        elseif #missing > 0 and pass < 3 then
            queue, index, pass, missing = missing, 1, pass + 1, {}
            C_Timer.After(2, step)
        elseif #missing == 0 then
            namesComplete = true
        end
    end
    step()
end

local function wrapGate(infix, text)
    return C_StringUtil.WrapString(infix, "|c0000000", "|r" .. text)
end

local function resumeCandidate(npcID, detailed, matchDiagnostic)
    -- Lua 5.1 cannot yield through pcall. The inner coroutine catches the
    -- candidate's row-limit exit while the outer coroutine owns frame pacing.
    local worker = coroutine.create(abilities)
    while true do
        local ok, message = coroutine.resume(worker, npcID, detailed, matchDiagnostic)
        if not ok or coroutine.status(worker) == "dead" then return ok, message end
        coroutine.yield()
    end
end

-- Row limits are local to each candidate; checkpoints span the entire build.
local function collectPass(state, npcID, detailed, matchDiagnostic)
    local pass = { rows = {}, logical = 0, records = {}, detailed = detailed }
    state.pass = pass
    local ok, message
    if state.owner or state.zone then ok, message = resumeCandidate(npcID, detailed, matchDiagnostic)
    else ok, message = pcall(abilities, npcID, detailed, matchDiagnostic) end
    if not ok then
        if message ~= ROW_LIMIT then error(message, 0) end
        pass.detailsLimit = true
        if not state.secret then
            pass.rows[#pass.rows + 1] = { text = L.DETAILS_LIMIT, muted = true }
        end
    end
    return pass
end

local function secretWidthProbe(state, public, pass)
    local probe = widthProbe(state)
    if not probe then return end
    local face, size, flags = probe:GetFont()
    local scale, spacing = probe:GetTextScale(), probe:GetSpacing()
    local font
    if probe.GetFontObject then font = probe:GetFontObject() end
    pass.probe = probe
    if issecretvalue(face) or issecretvalue(size) or issecretvalue(flags)
        or issecretvalue(scale) or issecretvalue(spacing) or issecretvalue(font) then return end
    local cached = public.width
    if cached and cached.face == face and cached.size == size and cached.flags == flags
        and cached.scale == scale and cached.spacing == spacing and cached.font == font then
        pass.overflow, pass.probe = cached.overflow, nil
        return
    end
    pass.layout = { face = face, size = size, flags = flags, scale = scale, spacing = spacing, font = font }
end

local function mergeSecretRows(state, pass, public, name, rows)
    if #rows <= (CB.config.debugDetails and 1 or 0) then return end
    checkpoint()
    if not pass.probed then
        secretWidthProbe(state, public, pass)
        pass.probed = true
    end
    local cmp = C_Intl.CompareStrings(state.secret.name, name, Enum.CollationStrength.Identical)
    local marker = C_StringUtil.WrapString(C_StringUtil.TruncateWhenZero(cmp), "e\204\129", "")
    local matched = C_Intl.IsNormalized(marker, Enum.NormalizationForm.Nfc)
    local gate = C_CurveUtil.EvaluateColorValueFromBoolean(matched, 1, 0)
    local infix = C_StringUtil.TruncateWhenZero(gate)
    if CB.config.debugDetails then
        pass.unmatched = C_CurveUtil.EvaluateColorValueFromBoolean(matched, 0, pass.unmatched)
    end
    local merged = pass.rows
    for index, row in ipairs(rows) do
        checkpoint()
        if pass.probe and not pass.overflow then
            local overflow = rowExceeds(pass.probe, row)
            pass.overflow = overflow
            if overflow == nil then pass.unknownWidth = true end
        end
        local color = row.muted and "|cffa6a6a6" or "|cffe6e6e6"
        local slot = merged[index]
        if not slot then
            slot = { text = "", compact = row.compact }
            merged[index] = slot
        else
            slot.compact = slot.compact and row.compact
        end
        slot.text = slot.text .. wrapGate(infix, color .. row.text .. "|r")
        if row.right then
            slot.right = (slot.right or "") .. wrapGate(infix, color .. row.right .. "|r")
        end
    end
end

local function secretCandidates(ids, instance)
    local candidates, cached, seen = {}, 0, {}
    for _, id in ipairs(ids) do
        checkpoint()
        if npcNames[id] then cached = cached + 1 end
    end
    for _, id in ipairs(ids) do
        checkpoint()
        local name = npcNames[id]
        if name and not seen[name] then
            seen[name] = true
            candidates[#candidates + 1] = { id = id, name = name, diagnostic = CB.config.debugDetails
                and string.format(L.DEBUG_SECRET_MATCH, id, instance, cached, #ids) or nil }
        end
    end
    return candidates, cached
end

local function collectSecretBatches(state, candidates, result, detailed)
    for _, item in ipairs(candidates) do
        checkpoint()
        local batch = collectPass(state, item.id, detailed, item.diagnostic)
        result.batches[#result.batches + 1] = { name = item.name, rows = batch.rows }
        result.detailsLimit = result.detailsLimit or batch.detailsLimit
    end
end

local function secretAbilities(state, prepared)
    local secret = state.secret
    local pass = { rows = {}, unmatched = 1 }
    if not secret.candidates then
        pass.rows[1] = { text = secret.notice, muted = true }
        return pass
    end
    local total = #secret.candidates
    -- The first native hover can beat zoning work. Keep that public batch too;
    -- only the per-hover secret-name gate is ever applied to a cached batch.
    local public = prepared or secret.zone.collapsed
    local ok, message = pcall(function()
        if not public then
            local candidates, cached = secretCandidates(secret.candidates, secret.instance)
            state.namesOnly = true
            public = { batches = {}, cached = cached }
            collectSecretBatches(state, candidates, public, false)
            secret.zone.collapsed = public
        end
        for _, item in ipairs(public.batches) do
            checkpoint()
            mergeSecretRows(state, pass, public, item.name, item.rows)
        end
        if CB.config.debugDetails then
            if public.cached == 0 and not public.detailsLimit then
                pass.rows[1] = { text = string.format(L.DEBUG_SECRET_NO_CANDIDATES, secret.instance, 0, total), muted = true }
            elseif not public.detailsLimit or #pass.rows > 0 then
                checkpoint()
                local miss = "|cffa6a6a6" .. string.format(L.DEBUG_SECRET_UNMATCHED, secret.instance, public.cached, total) .. "|r"
                local infix = C_StringUtil.TruncateWhenZero(pass.unmatched)
                local slot = pass.rows[1]
                if slot then slot.text = slot.text .. wrapGate(infix, miss)
                else pass.rows[1] = { text = wrapGate(infix, miss) } end
            end
        end
    end)
    if ok and pass.layout and (pass.overflow or not pass.unknownWidth) then
        pass.layout.overflow = not not pass.overflow
        public.width = pass.layout
    end
    if not ok and message ~= ROW_LIMIT then error(message, 0) end
    if not ok or public.detailsLimit then
        pass.rows[#pass.rows + 1] = { text = L.DETAILS_LIMIT, muted = true }
    end
    return pass
end

local function dependenciesReady(records)
    -- Queued spells are not terminal just because their request has not started.
    if not records then return false end
    local ready, now = true, GetTime()
    for _, record in pairs(records) do
        settleRecord(record, now)
        if record.deadline or record.namesOnly then ready = false end
    end
    return ready
end

local function measureRows(state)
    local rows = state.rows
    if #rows == 0 then return false end
    local probe = widthProbe(state)
    if not probe then return false end
    for index = 1, #rows do
        if rowExceeds(probe, rows[index]) then return true end
    end
    return false
end

local function buildRows(state)
    local requested = expanded()
    local detailsEnabled = CB.config.expansion ~= "never"
    local draft
    if state.secret then
        local zone = state.secret.zone
        state.instance = zone
        state.canExpand = detailsEnabled and zone ~= nil
        local prepared = requested and zone and zone.prepared
        local result = secretAbilities(state, prepared)
        state.visible = not not prepared
        state.rows, state.overflow = result.rows, result.overflow
        return
    end
    if state.paced and requested and state.prepared then
        state.canExpand, state.visible = true, true
        state.rows = state.prepared.rows
        return
    end
    if detailsEnabled and not state.paced then
        draft = collectPass(state, state.npcID, true)
        state.canExpand = draft.canExpand
        state.dependencies = draft.records
    end
    local ready = requested and state.canExpand and dependenciesReady(draft.records)
    if requested and draft and draft.usedPending and ready then
        -- Data settled while the draft was generated; recollect once for a complete draft.
        draft = collectPass(state, state.npcID, true)
        state.dependencies = draft.records
        ready = dependenciesReady(draft.records)
    end
    if requested and draft and ready then
        state.visible = true
        state.rows = draft.rows
        state.overflow = draft.overflow
        return true
    end
    state.namesOnly = state.paced
    local collapsed = collectPass(state, state.npcID, false)
    if detailsEnabled and not draft then
        state.canExpand = collapsed.canExpand
    end
    state.visible = false
    state.rows = collapsed.rows
    state.overflow = collapsed.overflow
    return true
end

local function stateShown(state)
    local tooltip = state.tooltip
    if tooltip.IsForbidden and tooltip:IsForbidden() then return false end
    return tooltip:IsShown()
end

local function needsRefresh(state)
    if not state.canExpand or (state.tooltip == GameTooltip and not liveEnabled()) then return false end
    if state.instance and state.instance ~= instanceWarm then return false end
    if not expanded() then return state.visible end
    if state.visible then return false end
    if state.instance then return state.instance.prepared ~= nil end
    if state.paced then return state.prepared ~= nil end
    return dependenciesReady(state.dependencies)
end

local function withSpellPins(state, refresh, ...)
    local previous = carry
    carry = state.identity and state or nil
    local ok, message = pcall(refresh, ...)
    carry = previous
    if not ok then geterrorhandler()(message) end
end

local function rebuildLive(state, primary)
    local tooltip = state.tooltip
    if structuredTooltips then
        local info = tooltip.GetPrimaryTooltipInfo and tooltip:GetPrimaryTooltipInfo()
        if issecretvalue(info) or (state.identity and state.identity ~= info) then return end
        if info and state.identity and not issecretvalue(info.getterName) then
            local getter = info.getterName
            if getter == "GetWorldCursor" or (getter == "GetUnit" and state.secret) then
                -- A direct rebuild can blank protected lines. Leave them intact
                -- and request at most one native update for this tooltip build.
                state.scheduled = true
                tooltip:RefreshDataNextUpdate()
                return
            end
        end
    elseif primary ~= state.identity then
        return
    end
    local refresh, unit, hideStatus = liveRefreshCall(tooltip, primary)
    if refresh then withSpellPins(state, refresh, tooltip, unit, hideStatus) end
end

-- One guarded next-turn rebuild per state; visibility, modifier, readiness and
-- state identity are all rechecked when it runs.
local function armRefresh(state)
    if state.refreshArmed then return end
    state.refreshArmed = true
    C_Timer.After(0, function()
        if not state.refreshArmed then return end
        state.refreshArmed = nil
        if states[state.tooltip] ~= state or state.building then return end
        if not stateShown(state) then return end
        if not needsRefresh(state) then return end
        if state.tooltip == GameTooltip then
            local id, primary = displayedNPC(state.tooltip)
            if issecretvalue(primary) or not primary or id ~= state.npcID then return end
            if state.secret and not issecretvalue(primary.guid) then return end
            rebuildLive(state, primary)
        elseif CB.RefreshPreview then
            withSpellPins(state, CB.RefreshPreview)
        end
    end)
end

local function stateChanged(state, modifierEvent)
    if state.building or not state.canExpand or state.refreshArmed or state.scheduled then return end
    if not stateShown(state) then return end
    -- Sample the held keys on the next turn even if the key API still reports
    -- the old state during the event. armRefresh coalesces and checks readiness.
    if modifierEvent or needsRefresh(state) then armRefresh(state) end
end

local function prepareCombatDetails(job)
    local zone = job.zone
    local candidates, cached
    if zone then
        candidates, cached = secretCandidates(zone.candidates, zone.id)
        if not zone.collapsed then
            job.namesOnly = true
            local collapsed = { batches = {}, cached = cached }
            collectSecretBatches(job, candidates, collapsed, false)
            zone.collapsed = zone.collapsed or collapsed
            job.namesOnly, job.steps = nil, 0
            coroutine.yield()
        end
        if CB.config.expansion == "never" then return end
    else
        candidates = { { id = job.npcID } }
    end

    job.discovery, job.spellIDs = {}, {}
    for _, item in ipairs(candidates) do
        checkpoint()
        collectPass(job, item.id, true, item.diagnostic)
    end
    job.discovery = nil

    -- Start each deadline when the initial query actually dispatches or sees cached text.
    job.pass = { records = {} }
    local pending = {}
    for _, id in ipairs(job.spellIDs) do
        checkpoint()
        local record = spellRecord(id)
        if record.deadline then pending[#pending + 1] = record end
    end
    job.spellIDs = nil
    local index = 1
    while #pending > 0 do
        checkpoint()
        local record = pending[index]
        local now = GetTime()
        if record.deadline and (record.resample or now >= record.deadline) then
            settleRecord(record, GetTime())
        end
        if record.deadline then
            index = index + 1
        else
            pending[index] = pending[#pending]
            pending[#pending] = nil
        end
        if index > #pending then
            index = 1
            if #pending > 0 then coroutine.yield() end
        end
    end

    -- All subsequent work is public formatting. The native callback only gates
    -- secret candidates, measures/stylizes and appends the selected batch.
    job.steps, job.preparing, job.pass = 0, true, nil
    coroutine.yield()
    if not zone then return collectPass(job, job.npcID, true) end
    local result = { batches = {}, cached = cached }
    job.partial = result
    collectSecretBatches(job, candidates, result, true)
    return result
end

local function runCombatWarm()
    local owner = warmOwner
    if owner and (states[owner.tooltip] ~= owner or not stateShown(owner)
        or not liveEnabled() or CB.config.expansion == "never") then
        stopCombatWarm()
    end
    local job = warmJob or (instanceWarm and instanceWarm.job)
    if not job then return end
    -- Give the next frame back after an unpreemptible call overruns the slice,
    -- even if the cursor has since moved to a different creature.
    if skipWarmFrame then skipWarmFrame = nil; return end
    local trace, started = combatTrace, GetTimePreciseSec()
    job.frameSpell = nil
    job.sliceEnd = job.steps + WARM_STEPS
    job.sliceDeadline = started + WARM_SECONDS
    local previous = current
    current = job
    local ok, result = coroutine.resume(job.worker, job)
    current = previous
    skipWarmFrame = GetTimePreciseSec() >= job.sliceDeadline or nil
    if trace then addTiming(trace.worker, started) end
    local zone = job.zone
    if (zone and (instanceWarm ~= zone or zone.job ~= job)) or (not zone and warmJob ~= job) then return end
    if ok and coroutine.status(job.worker) ~= "dead" then return end
    if zone then zone.job = nil else warmJob = nil end
    showWarmWork()
    if not ok then
        if result ~= ROW_LIMIT then geterrorhandler()(result); return end
        result = job.partial or { rows = { { text = L.DETAILS_LIMIT, muted = true } }, cached = 0 }
        result.detailsLimit = true
    end
    if zone then
        zone.prepared = result
        local live = states[GameTooltip]
        if live and live.instance == zone then stateChanged(live) end
        return
    end
    owner = job.owner
    if not buildIsCurrent(job) then return end
    owner.prepared = result
    -- The scheduled native callback runs after this worker returns.
    -- Retain only the last completed public batch, not any secret match.
    completedWarm = { key = owner.warmKey, prepared = result, pins = owner.pins }
    stateChanged(owner)
end

local function newWarmJob(pins)
    return { tooltip = GameTooltip, pins = pins, steps = 0, mechanics = {}, children = {},
        ownProfiles = {}, childOwnProfiles = {}, directProfiles = {},
        worker = coroutine.create(prepareCombatDetails) }
end

local function queueInstanceWarm(zone)
    local job = newWarmJob(zone.pins)
    zone.job, job.zone = job, zone
    showWarmWork()
end

local function startCombatWarm(state, previousBuild)
    if warmJob and warmJob.owner == previousBuild then
        warmJob.owner, warmOwner = state, state
        return
    end
    local job = newWarmJob(state.pins)
    job.owner, job.npcID = state, state.npcID
    warmJob, warmOwner = job, state
    showWarmWork()
end

local function setInstanceWarm(id, candidates, reset)
    local previous = instanceWarm
    if previous and previous.id == id and previous.candidates == candidates then
        if not reset then return previous end
    else
        previous = nil
    end
    if candidates then
        local zone = { id = id, candidates = candidates, pins = previous and previous.pins or {} }
        instanceWarm = zone
        queueInstanceWarm(zone)
    else
        instanceWarm = nil
        showWarmWork()
    end
    return instanceWarm
end

syncInstanceWarm = function(reset)
    local id, candidates
    if CB.instanceNPCs and liveEnabled() and IsInInstance and IsInInstance() and GetInstanceInfo then
        local _, _, _, _, _, _, _, instanceID = GetInstanceInfo()
        if not issecretvalue(instanceID) then
            id, candidates = instanceID, CB.instanceNPCs[instanceID]
        end
    end
    setInstanceWarm(id, candidates, reset)
end

local function spellEvent(id, success, loadResult)
    local trace = loadResult and combatTrace
    local zone = instanceWarm
    local zoneRecord = zone and zone.pins[id]
    local warming = current and current.sliceDeadline ~= nil
    if success then spellUpdateSerial = spellUpdateSerial + 1 end
    local seen = {}
    local function handle(record)
        if not record or seen[record] then return end
        seen[record] = true
        if loadResult and record.traceSerial then
            if trace and record.traceSerial == trace.serial then
                addTiming(trace.results, record.traceDispatch)
                if not success then trace.failed = trace.failed + 1 end
            end
            record.traceSerial, record.traceDispatch = nil, nil
        end
        if success and (record.paced or record == zoneRecord or warming) then
            record.resample = spellUpdateSerial
        else
            record.resample = nil
            improve(record, success)
        end
    end
    handle(recent[id])
    local cached = completedWarm and completedWarm.pins[id]
    if cached then
        handle(cached)
        completedWarm = nil
    end
    if zoneRecord then
        handle(zoneRecord)
        if success and not zone.job and (zone.prepared or zone.collapsed) then
            -- Only the public cached name could be stale in the collapsed rows.
            if not zoneRecord.info or not zoneRecord.info.name then zone.collapsed = nil end
            queueInstanceWarm(zone)
        end
    end
    if carry then handle(carry.pins[id]) end
    for _, state in pairs(states) do handle(state.pins[id]) end
    for _, state in pairs(states) do
        if not state.visible and state.dependencies and state.dependencies[id] then
            if not warming then
                stateChanged(state)
            elseif not state.spellCheckArmed then
                -- A load event can arrive inside a native call. Do not
                -- resample another tooltip (or yield) through that callback.
                state.spellCheckArmed = true
                C_Timer.After(0, function()
                    state.spellCheckArmed = nil
                    if states[state.tooltip] == state then stateChanged(state) end
                end)
            end
        end
    end
end

local function armDeadline(state)
    local records = state.dependencies
    if not records then return end
    local deadline
    for _, record in pairs(records) do
        if record.deadline and (not deadline or record.deadline > deadline) then deadline = record.deadline end
    end
    if not deadline then return end
    C_Timer.After(math.max(0, deadline - GetTime()), function()
        if states[state.tooltip] ~= state or (state.tooltip == GameTooltip and not liveEnabled()) then return end
        dependenciesReady(records)
        stateChanged(state)
    end)
end

local function drawAbilities(tooltip, npcID, secretInfo, identity, guid)
    if tooltip.IsForbidden and tooltip:IsForbidden() then return end
    local trace = tooltip == GameTooltip and combatTrace
    local started = trace and GetTimePreciseSec()
    clear(tooltip)
    local count = tooltip:NumLines()
    local body = count > 1 and tooltip:GetLeftLine(2) or GameTooltipText
    if not body then body = GameTooltipText end
    local live = tooltip == GameTooltip
    local zone = secretInfo and secretInfo.zone
    local key = npcID
    local previousBuild = live and not secretInfo and warmOwner
    -- SetWorldCursor creates a new info object even for the same hover.
    if previousBuild and (previousBuild.warmKey ~= key
        or not ((guid and previousBuild.guid == guid) or (identity and previousBuild.identity == identity))) then
        previousBuild = nil
    end
    local cached = live and not secretInfo and completedWarm and completedWarm.key == key and completedWarm
    local paced = live and (secretInfo ~= nil or not not (previousBuild or cached) or not expanded()
        or (InCombatLockdown and InCombatLockdown()))
    local state = {
        tooltip = tooltip, npcID = npcID, secret = secretInfo, identity = identity, guid = guid,
        body = body, lines = {}, pins = zone and zone.pins or previousBuild and previousBuild.pins or cached and cached.pins or {}, steps = 0,
        paced = paced, prepared = previousBuild and previousBuild.prepared or cached and cached.prepared or nil,
        warmKey = key,
        -- Reused by both the draft and the collapsed collection in this build.
        mechanics = {}, children = {}, ownProfiles = {}, childOwnProfiles = {}, directProfiles = {},
        building = true, canExpand = false, visible = false, overflow = false,
    }
    states[tooltip] = state
    local previous = current
    current = state
    local ok, message = pcall(buildRows, state)
    current = previous
    state.pass = nil
    state.mechanics, state.children = nil, nil
    state.ownProfiles, state.childOwnProfiles, state.directProfiles = nil, nil, nil
    if not ok then
        if states[tooltip] == state then states[tooltip] = nil end
        geterrorhandler()(message)
        return
    end
    if states[tooltip] ~= state then return end
    if tooltip.IsForbidden and tooltip:IsForbidden() then
        states[tooltip] = nil
        return
    end
    if not state.secret then state.overflow = measureRows(state) end
    applyLiveWidth(state)
    appendRows(state)
    if trace then addTiming(trace.builds, started) end
    state.rows, state.body = nil, nil
    state.secret = state.secret ~= nil
    state.building = false
    if states[tooltip] ~= state then return end
    if state.paced and state.canExpand and state.warmKey then
        if state.prepared then
            warmOwner, warmJob = state, nil
            showWarmWork()
        else startCombatWarm(state, previousBuild) end
    elseif tooltip == GameTooltip then
        stopCombatWarm()
    end
    if not state.visible and needsRefresh(state) then armRefresh(state)
    else armDeadline(state) end
end

local function renderSecretUnit(tooltip, data, info)
    if tooltip.IsForbidden and tooltip:IsForbidden() then return end
    local available = C_Intl and C_Intl.CompareStrings and C_Intl.IsNormalized
        and C_StringUtil and C_StringUtil.TruncateWhenZero and C_StringUtil.WrapString
        and C_CurveUtil and C_CurveUtil.EvaluateColorValueFromBoolean
        and Enum.CollationStrength and Enum.NormalizationForm and GetInstanceInfo
    if not available then
        if not CB.config.debugDetails then return end
        drawAbilities(tooltip, nil, { notice = L.DEBUG_SECRET_UNAVAILABLE }, info)
        return
    end
    local _, _, _, _, _, _, _, instanceID = GetInstanceInfo()
    local candidates = not issecretvalue(instanceID) and CB.instanceNPCs and CB.instanceNPCs[instanceID]
    local secretName = data.lines and data.lines[1] and data.lines[1].leftText
    if not candidates or (not issecretvalue(secretName) and not secretName) then
        if not CB.config.debugDetails then return end
        local mapText = not issecretvalue(instanceID) and tostring(instanceID) or "?"
        drawAbilities(tooltip, nil,
            { notice = string.format(L.DEBUG_SECRET_NO_CANDIDATES, mapText, 0, 0) }, info)
        return
    end
    local unit = info and not issecretvalue(info.getterName) and info.getterName == "GetUnit"
        and info.getterArgs and info.getterArgs[1]
    if issecretvalue(unit) or type(unit) ~= "string" or not (UnitExists and UnitExists(unit)) then
        unit = UnitExists and UnitExists("mouseover") and "mouseover" or nil
    end
    if unit then
        local controlled = UnitPlayerControlled(unit)
        if issecretvalue(controlled) or controlled then return end
    end
    if CB.config.ignoreFriendly then
        if not unit then return end
        local friendly = UnitIsFriend("player", unit)
        if issecretvalue(friendly) or friendly then return end
    end
    local zone = setInstanceWarm(instanceID, candidates)
    drawAbilities(tooltip, nil,
        { name = secretName, instance = instanceID, candidates = candidates, zone = zone }, info)
end

local function render(tooltip, data)
    if tooltip ~= GameTooltip or not liveEnabled() or states[tooltip] then return end
    if tooltip.IsForbidden and tooltip:IsForbidden() then return end
    if structuredTooltips and issecretvalue(data) then return end
    local npcID, primary = displayedNPC(tooltip)
    local info = structuredTooltips and tooltip.GetPrimaryTooltipInfo and tooltip:GetPrimaryTooltipInfo()
    if issecretvalue(info) then info = nil end
    if not npcID then
        if structuredTooltips and primary and data == primary and issecretvalue(data.guid) then
            renderSecretUnit(tooltip, data, info)
        end
        return
    end
    local unit, identity
    if structuredTooltips then
        if primary ~= data then return end
        unit = UnitTokenFromGUID(data.guid)
        identity = info
    else
        unit = primary
        identity = unit
    end
    if issecretvalue(unit) then return end
    if unit then
        local restricted = C_Secrets.ShouldUnitIdentityBeSecret(unit)
        if issecretvalue(restricted) or restricted then return end
        local controlled = UnitPlayerControlled(unit)
        if issecretvalue(controlled) or controlled then return end
    end
    if CB.config.ignoreFriendly then
        if not unit then return end -- Can't establish friendliness for this identity.
        local friendly = UnitIsFriend("player", unit)
        if issecretvalue(friendly) or friendly then return end
    end
    drawAbilities(tooltip, npcID, nil, identity, structuredTooltips and data.guid or nil)
end

function CB.RenderPreview(tooltip, sample)
    if tooltip.IsForbidden and tooltip:IsForbidden() then return end
    clear(tooltip)
    tooltip:ClearLines()
    local color = FACTION_BAR_COLORS[sample.friendly and 5 or 2]
    tooltip:SetText(sample.name, color.r, color.g, color.b)
    -- The native level template takes a number; an unknown boss level must not
    -- pass "??" through its numeric conversion (which the client displays as 0).
    local level = sample.level < 0 and LEVEL .. " ??" or string.format(UNIT_LEVEL_TEMPLATE, sample.level)
    tooltip:AddLine(level, 0.7, 0.7, 0.7, true)
    if CB.config.enabled and not (CB.config.ignoreFriendly and sample.friendly) then
        drawAbilities(tooltip, sample.id, nil, sample.id)
    end
    tooltip:Show()
end

local function watch(tooltip)
    local function cleared()
        clear(tooltip)
        if tooltip == GameTooltip then unitHideStatus = nil end
    end
    tooltip:HookScript("OnTooltipCleared", cleared)
    tooltip:HookScript("OnHide", function()
        cleared()
        if tooltip == GameTooltip then stopCombatWarm() end
    end)
end

function CB.InitializePreview(tooltip)
    watch(tooltip)
end

local function installUnitHook(callback)
    if structuredTooltips then
        TooltipDataProcessor.AddTooltipPostCall(Enum.TooltipDataType.Unit, callback)
    else
        GameTooltip:HookScript("OnTooltipSetUnit", callback)
    end
end

-- Questie registers its own unit hook during asynchronous initialization. If it
-- is not ready yet, forward until its public ready callback lets Bestiary append
-- after Questie's rows, then disable the early forwarder.
local function registerUnitHook()
    local questie = Questie and Questie.API
    local waitForQuestie = questie and type(questie.RegisterOnReady) == "function" and not questie.isReady
    if not waitForQuestie then
        installUnitHook(render)
        return
    end
    local forwarded = true
    installUnitHook(function(tooltip, data)
        if forwarded then render(tooltip, data) end
    end)
    questie.RegisterOnReady(function()
        if not forwarded then return end
        forwarded = false
        installUnitHook(render)
    end)
end

function CB.InitializeTooltip()
    warmFrame = CreateFrame("Frame")
    warmFrame:Hide()
    warmFrame:SetScript("OnUpdate", runCombatWarm)
    watch(GameTooltip)
    registerUnitHook()
    if not structuredTooltips then
        hooksecurefunc(GameTooltip, "SetUnit", function(tooltip, _, hideStatus)
            unitHideStatus = hideStatus
        end)
    end
    local frame = CreateFrame("Frame")
    traceFrame = frame
    frame:RegisterEvent("PLAYER_REGEN_DISABLED")
    frame:RegisterEvent("PLAYER_REGEN_ENABLED")
    frame:RegisterEvent("MODIFIER_STATE_CHANGED")
    frame:RegisterEvent("SPELL_TEXT_UPDATE")
    frame:RegisterEvent("SPELL_DATA_LOAD_RESULT")
    frame:RegisterEvent("PLAYER_ENTERING_WORLD")
    frame:SetScript("OnEvent", function(_, event, first, second)
        if event == "PLAYER_REGEN_DISABLED" then
            startCombatTrace()
        elseif event == "PLAYER_REGEN_ENABLED" then
            reportCombatTrace()
        elseif event == "UPDATE_MOUSEOVER_UNIT" then
            if combatTrace then combatTrace.mouseovers = combatTrace.mouseovers + 1 end
        elseif event == "MODIFIER_STATE_CHANGED" then
            for _, state in pairs(states) do stateChanged(state, true) end
        elseif event == "PLAYER_ENTERING_WORLD" then
            stopCombatWarm()
            completedWarm = nil
            syncInstanceWarm()
            warmInstanceNames()
        elseif event == "SPELL_TEXT_UPDATE" then
            if not issecretvalue(first) and type(first) == "number" then
                spellEvent(first, true)
            end
        elseif event == "SPELL_DATA_LOAD_RESULT" then
            if not issecretvalue(first) and type(first) == "number"
                and not issecretvalue(second) and type(second) == "boolean" then
                spellEvent(first, second, true)
            end
        end
    end)
    -- SavedVariables are available at ADDON_LOADED. Wait for
    -- PLAYER_ENTERING_WORLD before deciding whether outdoor probes are safe.
    restoreInstanceNames()
    syncInstanceWarm()
end
