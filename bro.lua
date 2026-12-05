--== Driving Suite (Matcha) - VFly + QuestESP + Auto-TP + Native UI ==--
local ENV = (type(getgenv) == "function" and getgenv()) or _G

if ENV.SuiteStop then pcall(ENV.SuiteStop) end
if _G.SuiteStop and _G.SuiteStop ~= ENV.SuiteStop then pcall(_G.SuiteStop) end

local Players = game:GetService("Players")
local RunService = game:GetService("RunService")
local Workspace = game:GetService("Workspace")

local V3, CF = Vector3.new, CFrame.new
local SEAT_RANGE = 9
local UNCONFIRMED_SEAT_RANGE = 4.5
local TAB_NAME = "DrivingSuite"
local MOVE_INTERVAL = 0.033 -- throttle movement writes to <= ~30 Hz

-- Monotonic run sequence guarantees unique widget/section IDs even within the same second
local runSeq = (type(ENV.__DrivingSuiteRunSeq) == "number" and ENV.__DrivingSuiteRunSeq or 0) + 1
ENV.__DrivingSuiteRunSeq = runSeq
local TAG = tostring(os.time()) .. "_" .. tostring(math.floor(tick() * 1000)) .. "_" .. tostring(runSeq)

-- Shared state in ENV (getgenv() with _G fallback for Matcha)
local Suite = {
    runId = runSeq,
    alive = true,
    stopped = false,
    hb = nil,
    rs = nil,
    connections = {},
    drawings = {},
    tabRegistered = false,
    owner = "none",      -- "none" | "fly" | "tp_glide" | "tp_instant"
    ownerOpId = 0,
    noclipEnabled = false,
    noclipPartsByAddr = {},
    blocks = {},
    ui = {},
}
ENV.DrivingSuite = Suite

-- UI programmatic sync guard (defensive against unverified callback behavior)
local syncing = false
local function safeSetUIValue(id, val)
    if not Suite.alive or not id or not UI or type(UI.SetValue) ~= "function" then
        return false
    end
    syncing = true
    local ok = pcall(UI.SetValue, id, val)
    syncing = false
    return ok
end

-- Shared Car Noclip helper (keyed by .Address per §37.1)
local function restoreCarNoclip()
    for addr, obj in pairs(Suite.noclipPartsByAddr) do
        if obj and obj.Parent then
            pcall(function() obj.CanCollide = true end)
        end
        Suite.noclipPartsByAddr[addr] = nil
    end
end

local function applyCarNoclip(car)
    restoreCarNoclip()
    if not Suite.noclipEnabled or not car or not car.model or not car.model.Parent then
        return
    end
    for _, obj in ipairs(car.model:GetDescendants()) do
        if obj:IsA("BasePart") then
            local ok, orig = pcall(function() return obj.CanCollide end)
            if ok and orig == true then
                local addr = obj.Address
                if addr then
                    Suite.noclipPartsByAddr[addr] = obj
                end
                pcall(function() obj.CanCollide = false end)
            end
        end
    end
end

