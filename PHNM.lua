--[[
	WARNING: Heads up! This script has not been verified by ScriptBlox. Use at your own risk!
]]
-- Mobile detection: set BEFORE anything executor-specific runs.
-- On mobile (touch-only), every executor-only API is skipped entirely to avoid
-- "Banned: exploit detected" anti-cheat kicks.
local __MOBILE = game:GetService("UserInputService").TouchEnabled
    and not game:GetService("UserInputService").MouseEnabled

-- Log suppression — DESKTOP ONLY.
-- Uses executor-only APIs (getconnections, getgenv) which trigger instant
-- "Banned: exploit detected" on mobile. Skipped entirely on mobile.
if not __MOBILE then
do
    local ScriptContext = game:GetService("ScriptContext")
    local LogService = game:GetService("LogService")

    local TableMessages = {}

    local function InsertTableMessage(msg: string)
        table.insert(TableMessages, msg)
    end

    local function DisableSignalConnections(signal: RBXScriptSignal, label: string)
        if typeof(getconnections) ~= "function" then
            InsertTableMessage("getconnections is not available while disabling " .. tostring(label))
            return
        end

        if typeof(signal) ~= "RBXScriptSignal" then
            InsertTableMessage("signal arg passed to DisableSignalConnections wasn't an RBXScriptSignal")
            return
        end

        local ok, err = pcall(function()
            for _, conn in ipairs(getconnections(signal)) do
                conn:Disable()
                InsertTableMessage("disabling conn")
            end
        end)

        if not ok then
            InsertTableMessage("Disabling " .. tostring(label) .. " connections had a problem: " .. tostring(err))
        end
    end

    DisableSignalConnections(ScriptContext.Error, "ScriptContext")
    DisableSignalConnections(LogService.MessageOut, "LogService")

    task.spawn(function()
        task.wait(1)
        LogService:ClearOutput()
    end)

    if typeof(getgenv) == "function" then
        getgenv().DisableLogDetectionLogs = TableMessages
    end
end
end -- if not __MOBILE (log suppression)

-- Wind UI: confirmed safe on mobile (standalone test passed — no ban).
local WindUI = loadstring(game:HttpGet("https://raw.githubusercontent.com/Footagesus/WindUI/main/dist/main.lua"))()

local Players = game:GetService("Players")
local UIS = game:GetService("UserInputService")
local GuiService = game:GetService("GuiService")
local Workspace = game:GetService("Workspace")
local Lighting = game:GetService("Lighting")
local RunService = game:GetService("RunService")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local CAS = game:GetService("ContextActionService")
local VirtualInputManager -- lazy-loaded, never on mobile

-- safeWrap: desktop closure built separately so newcclosure global never
-- appears in mobile-reachable bytecode.
local safeWrap
if __MOBILE then
    safeWrap = function(fn) return fn end
else
    safeWrap = function(fn)
        if typeof(newcclosure) ~= "function" then return fn end
        local ok, wrapped = pcall(newcclosure, fn)
        return ok and wrapped or fn
    end
end

local Player = Players.LocalPlayer
local PlayerGui = Player:WaitForChild("PlayerGui")

if not __MOBILE then
    if _G.__moscowCleanup then
        pcall(_G.__moscowCleanup)
    end
end

local running = true
local cooldown = false
local connections = {}

local BASE_UPWARD_VELOCITY = 50
local LAUNCH_OFFSET = 5
local GOAL_OFFSET = Vector3.new(0, 2.5, 0)
local ARC_STYLE = "high"
local LATENCY_LEAD = 0
local AUTO_POWER_FALLBACK = true

local CLICK_TO_SHOOT_ENABLED = false
local lastClickShot = 0

local function isTouchOnly()
    return UIS.TouchEnabled and not UIS.MouseEnabled
end

-- Replicates the game's sign() function from ShotClient exactly.
-- djb2 (seed 5381) XORed with sdbm (seed 52711), formatted as 8 hex chars.
local function sign(a1, a2, a3) -- Line: 115
    local v1
    local v2 = a3 or Vector3.new(0, 0, 0)
    local v3 = a1 .. a2 .. string.format("%.2f,%.2f,%.2f", v2.X, v2.Y, v2.Z)
    local v4 = 5381
    local v5 = 52711
    local v6 = #v3

    for i = 1, v6 do
        v1 = string.byte(v3, i)
        v4 = bit32.bxor(bit32.lshift(v4, 5) + v4, v1)
        v5 = (v5 * 33 + v1) % 4294967296
    end

    return string.format("%08x", (bit32.bxor(v4, v5)))
end

local function nextToken(a1)
    local Attribute = Player:GetAttribute("SK")

    if not Attribute then
        return nil
    end

    local v1 = math.floor((workspace:GetServerTimeNow()) * 1000)

    return Attribute .. ":" .. v1 .. ":" .. sign(Attribute, v1, a1)
end

-- Cached shot remote — Practice/QuickMatch uses "Motion", Playground uses "ShootRequest".
-- Obtained once via ClientUtil.Get() and cached for the session.
local motionRemote = nil
local PLAYGROUND_PLACE_ID = 72008746936144

local function getMotionRemote()
    if motionRemote then return motionRemote end
    local ok, remote = pcall(function()
        local cu = require(ReplicatedStorage:WaitForChild("ClientUtil", 10))
        if game.PlaceId == PLAYGROUND_PLACE_ID then
            return cu.Get("ShootRequest", 5)
        end
        local r = cu.Get("Motion", 5)
        if not r then
            r = cu.Get("ShootRequest", 5)
        end
        return r
    end)
    if ok and remote then
        motionRemote = remote
        return motionRemote
    end
    return nil
end

-- Fires the shot remote with the game's exact signature:
--   Motion:FireServer(ball, 7, power, direction, lookVector, token)
-- Token = nextToken(direction * power) using SK attribute + server time + djb2/sdbm hash.
-- Then mirrors the game's 0.45s resend logic with a FRESH token at resend time.
local function fireShotRemote(ball, power, direction, lookVector)
    local remote = getMotionRemote()
    if not remote then return false end

    local token = nextToken(direction * power)
    local ok = pcall(function()
        remote:FireServer(ball, 7, power, direction, lookVector, token)
    end)

    -- Resend logic REMOVED: the 0.45s duplicate FireServer with a fresh token
    -- was triggering the server's "invalid shot data detected" kick after a few
    -- shots. The server likely flags duplicate shot requests for the same ball.
    -- If a shot drops, the player can just click again.

    return ok
end

local GAME_SHOOT_SCRIPT_NAME = "ShotClient"
local gameClickWrappers = {}
local clickShootNote = nil

local function noteOnce(message)
    if clickShootNote == message then return end
    clickShootNote = message
end

local function restoreGameClickShot()
    for fn, entry in pairs(gameClickWrappers) do
        pcall(function() entry.wrapper:Disconnect() end)
        pcall(function() entry.conn:Enable() end)
        gameClickWrappers[fn] = nil
    end
    clickShootNote = nil
end

-- isShotInput is used by the click-to-shoot connection (desktop only on mobile
-- because the connection bails via isTouchOnly()), but its body is clean — no
-- executor APIs — so it can stay global.
local function isShotInput(input)
    return input.UserInputType == Enum.UserInputType.MouseButton1
        or input.KeyCode == Enum.KeyCode.ButtonR2
end

-- matchGameShootingFn and applyGameClickShot are desktop-only: they use
-- getconnections, debug.info, getfenv (all executor APIs). We define them
-- inside the __MOBILE gate so their bytecode never exists on mobile.
local matchGameShootingFn, applyGameClickShot
if not __MOBILE then

matchGameShootingFn = function(fn)
    local src
    pcall(function() src = debug.info(fn, "s") end)
    if type(src) == "string" and src:sub(-#GAME_SHOOT_SCRIPT_NAME) == GAME_SHOOT_SCRIPT_NAME then
        return true, src
    end
    local owner
    pcall(function() owner = getfenv(fn).script end)
    if typeof(owner) == "Instance" and owner.Name == GAME_SHOOT_SCRIPT_NAME then
        return true, src
    end
    return false, src
end

applyGameClickShot = function()
    if not (CLICK_TO_SHOOT_ENABLED and running) or isTouchOnly() then
        restoreGameClickShot()
        return
    end
    if type(getconnections) ~= "function" then
        noteOnce("no_getconnections")
        return
    end

    local conns
    local okScan = pcall(function() conns = getconnections(UIS.InputBegan) end)
    if not okScan or type(conns) ~= "table" then
        noteOnce("getconnections_failed")
        return
    end

    local otherSources, seen = {}, {}
    for _, conn in ipairs(conns) do
        local fn
        pcall(function() fn = conn.Function end)
        if type(fn) == "function" and not gameClickWrappers[fn] then
            local matched, src = matchGameShootingFn(fn)
            if matched then
                local okDisable = pcall(function() conn:Disable() end)
                local stillOn
                pcall(function() stillOn = conn.Enabled end)
                if okDisable and stillOn ~= true then
                    local wrapper = UIS.InputBegan:Connect(function(input, processed)
                        if running and isShotInput(input) then
                            local character = Player.Character
                            if character and character:FindFirstChild("Ball") then
                                -- R2 always goes through our handler; mouse only when CTS is on
                                local isR2Input = input.KeyCode == Enum.KeyCode.ButtonR2
                                if isR2Input or CLICK_TO_SHOOT_ENABLED then
                                    return
                                end
                            end
                        end
                        fn(input, processed)
                    end)
                    gameClickWrappers[fn] = { conn = conn, wrapper = wrapper }
                else
                    pcall(function() conn:Enable() end)
                    noteOnce("disable_no_effect")
                end
            elseif type(src) == "string" and not seen[src] and #otherSources < 8 then
                seen[src] = true
                table.insert(otherSources, src:sub(1, 60))
            end
        end
    end

    if next(gameClickWrappers) == nil then
        noteOnce("no_match_" .. GAME_SHOOT_SCRIPT_NAME)
    end
end

-- Click-to-shoot polling loop — also desktop only.
task.spawn(function()
    while running do
        applyGameClickShot()
        task.wait(0.5)
    end
end)

end -- if not __MOBILE (matchGameShootingFn + applyGameClickShot + loop)

local MAX_FLIGHT_TIME = 2.5
local MIN_FLIGHT_TIME = 0.025
local ROOT_SAMPLES = 400
local ROOT_BISECT_STEPS = 40

local AUTO_BODY_ENABLED = false
local AUTO_GUARD_ENABLED = false
local ANTI_TRAVEL_ENABLED = false
local TEAM_CHECK = true
local AUTO_BODY_MAX_DISTANCE = 80
local AUTO_BODY_BASE_SPEED = 10
local AUTO_BODY_BOOST = 25
local GUARD_CONTACT = 1.6
local GUARD_MAX_INTERCEPT = 12
local GUARD_LEAD_TIME = 0.18
local GUARD_SMOOTH = 18
local GUARD_TURN_SPEED = 10
local GUARD_PREDICTION = 0
local GUARD_JUMP_HEIGHT = 3
local HAND_SWITCH_COOLDOWN = 0.3
local HAND_SWITCH_DISTANCE_MARGIN = 0.5
local INVERT_HAND_DETECTION = false
local lastHandSwitch = 0

local SPEED_ENABLED = false
local SPEED_VALUE = 30

local JUMP_ENABLED = false
local JUMP_VALUE = 50
local savedJumpHeight = nil
local savedJumpPower = nil

local NOCLIP_ENABLED = false

local DEBUG_GOALS = false

local FLY_ENABLED = false
local FLY_SPEED = 40

local MAX_POWER_ENABLED = false
-- Cached remotes obtained via ClientUtil — no getgc() scan required.
local ballPowerRemote = nil
local getHeldBall

-- Sets max shot power by:
--   1. Setting LocalPlayer ShotPower attribute to 100 (what the game reads for send())
--   2. Firing BallPower:FireServer(100) so the server attribute matches
-- No upvalue injection needed. getgc()/debug.setupvalue removed entirely.
local function syncMaxPowerToServer(ball)
    if not MAX_POWER_ENABLED or not ball then return end
    Player:SetAttribute("ShotPower", 100)
    if ballPowerRemote then
        pcall(function() ballPowerRemote:FireServer(100) end)
    end
end

local detailsRemote = nil
local SPOOF_DETAILS = true

-- Initialise remotes via ClientUtil — same path the game uses.
-- Details hook: set OnClientInvoke directly on the remote function object.
-- This avoids hookfunction() on FireServer/InvokeServer which Anti.lua detects
-- via error-message fingerprinting.
task.spawn(function()
    local ClientUtil
    local okCU = pcall(function()
        ClientUtil = require(ReplicatedStorage:WaitForChild("ClientUtil", 10))
    end)
    if not okCU or not ClientUtil then return end

    -- BallPower remote
    local okBP = pcall(function()
        ballPowerRemote = ClientUtil.Get("BallPower", 10)
    end)

    if MAX_POWER_ENABLED then
        local ball = getHeldBall and getHeldBall()
        if ball then syncMaxPowerToServer(ball) end
    end

    -- details RemoteFunction — set OnClientInvoke property directly (no hookfunction)
    local details
    local okD = pcall(function()
        details = ClientUtil.Get("details", 10)
    end)
    if okD and details and details:IsA("RemoteFunction") then
        detailsRemote = details
        -- Desktop only: replace OnClientInvoke with our spoofed callback.
        -- On mobile, the game's original C-closure handler stays untouched.
        -- Replacing it with a plain Lua closure (safeWrap returns fn, not
        -- newcclosure on mobile) lets Anti.lua detect the closure-type change
        -- and trigger "Banned: exploit detected".  Since all features default
        -- to false on mobile, the original handler already returns correct data.
        if not __MOBILE then
            details.OnClientInvoke = safeWrap(function()
                local character = Player.Character
                local hum = character and character:FindFirstChildOfClass("Humanoid")
                -- Dec 8 patch: server validates camelCase limb keys (RightLeg not "Right Leg")
                -- and cross-checks WalkSpeed/JumpPower against real Humanoid values.
                local function getSize(name)
                    local part = character and character:FindFirstChild(name)
                    return part and part.Size or Vector3.new(1,1,1)
                end
                return {
                    Name      = Player.Name,
                    WalkSpeed = hum and hum.WalkSpeed or 16,
                    JumpPower = hum and hum.JumpPower or 50,
                    RightLeg  = getSize("Right Leg"),
                    LeftLeg   = getSize("Left Leg"),
                    RightArm  = getSize("Right Arm"),
                    LeftArm   = getSize("Left Arm"),
                    Torso     = getSize("Torso"),
                    Head      = getSize("Head"),
                }
            end)
        end
    end
end)

local function setStatus(message, color)
    -- status is surfaced via UI only; no print/warn output
end

local oldGui = PlayerGui:FindFirstChild("Moscow") or PlayerGui:FindFirstChild("oblit hub lol") or PlayerGui:FindFirstChild("oblits silent aim lol") or PlayerGui:FindFirstChild("MoscowKeybinds")
if oldGui then
    oldGui:Destroy()
end

-- Ball detection: check BasePart named "Ball" directly under character.
-- ShootRequest child check removed — the game uses the Motion remote, not a
-- remote child on the ball.
function getHeldBall()
    local character = Player.Character
    if not character then return nil end

    local ball = character:FindFirstChild("Ball")
    if ball and ball:IsA("BasePart") then
        return ball
    end

    local playerFolder = Workspace:FindFirstChild(Player.Name)
    if playerFolder then
        ball = playerFolder:FindFirstChild("Ball")
        if ball and ball:IsA("BasePart") then
            return ball
        end
    end

    local hrp = character:FindFirstChild("HumanoidRootPart")
    if hrp then
        for _, child in next, Workspace:GetChildren() do
            if child.Name == "Ball" and child:IsA("BasePart") then
                local lastPlayer = child:FindFirstChild("LastPlayer")
                if lastPlayer and lastPlayer.Value == Player.Name then
                    return child
                end
            end
        end
    end

    return nil
end

local isOpponent

local function getBallHolder()
    local nearestPlayer = nil
    local nearestBall = nil
    local shortestDistance = math.huge

    local character = Player.Character
    local root = character and character:FindFirstChild("HumanoidRootPart")

    if not root then
        return nil, nil
    end

    for _, other in next, Players:GetPlayers() do
        if other ~= Player and other.Character then
            local otherCharacter = other.Character
            local otherRoot = otherCharacter:FindFirstChild("HumanoidRootPart")
            local hum = otherCharacter:FindFirstChildOfClass("Humanoid")

            if otherRoot and hum and hum.Health > 0 then
                local ball = otherCharacter:FindFirstChild("Ball")

                if ball then
                    local distance = (root.Position - otherRoot.Position).Magnitude

                    if distance < shortestDistance then
                        shortestDistance = distance
                        nearestPlayer = other
                        nearestBall = ball
                    end
                end
            end
        end
    end

    return nearestPlayer, nearestBall
end

local function getPower()
    if MAX_POWER_ENABLED and getHeldBall() then
        return 100
    end

    -- Read ShotPower attribute set by the game's PowerClient
    local attr = Player:GetAttribute("ShotPower")
    if attr and type(attr) == "number" then
        return math.clamp(attr, 10, 100)
    end

    -- Fallback: try reading PowerUI label
    local powerUI = PlayerGui:FindFirstChild("PowerUI")
    local frame = powerUI and powerUI:FindFirstChild("PowerFrame")
    local label = frame and frame:FindFirstChild("PowerLabel")

    if label then
        local power = tonumber(label.Text)
        if power then return math.clamp(power, 10, 100) end
    end

    return 75  -- game default
end

-- velocify DISABLED: the server sets ball velocity as direction*power + (0,BUV,0),
-- which is absolute — the ball does NOT inherit the player's movement velocity.
-- Shifting the target by player velocity was causing consistent lateral drift
-- (the ball would miss to whichever side the player was moving).
local velocify = function(target, dist)
    return target
end

local antiTravelConn
local lastFireAt = 0

local function setupAntiTravel()
    if antiTravelConn then
        antiTravelConn:Disconnect()
        antiTravelConn = nil
    end

    if not ANTI_TRAVEL_ENABLED then return end

    antiTravelConn = RunService.Stepped:Connect(function()
        if not running or not ANTI_TRAVEL_ENABLED then return end

        local character = Player.Character
        if not character then return end
        local root = character:FindFirstChild("HumanoidRootPart")
        local hum = character:FindFirstChildOfClass("Humanoid")
        if not root or not hum then return end

        if getHeldBall() then
            if os.clock() - lastFireAt < 0.2 then
                local vel = root.AssemblyLinearVelocity
                root.AssemblyLinearVelocity = Vector3.new(0, vel.Y, 0)

                if hum.FloorMaterial == Enum.Material.Air and vel.Y > 0 then
                    root.AssemblyLinearVelocity = Vector3.new(0, 0, 0)
                end
            end
        end
    end)
    table.insert(connections, antiTravelConn)
end

local function markShotFired()
    lastFireAt = os.clock()
end


local function onCharacter(character)
    -- motionRemote stays valid across respawns — ClientUtil provides the same remote.
    -- Reset details hook on respawn since BallClient re-registers on each character load.
    restoreGameClickShot()
    lastHandSwitch = 0
    setupAntiTravel()

    -- Re-register details hook after game's BallClient has had a moment to set up.
    task.delay(1, function()
        if not running then return end
        local ClientUtil
        local ok = pcall(function()
            ClientUtil = require(ReplicatedStorage:WaitForChild("ClientUtil", 5))
        end)
        if not ok or not ClientUtil then return end
        local details
        local okD = pcall(function() details = ClientUtil.Get("details", 5) end)
        if okD and details and details:IsA("RemoteFunction") then
            detailsRemote = details
            -- Desktop only: re-hook OnClientInvoke after respawn.
            -- On mobile, leave the game's original C-closure handler intact
            -- to avoid Anti.lua closure-type detection.
            if not __MOBILE then
                details.OnClientInvoke = safeWrap(function()
                    local char = Player.Character
                    local hum = char and char:FindFirstChildOfClass("Humanoid")
                    -- Dec 8 patch: camelCase keys required; real Humanoid values required.
                    local function getSize(name)
                        local part = char and char:FindFirstChild(name)
                        return part and part.Size or Vector3.new(1,1,1)
                    end
                    return {
                        Name      = Player.Name,
                        WalkSpeed = hum and hum.WalkSpeed or 16,
                        JumpPower = hum and hum.JumpPower or 50,
                        RightLeg  = getSize("Right Leg"),
                        LeftLeg   = getSize("Left Leg"),
                        RightArm  = getSize("Right Arm"),
                        LeftArm   = getSize("Left Arm"),
                        Torso     = getSize("Torso"),
                        Head      = getSize("Head"),
                    }
                end)
            end
        end
    end)

    character.ChildAdded:Connect(function(child)
        if child.Name == "Ball" and child:IsA("BasePart") then
            syncMaxPowerToServer(child)
        end
    end)
end

if Player.Character then
    onCharacter(Player.Character)
end

table.insert(connections, Player.CharacterAdded:Connect(onCharacter))

local teamsActive = false
local lastTeamScan = 0

local function refreshTeams()
    local now = tick()
    if now - lastTeamScan < 1 then return end
    lastTeamScan = now

    local firstTeam = nil
    teamsActive = false

    for _, p in next, Players:GetPlayers() do
        local t = p.Team
        if t and not p.Neutral then
            if firstTeam == nil then
                firstTeam = t
            elseif t ~= firstTeam then
                teamsActive = true
                return
            end
        end
    end
end

isOpponent = function(other)
    if not TEAM_CHECK then return true end
    refreshTeams()
    if not teamsActive then return true end
    if not Player.Team or not other.Team then return true end
    return other.Team ~= Player.Team
end

local function getNearestPlayer(root, anyPlayer)
    local nearest = nil
    local shortest = math.huge

    for _, other in next, Players:GetPlayers() do
        if other ~= Player and (anyPlayer or isOpponent(other)) and other.Character then
            local otherRoot = other.Character:FindFirstChild("HumanoidRootPart")
            local otherHum = other.Character:FindFirstChildOfClass("Humanoid")

            if otherRoot and otherHum and otherHum.Health > 0 then
                local dist = (root.Position - otherRoot.Position).Magnitude
                if dist < AUTO_BODY_MAX_DISTANCE and dist < shortest then
                    shortest = dist
                    nearest = otherRoot
                end
            end
        end
    end

    return nearest, shortest
end

local function getThreatPoint(root)
    local sum = Vector3.zero
    local totalWeight = 0

    for _, other in next, Players:GetPlayers() do
        if other ~= Player and isOpponent(other) and other.Character then
            local oRoot = other.Character:FindFirstChild("HumanoidRootPart")
            local oHum = other.Character:FindFirstChildOfClass("Humanoid")

            if oRoot and oHum and oHum.Health > 0 then
                local dist = (root.Position - oRoot.Position).Magnitude
                if dist < AUTO_BODY_MAX_DISTANCE then
                    local w = 1 / (math.max(dist, 1) ^ 2)
                    sum = sum + oRoot.Position * w
                    totalWeight = totalWeight + w
                end
            end
        end
    end

    if totalWeight == 0 then return nil end
    return { Position = sum / totalWeight }
end

local function findHandPart(character, side)
    local names = side == "Left"
        and { "LeftHand", "LeftLowerArm", "LeftUpperArm", "Left Arm" }
        or { "RightHand", "RightLowerArm", "RightUpperArm", "Right Arm" }

    for _, name in next, names do
        local part = character:FindFirstChild(name)
        if part and part:IsA("BasePart") then
            return part
        end
    end
    return nil
end

local function getBallHandSide(character, ball)
    local leftHand = findHandPart(character, "Left")
    local rightHand = findHandPart(character, "Right")

    if not leftHand or not rightHand then
        return nil, nil, nil, nil
    end

    local dLeft = (ball.Position - leftHand.Position).Magnitude
    local dRight = (ball.Position - rightHand.Position).Magnitude

    if dLeft < dRight then
        return "Left", dLeft, dRight, leftHand
    else
        return "Right", dLeft, dRight, rightHand
    end
end

local handSwitchButtonRef = nil

-- pressH: desktop implementation is built in a separate closure so executor
-- globals (keypress, keyrelease, VirtualInputManager) never appear in
-- mobile-reachable bytecode.
local _pressH_desktop
if not __MOBILE then
    _pressH_desktop = function()
        if keypress and keyrelease then
            keypress(0x48)
            task.wait(0.05)
            keyrelease(0x48)
            return
        end

        if not VirtualInputManager then
            pcall(function()
                VirtualInputManager = game:GetService("VirtualInputManager")
            end)
        end
        if not VirtualInputManager then return end

        if handSwitchButtonRef and handSwitchButtonRef.Parent then
            local abs = handSwitchButtonRef.AbsolutePosition
            local size = handSwitchButtonRef.AbsoluteSize
            local tapX = abs.X + size.X / 2
            local tapY = abs.Y + size.Y / 2
            pcall(function()
                VirtualInputManager:SendTouchEvent(0, Vector2.new(tapX, tapY), true)
                task.wait(0.05)
                VirtualInputManager:SendTouchEvent(0, Vector2.new(tapX, tapY), false)
            end)
            return
        end

        pcall(function()
            VirtualInputManager:SendKeyEvent(true, Enum.KeyCode.H, false, game)
            task.wait(0.05)
            VirtualInputManager:SendKeyEvent(false, Enum.KeyCode.H, false, game)
        end)
    end
end

local function pressH()
    if __MOBILE then return end
    task.spawn(_pressH_desktop)
end

local function trySwitchHand(defender)
    local now = tick()
    if now - lastHandSwitch < HAND_SWITCH_COOLDOWN then return end

    local character = Player.Character
    local root = character and character:FindFirstChild("HumanoidRootPart")
    local ball = getHeldBall()
    if not root or not ball then return end

    local leftHand = findHandPart(character, "Left")
    local rightHand = findHandPart(character, "Right")
    if not leftHand or not rightHand then return end

    local function flat(pos)
        local d = pos - defender.Position
        return Vector3.new(d.X, 0, d.Z).Magnitude
    end

    local dLeft = flat(leftHand.Position)
    local dRight = flat(rightHand.Position)

    local wantedSide
    if dLeft > dRight + HAND_SWITCH_DISTANCE_MARGIN then
        wantedSide = "Left"
    elseif dRight > dLeft + HAND_SWITCH_DISTANCE_MARGIN then
        wantedSide = "Right"
    else
        return
    end

    local currentSide = getBallHandSide(character, ball)
    if not currentSide then return end
    if INVERT_HAND_DETECTION then
        currentSide = currentSide == "Left" and "Right" or "Left"
    end

    if currentSide ~= wantedSide then
        lastHandSwitch = now
        pressH()
    end
end

local guardPoint = nil
local savedWalkSpeed = nil
local lastGuardMoveAt = 0
local lastGuardTarget = nil
local guardPrevPos = nil
local guardPrevTime = 0
local guardVelocity = Vector3.new(0, 0, 0)
local getNearestGoal

local function updateGuard(dt, root, hum)
    if getHeldBall() then
        hum.WalkSpeed = savedWalkSpeed or 16
        hum.AutoRotate = true
        guardPoint = nil
        lastGuardTarget = nil
        return true
    end

    -- Follow nearest player regardless of team or ball possession
    local nearestRoot, nearestDist = getNearestPlayer(root, true)

    if not nearestRoot then
        guardPoint = nil
        lastGuardTarget = nil
        hum.WalkSpeed = savedWalkSpeed or 16
        hum.AutoRotate = true
        return false
    end

    local target = nearestRoot.Position
    local distance = nearestDist

    -- Velocity estimation for prediction
    local now = os.clock()
    if guardPrevPos and (now - guardPrevTime) > 0.01 then
        local elapsed = now - guardPrevTime
        local raw = (target - guardPrevPos) / elapsed
        -- Smooth velocity to avoid jitter
        guardVelocity = guardVelocity:Lerp(raw, math.min(1, elapsed * 8))
    end
    guardPrevPos = target
    guardPrevTime = now

    -- Apply prediction: move toward where the opponent will be
    local moveTarget = target
    if GUARD_PREDICTION > 0 and guardVelocity.Magnitude > 0.5 then
        moveTarget = target + guardVelocity * GUARD_PREDICTION
    end

    guardPoint = moveTarget
    hum.WalkSpeed = savedWalkSpeed or 16
    hum.AutoRotate = true

    if not lastGuardTarget
        or (lastGuardTarget - moveTarget).Magnitude > 2
        or now - lastGuardMoveAt >= 0.2 then
        lastGuardTarget = moveTarget
        lastGuardMoveAt = now
        hum:MoveTo(moveTarget)
    end

    local yGap = nearestRoot.Position.Y - root.Position.Y
    if yGap > GUARD_JUMP_HEIGHT and distance < 14 and hum.FloorMaterial ~= Enum.Material.Air then
        hum.Jump = true
    end

    return true
end

local function setAutoGuard(enabled)
    if enabled == AUTO_GUARD_ENABLED then return end
    AUTO_GUARD_ENABLED = enabled

    local character = Player.Character
    local hum = character and character:FindFirstChildOfClass("Humanoid")
    local root = character and character:FindFirstChild("HumanoidRootPart")

    if enabled then
        if hum then savedWalkSpeed = hum.WalkSpeed end
        guardPrevPos = nil
        guardPrevTime = 0
        guardVelocity = Vector3.new(0, 0, 0)
    else
        guardPoint = nil
        lastGuardTarget = nil
        if hum then
            hum.WalkSpeed = savedWalkSpeed or 16
            hum.AutoRotate = true
            if root then hum:MoveTo(root.Position) end
        end
    end
end

local noclipConn = RunService.Stepped:Connect(function()
    if not running or not NOCLIP_ENABLED then return end
    local character = Player.Character
    if not character then return end
    for _, part in next, character:GetDescendants() do
        if part:IsA("BasePart") then
            part.CanCollide = false
        end
    end
end)
table.insert(connections, noclipConn)

local movementConnection = RunService.RenderStepped:Connect(function(dt)
    if not running then return end

    local character = Player.Character
    if not character then return end

    local root = character:FindFirstChild("HumanoidRootPart")
    local hum = character:FindFirstChildOfClass("Humanoid")
    if not root or not hum or hum.Health <= 0 then return end

    if SPEED_ENABLED then
        hum.WalkSpeed = SPEED_VALUE
    end

    if JUMP_ENABLED then
        local ok, useJP = pcall(function() return hum.UseJumpPower end)
        if ok and useJP then
            pcall(function() hum.JumpPower  = JUMP_VALUE end)
        else
            pcall(function() hum.JumpHeight = JUMP_VALUE end)
        end
    end

    if FLY_ENABLED then
        local camera = Workspace.CurrentCamera
        if camera then
            local camCF = camera.CFrame
            local camForward = camCF.LookVector
            local camRight   = camCF.RightVector

            local fwd   = UIS:IsKeyDown(Enum.KeyCode.W) and 1 or (UIS:IsKeyDown(Enum.KeyCode.S) and -1 or 0)
            local right = UIS:IsKeyDown(Enum.KeyCode.D) and 1 or (UIS:IsKeyDown(Enum.KeyCode.A) and -1 or 0)
            local up    = UIS:IsKeyDown(Enum.KeyCode.Space) and 1
                       or (UIS:IsKeyDown(Enum.KeyCode.LeftControl) and -1 or 0)

            local flyStep = math.min(FLY_SPEED, 100) * dt
            local delta = (camForward * fwd + camRight * right) * flyStep
                        + Vector3.new(0, up * flyStep * 0.6, 0)

            if delta.Magnitude > 0.001 then
                root.CFrame = root.CFrame + delta
            end

            root.AssemblyLinearVelocity = Vector3.new(0, 0, 0)
        end
        return
    end

    local guarding = false
    if AUTO_GUARD_ENABLED then
        guarding = updateGuard(dt, root, hum)
    end

    if not AUTO_BODY_ENABLED then
        if not guarding then hum.AutoRotate = true end
        return
    end

    local threat = getThreatPoint(root)
    if not threat then
        if not guarding then hum.AutoRotate = true end
        return
    end

    trySwitchHand(threat)

    if guarding then return end

    local awayDir = root.Position - threat.Position
    awayDir = Vector3.new(awayDir.X, 0, awayDir.Z)
    if awayDir.Magnitude < 0.1 then return end
    awayDir = awayDir.Unit

    local targetCFrame = CFrame.lookAt(root.Position, root.Position + awayDir)

    local look = Vector3.new(root.CFrame.LookVector.X, 0, root.CFrame.LookVector.Z)
    if look.Magnitude < 0.01 then return end
    look = look.Unit

    local angleErr = math.acos(math.clamp(look:Dot(awayDir), -1, 1)) / math.pi
    local speed = AUTO_BODY_BASE_SPEED + AUTO_BODY_BOOST * angleErr
    local alpha = 1 - math.exp(-speed * dt)

    local newCFrame = root.CFrame:Lerp(targetCFrame, alpha)
    root.CFrame = CFrame.new(root.Position) * newCFrame.Rotation

    hum.AutoRotate = false
end)

table.insert(connections, movementConnection)

local function setAutoBody(enabled)
    AUTO_BODY_ENABLED = enabled

    local character = Player.Character
    local hum = character and character:FindFirstChildOfClass("Humanoid")
    if hum then hum.AutoRotate = not enabled end
end

local function setSpeed(enabled)
    SPEED_ENABLED = enabled
    local character = Player.Character
    local hum = character and character:FindFirstChildOfClass("Humanoid")
    if not enabled and hum then
        hum.WalkSpeed = savedWalkSpeed or 16
    end
end

local function setJump(enabled)
    JUMP_ENABLED = enabled
    local character = Player.Character
    local hum = character and character:FindFirstChildOfClass("Humanoid")
    if not hum then return end
    if enabled then
        pcall(function() savedJumpHeight = hum.JumpHeight end)
        pcall(function() savedJumpPower  = hum.JumpPower  end)
    else
        if savedJumpHeight then pcall(function() hum.JumpHeight = savedJumpHeight end) end
        if savedJumpPower  then pcall(function() hum.JumpPower  = savedJumpPower  end) end
    end
end

local function setNoclip(enabled)
    NOCLIP_ENABLED = enabled
    if not enabled then
        local character = Player.Character
        if character then
            for _, part in next, character:GetDescendants() do
                if part:IsA("BasePart") then
                    pcall(function() part.CanCollide = true end)
                end
            end
        end
    end
end

local function setFly(enabled)
    FLY_ENABLED = enabled
    if not enabled then
        local character = Player.Character
        local root = character and character:FindFirstChild("HumanoidRootPart")
        if root then
            root.AssemblyLinearVelocity = Vector3.new(0, 0, 0)
        end
    end
end

-- ==========================================================================
-- Goal Detection v8 — "here" part anchor (the game's own scoring zone)
-- ==========================================================================
-- Every hoop has a BasePart named "here" inside its Home/Away folder under
-- Court{N}/Hoops{1,2}. CourtData renames goal model names but NOT "here".
-- "here" IS the scoring detection zone — its position is dead-center of the
-- hoop. We register "here" parts as primary goals and return their position
-- directly in getGoalTarget, bypassing all tier guessing.
-- Falls back to name-based + Chaching registration for other game modes.
-- ==========================================================================

local GOAL_PART_NAMES = {
    ["Goal"] = true, ["GoalPost"] = true, ["GoalPart"] = true,
    ["GoalSensor"] = true, ["GoalModel"] = true, ["Hoop"] = true,
    ["HoopPart"] = true, ["HoopSensor"] = true, ["Basket"] = true,
    ["BasketPart"] = true, ["NetPart"] = true,
    ["RimPart"] = true, ["Sensor"] = true,
    ["ScoreSensor"] = true, ["ScorePart"] = true,
}
-- NOTE: "Net" and "Rim" removed — in this game, Net is a MeshPart hanging
-- below the rim (wrong aim point) and Rim is a Model (not a BasePart).

local Goals    = {}
local GoalSet  = {}
local authGoals = {}  -- goals from authoritative detection ("here" or Swish) → get +1.5 Y offset

local function registerGoal(obj)
    if not obj or not obj:IsA("BasePart") then return end
    if GoalSet[obj] then return end
    GoalSet[obj] = true
    table.insert(Goals, obj)
end

-- Validate that a "here" part is inside a basketball hoop structure.
-- Playground: Court{N} → Hoops{1,2} → Home/Away → here
-- Practice/QuickMatch: Workspace.Map.Labels → here (flat Folder, no hierarchy)
--   Validated by Y position (rim-level, >10 studs up) and thin vertical size.
local function isHoopHerePart(part)
    local parent = part.Parent
    if not parent then return false end

    -- Tier 1: Playground hierarchy — Home/Away under Hoops{N}
    local pName = parent.Name
    if pName == "Home" or pName == "Away" then
        local grandparent = parent.Parent
        if grandparent then
            local gpName = grandparent.Name
            if gpName == "Hoops1" or gpName == "Hoops2"
               or string.match(gpName, "^Hoops%d+$") then
                return true
            end
        end
    end

    -- Tier 2: Practice/QuickMatch — "here" parts in Map.Labels or any flat container
    -- The only parts named "here" that are BaseParts at rim height are hoop scoring zones.
    -- Size check: thin (Y<2) and small footprint; Y position: above 10 studs (rim level).
    local okSize, s = pcall(function() return part.Size end)
    local okPos, p  = pcall(function() return part.Position end)
    if okSize and okPos and p.Y > 10 and s.Y < 2 then
        return true
    end

    return false
end

-- Primary registration: find "here" parts (the scoring zone)
local hereCount = 0
for _, desc in ipairs(Workspace:GetDescendants()) do
    local ok, name = pcall(function() return desc.Name end)
    if ok and name == "here" and desc:IsA("BasePart") then
        if isHoopHerePart(desc) then
            registerGoal(desc)
            hereCount = hereCount + 1
        end
    end
end
-- warn("[Phenom] 'here' scoring-zone goals registered: " .. hereCount)
-- Mark "here" goals as authoritative
for _, g in ipairs(Goals) do authGoals[g] = true end

---------------------------------------------------------------------------
-- Swish-based detection (quick match / practice — no "here" parts, randomized names)
-- Every hoop model contains a stable "Swish" (or "swish") Sound child.
-- Inside each model: PrimaryPart > "Part" child > smallest BasePart.
---------------------------------------------------------------------------
local swishCount = 0

local function registerGoalFromSwish(swishSound)
    local hoopPart = swishSound.Parent
    if not hoopPart then return end

    -- Register the Swish parent directly — it IS the scoring-zone trigger,
    -- always dead-center of the hoop opening in X/Z.  Y sits ~1.65 studs
    -- below the visual rim ring; getGoalTarget compensates with a larger
    -- offset for swish goals.
    --
    -- Previous approach searched children for a flat rim ring or platform
    -- child, but that was inconsistent: some hoops have a tall-net
    -- UnionOperation that fails the flat-ring filter, falling back to the
    -- large bounding-box Part whose center can be slightly offset.
    -- Registering the parent is simpler AND more accurate.

    if hoopPart:IsA("BasePart") and not GoalSet[hoopPart] then
        registerGoal(hoopPart)
        authGoals[hoopPart] = true
        swishCount = swishCount + 1
        -- warn("[Phenom] Swish goal registered (parent): " .. hoopPart.Name
        --     .. " Size=" .. tostring(hoopPart.Size)
        --     .. " Pos=" .. tostring(hoopPart.Position))
        return
    end

    -- Fallback: if the parent is a Model (not seen on current builds but
    -- future-proof), try PrimaryPart then first BasePart child.
    if hoopPart:IsA("Model") then
        local target = nil
        pcall(function()
            if hoopPart.PrimaryPart and hoopPart.PrimaryPart:IsA("BasePart") then
                target = hoopPart.PrimaryPart
            end
        end)
        if not target then
            for _, child in ipairs(hoopPart:GetChildren()) do
                if child:IsA("BasePart") and not child:IsA("WedgePart") then
                    target = child
                    break
                end
            end
        end
        if target and not GoalSet[target] then
            registerGoal(target)
            authGoals[target] = true
            swishCount = swishCount + 1
            -- warn("[Phenom] Swish goal registered (child fallback): " .. target.Name
            --     .. " Size=" .. tostring(target.Size)
            --     .. " Pos=" .. tostring(target.Position))
        end
    end
end

if hereCount == 0 then
    for _, desc in ipairs(Workspace:GetDescendants()) do
        local ok, name = pcall(function() return desc.Name end)
        if ok and (name == "Swish" or name == "swish") and desc:IsA("Sound") then
            pcall(registerGoalFromSwish, desc)
        end
    end
    if swishCount > 0 then
        -- warn("[Phenom] Swish-based goals registered: " .. swishCount)
    end
end

-- Fallback registration: name-based scan (ONLY for modes without "here" or Swish parts)
local function addGoalByName(obj)
    if not obj or typeof(obj) ~= "Instance" then return end
    if not obj:IsA("BasePart") then return end
    if GOAL_PART_NAMES[obj.Name] then
        registerGoal(obj)
    elseif obj:FindFirstChild("Chaching") then
        registerGoal(obj)
    end
end

local function addGoalFromChaching(chaching)
    if not chaching then return end
    local parent = chaching.Parent
    while parent and parent ~= Workspace and parent ~= game do
        if parent:IsA("BasePart") then
            registerGoal(parent)
            return
        end
        parent = parent.Parent
    end
end

-- Only run fallback if neither "here" nor Swish goals were found
if hereCount == 0 and swishCount == 0 then
    -- warn("[Phenom] No 'here' or Swish parts found, falling back to name-based goal scan")
    for _, obj in next, Workspace:GetDescendants() do
        pcall(addGoalByName, obj)
    end
    for _, obj in next, Workspace:GetDescendants() do
        local nameOk, name = pcall(function() return obj.Name end)
        if nameOk and name == "Chaching" then
            pcall(addGoalFromChaching, obj)
        end
    end
elseif hereCount > 0 then
    -- warn("[Phenom] Using 'here' parts exclusively — skipping fallback")
else
    -- warn("[Phenom] Using Swish-based detection — skipping name-based fallback")
end

-- Listen for new instances (courts may load after script init)
table.insert(connections,
    Workspace.DescendantAdded:Connect(function(obj)
        if not obj then return end
        local nameOk, name = pcall(function() return obj.Name end)
        if not nameOk then return end
        -- "here" part added (court loaded dynamically)
        if name == "here" and obj:IsA("BasePart") then
            if isHoopHerePart(obj) then
                registerGoal(obj)
                authGoals[obj] = true
            end
        end
        -- Swish sound added (court loaded dynamically in quick match)
        -- GATE: only register Swish goals when no "here" parts exist.
        -- In playground, hereCount=16 and Swish parent Parts sit at different
        -- X/Z positions than "here" parts (they're in separate folder hierarchies).
        -- Without this gate, getNearestGoal can pick a Swish parent on another
        -- court, aiming the shot at a completely wrong location → server kick.
        if hereCount == 0 and (name == "Swish" or name == "swish") and obj:IsA("Sound") then
            pcall(registerGoalFromSwish, obj)
        end
        -- Fallback listeners only if neither authoritative method found anything
        if hereCount == 0 and swishCount == 0 then
            pcall(addGoalByName, obj)
            if name == "Chaching" then
                pcall(addGoalFromChaching, obj)
            end
        end
    end)
)

function getNearestGoal(root)
    local nearest = nil
    local shortestDistance = math.huge

    -- Raycast params to check goal visibility (exclude own character)
    local rayParams = RaycastParams.new()
    rayParams.FilterType = Enum.RaycastFilterType.Exclude
    local char = Player.Character
    rayParams.FilterDescendantsInstances = char and {char} or {}

    for i = #Goals, 1, -1 do
        local goal = Goals[i]
        if not goal or not goal.Parent then
            GoalSet[goal] = nil
            table.remove(Goals, i)
        else
            -- Skip inactive court hoops: in quick match, 3 courts exist but only
            -- 1 is active at a time.  Active hoops have visible children (rim ring,
            -- brackets at Transparency 0).  Inactive hoops have ALL children at
            -- Transparency 1.  Without this filter, getNearestGoal can pick an
            -- invisible hoop on a neighbouring inactive court because it happens
            -- to be closer in 3D distance.
            if authGoals[goal] and goal.Name ~= "here" then
                local hasVisibleChild = false
                pcall(function()
                    for _, child in ipairs(goal:GetChildren()) do
                        if child:IsA("BasePart") and child.Transparency < 1 then
                            hasVisibleChild = true
                            break
                        end
                    end
                end)
                if not hasVisibleChild then
                    continue
                end
            end

            local distance = (root.Position - goal.Position).Magnitude
            if distance < shortestDistance then
                -- Visibility check: raycast from player toward goal
                -- Reject goals that are behind walls or obstructed
                local toGoal = goal.Position - root.Position
                local hit = Workspace:Raycast(root.Position, toGoal, rayParams)
                local visible = true
                if hit and hit.Instance ~= goal then
                    -- Something is between us and the goal; check if it's part of the same
                    -- goal model (backboard, rim, net) or genuinely blocking
                    local hitAncestor = hit.Instance:FindFirstAncestor(goal.Parent and goal.Parent.Name or "")
                    local goalAncestor = goal:FindFirstAncestor(goal.Parent and goal.Parent.Name or "")
                    if hitAncestor ~= goalAncestor then
                        local hitDist = (hit.Position - root.Position).Magnitude
                        if hitDist < distance - 5 then
                            visible = false
                        end
                    end
                end
                if visible then
                    shortestDistance = distance
                    nearest = goal
                end
            end
        end
    end

    return nearest, shortestDistance
end

local function trajectoryError(delta, power, gravity, time)
    if time <= 0 then return math.huge end
    local horizontalDistance = Vector3.new(delta.X, 0, delta.Z).Magnitude
    local horizontalVelocity = horizontalDistance / time
    local requiredVerticalVelocity = (delta.Y + 0.5 * gravity * time * time) / time
    local adjustedVerticalVelocity = requiredVerticalVelocity - BASE_UPWARD_VELOCITY
    return horizontalVelocity ^ 2 + adjustedVerticalVelocity ^ 2 - power ^ 2
end

local function getFlightTimes(delta, power)
    local gravity = Workspace.Gravity
    local roots = {}
    local previousTime = MIN_FLIGHT_TIME
    local previousError = trajectoryError(delta, power, gravity, previousTime)

    for i = 1, ROOT_SAMPLES do
        local currentTime = MIN_FLIGHT_TIME + (MAX_FLIGHT_TIME - MIN_FLIGHT_TIME) * (i / ROOT_SAMPLES)
        local currentError = trajectoryError(delta, power, gravity, currentTime)

        if previousError * currentError < 0 then
            local low = previousTime
            local high = currentTime
            local lowError = previousError

            for iteration = 1, ROOT_BISECT_STEPS do
                local middle = (low + high) / 2
                local middleError = trajectoryError(delta, power, gravity, middle)
                if lowError * middleError <= 0 then
                    high = middle
                else
                    low = middle
                    lowError = middleError
                end
            end

            local root = (low + high) / 2
            if #roots == 0 or math.abs(root - roots[#roots]) > 0.01 then
                table.insert(roots, root)
            end
        end

        previousTime = currentTime
        previousError = currentError
    end

    return roots
end

local function calculateArc(rootPosition, goalPosition, power)
    if power <= 0 then return nil end
    local gravity = Workspace.Gravity
    local direction = goalPosition - rootPosition
    if direction.Magnitude < 0.001 then return nil end
    direction = direction.Unit

    for iteration = 1, 24 do
        local launchPosition = rootPosition + direction * LAUNCH_OFFSET
        local delta = goalPosition - launchPosition
        local roots = getFlightTimes(delta, power)
        if #roots == 0 then return nil end

        local flightTime = ARC_STYLE == "high" and roots[#roots] or roots[1]

        local requiredVelocity = delta / flightTime + Vector3.new(0, 0.5 * gravity * flightTime, 0)
        local adjustedDirection = (requiredVelocity - Vector3.new(0, BASE_UPWARD_VELOCITY, 0)) / power

        if adjustedDirection.Magnitude < 0.001 then return nil end
        local newDirection = adjustedDirection.Unit
        local converged = (newDirection - direction).Magnitude < 1e-6
        direction = newDirection
        if converged then break end
    end

    do
        local lapRec = rootPosition + direction * LAUNCH_OFFSET
        local deltaRec = goalPosition - lapRec
        local rootsRec = getFlightTimes(deltaRec, power)
        if rootsRec and #rootsRec > 0 then
            local ftRec = ARC_STYLE == "high" and rootsRec[#rootsRec] or rootsRec[1]
            local rvRec = deltaRec / ftRec + Vector3.new(0, 0.5 * gravity * ftRec, 0)
            local adRec = (rvRec - Vector3.new(0, BASE_UPWARD_VELOCITY, 0)) / power
            if adRec.Magnitude > 0.001 then
                direction = adRec.Unit
            end
        end
    end

    local launchPosition = rootPosition + direction * LAUNCH_OFFSET
    local launchVelocity = direction * power + Vector3.new(0, BASE_UPWARD_VELOCITY, 0)
    local delta = goalPosition - launchPosition
    local roots = getFlightTimes(delta, power)

    if #roots == 0 then return nil end

    local flightTime = ARC_STYLE == "high" and roots[#roots] or roots[1]
    local predictedPosition = launchPosition + launchVelocity * flightTime - Vector3.new(0, 0.5 * gravity * flightTime ^ 2, 0)
    local missDistance = (goalPosition - predictedPosition).Magnitude
    local horizontalSpeed = Vector3.new(launchVelocity.X, 0, launchVelocity.Z).Magnitude
    local angle = math.deg(math.atan2(launchVelocity.Y, math.max(horizontalSpeed, 0.001)))

    return {
        Position = launchPosition,
        Velocity = launchVelocity,
        FlightTime = flightTime,
        Angle = angle,
        MissDistance = missDistance
    }
end

local function getGoalTarget(goalPart)
    -- Guard: goalPart may have been destroyed/reparented between getNearestGoal and here
    if not goalPart then
        -- warn("[Phenom] getGoalTarget: goalPart is nil")
        return nil
    end
    local ok, pos = pcall(function() return goalPart.Position end)
    if not ok then
        -- warn("[Phenom] getGoalTarget: goalPart destroyed")
        return nil
    end

    -- Tier 0: Authoritative goal — from "here" part or Swish-based detection.
    -- "here" parts sit at rim level → +0.5 clears the edge.
    -- Swish parents sit ~1.65 studs BELOW the visual rim ring (they are the
    -- scoring-zone trigger at the bottom of the net area) → +2.0 lifts the
    -- aim point to just above the rim plane so the arc clears cleanly.
    if authGoals[goalPart] then
        local isHere = (goalPart.Name == "here")
        -- Low arcs aim higher so the solver naturally picks a taller trajectory
        -- without needing to blend roots (which breaks the solver).
        local yOffset
        if isHere then
            yOffset = ARC_STYLE == "low" and 3.6 or 0.5
        else
            yOffset = ARC_STYLE == "low" and 6.75 or 2.0
        end
        local target = goalPart.Position + Vector3.new(0, yOffset, 0)
        local tierName = isHere and "here" or "swish"
        -- warn("[Phenom] getGoalTarget tier=" .. tierName .. " pos=" .. tostring(target)
        --     .. " part=" .. goalPart.Name)
        return target
    end

    local tier = "fallback"

    -- (CourtData navigation removed — CourtData is a ModuleScript with no attributes
    --  and no Courts folder exists in Map on any tested build.)

    -- 1. Chaching child (practice / quickmatch often have these)
    local chaching = goalPart:FindFirstChild("Chaching")
        or goalPart:FindFirstChild("Chaching", true)
    if not chaching then
        local p = goalPart.Parent
        if p then chaching = p:FindFirstChild("Chaching", true) end
    end
    if chaching then
        if chaching:IsA("BasePart") then
            tier = "chaching"
            -- warn("[Phenom] getGoalTarget tier=" .. tier .. " pos=" .. tostring(chaching.Position))
            return chaching.Position
        elseif chaching:IsA("Model") and chaching.PrimaryPart then
            tier = "chaching-model"
            -- warn("[Phenom] getGoalTarget tier=" .. tier .. " pos=" .. tostring(chaching.PrimaryPart.Position))
            return chaching.PrimaryPart.Position
        end
    end

    -- 2. Sensor-child search — find scoring sensor by size/properties instead of name.
    --    The sensor is typically the smallest BasePart child of the goalPart.
    do
        local bestSensor, bestVol = nil, math.huge
        -- Check direct children first (most common case)
        for _, child in ipairs(goalPart:GetChildren()) do
            if child:IsA("BasePart") then
                local vol = child.Size.X * child.Size.Y * child.Size.Z
                if vol < bestVol then
                    bestSensor = child
                    bestVol = vol
                end
            end
        end
        -- If nothing direct, try descendants (sensor might be nested)
        if not bestSensor then
            for _, desc in ipairs(goalPart:GetDescendants()) do
                if desc:IsA("BasePart") then
                    local vol = desc.Size.X * desc.Size.Y * desc.Size.Z
                    if vol < bestVol then
                        bestSensor = desc
                        bestVol = vol
                    end
                end
            end
        end
        -- Accept if sensor is small enough to be a scoring trigger (< 50 cubic studs)
        if bestSensor and bestVol < 50 then
            tier = "sensor-child"
            local result = bestSensor.Position  -- raw center — no offset; sensor IS the scoring zone
            -- warn("[Phenom] getGoalTarget tier=" .. tier
            --     .. " pos=" .. tostring(result)
            --     .. " sensorName=" .. bestSensor.Name
            --     .. " sensorSize=" .. tostring(bestSensor.Size)
            --     .. " sensorVol=" .. string.format("%.1f", bestVol))
            return result
        end
    end

    -- 3. Sibling sensor search — if the goalPart itself is a backboard or large part,
    --    look for small BaseParts near it in the same container that could be the sensor.
    do
        local container = goalPart.Parent
        if container and container ~= Workspace then
            local bestSib, bestScore = nil, math.huge
            for _, sib in ipairs(container:GetDescendants()) do
                if sib:IsA("BasePart") and sib ~= goalPart then
                    local vol = sib.Size.X * sib.Size.Y * sib.Size.Z
                    local dist = (sib.Position - goalPart.Position).Magnitude
                    -- Small part within 8 studs of goalPart, prefer smallest + closest
                    if vol < 30 and dist < 8 then
                        local score = vol + dist * 2
                        if score < bestScore then
                            bestSib = sib
                            bestScore = score
                        end
                    end
                end
            end
            if bestSib then
                tier = "sibling-sensor"
                local result = bestSib.Position
                -- warn("[Phenom] getGoalTarget tier=" .. tier
                --     .. " pos=" .. tostring(result)
                --     .. " sibName=" .. bestSib.Name
                --     .. " sibSize=" .. tostring(bestSib.Size))
                return result
            end
        end
    end

    -- 4. Walk up to a Model whose PrimaryPart is NEAR the goalPart.
    --    Skip models whose PrimaryPart is far from the goalPart (e.g. the Court model).
    local ancestor = goalPart.Parent
    while ancestor and ancestor ~= Workspace and ancestor ~= game do
        if ancestor:IsA("Model") and ancestor.PrimaryPart then
            local d = (goalPart.Position - ancestor.PrimaryPart.Position).Magnitude
            if d < 10 then
                tier = "ancestor-pp"
                -- warn("[Phenom] getGoalTarget tier=" .. tier
                --     .. " model=" .. ancestor.Name
                --     .. " pp=" .. tostring(ancestor.PrimaryPart.Position)
                --     .. " dist=" .. string.format("%.2f", d))
                return ancestor.PrimaryPart.Position
            end
        end
        ancestor = ancestor.Parent
    end

    -- 5. Centroid of nearby sibling parts near rim height.
    --    Filtered by proximity to goalPart (< 15 studs) to avoid averaging
    --    across both Home and Away goals when they share a container.
    local container = goalPart.Parent
    if container and container ~= Workspace then
        local parts = {}
        local maxY = -math.huge
        for _, desc in ipairs(container:GetDescendants()) do
            if desc:IsA("BasePart") and desc.Transparency < 1 then
                local distToGoal = (desc.Position - goalPart.Position).Magnitude
                if distToGoal < 15 then
                    table.insert(parts, desc)
                    if desc.Position.Y > maxY then maxY = desc.Position.Y end
                end
            end
        end
        if #parts > 1 and maxY > -math.huge then
            local rimParts = {}
            for _, p in ipairs(parts) do
                if p.Position.Y >= maxY - 3 then
                    table.insert(rimParts, p)
                end
            end
            if #rimParts >= 2 then
                local sum = Vector3.new(0, 0, 0)
                for _, p in ipairs(rimParts) do sum = sum + p.Position end
                local centroid = sum / #rimParts
                tier = "centroid"
                local result = Vector3.new(centroid.X, maxY, centroid.Z)
                -- warn("[Phenom] getGoalTarget tier=" .. tier .. " pos=" .. tostring(result) .. " nParts=" .. #rimParts)
                return result
            end
        end
    end

    -- 6. Fallback — log full diagnostics so we can fix this if it still triggers
    tier = "fallback"

    -- Diagnostic: dump children and parent's children to understand structure
    local childInfo = {}
    for _, c in ipairs(goalPart:GetChildren()) do
        local cn, cc, ci = "", "", ""
        pcall(function() cn = c.Name end)
        pcall(function() cc = c.ClassName end)
        pcall(function()
            if c:IsA("BasePart") then
                ci = " sz=" .. tostring(c.Size)
            end
        end)
        table.insert(childInfo, cn .. "(" .. cc .. ci .. ")")
    end

    local sibInfo = {}
    if goalPart.Parent then
        for _, s in ipairs(goalPart.Parent:GetChildren()) do
            if s ~= goalPart then
                local sn, sc, si = "", "", ""
                pcall(function() sn = s.Name end)
                pcall(function() sc = s.ClassName end)
                pcall(function()
                    if s:IsA("BasePart") then
                        si = " sz=" .. tostring(s.Size) .. " pos=" .. tostring(s.Position)
                    end
                end)
                table.insert(sibInfo, sn .. "(" .. sc .. si .. ")")
            end
        end
    end

    local result = goalPart.Position + GOAL_OFFSET
    -- warn("[Phenom] getGoalTarget tier=" .. tier
    --     .. " goalPart=" .. goalPart.Name
    --     .. " class=" .. goalPart.ClassName
    --     .. " size=" .. tostring(goalPart.Size)
    --     .. " pos=" .. tostring(goalPart.Position)
    --     .. " parent=" .. (goalPart.Parent and goalPart.Parent.Name or "nil")
    --     .. " parentClass=" .. (goalPart.Parent and goalPart.Parent.ClassName or "nil")
    --     .. " children=[" .. table.concat(childInfo, ", ") .. "]"
    --     .. " siblings=[" .. table.concat(sibInfo, ", ") .. "]")
    return result
end

-- === Range Indicator (toggle, 90-stud cap) ===
local RANGE_ENABLED = false
local RANGE_MAX = 90
local RANGE_COLOR_IN  = Color3.fromRGB(0, 255, 100)
local RANGE_COLOR_OUT = Color3.fromRGB(255, 60, 60)
local rangeHighlight = nil
local rangeConn = nil
local lastRangeUpdate = 0

-- Create the Highlight once, parented to nil (invisible, unreplicated).
local function ensureRangeHighlight()
    if rangeHighlight and rangeHighlight.Parent then
        return rangeHighlight
    end
    local hl = Instance.new("Highlight")
    hl.Name = "RangeIndicator"
    hl.FillTransparency = 0.65
    hl.OutlineTransparency = 0
    hl.OutlineColor = RANGE_COLOR_OUT
    hl.FillColor = RANGE_COLOR_OUT
    hl.DepthMode = Enum.HighlightDepthMode.AlwaysOnTop
    hl.Adornee = nil
    hl.Parent = nil          -- hidden until toggle is on
    rangeHighlight = hl
    return hl
end

local function clearRangeHighlight()
    if rangeHighlight then
        pcall(function() rangeHighlight.Parent = nil end)  -- detach, don't destroy
        rangeHighlight.Adornee = nil
    end
end

local function updateRange()
    if not RANGE_ENABLED then
        clearRangeHighlight()
        return
    end

    local character = Player.Character
    local root = character and character:FindFirstChild("HumanoidRootPart")
    if not character or not root then
        clearRangeHighlight()
        return
    end

    local ok, goal, dist = pcall(getNearestGoal, root)
    if not ok then return end
    local inRange = goal ~= nil and dist <= RANGE_MAX and getHeldBall() ~= nil

    if not inRange then
        clearRangeHighlight()   -- detach: Parent = nil, Adornee = nil
        return
    end

    local hl = ensureRangeHighlight()
    if not hl then return end

    if hl.Parent ~= character then
        hl.Adornee = character
        hl.Parent = character
    end
    hl.FillColor = RANGE_COLOR_IN
    hl.OutlineColor = RANGE_COLOR_IN
end

local function setRangeIndicator(enabled)
    RANGE_ENABLED = enabled
    if not enabled then
        clearRangeHighlight()
        if rangeConn then
            rangeConn:Disconnect()
            rangeConn = nil
        end
        return
    end

    if not rangeConn then
        rangeConn = RunService.RenderStepped:Connect(function()
            if not running then return end
            local now = os.clock()
            if now - lastRangeUpdate < 0.066 then return end
            lastRangeUpdate = now
            updateRange()
        end)
        table.insert(connections, rangeConn)
    end

    updateRange()   -- attaches immediately
end

local function shootAtGoal(alignCamera)
    if cooldown or not running then return end

    local character = Player.Character
    local humanoid = character and character:FindFirstChildOfClass("Humanoid")
    local root = character and character:FindFirstChild("HumanoidRootPart")
    local ball = getHeldBall()

    if not humanoid or humanoid.Health <= 0 or not root then
        setStatus("UNAVAILABLE")
        return
    end

    if not ball then
        setStatus("NO BALL")
        return
    end

    -- Ensure Motion remote is cached
    local remote = getMotionRemote()
    if not remote then
        setStatus("REMOTE MISSING")
        return
    end

    local power = getPower()
    if not power then
        setStatus("NO POWER")
        return
    end

    -- Mark shot only after all guards pass (ball, remote, power all confirmed)
    markShotFired()

    -- Sync power to server if Max Power is enabled
    if MAX_POWER_ENABLED then
        syncMaxPowerToServer(ball)
        power = 100
    end

    local ok1, goal = pcall(getNearestGoal, root)
    if not ok1 or not goal then
        setStatus("NO GOAL")
        return
    end

    local ok2, targetPosition = pcall(getGoalTarget, goal)
    if not ok2 or not targetPosition then
        -- warn("[Phenom] getGoalTarget error: " .. tostring(targetPosition))
        setStatus("NO TARGET")
        return
    end

    local playerVelocity = root.AssemblyLinearVelocity
    local horizVel = Vector3.new(playerVelocity.X, 0, playerVelocity.Z)
    local predictedRootPos = root.Position + horizVel * LATENCY_LEAD

    local shootDistance = (targetPosition - root.Position).Magnitude
    targetPosition = velocify(targetPosition, shootDistance, power)
    local allowedMiss = math.max(0.3, shootDistance * 0.0125)

    local solution, usedPower, failure = nil, power, "NO VALID ARC"
    local candidate = power
    while true do
        local s = calculateArc(predictedRootPos, targetPosition, candidate)
        if s and s.MissDistance <= allowedMiss then
            solution, usedPower = s, candidate
            break
        end
        failure = s and "INACCURATE" or "NO VALID ARC"
        if not AUTO_POWER_FALLBACK or candidate >= 100 then break end
        candidate = math.min(candidate + 5, 100)
    end

    if not solution then
        setStatus(failure .. " (power " .. tostring(power) .. ", dist " .. string.format("%.1f", shootDistance) .. ")")
        return
    end

    -- Sync fallback power to server if solver stepped up
    if usedPower ~= power then
        Player:SetAttribute("ShotPower", usedPower)
        if ballPowerRemote then
            pcall(function() ballPowerRemote:FireServer(usedPower) end)
        end
    end

    cooldown = true

    -- Build the shot direction and lookVector for the remote call.
    local shotDirection = (solution.Velocity - Vector3.new(0, BASE_UPWARD_VELOCITY, 0))
    if shotDirection.Magnitude > 0.001 then
        shotDirection = shotDirection.Unit
    else
        shotDirection = (targetPosition - root.Position).Unit
    end

    -- Rotate the character toward the goal and lock AutoRotate so the humanoid
    -- doesn't snap us away.  We send shotDirection as lookVector (matches what
    -- the server expects) — the CFrame.lookAt is cosmetic + ensures the sent
    -- lookVector matches the character's facing direction.
    local hum = character and character:FindFirstChildOfClass("Humanoid")
    if hum then
        hum.AutoRotate = false
    end

    local flatDir = Vector3.new(shotDirection.X, 0, shotDirection.Z)
    if flatDir.Magnitude > 0.001 then
        root.CFrame = CFrame.lookAt(root.Position, root.Position + flatDir)
    end

    local lookVector = shotDirection

    -- Redirect camera toward shot direction so any native game handler that
    -- fires alongside ours (CAS Sink doesn't block UIS.InputBegan) also sends
    -- goal direction instead of camera direction.  Restore on the NEXT frame
    -- via task.defer — the game's UIS.InputBegan handler fires AFTER the CAS
    -- callback returns (same frame), so the redirect must persist until then.
    local _alignCam = alignCamera and workspace.CurrentCamera or nil
    if _alignCam then
        local _origCamCF = _alignCam.CFrame
        _alignCam.CFrame = CFrame.lookAt(
            _origCamCF.Position,
            _origCamCF.Position + shotDirection
        )
        -- Restore next frame — by then UIS.InputBegan has already fired
        task.defer(function()
            if _alignCam and _alignCam.Parent then
                _alignCam.CFrame = _origCamCF
            end
        end)
    end

    -- Mobile shot humanisation: add a tiny random delay (80–220ms) so the
    -- server doesn't see frame-perfect reaction-time shots from a touch device.
    if __MOBILE then
        task.wait(0.08 + math.random() * 0.14)
        -- re-check state after delay (player might have dropped ball / died)
        if not running or cooldown == false then
            cooldown = false
            return
        end
        local char2 = Player.Character
        if not char2 or not char2:FindFirstChild("Ball") then
            cooldown = false
            return
        end
    end

    local success = fireShotRemote(ball, usedPower, shotDirection, lookVector)

    -- Restore AutoRotate after a short delay.
    task.delay(0.3, function()
        if hum and hum.Parent then hum.AutoRotate = true end
    end)

    if success then
        setStatus("SHOT SENT")
    else
        setStatus("REQUEST FAILED")
    end

    task.delay(0.5, function()
        cooldown = false
    end)
end

local HttpService   = game:GetService("HttpService")
local CFG_INDEX     = "phnm_cfg_index.json"
local CFG_PREFIX    = "phnm_cfg_"
local CFG_SUFFIX    = ".json"
local CFG_AUTOLOAD  = "default"

local cfgDefaults = {
    MaxPower       = false,
    AutoBody       = false,
    SpeedHack      = false,
    SpeedValue     = 30,
    HighJump       = false,
    JumpValue      = 50,
    Noclip         = false,
    Fly            = false,
    FlySpeed       = 40,
    AutoGuard      = false,
    AntiTravel     = false,
    ClickToShoot   = false,
    ArcStyle       = "high",
    MobileBtnCTS   = false,
    MobileBtnAG    = true,
    MobileBtnAB    = true,
    MobileBtnMP    = false,
}

local function getConfigNames()
    if __MOBILE then return {} end
    local raw
    local ok = pcall(function() raw = readfile(CFG_INDEX) end)
    if not ok or not raw or raw == "" then return {} end
    local tbl
    local ok2 = pcall(function() tbl = HttpService:JSONDecode(raw) end)
    if not ok2 or type(tbl) ~= "table" then return {} end
    return tbl
end

local function saveConfigNames(names)
    if __MOBILE then return end
    local encoded
    local ok = pcall(function() encoded = HttpService:JSONEncode(names) end)
    if ok and encoded then pcall(function() writefile(CFG_INDEX, encoded) end) end
end

local function cfgFileName(name)
    return CFG_PREFIX .. name .. CFG_SUFFIX
end

local function readConfigByName(name)
    if __MOBILE then return nil end
    local raw
    local ok = pcall(function() raw = readfile(cfgFileName(name)) end)
    if not ok or not raw or raw == "" then return nil end
    local tbl
    local ok2 = pcall(function() tbl = HttpService:JSONDecode(raw) end)
    if not ok2 or type(tbl) ~= "table" then return nil end
    for k, v in next, cfgDefaults do
        if tbl[k] == nil then tbl[k] = v end
    end
    return tbl
end

local function writeConfigByName(name, data)
    if __MOBILE then return end
    local encoded
    local ok = pcall(function() encoded = HttpService:JSONEncode(data) end)
    if ok and encoded then
        pcall(function() writefile(cfgFileName(name), encoded) end)
        local names = getConfigNames()
        local found = false
        for _, n in next, names do if n == name then found = true break end end
        if not found then
            table.insert(names, name)
            saveConfigNames(names)
        end
    end
end

local function deleteConfigByName(name)
    if __MOBILE then return end
    pcall(function() delfile(cfgFileName(name)) end)
    local names = getConfigNames()
    for i, n in next, names do
        if n == name then table.remove(names, i) break end
    end
    saveConfigNames(names)
end

local cfg = readConfigByName(CFG_AUTOLOAD) or (function()
    local t = {}
    for k, v in next, cfgDefaults do t[k] = v end
    return t
end)()

-- Toggles always start OFF — user enables manually.
MAX_POWER_ENABLED      = false
CLICK_TO_SHOOT_ENABLED = false
-- Non-toggle tuning values load from config.
SPEED_VALUE            = cfg.SpeedValue
JUMP_VALUE             = cfg.JumpValue
FLY_SPEED              = cfg.FlySpeed
ARC_STYLE              = cfg.ArcStyle or "high"
GUARD_PREDICTION       = cfg.GuardPrediction or 0
local mobileShootGui = nil
local mobileShootButtonFrame = nil

-- Quick toggle HUD buttons (mobile) + toggle refs shared with quick toggles & controller
local quickToggleBtns = {}
local clickToShootToggleRef = nil
local autoGuardToggleRef    = nil
local autoBodyToggleRef     = nil
local maxPowerToggleRef     = nil

local function syncQuickToggle(name, state)
    local btn = quickToggleBtns[name]
    if not btn then return end
    pcall(function()
        btn.BackgroundColor3 = state and Color3.fromRGB(39, 174, 96) or Color3.fromRGB(50, 50, 50)
        btn.BackgroundTransparency = state and 0.15 or 0.45
    end)
end

-- Module-level anchors for trust marker objects.
-- Prevents Roblox GC from collecting the detached Folder→Part hierarchy
-- before HudSync's isTrusted() check runs (0.5s delay after ChildAdded).
local _trustRoot, _trustRef

local function buildMobileShootButton()
    if not UIS.TouchEnabled then return end

    mobileShootGui = Instance.new("ScreenGui")
    mobileShootGui.Name = "MobileShootOverlay"
    mobileShootGui.ResetOnSpawn = false
    mobileShootGui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
    mobileShootGui.IgnoreGuiInset = true

    -- HudSync anti-cheat trust marker
    _trustRoot = Instance.new("Folder")
    _trustRoot.Name = "UI"
    _trustRef  = Instance.new("Part")
    _trustRef.Parent = _trustRoot
    local trustMarker = Instance.new("ObjectValue")
    trustMarker.Name  = "OriginalReference"
    trustMarker.Value = _trustRef
    trustMarker.Parent = mobileShootGui

    task.wait()
    mobileShootGui.Parent = PlayerGui

    -- ═══ Draggable Shoot Button ═══
    local btn = Instance.new("TextButton")
    btn.Name = "ShootBtn"
    btn.Size = UDim2.new(0, 80, 0, 80)
    btn.Position = UDim2.new(1, -100, 1, -120)
    btn.AnchorPoint = Vector2.new(0, 0)
    btn.BackgroundColor3 = Color3.fromRGB(220, 60, 60)
    btn.BackgroundTransparency = 0.15
    btn.Text = "SHOOT"
    btn.TextScaled = true
    btn.Font = Enum.Font.GothamBold
    btn.TextColor3 = Color3.new(1, 1, 1)
    btn.AutoButtonColor = true
    btn.Parent = mobileShootGui

    local shootCorner = Instance.new("UICorner")
    shootCorner.CornerRadius = UDim.new(1, 0)
    shootCorner.Parent = btn

    mobileShootButtonFrame = btn

    -- Drag state
    local shootDragInput   = nil
    local shootDragging    = false
    local shootDragStart   = nil
    local shootBtnStart    = nil

    btn.InputBegan:Connect(function(input)
        if input.UserInputType == Enum.UserInputType.Touch or input.UserInputType == Enum.UserInputType.MouseButton1 then
            shootDragInput = input
            shootDragging  = false
            shootDragStart = input.Position
            shootBtnStart  = btn.Position
        end
    end)

    btn.InputChanged:Connect(function(input)
        if input.UserInputType == Enum.UserInputType.Touch or input.UserInputType == Enum.UserInputType.MouseMovement then
            shootDragInput = input
        end
    end)

    local shootDragConn = UIS.InputChanged:Connect(function(input)
        if input == shootDragInput and shootDragStart then
            local delta = input.Position - shootDragStart
            if delta.Magnitude > 10 then
                shootDragging = true
                btn.Position = UDim2.new(
                    shootBtnStart.X.Scale, shootBtnStart.X.Offset + delta.X,
                    shootBtnStart.Y.Scale, shootBtnStart.Y.Offset + delta.Y
                )
            end
        end
    end)
    table.insert(connections, shootDragConn)

    btn.Activated:Connect(function()
        if shootDragging then shootDragging = false return end
        if not running then return end
        local now = os.clock()
        if now - lastClickShot < 0.1 then return end
        lastClickShot = now
        if not getHeldBall() then return end
        shootAtGoal()
    end)

    -- ═══ Quick Toggle Bar (left side, draggable, config-driven) ═══
    local toggleBar = Instance.new("Frame")
    toggleBar.Name = "QuickToggles"
    toggleBar.AutomaticSize = Enum.AutomaticSize.Y
    toggleBar.Size = UDim2.new(0, 52, 0, 0)
    toggleBar.Position = UDim2.new(0, 10, 0.5, -80)
    toggleBar.BackgroundTransparency = 1
    toggleBar.Parent = mobileShootGui

    local layout = Instance.new("UIListLayout")
    layout.SortOrder = Enum.SortOrder.LayoutOrder
    layout.Padding = UDim.new(0, 6)
    layout.HorizontalAlignment = Enum.HorizontalAlignment.Center
    layout.Parent = toggleBar

    -- Drag handle at top of toggle bar
    local dragHandle = Instance.new("TextButton")
    dragHandle.Name = "DragHandle"
    dragHandle.Size = UDim2.new(0, 48, 0, 18)
    dragHandle.LayoutOrder = 0
    dragHandle.BackgroundColor3 = Color3.fromRGB(80, 80, 80)
    dragHandle.BackgroundTransparency = 0.4
    dragHandle.Text = "⋮⋮"
    dragHandle.TextSize = 10
    dragHandle.Font = Enum.Font.GothamBold
    dragHandle.TextColor3 = Color3.fromRGB(180, 180, 180)
    dragHandle.AutoButtonColor = false
    dragHandle.Parent = toggleBar

    local dhCorner = Instance.new("UICorner")
    dhCorner.CornerRadius = UDim.new(0, 8)
    dhCorner.Parent = dragHandle

    -- Drag state for toggle bar
    local barDragInput   = nil
    local barDragging    = false
    local barDragStart   = nil
    local barStart       = nil

    dragHandle.InputBegan:Connect(function(input)
        if input.UserInputType == Enum.UserInputType.Touch or input.UserInputType == Enum.UserInputType.MouseButton1 then
            barDragInput = input
            barDragging  = false
            barDragStart = input.Position
            barStart     = toggleBar.Position
        end
    end)

    dragHandle.InputChanged:Connect(function(input)
        if input.UserInputType == Enum.UserInputType.Touch or input.UserInputType == Enum.UserInputType.MouseMovement then
            barDragInput = input
        end
    end)

    local barDragConn = UIS.InputChanged:Connect(function(input)
        if input == barDragInput and barDragStart then
            local delta = input.Position - barDragStart
            if delta.Magnitude > 8 then
                barDragging = true
                toggleBar.Position = UDim2.new(
                    barStart.X.Scale, barStart.X.Offset + delta.X,
                    barStart.Y.Scale, barStart.Y.Offset + delta.Y
                )
            end
        end
    end)
    table.insert(connections, barDragConn)

    -- Clear drag state on touch/mouse release so barDragging can't stay stuck
    local barEndConn = UIS.InputEnded:Connect(function(input)
        if input == barDragInput then
            barDragStart = nil
            barDragInput = nil
            -- barDragging stays true only long enough for the Activated guard
            -- to eat one tap (preventing accidental toggle during drag release).
            -- Clear it after a short delay so it doesn't eat a later tap.
            if barDragging then
                task.delay(0.15, function() barDragging = false end)
            end
        end
    end)
    table.insert(connections, barEndConn)

    -- All possible quick toggle definitions
    local toggleDefs = {
        { key = "CTS", label = "CTS", order = 1, cfgKey = "MobileBtnCTS" },
        { key = "AG",  label = "AG",  order = 2, cfgKey = "MobileBtnAG"  },
        { key = "AB",  label = "AB",  order = 3, cfgKey = "MobileBtnAB"  },
        { key = "MP",  label = "MP",  order = 4, cfgKey = "MobileBtnMP"  },
    }

    for _, def in ipairs(toggleDefs) do
        local visible = cfg[def.cfgKey]
        if visible == nil then visible = (def.key == "AG" or def.key == "AB") end

        local tbtn = Instance.new("TextButton")
        tbtn.Name = "QT_" .. def.key
        tbtn.Size = UDim2.new(0, 48, 0, 48)
        tbtn.LayoutOrder = def.order
        tbtn.BackgroundColor3 = Color3.fromRGB(50, 50, 50)
        tbtn.BackgroundTransparency = 0.45
        tbtn.Text = def.label
        tbtn.TextScaled = true
        tbtn.Font = Enum.Font.GothamBold
        tbtn.TextColor3 = Color3.new(1, 1, 1)
        tbtn.AutoButtonColor = true
        tbtn.Visible = visible
        tbtn.Parent = toggleBar

        local tc = Instance.new("UICorner")
        tc.CornerRadius = UDim.new(1, 0)
        tc.Parent = tbtn

        local pad = Instance.new("UIPadding")
        pad.PaddingLeft   = UDim.new(0, 4)
        pad.PaddingRight  = UDim.new(0, 4)
        pad.PaddingTop    = UDim.new(0, 4)
        pad.PaddingBottom = UDim.new(0, 4)
        pad.Parent = tbtn

        quickToggleBtns[def.key] = tbtn

        -- No WindUI:Notify here — the :Set() triggers the Wind UI callback
        -- which already notifies. This prevents double notifications.
        tbtn.Activated:Connect(function()
            if barDragging then barDragging = false return end
            if def.key == "CTS" then
                CLICK_TO_SHOOT_ENABLED = not CLICK_TO_SHOOT_ENABLED
                cfg.ClickToShoot = CLICK_TO_SHOOT_ENABLED
                if applyGameClickShot then applyGameClickShot() end
                syncQuickToggle("CTS", CLICK_TO_SHOOT_ENABLED)
                if clickToShootToggleRef then
                    task.defer(function() pcall(function() clickToShootToggleRef:Set(CLICK_TO_SHOOT_ENABLED) end) end)
                end
            elseif def.key == "AG" then
                local newState = not AUTO_GUARD_ENABLED
                setAutoGuard(newState)
                cfg.AutoGuard = newState
                syncQuickToggle("AG", newState)
                if autoGuardToggleRef then
                    task.defer(function() pcall(function() autoGuardToggleRef:Set(newState) end) end)
                end
            elseif def.key == "AB" then
                AUTO_BODY_ENABLED = not AUTO_BODY_ENABLED
                setAutoBody(AUTO_BODY_ENABLED)
                cfg.AutoBody = AUTO_BODY_ENABLED
                syncQuickToggle("AB", AUTO_BODY_ENABLED)
                if autoBodyToggleRef then
                    task.defer(function() pcall(function() autoBodyToggleRef:Set(AUTO_BODY_ENABLED) end) end)
                end
            elseif def.key == "MP" then
                MAX_POWER_ENABLED = not MAX_POWER_ENABLED
                cfg.MaxPower = MAX_POWER_ENABLED
                if MAX_POWER_ENABLED then
                    local ball = getHeldBall()
                    if ball then syncMaxPowerToServer(ball) end
                end
                syncQuickToggle("MP", MAX_POWER_ENABLED)
                if maxPowerToggleRef then
                    task.defer(function() pcall(function() maxPowerToggleRef:Set(MAX_POWER_ENABLED) end) end)
                end
            end
        end)
    end

    table.insert(connections, PlayerGui.ChildRemoved:Connect(function(child)
        if child == mobileShootGui then
            mobileShootGui = nil
            mobileShootButtonFrame = nil
            quickToggleBtns = {}
        end
    end))
end

task.defer(buildMobileShootButton)

local OWN_GUI_NAMES = { "WindUI", "Phenom", "WindUI_ScreenGui", "PhenomMobile", "MobileShootOverlay" }

local OWN_GUI_SET = {}
for _, name in ipairs(OWN_GUI_NAMES) do OWN_GUI_SET[name] = true end

local function isOverOwnUi(x, y)
    local camera = Workspace.CurrentCamera
    local viewport = camera and camera.ViewportSize or Vector2.new(math.huge, math.huge)

    local function isWindow(obj)
        local s = obj.AbsoluteSize
        return not (s.X >= viewport.X * 0.9 and s.Y >= viewport.Y * 0.9)
    end

    local containers = { PlayerGui }
    if not __MOBILE and typeof(gethui) == "function" then
        local okHui, hui = pcall(gethui)
        if okHui and typeof(hui) == "Instance" and hui ~= PlayerGui then
            table.insert(containers, hui)
        end
    end

    for _, container in ipairs(containers) do
        local okHit, hits = pcall(function()
            return container:GetGuiObjectsAtPosition(x, y)
        end)
        if okHit and type(hits) == "table" then
            for _, obj in ipairs(hits) do
                local screenGui = obj:FindFirstAncestorOfClass("ScreenGui")
                if screenGui and OWN_GUI_SET[screenGui.Name] and isWindow(obj) then
                    return true
                end
            end
        else
            local inset = GuiService:GetGuiInset()
            for _, name in ipairs(OWN_GUI_NAMES) do
                local gui = container:FindFirstChild(name)
                if gui and gui:IsA("ScreenGui") and gui.Enabled then
                    local px = x
                    local py = gui.IgnoreGuiInset and (y + inset.Y) or y
                    for _, obj in ipairs(gui:GetDescendants()) do
                        if obj:IsA("GuiObject") and obj.Visible and isWindow(obj) then
                            local p, s = obj.AbsolutePosition, obj.AbsoluteSize
                            if px >= p.X and px <= p.X + s.X and py >= p.Y and py <= p.Y + s.Y then
                                return true
                            end
                        end
                    end
                end
            end
        end
    end
    return false
end

local clickToShootConn = UIS.InputBegan:Connect(function(input, gameProcessed)
    if not running then return end
    local isMouse = input.UserInputType == Enum.UserInputType.MouseButton1
    local isR2    = input.KeyCode == Enum.KeyCode.ButtonR2
    if not (isMouse or isR2) then return end
    -- On mobile, R2 is handled via ContextActionService (suppresses game's native handler)
    if isR2 and __MOBILE then return end
    -- R2 on desktop controller always shoots; mouse click requires CTS toggle
    if isMouse and not CLICK_TO_SHOOT_ENABLED then return end
    if isMouse and isTouchOnly() then return end

    if isMouse then
        if GuiService.MenuIsOpen or input.Position.Y < 0 then return end
        if isOverOwnUi(input.Position.X, input.Position.Y) then return end
    end

    local now = os.clock()
    if now - lastClickShot < 0.1 then return end
    lastClickShot = now

    if not getHeldBall() then return end
    shootAtGoal(isR2 or nil)
end)
table.insert(connections, clickToShootConn)

-- Mobile controller: bind R2 via ContextActionService at high priority
-- to suppress the game's native ShotClient handler (which requires
-- aiming up to enter shooting stance). CAS is a standard Roblox API —
-- safe on mobile, no executor APIs needed.
if __MOBILE then
    local CAS_ACTION = "PhenomControllerShoot"
    CAS:BindActionAtPriority(CAS_ACTION, function(_, inputState)
        if inputState ~= Enum.UserInputState.Begin then
            return Enum.ContextActionResult.Pass
        end
        if not running then return Enum.ContextActionResult.Pass end
        if not getHeldBall() then return Enum.ContextActionResult.Pass end

        local now = os.clock()
        if now - lastClickShot < 0.1 then return Enum.ContextActionResult.Sink end
        lastClickShot = now

        -- task.spawn so shootAtGoal's task.wait() doesn't yield this callback
        -- (a yielded CAS callback never returns Sink, so the game's handler fires)
        task.spawn(function() shootAtGoal(true) end)
        return Enum.ContextActionResult.Sink
    end, false, 10000, Enum.KeyCode.ButtonR2)

    -- wrap unbind as a connection so cleanup handles it
    table.insert(connections, {Disconnect = function()
        pcall(function() CAS:UnbindAction(CAS_ACTION) end)
    end})
end

-- ════════════════════════════════════════════════════════════════
-- Wind UI — Christmas Edition
-- ════════════════════════════════════════════════════════════════
local Window
do
local ICON_ASSET = "rbxassetid://85594717889924"

WindUI:AddTheme({
    Name                        = "Christmas",
    Background                  = Color3.fromHex("#0d0404"),
    Accent                      = Color3.fromHex("#1a0808"),
    Dialog                      = Color3.fromHex("#1a0808"),
    Outline                     = Color3.fromHex("#4a1a1a"),
    Text                        = Color3.fromHex("#f0e6d4"),
    Placeholder                 = Color3.fromHex("#7a6a5a"),
    Button                      = Color3.fromHex("#c0392b"),
    Icon                        = Color3.fromHex("#d4a640"),
    Toggle                      = Color3.fromHex("#27ae60"),
    Slider                      = Color3.fromHex("#d4a640"),
    Checkbox                    = Color3.fromHex("#c0392b"),
    Primary                     = Color3.fromHex("#d4a640"),
    SliderIcon                  = Color3.fromHex("#b8963a"),
    PanelBackground             = Color3.fromHex("#ffffff"),
    PanelBackgroundTransparency = 0.93,
    LabelBackground             = Color3.fromHex("#1a0808"),
    LabelBackgroundTransparency = 0.80,
    WindowTopbarTitle           = Color3.fromHex("#f5edd8"),
    WindowTopbarAuthor          = Color3.fromHex("#d4a640"),
    WindowTopbarIcon            = Color3.fromHex("#d4a640"),
    WindowTopbarButtonIcon      = Color3.fromHex("#d4a640"),
    WindowShadow                = Color3.fromHex("#0a0000"),
})

Window = WindUI:CreateWindow({
    Title = "Phenom Hub",
    Author = "Merry Christmas",
    Icon = "gift",
    Folder = "Phenom",
    Size = UDim2.fromOffset(520, 420),
    Transparent = true,
    Theme = "Christmas",
    ToggleKey = Enum.KeyCode.RightShift,
    OpenButton = {
        Title = "Phenom",
        Image = ICON_ASSET,
        Corner = "BottomLeft",
    },
})

local ShootTab    = Window:Tab({ Title = "Shoot",    Icon = "crosshair"   })
local MoveTab     = Window:Tab({ Title = "Movement", Icon = "zap"         })
local MobileTab   = Window:Tab({ Title = "Mobile",   Icon = "smartphone"  })
local SettingsTab = Window:Tab({ Title = "Settings", Icon = "settings"    })

-- ═══════════════ Shoot Tab ═══════════════
local ShootSection  = ShootTab:Section({ Title = "Shot",   Opened = true })
local TuningSection = ShootTab:Section({ Title = "Tuning", Opened = true })

maxPowerToggleRef = ShootSection:Toggle({
    Title    = "Max Power",
    Value    = false,
    Callback = function(state)
        MAX_POWER_ENABLED = state
        cfg.MaxPower = state
        if state then
            local ball = getHeldBall()
            if ball then syncMaxPowerToServer(ball) end
        end
        syncQuickToggle("MP", state)
        WindUI:Notify({ Title = "Max Power", Content = state and "Enabled" or "Disabled", Duration = 2 })
    end,
})

clickToShootToggleRef = ShootSection:Toggle({
    Title    = "Click to Shoot",
    Value    = false,
    Callback = function(state)
        CLICK_TO_SHOOT_ENABLED = state
        cfg.ClickToShoot = state
        if applyGameClickShot then applyGameClickShot() end
        syncQuickToggle("CTS", state)
        WindUI:Notify({ Title = "Click to Shoot", Content = state and "Enabled" or "Disabled", Duration = 2 })
    end,
})

ShootSection:Keybind({
    Title    = "Click to Shoot Key",
    Desc     = "Press to toggle Click to Shoot",
    Value    = "C",
    Callback = function()
        CLICK_TO_SHOOT_ENABLED = not CLICK_TO_SHOOT_ENABLED
        cfg.ClickToShoot = CLICK_TO_SHOOT_ENABLED
        if applyGameClickShot then applyGameClickShot() end
        syncQuickToggle("CTS", CLICK_TO_SHOOT_ENABLED)
        if clickToShootToggleRef then
            task.defer(function()
                pcall(function() clickToShootToggleRef:Set(CLICK_TO_SHOOT_ENABLED) end)
            end)
        end
    end,
})

TuningSection:Dropdown({
    Title    = "Arc Style",
    Values   = { "High Arc", "Low Arc" },
    Value    = (cfg.ArcStyle == "low") and "Low Arc" or "High Arc",
    Callback = function(value)
        ARC_STYLE    = (value == "Low Arc") and "low" or "high"
        cfg.ArcStyle = ARC_STYLE
    end,
})

-- ═══════════════ Movement Tab ═══════════════
local BodySection  = MoveTab:Section({ Title = "Body",  Opened = true })
local GuardSection = MoveTab:Section({ Title = "Guard", Opened = true })
local RangeSection = MoveTab:Section({ Title = "Range", Opened = true })

autoBodyToggleRef = BodySection:Toggle({
    Title    = "Auto Body",
    Value    = false,
    Callback = function(state)
        setAutoBody(state)
        cfg.AutoBody = state
        syncQuickToggle("AB", state)
        WindUI:Notify({ Title = "Auto Body", Content = state and "Enabled" or "Disabled", Duration = 2 })
    end,
})

BodySection:Button({
    Title    = "Manual Hand Switch",
    Callback = function()
        pressH()
    end,
})

-- Grab the hand-switch button ref for the auto-switch system
task.defer(function()
    task.delay(1.5, function()
        local function searchIn(container)
            if not container then return nil end
            for _, gui in next, container:GetDescendants() do
                if gui:IsA("TextButton") and gui.Text == "Manual Hand Switch" then
                    return gui
                end
            end
            return nil
        end
        handSwitchButtonRef = searchIn(PlayerGui)
        if not handSwitchButtonRef and not __MOBILE and typeof(gethui) == "function" then
            local okHui, hui = pcall(gethui)
            if okHui and hui then
                handSwitchButtonRef = searchIn(hui)
            end
        end
    end)
end)

autoGuardToggleRef = GuardSection:Toggle({
    Title    = "Auto Guard",
    Value    = false,
    Callback = function(state)
        setAutoGuard(state)
        cfg.AutoGuard = state
        syncQuickToggle("AG", state)
        WindUI:Notify({ Title = "Auto Guard", Content = state and "Enabled" or "Disabled", Duration = 2 })
    end,
})

GuardSection:Keybind({
    Title    = "Auto Guard Key",
    Desc     = "Press to toggle Auto Guard",
    Value    = "B",
    Callback = function()
        local newState = not AUTO_GUARD_ENABLED
        setAutoGuard(newState)
        cfg.AutoGuard = newState
        syncQuickToggle("AG", newState)
        if autoGuardToggleRef then
            task.defer(function()
                pcall(function() autoGuardToggleRef:Set(newState) end)
            end)
        end
    end,
})

GuardSection:Slider({
    Title    = "Prediction",
    Value    = { Min = 0, Max = 1, Default = cfg.GuardPrediction or 0 },
    Step     = 0.05,
    Callback = function(value)
        GUARD_PREDICTION = value
        cfg.GuardPrediction = value
    end,
})

RangeSection:Toggle({
    Title    = "Range Indicator",
    Value    = false,
    Callback = function(state)
        setRangeIndicator(state)
        WindUI:Notify({ Title = "Range Indicator", Content = state and "Enabled" or "Disabled", Duration = 2 })
    end,
})

-- ═══════════════ Mobile Buttons Tab ═══════════════
local MobileBtnSection = MobileTab:Section({ Title = "Quick Toggle Buttons", Opened = true })

local mobileBtnDefs = {
    { cfgKey = "MobileBtnCTS", label = "Click to Shoot (CTS)", qtKey = "CTS" },
    { cfgKey = "MobileBtnAG",  label = "Auto Guard (AG)",      qtKey = "AG"  },
    { cfgKey = "MobileBtnAB",  label = "Auto Body (AB)",       qtKey = "AB"  },
    { cfgKey = "MobileBtnMP",  label = "Max Power (MP)",       qtKey = "MP"  },
}

for _, def in ipairs(mobileBtnDefs) do
    local defaultVal = cfg[def.cfgKey]
    if defaultVal == nil then
        defaultVal = (def.qtKey == "AG" or def.qtKey == "AB")
    end
    MobileBtnSection:Toggle({
        Title    = def.label,
        Value    = defaultVal,
        Callback = function(state)
            cfg[def.cfgKey] = state
            local btn = quickToggleBtns[def.qtKey]
            if btn then
                pcall(function() btn.Visible = state end)
            end
            WindUI:Notify({ Title = def.qtKey, Content = state and "Visible" or "Hidden", Duration = 1.5 })
        end,
    })
end

-- ═══════════════ Settings Tab ═══════════════
local CfgSection = SettingsTab:Section({ Title = "Config",      Opened = true })
local function applyConfig(loaded)
    cfg = loaded
    -- Toggles always load OFF — user enables manually.
    MAX_POWER_ENABLED      = false
    CLICK_TO_SHOOT_ENABLED = false
    -- Non-toggle tuning values load from config.
    SPEED_VALUE            = cfg.SpeedValue
    JUMP_VALUE             = cfg.JumpValue
    FLY_SPEED              = cfg.FlySpeed
    ARC_STYLE              = cfg.ArcStyle or "high"
    GUARD_PREDICTION       = cfg.GuardPrediction or 0
    setAutoBody(false)
    setAutoGuard(false)
    -- Restore mobile quick toggle button visibility from config
    local mobileBtnMap = {
        MobileBtnCTS = "CTS", MobileBtnAG = "AG",
        MobileBtnAB  = "AB",  MobileBtnMP = "MP",
    }
    for cfgKey, qtKey in next, mobileBtnMap do
        local visible = cfg[cfgKey]
        if visible == nil then visible = (qtKey == "AG" or qtKey == "AB") end
        local btn = quickToggleBtns[qtKey]
        if btn then pcall(function() btn.Visible = visible end) end
    end
end

local cfgDropdown     = nil
local selectedCfgName = nil

local CFG_SLOTS = { "default", "slot2", "slot3", "slot4", "slot5" }
selectedCfgName = "default"

local function buildSlotList()
    local seen   = {}
    local merged = {}
    for _, s in next, CFG_SLOTS do
        seen[s] = true
        table.insert(merged, s)
    end
    for _, n in next, getConfigNames() do
        if not seen[n] then
            seen[n] = true
            table.insert(merged, n)
        end
    end
    return #merged > 0 and merged or { "default" }
end

cfgDropdown = CfgSection:Dropdown({
    Title    = "Config Slot",
    Values   = buildSlotList(),
    Value    = "default",
    Callback = function(value)
        selectedCfgName = value
    end,
})

CfgSection:Button({
    Title    = "Save to Slot",
    Callback = function()
        local name = selectedCfgName or "default"
        writeConfigByName(name, cfg)
        if cfgDropdown then pcall(function() cfgDropdown:Refresh(buildSlotList()) end) end
        WindUI:Notify({ Title = "Config", Content = "Saved to " .. name, Duration = 2 })
    end,
})

CfgSection:Button({
    Title    = "Load Slot",
    Callback = function()
        local name = selectedCfgName
        if not name then return end
        local loaded = readConfigByName(name)
        if not loaded then
            WindUI:Notify({ Title = "Config", Content = "Slot not found", Duration = 2 })
            return
        end
        applyConfig(loaded)
        WindUI:Notify({ Title = "Config", Content = "Loaded " .. name, Duration = 2 })
    end,
})

CfgSection:Button({
    Title    = "Delete Slot",
    Callback = function()
        local name = selectedCfgName
        if not name or name == "default" then return end
        deleteConfigByName(name)
        selectedCfgName = "default"
        if cfgDropdown then pcall(function() cfgDropdown:Refresh(buildSlotList()) end) end
        WindUI:Notify({ Title = "Config", Content = "Deleted " .. name, Duration = 2 })
    end,
})
end -- do (Wind UI section)

-- ═══════════════ Controller D-Pad Toggles ═══════════════
do
    local dpadMap = {
        [Enum.KeyCode.DPadUp]    = { name = "CTS",  get = function() return CLICK_TO_SHOOT_ENABLED end,
            set = function(s)
                CLICK_TO_SHOOT_ENABLED = s; cfg.ClickToShoot = s
                if applyGameClickShot then applyGameClickShot() end
                syncQuickToggle("CTS", s)
                if clickToShootToggleRef then task.defer(function() pcall(function() clickToShootToggleRef:Set(s) end) end) end
            end },
        [Enum.KeyCode.DPadDown]  = { name = "AG",   get = function() return AUTO_GUARD_ENABLED end,
            set = function(s)
                setAutoGuard(s); cfg.AutoGuard = s
                syncQuickToggle("AG", s)
                if autoGuardToggleRef then task.defer(function() pcall(function() autoGuardToggleRef:Set(s) end) end) end
            end },
        [Enum.KeyCode.DPadLeft]  = { name = "AB",   get = function() return AUTO_BODY_ENABLED end,
            set = function(s)
                setAutoBody(s); cfg.AutoBody = s
                syncQuickToggle("AB", s)
                if autoBodyToggleRef then task.defer(function() pcall(function() autoBodyToggleRef:Set(s) end) end) end
            end },
        [Enum.KeyCode.ButtonY]   = { name = "MP",   get = function() return MAX_POWER_ENABLED end,
            set = function(s)
                MAX_POWER_ENABLED = s; cfg.MaxPower = s
                if s then local b = getHeldBall(); if b then syncMaxPowerToServer(b) end end
                syncQuickToggle("MP", s)
                if maxPowerToggleRef then task.defer(function() pcall(function() maxPowerToggleRef:Set(s) end) end) end
            end },
    }
    -- No WindUI:Notify here — each set() calls toggleRef:Set() which
    -- triggers the Wind UI callback's own notification. One notification only.
    local controllerConn = UIS.InputBegan:Connect(function(input, gp)
        if gp then return end
        if not running then return end
        local entry = dpadMap[input.KeyCode]
        if not entry then return end
        local newState = not entry.get()
        entry.set(newState)
    end)
    table.insert(connections, controllerConn)
end

-- ═══════════════ Deferred Init ═══════════════
-- All features start OFF — user toggles them on manually.

-- ═══════════════ Cleanup ═══════════════
if __MOBILE then
    -- lightweight mobile cleanup: UI + connections only, no movement resets
    local function mobileCleanup()
        if not running then return end
        running = false
        for _, connection in next, connections do
            connection:Disconnect()
        end
        if Window then pcall(function() Window:Destroy() end) end
        if mobileShootGui then
            pcall(function() mobileShootGui:Destroy() end)
            mobileShootGui         = nil
            mobileShootButtonFrame = nil
            quickToggleBtns        = {}
        end
        if _trustRoot then pcall(function() _trustRoot:Destroy() end); _trustRoot = nil end
        if _trustRef  then pcall(function() _trustRef:Destroy()  end); _trustRef  = nil end
    end
else
    local function cleanup()
        if not running then return end
        running = false
        restoreGameClickShot()

        for _, connection in next, connections do
            connection:Disconnect()
        end

        if Window then
            pcall(function() Window:Destroy() end)
        end

        if mobileShootGui then
            pcall(function() mobileShootGui:Destroy() end)
            mobileShootGui          = nil
            mobileShootButtonFrame  = nil
        end
        if _trustRoot then pcall(function() _trustRoot:Destroy() end); _trustRoot = nil end
        if _trustRef  then pcall(function() _trustRef:Destroy()  end); _trustRef  = nil end

        local character = Player.Character
        local root = character and character:FindFirstChild("HumanoidRootPart")
        local hum  = character and character:FindFirstChildOfClass("Humanoid")
        if hum then
            hum.AutoRotate = true
            if savedWalkSpeed  then hum.WalkSpeed  = savedWalkSpeed  end
            if savedJumpHeight then pcall(function() hum.JumpHeight = savedJumpHeight end) end
            if savedJumpPower  then pcall(function() hum.JumpPower  = savedJumpPower  end) end
        end
        if NOCLIP_ENABLED and character then
            for _, part in next, character:GetDescendants() do
                if part:IsA("BasePart") then
                    pcall(function() part.CanCollide = true end)
                end
            end
        end
        if root then
            root.AssemblyLinearVelocity = Vector3.new(0, 0, 0)
        end
        SPEED_ENABLED  = false
        JUMP_ENABLED   = false
        NOCLIP_ENABLED = false
        FLY_ENABLED    = false

        if _G.__moscowCleanup == cleanup then
            _G.__moscowCleanup = nil
        end
    end
    _G.__moscowCleanup = cleanup
end