-- Early cleanup registration so partial initialization never leaks resources
local function registerConnection(conn)
    if conn then
        Suite.connections[#Suite.connections + 1] = conn
    end
    return conn
end

local function registerDrawing(d)
    if d then
        Suite.drawings[#Suite.drawings + 1] = d
    end
    return d
end

local function suiteStop()
    if Suite.stopped then return end
    Suite.stopped = true
    Suite.alive = false
    Suite.owner = "none"
    Suite.ownerOpId = Suite.ownerOpId + 1

    for i = 1, #Suite.connections do
        pcall(function() Suite.connections[i]:Disconnect() end)
    end
    Suite.connections = {}
    Suite.hb = nil
    Suite.rs = nil

    if Suite.blocks.fly and Suite.blocks.fly.stop then pcall(Suite.blocks.fly.stop) end
    if Suite.blocks.tp and Suite.blocks.tp.stop then pcall(Suite.blocks.tp.stop) end
    if Suite.blocks.esp and Suite.blocks.esp.stop then pcall(Suite.blocks.esp.stop) end

    restoreCarNoclip()

    for i = 1, #Suite.drawings do
        pcall(function() Suite.drawings[i]:Remove() end)
    end
    Suite.drawings = {}

    if Suite.tabRegistered and UI and type(UI.RemoveTab) == "function" then
        pcall(UI.RemoveTab, TAB_NAME)
        Suite.tabRegistered = false
    end

    if ENV.DrivingSuite == Suite then
        ENV.DrivingSuite = nil
    end
end

ENV.SuiteStop = suiteStop
_G.SuiteStop = suiteStop

-- Shared helpers (deduplicated)
local function say(msg)
    pcall(notify, msg, "Suite", 3)
end

local function key(vk)
    local ok, v = pcall(iskeypressed, vk)
    return ok and v == true
end

local function getChar()
    local lp = Players.LocalPlayer
    local ch = lp and lp.Character
    if not ch then return nil, nil, nil end
    return ch, ch:FindFirstChild("HumanoidRootPart"), ch:FindFirstChildOfClass("Humanoid")
end

-- Validates driver occupancy where exposed; falls back strictly to player's own named car
local function makeCarHandle(model, seat, chassis, occupancyConfirmed)
    return {
        model = model,
        seat = seat,
        chassis = chassis,
        modelAddr = model.Address,
        seatAddr = seat.Address,
        chassisAddr = chassis.Address,
        occupancyConfirmed = occupancyConfirmed == true,
    }
end

local function checkSeatOccupancy(seat, hum)
    if not seat or not hum then return "unknown" end
    local okSeatPart, seatPart = pcall(function() return hum.SeatPart end)
    if okSeatPart and seatPart ~= nil then
        if seatPart == seat or (seatPart.Address and seatPart.Address == seat.Address) then
            return "driver"
        end
        return "other_seat"
    end
    local okOcc, occ = pcall(function() return seat.Occupant end)
    if okOcc and occ ~= nil then
        if occ == hum or (occ.Address and occ.Address == hum.Address) then
            return "driver"
        end
        return "occupied_by_other"
    end
    return "unknown"
end

local function findCar()
    local _, hrp, hum = getChar()
    if not hrp then return nil end
    local lp = Players.LocalPlayer
    if not lp then return nil end

    -- 1. Direct check via Humanoid.SeatPart if readable
    if hum then
        local okSp, sp = pcall(function() return hum.SeatPart end)
        if okSp and sp and sp.ClassName == "VehicleSeat" and sp.Name == "DriverSeat" then
            local m = sp.Parent
            local chassis = m and m:FindFirstChild("Chassis")
            if m and chassis then
                return makeCarHandle(m, sp, chassis, true)
            end
        end
    end

    -- 2. Scan for confirmed driver occupancy first; otherwise allow only player's own named car
    local named = Workspace:FindFirstChild(lp.Name .. "Car")
    local list = Workspace:GetChildren()
    local best, bestD = nil, SEAT_RANGE
    local namedFallback, namedFallbackD = nil, UNCONFIRMED_SEAT_RANGE

    for i = 1, #list do
        local m = list[i]
        if m == named or m.ClassName == "Model" then
            local seat = m:FindFirstChild("DriverSeat")
            local chassis = m:FindFirstChild("Chassis")
            if seat and chassis and seat.ClassName == "VehicleSeat" then
                local occState = checkSeatOccupancy(seat, hum)
                local d = (seat.Position - hrp.Position).Magnitude
                if occState == "driver" and d < bestD then
                    best = makeCarHandle(m, seat, chassis, true)
                    bestD = d
                elseif occState == "unknown" and m == named and d < namedFallbackD then
                    namedFallback = makeCarHandle(m, seat, chassis, false)
                    namedFallbackD = d
                end
            end
        end
    end

    return best or namedFallback
end

local function isCarStillValid(car, maxRange)
    if not car or not car.model or not car.seat or not car.chassis then return false end
    if not car.model.Parent or not car.seat.Parent or not car.chassis.Parent then return false end
    if car.chassisAddr and car.chassis.Address ~= car.chassisAddr then return false end

    local _, hrp, hum = getChar()
    if not hrp then return false end

    local occState = checkSeatOccupancy(car.seat, hum)
    if occState == "driver" then
        return true
    elseif occState == "other_seat" or occState == "occupied_by_other" then
        return false
    end

    local limit = car.occupancyConfirmed and (maxRange or (SEAT_RANGE + 4)) or (UNCONFIRMED_SEAT_RANGE + 2)
    local okPos, seatPos = pcall(function() return car.seat.Position end)
    local okHrp, hrpPos = pcall(function() return hrp.Position end)
    if not okPos or not okHrp or typeof(seatPos) ~= "Vector3" or typeof(hrpPos) ~= "Vector3" then
        return false
    end
    return (seatPos - hrpPos).Magnitude <= limit
end

--============================================================================--
-- Shared Target Cache (Heartbeat-only discovery; keyed by .Address)
--============================================================================--
local targetCache = {
    valid = false,
    pos = nil,
    label = "Job Target",
    stamp = 0,
    paperChildCount = -1,
    lastError = nil,
}

local subCache = {
    paperAddr = nil,
    labelsByAddr = {},
    subText = nil,
}

local function invalidateTargetCache(err)
    targetCache.valid = false
    targetCache.pos = nil
    targetCache.label = "Job Target"
    targetCache.stamp = 0
    targetCache.paperChildCount = -1
    targetCache.lastError = err
    subCache.paperAddr = nil
    subCache.labelsByAddr = {}
    subCache.subText = nil
end

local function getPaper()
    local lp = Players.LocalPlayer
    local pg = lp and lp:FindFirstChild("PlayerGui")
    local lic = pg and pg:FindFirstChild("LicenseUI")
    local sheet = lic and lic:FindFirstChild("TestSheet")
    return sheet and sheet:FindFirstChild("Paper") or nil
end

local function rescanPaperSubs(paper)
    subCache.labelsByAddr = {}
    subCache.paperAddr = paper and paper.Address or nil
    if not paper then
        subCache.subText = nil
        return nil
    end

    local best = nil
    for _, d in ipairs(paper:GetDescendants()) do
        if d.Name == "Sub" and (d:IsA("TextLabel") or d:IsA("TextButton")) then
            local addr = d.Address
            if addr then
                subCache.labelsByAddr[addr] = d
            end
            local raw = d.Text
            if type(raw) == "string" and #raw > 5 and not string.find(raw, "^%d+%s*/%s*%d+$") then
                best = raw
            end
        end
    end
    subCache.subText = best
    return best
end

local function readCachedSubText()
    local best = nil
    for addr, d in pairs(subCache.labelsByAddr) do
        if d and d.Parent then
            local raw = d.Text
            if type(raw) == "string" and #raw > 5 and not string.find(raw, "^%d+%s*/%s*%d+$") then
                best = raw
            end
        else
            subCache.labelsByAddr[addr] = nil
        end
    end
    subCache.subText = best
    return best
end

local function refreshTargetCacheInner(now)
    local paper = getPaper()
    local curCount = paper and #paper:GetChildren() or -1
    local curAddr = paper and paper.Address or nil
    local needPaperScan = (curCount ~= targetCache.paperChildCount)
        or (curAddr ~= subCache.paperAddr)
        or ((now - targetCache.stamp) >= 2)

    local sub
    if needPaperScan then
        sub = rescanPaperSubs(paper)
        targetCache.paperChildCount = curCount
        targetCache.stamp = now
    else
        sub = readCachedSubText()
    end

    -- 1. BayGlow (direct Workspace child; small child list)
    local bay = Workspace:FindFirstChild("BayGlow")
    if bay then
        local sx, sy, sz, n = 0, 0, 0, 0
        for _, c in ipairs(bay:GetChildren()) do
            if c:IsA("BasePart") and c.Name == "Edge" then
                local p = c.Position
                sx, sy, sz = sx + p.X, sy + p.Y, sz + p.Z
                n = n + 1
            end
        end
        if n > 0 then
            targetCache.pos = V3(sx / n, sy / n, sz / n)
            targetCache.label = sub or "Job Target"
            targetCache.valid = true
            targetCache.lastError = nil
            return
        end
        local p = bay:FindFirstChildWhichIsA("BasePart", true)
        if p then
            targetCache.pos = p.Position
            targetCache.label = sub or "Job Target"
            targetCache.valid = true
            targetCache.lastError = nil
            return
        end
    end

    -- 2. RaceStart fallback from matched Sub text
    if sub then
        local low = string.lower(sub)
        if string.find(low, "grid", 1, true) then
            local rs = Workspace:FindFirstChild("RaceStart")
            if rs then
                for _, c in ipairs(rs:GetChildren()) do
                    if string.find(low, string.lower(c.Name), 1, true) then
                        local p = c:FindFirstChildWhichIsA("BasePart", true)
                        if p then
                            targetCache.pos = p.Position
                            targetCache.label = sub
                            targetCache.valid = true
                            targetCache.lastError = nil
                            return
                        end
                    end
                end
            end
        end
    end

    targetCache.valid = true
    targetCache.pos = nil
    targetCache.label = "Job Target"
    targetCache.lastError = nil
end

local function refreshTargetCache(now)
    local ok, err = pcall(refreshTargetCacheInner, now)
    if not ok then
        invalidateTargetCache(err)
        return false
    end
    return true
end

local function resolveJobTarget(yOffset)
    if not targetCache.valid or not targetCache.pos then
        return nil, "Job Target"
    end
    return targetCache.pos + V3(0, yOffset, 0), targetCache.label
end

--============================================================================--
-- BLOCK 1: VFly (Car Flight) | Stop: ENV.VFlyStop() / _G.VFlyStop()
--============================================================================--
do
    local cfg = {
        hotkey = 0x47, -- G
        speed = 200,
        boostMul = 1.6,
        climb = 60,
        seatRange = SEAT_RANGE,
    }

    local st = {
        active = true,
        on = false,
        car = nil,
        lastKey = false,
        nextCheck = 0,
        opSeq = 0,
        opId = 0,
        validationState = "idle", -- "idle" | "pending" | "verified" | "inconclusive"
    }

    local function stopFly(msg, allowResumeTP)
        local wasOn = st.on
        local car = st.car
        st.opSeq = st.opSeq + 1
        st.opId = st.opSeq

        if car and car.chassis and car.chassis.Parent then
            pcall(function() car.chassis.AssemblyLinearVelocity = V3(0, 0, 0) end)
        end
        restoreCarNoclip()
        st.on, st.car = false, nil
        st.validationState = "idle"
        if Suite.owner == "fly" then
            Suite.owner = "none"
            Suite.ownerOpId = 0
        end
        safeSetUIValue(Suite.ui.flyToggleId, false)
        if msg then say(msg) end

        -- Arbitration: resume auto-TP when fly turns off if TP is still armed
        if wasOn and allowResumeTP and Suite.alive and Suite.blocks.tp and Suite.blocks.tp.resumeIfArmed then
            Suite.blocks.tp.resumeIfArmed()
        end
    end

    local function startFly(car)
        if not Suite.alive or not st.active or not car then return false end
        -- Arbitration: toggling fly on stops auto-TP movement
        if Suite.blocks.tp and Suite.blocks.tp.pauseMove then
            Suite.blocks.tp.pauseMove()
        end
        st.opSeq = st.opSeq + 1
        st.opId = st.opSeq
        st.car, st.on = car, true
        st.validationState = "idle"
        Suite.owner = "fly"
        Suite.ownerOpId = st.opId
        applyCarNoclip(car)
        safeSetUIValue(Suite.ui.flyToggleId, true)
        say("Flying " .. car.model.Name .. (car.occupancyConfirmed and "" or " (driver seat unconfirmed)"))
        return true
    end

    local function validateFirstWrite(ch, beforeVel, expectedVel, myRun, myOp)
        st.validationState = "pending"
        task.spawn(function()
            task.wait(0.08)
            if not Suite.alive or Suite.runId ~= myRun or not st.active or not st.on or st.opId ~= myOp then
                return
            end
            if not st.car or st.car.chassis ~= ch or not ch.Parent then
                return
            end
            local ok, actual = pcall(function() return ch.AssemblyLinearVelocity end)
            if not ok or typeof(actual) ~= "Vector3" then
                st.validationState = "inconclusive"
                say("VFly velocity check inconclusive (read unavailable)")
                return
            end

            local expMag = expectedVel.Magnitude
            if expMag < 1e-4 then
                st.validationState = "inconclusive"
                return
            end
            local expDir = expectedVel / expMag
            local delta = typeof(beforeVel) == "Vector3" and (actual - beforeVel) or actual
            local alignDelta = delta:Dot(expDir)
            local alignActual = actual:Dot(expDir)
            local relErr = (actual - expectedVel).Magnitude / expMag

            if alignActual > 2 and (relErr < 0.75 or alignDelta > 2) then
                st.validationState = "verified"
            elseif delta.Magnitude < 0.5 and alignActual < 1 then
                st.validationState = "idle"
                stopFly("VFly write not verified - disabled", false)
            else
                st.validationState = "inconclusive"
                say("VFly velocity write inconclusive (local)")
            end
        end)
    end

    local function step()
        if Suite.owner ~= "fly" or Suite.ownerOpId ~= st.opId then return end
        local ch = st.car.chassis
        local cam = Workspace.CurrentCamera
        if not cam then return end

        local cf = cam.CFrame
        local look = cf.LookVector
        local right = cf.RightVector

        -- Held-key reads kept independent of isrbxactive() gate
        local fwd = (key(0x57) and 1 or 0) - (key(0x53) and 1 or 0)
        local side = (key(0x44) and 1 or 0) - (key(0x41) and 1 or 0)
        local up = (key(0x20) and 1 or 0) - ((key(0xA2) or key(0x11)) and 1 or 0)
        local spd = cfg.speed * ((key(0xA0) or key(0x10)) and cfg.boostMul or 1)

        local dir = look * fwd + right * side
        if dir.Magnitude > 1e-6 then dir = dir.Unit end

        local targetVel = dir * spd + V3(0, up * cfg.climb, 0)
        local needValidate = (st.validationState == "idle") and (targetVel.Magnitude > 5)
        local beforeVel = nil
        if needValidate then
            local okB, bv = pcall(function() return ch.AssemblyLinearVelocity end)
            if okB and typeof(bv) == "Vector3" then beforeVel = bv end
        end

        ch.AssemblyLinearVelocity = targetVel

        if needValidate then
            validateFirstWrite(ch, beforeVel, targetVel, Suite.runId, st.opId)
        end
    end

    local api = {
        cfg = cfg,
        state = st,
        isFlying = function() return Suite.alive and st.active and st.on end,
        stopFly = function(msg) stopFly(msg, false) end,
        resetLatch = function() st.lastKey = false end,
        setFromUI = function(wantOn)
            if syncing or not Suite.alive or not st.active then return end
            if wantOn and not st.on then
                local car = findCar()
                if car then
                    startFly(car)
                else
                    say("Get in your car first")
                    safeSetUIValue(Suite.ui.flyToggleId, false)
                end
            elseif not wantOn and st.on then
                stopFly("VFly off", true)
            end
        end,
        hbTick = function(now, focused)
            if not Suite.alive or not st.active then return end
            if focused then
                local pressed = key(cfg.hotkey)
                if pressed and not st.lastKey then
                    if st.on then
                        stopFly("VFly off", true)
                    else
                        local car = findCar()
                        if car then startFly(car) else say("Get in your car first") end
                    end
                end
                st.lastKey = pressed
            end
            if not st.on then return end

            if now >= st.nextCheck then
                st.nextCheck = now + 0.5
                if not isCarStillValid(st.car, cfg.seatRange + 4) then
                    stopFly("Left the car - VFly off", true)
                end
            end
        end,
        moveTick = function()
            if not Suite.alive or not st.active or not st.on then return end
            if Suite.owner ~= "fly" or Suite.ownerOpId ~= st.opId then return end
            local ok, err = pcall(step)
            if not ok then stopFly("VFly error: " .. tostring(err), false) end
        end,
        stop = function()
            st.active = false
            stopFly(nil, false)
        end,
    }

    Suite.blocks.fly = api
    ENV.VFlyStart = function()
        if not Suite.alive then
            say("Suite is unloaded; re-execute script to restart")
            return
        end
        st.active = true
        local c = findCar()
        if c then startFly(c) else say("Get in your car first") end
    end
    ENV.VFlyStop = api.stop
    _G.VFlyStart = ENV.VFlyStart
    _G.VFlyStop = ENV.VFlyStop
end

--============================================================================--
-- BLOCK 2: Quest ESP (Target Beacon) | Stop: ENV.QuestESPStop() / _G.QuestESPStop()
--============================================================================--
do
    local st = {
        active = true,
        enabled = true,
        shown = false,
        targetPos = nil,
        targetName = "Job Target",
        lastDrawnText = nil,
        nextScan = 0,
    }

    local dot = registerDrawing(Drawing.new("Circle"))
    pcall(function()
        dot.Radius = 8
        dot.Filled = true
        dot.Color = Color3.fromRGB(110, 255, 130)
        dot.Transparency = 1
        dot.ZIndex = 10
        dot.Visible = false
    end)

    local ring = registerDrawing(Drawing.new("Circle"))
    pcall(function()
        ring.Radius = 15
        ring.Filled = false
        ring.Thickness = 2
        ring.Color = Color3.fromRGB(40, 220, 90)
        ring.Transparency = 1
        ring.ZIndex = 9
        ring.Visible = false
    end)

    local txt = registerDrawing(Drawing.new("Text"))
    pcall(function()
        txt.Size = 16
        txt.Color = Color3.fromRGB(180, 255, 190)
        txt.Center = true
        txt.Outline = true
        txt.Transparency = 1
        txt.ZIndex = 11
        txt.Visible = false
    end)

    -- Write-only visibility tracking (never reads Drawing.Visible)
    local function hideAll(force)
        if not force and not st.shown then return end
        pcall(function() dot.Visible = false end)
        pcall(function() ring.Visible = false end)
        pcall(function() txt.Visible = false end)
        st.shown = false
    end

    local api = {
        state = st,
        setEnabled = function(v)
            if syncing or not Suite.alive or not st.active then return end
            st.enabled = v == true
            if not st.enabled then hideAll(true) end
        end,
        hbTick = function(now)
            if not Suite.alive or not st.active or not st.enabled then return end
            if now >= st.nextScan then
                st.nextScan = now + 0.3
                if not refreshTargetCache(now) then
                    st.targetPos = nil
                    return
                end
                local p, lbl = resolveJobTarget(12)
                if p then
                    if not st.targetPos or (p - st.targetPos).Magnitude > 10 then
                        say(lbl)
                    end
                    st.targetPos, st.targetName = p, lbl
                else
                    st.targetPos = nil
                end
            end
        end,
        renderTick = function()
            if not Suite.alive or not st.active or not st.enabled or not st.targetPos then
                hideAll(false)
                return
            end

            local okProj, pos, onScreen = pcall(WorldToScreen, st.targetPos)
            if okProj and onScreen and pos then
                local _, hrp = getChar()
                local dist = hrp and math.floor((st.targetPos - hrp.Position).Magnitude) or 0
                local labelText = string.format("%s (%d studs)", st.targetName, dist)
                local okDraw = pcall(function()
                    local v2 = Vector2.new(pos.X, pos.Y)
                    dot.Position = v2
                    ring.Position = v2
                    txt.Position = Vector2.new(pos.X, pos.Y - 26)
                    if labelText ~= st.lastDrawnText then
                        txt.Text = labelText
                        st.lastDrawnText = labelText
                    end
                    dot.Visible = true
                    ring.Visible = true
                    txt.Visible = true
                end)
                if okDraw then
                    st.shown = true
                else
                    hideAll(true)
                end
            else
                hideAll(false)
            end
        end,
        stop = function()
            st.active = false
            st.targetPos = nil
            st.lastDrawnText = nil
            hideAll(true)
            pcall(function() dot:Remove() end)
            pcall(function() ring:Remove() end)
            pcall(function() txt:Remove() end)
        end,
    }

    Suite.blocks.esp = api
    ENV.QuestESPStop = api.stop
    _G.QuestESPStop = ENV.QuestESPStop
end

--============================================================================--
-- BLOCK 3: Auto Job TP (Glide + Instant TP + Staged Approach)
-- Stop: ENV.JobTPStop() / _G.JobTPStop()
--============================================================================--
do
    local cfg = {
        toggleKey = 0x48, -- H
        instantKey = 0x54, -- T
        cruiseSpeed = 260,
        climbSpeed = 160,
        dropSpeed = 110,
        accel = 220,
        cruiseY = 85,
        arriveDist = 6,
        newBayDist = 15,
        -- Staged-Approach Mode
        stageDist = 0,       -- 0-200 studs (0 = direct target)
        settleDelay = 0.4,   -- 0-3 seconds local settle window
        lowApproach = false, -- OFF by default (when ON: cruiseY<=8, climbSpeed<=40)
    }

    local st = {
        active = true,
        armed = true,
        moving = false,
        phase = "idle", -- "idle" | "moving_to_stage" | "moving_to_bay" | "settling_stage" | "settling_bay" | "staged_local" | "reached_bay_local"
        car = nil,
        bayTarget = nil,
        moveTarget = nil,
        isStaged = false,
        lastBay = nil,
        lastToggle = false,
        lastInstant = false,
        nextScan = 0,
        nextCarCheck = 0,
        curVel = V3(0, 0, 0),
        settlingUntil = nil,
        opSeq = 0,
        opId = 0,
        validationState = "idle", -- "idle" | "pending" | "verified" | "inconclusive"
        tpPendingOpId = nil,
    }

    local function moveToward(cur, target, maxDelta)
        local diff = target - cur
        local mag = diff.Magnitude
        if mag <= maxDelta or mag < 1e-4 then return target end
        return cur + (diff / mag) * maxDelta
    end

    -- Returns (moveTarget, isStaged)
    local function computeMoveTarget(bay, carPos)
        if cfg.stageDist <= 0 or not carPos then
            return bay, false
        end
        local dx = bay.X - carPos.X
        local dz = bay.Z - carPos.Z
        local hdist = math.sqrt(dx * dx + dz * dz)
        if hdist <= cfg.stageDist or hdist < 1e-4 then
            return V3(carPos.X, bay.Y, carPos.Z), true
        end
        return V3(
            bay.X - (dx / hdist) * cfg.stageDist,
            bay.Y,
            bay.Z - (dz / hdist) * cfg.stageDist
        ), true
    end

    local function stopMove(msg, finalPhase)
        local car = st.car
        st.opSeq = st.opSeq + 1
        st.opId = st.opSeq
        st.tpPendingOpId = nil

        if car and car.chassis and car.chassis.Parent then
            pcall(function() car.chassis.AssemblyLinearVelocity = V3(0, 0, 0) end)
        end
        restoreCarNoclip()
        st.moving = false
        st.phase = finalPhase or "idle"
        st.car = nil
        st.bayTarget = nil
        st.moveTarget = nil
        st.isStaged = false
        st.curVel = V3(0, 0, 0)
        st.settlingUntil = nil
        st.validationState = "idle"
        if Suite.owner == "tp_glide" or Suite.owner == "tp_instant" then
            Suite.owner = "none"
            Suite.ownerOpId = 0
        end
        if msg then say(msg) end
    end

    local function validateFirstMoveWrite(ch, beforeVel, expectedVel, myRun, myOp)
        st.validationState = "pending"
        task.spawn(function()
            task.wait(0.08)
            if not Suite.alive or Suite.runId ~= myRun or not st.active or not st.moving or st.opId ~= myOp then
                return
            end
            if not st.car or st.car.chassis ~= ch or not ch.Parent then
                return
            end
            local ok, actual = pcall(function() return ch.AssemblyLinearVelocity end)
            if not ok or typeof(actual) ~= "Vector3" then
                st.validationState = "inconclusive"
                say("JobTP velocity check inconclusive (read unavailable)")
                return
            end

            local expMag = expectedVel.Magnitude
            if expMag < 1e-4 then
                st.validationState = "inconclusive"
                return
            end
            local expDir = expectedVel / expMag
            local delta = typeof(beforeVel) == "Vector3" and (actual - beforeVel) or actual
            local alignDelta = delta:Dot(expDir)
            local alignActual = actual:Dot(expDir)
            local relErr = (actual - expectedVel).Magnitude / expMag

            if alignActual > 2 and (relErr < 0.75 or alignDelta > 2) then
                st.validationState = "verified"
            elseif delta.Magnitude < 0.5 and alignActual < 1 then
                st.validationState = "idle"
                stopMove("JobTP write not verified - disarmed", "idle")
                st.armed = false
                safeSetUIValue(Suite.ui.tpToggleId, false)
            else
                st.validationState = "inconclusive"
                say("JobTP velocity write inconclusive (local)")
            end
        end)
    end

    local function instantTP()
        if not Suite.alive or not st.active then return end
        if st.tpPendingOpId ~= nil then return end

        -- Validate prerequisites BEFORE stopping VFly or cancelling active movement
        local car = findCar()
        if not car then
            say("Get in your car first")
            return
        end
        if not refreshTargetCache(tick()) then
            say("Target refresh failed")
            return
        end
        local bay, label = resolveJobTarget(3.5)
        if not bay then
            say("No active job target")
            return
        end

        local ch = car.chassis
        local okOrig, origPos = pcall(function() return ch.Position end)
        if not okOrig or typeof(origPos) ~= "Vector3" then
            say("Cannot read car position")
            return
        end

        local dest, isStaged = computeMoveTarget(bay, origPos)
        if (origPos - dest).Magnitude <= math.max(cfg.arriveDist, 4) then
            say(isStaged and "Already near staging point; instant TP skipped" or "Already near target area; instant TP skipped")
            return
        end

        -- Prerequisites verified: now arbitrate ownership (stop VFly and leave it off)
        if Suite.blocks.fly and Suite.blocks.fly.stopFly then
            Suite.blocks.fly.stopFly(nil)
        end
        stopMove(nil, "idle")

        st.opSeq = st.opSeq + 1
        st.opId = st.opSeq
        local myRun = Suite.runId
        local myOp = st.opId
        st.tpPendingOpId = myOp
        st.lastBay = bay
        Suite.owner = "tp_instant"
        Suite.ownerOpId = myOp

        task.spawn(function()
            local writeOk, writeErr = pcall(function()
                ch.AssemblyLinearVelocity = V3(0, 0, 0)
                ch.CFrame = CF(dest.X, dest.Y, dest.Z)
                ch.AssemblyLinearVelocity = V3(0, 0, 0)
            end)

            if not writeOk then
                if Suite.runId == myRun and st.opId == myOp then
                    st.tpPendingOpId = nil
                    if Suite.owner == "tp_instant" and Suite.ownerOpId == myOp then
                        Suite.owner = "none"
                        Suite.ownerOpId = 0
                    end
                    say("Instant TP write error: " .. tostring(writeErr))
                end
                return
            end

            -- Verification delay (120 ms) before reading back position
            task.wait(0.12)

            if not Suite.alive or Suite.runId ~= myRun or not st.active or st.opId ~= myOp then
                return
            end
            st.tpPendingOpId = nil
            if Suite.owner == "tp_instant" and Suite.ownerOpId == myOp then
                Suite.owner = "none"
                Suite.ownerOpId = 0
            end

            if not ch.Parent then
                say("Instant TP not verified (chassis missing)")
                return
            end
            local okAfter, afterPos = pcall(function() return ch.Position end)
            if not okAfter or typeof(afterPos) ~= "Vector3" then
                say("Instant TP inconclusive (position read failed)")
                return
            end

            local moved = (afterPos - origPos).Magnitude
            local errDist = (afterPos - dest).Magnitude
            local destTag = isStaged and "staging point (intermediate)" or (label or "target area")
            if moved <= 1 then
                say("Instant TP not verified (no position change)")
            elseif errDist <= math.max(cfg.arriveDist + 6, 12) then
                st.phase = isStaged and "staged_local" or "reached_bay_local"
                say("Instant TP local position near " .. destTag .. " (game completion unconfirmed)")
            else
                say("Instant TP inconclusive (" .. tostring(math.floor(errDist)) .. " studs from destination)")
            end
        end)
    end

    local function stepMove(dt)
        if Suite.owner ~= "tp_glide" or Suite.ownerOpId ~= st.opId then return end
        if Suite.blocks.fly and Suite.blocks.fly.isFlying() then return end

        local car = st.car
        local target = st.moveTarget
        if not car or not car.chassis.Parent or not target then
            stopMove(nil, "idle")
            return
        end

        if dt > 0.1 then dt = 0.1 end
        local ch = car.chassis
        local p = ch.Position
        local dx, dz = target.X - p.X, target.Z - p.Z
        local horizDist = math.sqrt(dx * dx + dz * dz)
        local dy = target.Y - p.Y

        if horizDist <= cfg.arriveDist and math.abs(dy) <= 4 then
            if cfg.settleDelay > 0 then
                local now = tick()
                if not st.settlingUntil then
                    st.settlingUntil = now + cfg.settleDelay
                    st.phase = st.isStaged and "settling_stage" or "settling_bay"
                end
                st.curVel = V3(0, 0, 0)
                ch.AssemblyLinearVelocity = st.curVel
                if now >= st.settlingUntil then
                    local okV, vNow = pcall(function() return ch.AssemblyLinearVelocity end)
                    local velNote = (okV and typeof(vNow) == "Vector3" and vNow.Magnitude < 2)
                        and "local speed settled"
                        or "local speed still nonzero"
                    if st.isStaged then
                        stopMove("Reached staging point (intermediate; " .. velNote .. ")", "staged_local")
                    else
                        stopMove("Reached target area (" .. velNote .. "; game completion unconfirmed)", "reached_bay_local")
                    end
                end
            else
                if st.isStaged then
                    stopMove("Reached staging point (intermediate)", "staged_local")
                else
                    stopMove("Reached target area (local; game completion unconfirmed)", "reached_bay_local")
                end
            end
            return
        end

        st.settlingUntil = nil
        st.phase = st.isStaged and "moving_to_stage" or "moving_to_bay"

        local effCruiseY = cfg.lowApproach and math.min(cfg.cruiseY, 8) or cfg.cruiseY
        local effClimb = cfg.lowApproach and math.min(cfg.climbSpeed, 40) or cfg.climbSpeed

        local desired
        if horizDist > 16 then
            local vy = p.Y < effCruiseY - 4 and effClimb or math.clamp((effCruiseY - p.Y) * 3, -40, 40)
            local spd = math.min(cfg.cruiseSpeed, horizDist * 3.5)
            desired = V3((dx / horizDist) * spd, vy, (dz / horizDist) * spd)
        else
            local vx, vz = 0, 0
            if horizDist > 0.5 then
                local spd = math.min(50, horizDist * 4)
                vx = (dx / horizDist) * spd
                vz = (dz / horizDist) * spd
            end
            local vy = math.clamp(dy * 3.5, -cfg.dropSpeed, effClimb)
            desired = V3(vx, vy, vz)
        end

        st.curVel = moveToward(st.curVel, desired, cfg.accel * dt)

        local needValidate = (st.validationState == "idle") and (st.curVel.Magnitude > 5)
        local beforeVel = nil
        if needValidate then
            local okB, bv = pcall(function() return ch.AssemblyLinearVelocity end)
            if okB and typeof(bv) == "Vector3" then beforeVel = bv end
        end

        ch.AssemblyLinearVelocity = st.curVel

        if needValidate then
            validateFirstMoveWrite(ch, beforeVel, st.curVel, Suite.runId, st.opId)
        end
    end

    local api = {
        cfg = cfg,
        state = st,
        instantTP = instantTP,
        pauseMove = function()
            if st.moving or st.tpPendingOpId ~= nil then
                stopMove(nil, "idle")
            end
        end,
        resumeIfArmed = function()
            if Suite.alive and st.active and st.armed then
                st.lastBay = nil
                st.nextScan = 0
            end
        end,
        setArmed = function(v)
            if syncing or not Suite.alive or not st.active then return end
            st.armed = v == true
            if not st.armed and (st.moving or st.tpPendingOpId ~= nil) then
                stopMove("Auto-TP paused", "idle")
            elseif st.armed then
                st.lastBay = nil
                st.nextScan = 0
            end
        end,
        resetLatch = function()
            st.lastToggle = false
            st.lastInstant = false
        end,
        hbTick = function(now, focused)
            if not Suite.alive or not st.active then return end
            if focused then
                local tPressed = key(cfg.toggleKey)
                if tPressed and not st.lastToggle then
                    st.armed = not st.armed
                    safeSetUIValue(Suite.ui.tpToggleId, st.armed)
                    if not st.armed and (st.moving or st.tpPendingOpId ~= nil) then
                        stopMove("Auto-TP paused", "idle")
                    else
                        say(st.armed and "Auto-TP ON (H)" or "Auto-TP OFF (H)")
                    end
                end
                st.lastToggle = tPressed

                local iPressed = key(cfg.instantKey)
                if iPressed and not st.lastInstant then
                    instantTP()
                end
                st.lastInstant = iPressed
            end

            -- Continuously validate vehicle occupancy/validity while moving
            if st.moving and now >= st.nextCarCheck then
                st.nextCarCheck = now + 0.5
                if not isCarStillValid(st.car, SEAT_RANGE + 4) then
                    stopMove("Left the car - Auto-TP cancelled", "idle")
                    return
                end
            end

            if not st.armed then return end
            if st.tpPendingOpId ~= nil then return end
            if Suite.blocks.fly and Suite.blocks.fly.isFlying() then return end

            if now >= st.nextScan then
                st.nextScan = now + 0.25
                if not refreshTargetCache(now) then
                    st.lastBay = nil
                    if st.moving then stopMove("Target refresh failed - Auto-TP stopped", "idle") end
                    return
                end
                local bay, label = resolveJobTarget(3.5)
                if bay then
                    local isNew = not st.lastBay or (bay - st.lastBay).Magnitude > cfg.newBayDist
                    if isNew then
                        local car = findCar()
                        if car then
                            local okPos, carPos = pcall(function() return car.chassis.Position end)
                            local okVel, carVel = pcall(function() return car.chassis.AssemblyLinearVelocity end)
                            if okPos and typeof(carPos) == "Vector3" then
                                st.opSeq = st.opSeq + 1
                                st.opId = st.opSeq
                                st.lastBay = bay
                                st.car = car
                                st.bayTarget = bay
                                local moveTarget, isStaged = computeMoveTarget(bay, carPos)
                                st.moveTarget = moveTarget
                                st.isStaged = isStaged
                                st.phase = isStaged and "moving_to_stage" or "moving_to_bay"
                                st.curVel = (okVel and typeof(carVel) == "Vector3") and carVel or V3(0, 0, 0)
                                st.settlingUntil = nil
                                st.validationState = "idle"
                                st.moving = true
                                st.nextCarCheck = now + 0.5
                                Suite.owner = "tp_glide"
                                Suite.ownerOpId = st.opId
                                applyCarNoclip(car)
                                say("Auto-TP -> " .. (isStaged and ("staging near " .. (label or "target")) or (label or "target")))
                            end
                        end
                    end
                else
                    st.lastBay = nil
                    if st.moving then stopMove(nil, "idle") end
                end
            end
        end,
        moveTick = function(dt)
            if not Suite.alive or not st.active or not st.armed or not st.moving then return end
            if Suite.owner ~= "tp_glide" or Suite.ownerOpId ~= st.opId then return end
            if Suite.blocks.fly and Suite.blocks.fly.isFlying() then return end
            local ok, err = pcall(stepMove, dt)
            if not ok then stopMove("JobTP error: " .. tostring(err), "idle") end
        end,
        stop = function()
            st.active = false
            stopMove(nil, "idle")
        end,
    }

    Suite.blocks.tp = api
    ENV.JobTPStop = api.stop
    _G.JobTPStop = ENV.JobTPStop
end

--============================================================================--
-- BLOCK 4: Matcha Native UI Binding | Teardown: UI.RemoveTab(TAB_NAME)
--============================================================================--
do
    if UI and type(UI.AddTab) == "function" then
        pcall(UI.RemoveTab, TAB_NAME)
        local uiOk, uiErr = pcall(UI.AddTab, TAB_NAME, function(tab)
            if not Suite.alive then return end

            -- Guard widget construction so unverified construction callbacks cannot overwrite live state
            syncing = true
            local buildOk, buildErr = pcall(function()
                local flyBlk = Suite.blocks.fly
                local tpBlk = Suite.blocks.tp
                local espBlk = Suite.blocks.esp

                local left = tab:Section("Flight & Auto-TP " .. TAG, "Left")

                local flyId = "vfly_on_" .. TAG
                Suite.ui.flyToggleId = flyId
                left:Toggle(flyId, "VFly (G)", flyBlk and flyBlk.state.on or false, function(v)
                    if Suite.alive and Suite.blocks.fly then Suite.blocks.fly.setFromUI(v) end
                end)
                local flyKb = left:Keybind("vfly_kb_" .. TAG, 0x47, "toggle")
                if flyKb and type(flyKb.AddToHotkey) == "function" then
                    pcall(function() flyKb:AddToHotkey("VFly", flyId) end)
                end

                left:SliderInt("vfly_spd_" .. TAG, "Fly Speed", 50, 400, flyBlk and flyBlk.cfg.speed or 200, function(v)
                    if not syncing and Suite.alive and Suite.blocks.fly then Suite.blocks.fly.cfg.speed = v end
                end)
                left:SliderFloat("vfly_boost_" .. TAG, "Boost Mult", 1.0, 3.0, flyBlk and flyBlk.cfg.boostMul or 1.6, "%.1fx", function(v)
                    if not syncing and Suite.alive and Suite.blocks.fly then Suite.blocks.fly.cfg.boostMul = v end
                end)
                left:SliderInt("vfly_climb_" .. TAG, "Climb Speed", 20, 150, flyBlk and flyBlk.cfg.climb or 60, function(v)
                    if not syncing and Suite.alive and Suite.blocks.fly then Suite.blocks.fly.cfg.climb = v end
                end)
                left:Toggle("suite_noclip_" .. TAG, "Car Noclip", Suite.noclipEnabled, function(v)
                    if syncing or not Suite.alive then return end
                    Suite.noclipEnabled = (v == true)
                    if Suite.noclipEnabled then
                        if Suite.owner == "fly" and Suite.blocks.fly and Suite.blocks.fly.state.car then
                            applyCarNoclip(Suite.blocks.fly.state.car)
                        elseif Suite.owner == "tp_glide" and Suite.blocks.tp and Suite.blocks.tp.state.car then
                            applyCarNoclip(Suite.blocks.tp.state.car)
                        end
                    else
                        restoreCarNoclip()
                    end
                end)

                left:Spacing()

                local tpId = "jobtp_armed_" .. TAG
                Suite.ui.tpToggleId = tpId
                left:Toggle(tpId, "Auto-TP Armed (H)", tpBlk and tpBlk.state.armed or false, function(v)
                    if Suite.alive and Suite.blocks.tp then Suite.blocks.tp.setArmed(v) end
                end)
                local tpKb = left:Keybind("jobtp_kb_" .. TAG, 0x48, "toggle")
                if tpKb and type(tpKb.AddToHotkey) == "function" then
                    pcall(function() tpKb:AddToHotkey("Auto-TP", tpId) end)
                end

                left:SliderInt("jobtp_spd_" .. TAG, "TP Cruise Speed", 50, 400, tpBlk and tpBlk.cfg.cruiseSpeed or 260, function(v)
                    if not syncing and Suite.alive and Suite.blocks.tp then Suite.blocks.tp.cfg.cruiseSpeed = v end
                end)

                -- Staged-Approach Mode controls (initialized from live runtime cfg)
                left:SliderInt("jobtp_stage_" .. TAG, "Stage Distance", 0, 200, tpBlk and tpBlk.cfg.stageDist or 0, function(v)
                    if not syncing and Suite.alive and Suite.blocks.tp then Suite.blocks.tp.cfg.stageDist = v end
                end)
                left:SliderFloat("jobtp_settle_" .. TAG, "Settle Delay", 0.0, 3.0, tpBlk and tpBlk.cfg.settleDelay or 0.4, "%.1fs", function(v)
                    if not syncing and Suite.alive and Suite.blocks.tp then Suite.blocks.tp.cfg.settleDelay = v end
                end)
                left:SliderInt("jobtp_arrive_" .. TAG, "Arrive Distance", 1, 20, tpBlk and tpBlk.cfg.arriveDist or 6, function(v)
                    if not syncing and Suite.alive and Suite.blocks.tp then Suite.blocks.tp.cfg.arriveDist = v end
                end)
                left:Toggle("jobtp_low_" .. TAG, "Low Approach", tpBlk and tpBlk.cfg.lowApproach or false, function(v)
                    if not syncing and Suite.alive and Suite.blocks.tp then Suite.blocks.tp.cfg.lowApproach = (v == true) end
                end)

                left:Button("Instant TP (T)", function()
                    if not Suite.alive or not Suite.blocks.tp or not Suite.blocks.tp.state.active then return end
                    task.spawn(function()
                        if Suite.alive and Suite.blocks.tp then Suite.blocks.tp.instantTP() end
                    end)
                end)

                local right = tab:Section("Quest ESP & Suite " .. TAG, "Right")
                right:Toggle("qesp_on_" .. TAG, "Quest ESP", espBlk and espBlk.state.enabled or false, function(v)
                    if Suite.alive and Suite.blocks.esp then Suite.blocks.esp.setEnabled(v) end
                end)
                right:Spacing()
                right:Text("G: Fly | H: Auto-TP | T: Instant TP")
                right:Button("Unload Suite", function()
                    task.spawn(function()
                        if ENV.SuiteStop then pcall(ENV.SuiteStop) end
                    end)
                end)
            end)
            syncing = false
            if not buildOk then
                say("UI build failed: " .. tostring(buildErr))
            end
        end)
        if uiOk then
            Suite.tabRegistered = true
        else
            say("UI tab registration failed: " .. tostring(uiErr))
        end
    end
end

--============================================================================--
-- Heartbeat (Scanning + Edge Latches) & RenderStepped (ESP + Throttled Movement)
--============================================================================--
local lastFocused = false
Suite.hb = registerConnection(RunService.Heartbeat:Connect(function()
    if not Suite.alive then return end

    local focused = isrbxactive()
    if lastFocused and not focused then
        if Suite.blocks.fly then Suite.blocks.fly.resetLatch() end
        if Suite.blocks.tp then Suite.blocks.tp.resetLatch() end
    end
    lastFocused = focused

    local now = tick()
    if Suite.blocks.fly then Suite.blocks.fly.hbTick(now, focused) end
    if Suite.blocks.tp then Suite.blocks.tp.hbTick(now, focused) end
    if Suite.blocks.esp then Suite.blocks.esp.hbTick(now) end
end))

local moveAccum = 0
Suite.rs = registerConnection(RunService.RenderStepped:Connect(function(dt)
    if not Suite.alive then return end

    -- Drawing projection every frame (no discovery or allocation)
    if Suite.blocks.esp then Suite.blocks.esp.renderTick() end

    -- Throttled movement writes (<= ~30 Hz / 33 ms)
    moveAccum = moveAccum + (dt or 0)
    if moveAccum >= MOVE_INTERVAL then
        local stepDt = moveAccum
        moveAccum = 0
        if Suite.owner == "fly" and Suite.blocks.fly and Suite.blocks.fly.isFlying() then
            Suite.blocks.fly.moveTick()
        elseif Suite.owner == "tp_glide" and Suite.blocks.tp then
            Suite.blocks.tp.moveTick(stepDt)
        end
    end
end))

say("Suite armed (G Fly | H Auto-TP | T Instant TP)")
return true