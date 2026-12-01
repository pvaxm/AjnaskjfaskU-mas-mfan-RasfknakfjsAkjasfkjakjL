local Blossom = loadstring(game:HttpGet("https://raw.githubusercontent.com/mmr1337/Blossom/refs/heads/main/Blossom.luau"))()

local Players = game:GetService("Players")
local UIS = game:GetService("UserInputService")
local GuiService = game:GetService("GuiService")
local Workspace = game:GetService("Workspace")
local Lighting = game:GetService("Lighting")
local RunService = game:GetService("RunService")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local VirtualInputManager = game:GetService("VirtualInputManager")

local Player = Players.LocalPlayer
local PlayerGui = Player:WaitForChild("PlayerGui")

if _G.__moscowCleanup then
    pcall(_G.__moscowCleanup)
end

local running = true
local cooldown = false
local connections = {}

local BASE_UPWARD_VELOCITY = 50
local LAUNCH_OFFSET = 5
-- FIX 2: GOAL_OFFSET increased from 0.5 → 2.5; getGoalTarget() (below) uses Chaching
-- position directly when available, falling back to goal.Position + GOAL_OFFSET.
local GOAL_OFFSET = Vector3.new(0, 2.5, 0)
local ARC_STYLE = "high"
-- Seconds of horizontal root velocity added to the launch position. The handler sends origin = HRP + dir*5,
-- so any lead puts the origin off that formula. 0 = exact match. Raise only if shots land short while moving.
local LATENCY_LEAD = 0
-- When the selected power cannot reach the goal (or the solved arc misses), try 5-power steps up to 100
-- and tell the server via BallPower before firing, instead of dropping the shot.
local AUTO_POWER_FALLBACK = true

-- CHANGE 1: Click to Shoot state
local CLICK_TO_SHOOT_ENABLED = false
local lastClickShot = 0

-- TouchEnabled is also true on touchscreen laptops and hybrids, which have a mouse. Only a device with
-- no mouse is treated as mobile, so Click to Shoot works with a mouse on those.
local function isTouchOnly()
    return UIS.TouchEnabled and not UIS.MouseEnabled
end

-- Mirrors the game's fireShot() token: LocalPlayer attribute "SK", ":", then server time in whole
-- milliseconds. Built per call so the 0.45s resend carries a fresh timestamp, as the game's does.
-- When "SK" is unset the game sends nil, so this does too.
local warnedNoShotKey = false
local function nextShotToken()
    local key = Player:GetAttribute("SK")
    if not key then
        if not warnedNoShotKey then
            warnedNoShotKey = true
            print("[Aural] Player attribute 'SK' is not set; shots go out with a nil token, same as the game's own fireShot()")
        end
        return nil
    end
    return key .. ":" .. math.floor(Workspace:GetServerTimeNow() * 1000)
end

local function fireShotRemote(remote, position, velocity, cameraCFrame, direction)
    return pcall(function()
        remote:FireServer(position, velocity, cameraCFrame, nil, direction, nextShotToken())
    end)
end

-- Click to Shoot ordering without any metamethod hook.
-- The game's InputBegan handler is connected before ours, so on one click its unaimed shot reaches the
-- server first and our aimed shot is the one ignored. While Click to Shoot is on, the game's connection
-- is disabled and a wrapper connection forwards every input to the game's original function, except
-- shot inputs (MouseButton1 / ButtonR2) while the ball is held. That keeps power, drop and dunk keys
-- working. When Click to Shoot is off the original connection is re-enabled, because the game's
-- foreignCaller() would otherwise see this script's frame on the stack and report it in argument 4.
-- Desktop only: mobile keeps the game's own touch path.
local GAME_SHOOT_SCRIPT_NAME = "ShootingClient" -- source: script path in your paste (StarterGui.ShootingClient)
local gameClickWrappers = {} -- [game's original handler function] = { conn = ..., wrapper = ... }
local clickShootNote = nil -- last diagnostic printed, so the poll loop does not repeat it every 0.5s

local function noteOnce(message)
    if clickShootNote == message then return end
    clickShootNote = message
    print("[Aural] Click to Shoot: " .. message)
end

local function restoreGameClickShot()
    for fn, entry in pairs(gameClickWrappers) do
        pcall(function() entry.wrapper:Disconnect() end)
        pcall(function() entry.conn:Enable() end)
        gameClickWrappers[fn] = nil
    end
    clickShootNote = nil
end

local function isShotInput(input)
    return input.UserInputType == Enum.UserInputType.MouseButton1
        or input.KeyCode == Enum.KeyCode.ButtonR2
end

-- A game closure is recognised by its script source (debug.info "s", the script's full name) or, as a
-- fallback, by the `script` global in its environment.
local function matchGameShootingFn(fn)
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

local function applyGameClickShot()
    if not (CLICK_TO_SHOOT_ENABLED and running) or isTouchOnly() then
        restoreGameClickShot()
        return
    end
    if type(getconnections) ~= "function" then
        noteOnce("this executor has no getconnections, so the game's own shot cannot be disabled")
        return
    end

    local conns
    local okScan = pcall(function() conns = getconnections(UIS.InputBegan) end)
    if not okScan or type(conns) ~= "table" then
        noteOnce("getconnections(UIS.InputBegan) failed")
        return
    end

    local otherSources, seen = {}, {}
    for _, conn in ipairs(conns) do
        local fn
        pcall(function() fn = conn.Function end)
        if type(fn) == "function" and not gameClickWrappers[fn] then
            local matched, src = matchGameShootingFn(fn)
            if matched then
                -- Wrap only if the original is really off; with both live the game's unaimed shot
                -- would fire first again.
                local okDisable = pcall(function() conn:Disable() end)
                local stillOn
                pcall(function() stillOn = conn.Enabled end)
                if okDisable and stillOn ~= true then
                    local wrapper = UIS.InputBegan:Connect(function(input, processed)
                        if CLICK_TO_SHOOT_ENABLED and running and isShotInput(input) then
                            local character = Player.Character
                            if character and character:FindFirstChild("Ball") then
                                return
                            end
                        end
                        fn(input, processed)
                    end)
                    gameClickWrappers[fn] = { conn = conn, wrapper = wrapper }
                else
                    pcall(function() conn:Enable() end)
                    noteOnce("found the game's InputBegan connection but Disable() did not take effect")
                end
            elseif type(src) == "string" and not seen[src] and #otherSources < 8 then
                seen[src] = true
                table.insert(otherSources, src:sub(1, 60))
            end
        end
    end

    if next(gameClickWrappers) == nil then
        noteOnce("no UIS.InputBegan connection matched '" .. GAME_SHOOT_SCRIPT_NAME
            .. "'. Sources seen: " .. (#otherSources > 0 and table.concat(otherSources, " | ") or "(none)")
            .. ". Set GAME_SHOOT_SCRIPT_NAME to the game's one; until then its own shot may still fire first")
    end
end

task.spawn(function()
    while running do
        applyGameClickShot()
        task.wait(0.5)
    end
end)

local MAX_FLIGHT_TIME = 4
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
local GUARD_WALK_SPEED = 26
local GUARD_JUMP_HEIGHT = 3
local HAND_SWITCH_COOLDOWN = 0.3
local HAND_SWITCH_DISTANCE_MARGIN = 0.5
local INVERT_HAND_DETECTION = false
local lastHandSwitch = 0

local JUMP_SHOT_ENABLED = false
local JUMP_SHOT_DELAY = 0.32
local jumpShotPending = false
local jumpShotToken = 0

local SPEED_ENABLED = false
local SPEED_VALUE = 30

local JUMP_ENABLED = false
local JUMP_VALUE = 50
local savedJumpHeight = nil
local savedJumpPower = nil

local NOCLIP_ENABLED = false

local DEBUG_GOALS = false  -- flip to true to print goal detection to console

local FLY_ENABLED = false
local FLY_SPEED = 40

local MAX_POWER_ENABLED = false
local ballPowerRemote = nil
local getHeldBall -- forward declaration: the task.spawn below calls it before its definition

-- MP-5: Upvalue injection state
-- The game's shooting.lua closure uses u130 (default 75) as shot power.
-- BallPower:FireServer only changes the server attribute; u130 is untouched.
-- We locate u130 via getgc() — find sendBallPower/u207 (they close over both
-- the BallPower RemoteEvent and u130), then debug.setupvalue to override it.
local _gamePowerFn  = nil  -- function whose upvalue list contains u130
local _gamePowerIdx = nil  -- index of u130 in that function's upvalue table

-- FIX MP-5: Functions defined BEFORE task.spawn to avoid forward-reference issues
-- when the executor resolves WaitForChild synchronously on a loaded game.
--
-- Walk every GC closure; find the one that closes over BOTH the BallPower RemoteEvent
-- (u220 in the game script) AND a numeric value in [10,100] (u130).
-- Uses pcall(function()...end) wrappers throughout — this executor enforces strict
-- single-argument pcall typing, so the multi-arg form is replaced with lambdas.
-- debug.getinfo is called with one argument only (executor does not accept the "what" string).
-- Upvalue iteration breaks on nil name instead of relying on info.nups.
local _lastGcScan = -math.huge
local GC_RESCAN_COOLDOWN = 5 -- a failed scan is not repeated for this many seconds

local function _findGamePowerUpvalue()
    if not ballPowerRemote then return false end
    if os.clock() - _lastGcScan < GC_RESCAN_COOLDOWN then return false end
    _lastGcScan = os.clock()
    local ok, gc = pcall(function() return getgc(true) end)
    if not ok or type(gc) ~= "table" then return false end

    for _, fn in ipairs(gc) do
        if type(fn) ~= "function" then continue end

        if iscclosure and iscclosure(fn) then continue end

        local hasRemote = false
        local numIdx    = nil
        pcall(function()
            local i = 1
            while true do
                local name, val = debug.getupvalue(fn, i)
                if name == nil then break end

                if typeof(val) == "Instance" and val:IsA("RemoteEvent") and val.Name == "BallPower" then
                    hasRemote = true
                elseif type(val) == "number" and val >= 10 and val <= 100 then
                    numIdx = i
                end
                i += 1
            end
        end)

        if hasRemote and numIdx then
            _gamePowerFn  = fn
            _gamePowerIdx = numIdx
            return true
        end
    end
    return false
end

local function _setGamePowerTo100()
    if not _gamePowerFn or not _gamePowerIdx then
        _findGamePowerUpvalue()
    end
    if _gamePowerFn and _gamePowerIdx then
        local fn, idx = _gamePowerFn, _gamePowerIdx
        pcall(function() debug.setupvalue(fn, idx, 100) end)
    end
end

local function syncMaxPowerToServer(ball)
    if not MAX_POWER_ENABLED or not ball then return end
    if not ballPowerRemote then return end
    -- FIX MP-5: Inject u130 = 100 into the game script's closure BEFORE firing the remote,
    -- so both the server attribute and the shot velocity formula are in sync.
    _setGamePowerTo100()
    pcall(function() ballPowerRemote:FireServer(100) end)
end

local detailsRemote = nil
local SPOOF_DETAILS = true

task.spawn(function()
    local remotes = ReplicatedStorage:WaitForChild("[Game] Remotes", 10)
    if remotes then
        ballPowerRemote = remotes:WaitForChild("BallPower", 10)
        -- FIX MP-1: If Max Power was enabled before the remote resolved, fire it now.
        -- FIX MP-5: Pre-cache u130 upvalue now that ballPowerRemote is resolved.
        --           _findGamePowerUpvalue needs ballPowerRemote to fingerprint the closure.
        _findGamePowerUpvalue()
        if MAX_POWER_ENABLED then
            local ball = getHeldBall()
            if ball then syncMaxPowerToServer(ball) end
        end
        local details = remotes:FindFirstChild("details")
        if details and details:IsA("RemoteFunction") then
            detailsRemote = details
            details.OnClientInvoke = function()
                local character = Player.Character
                local hum = character and character:FindFirstChildOfClass("Humanoid")
                local result = {
                    Name      = Player.Name,
                    WalkSpeed = SPOOF_DETAILS and 16 or (hum and hum.WalkSpeed or 16),
                    JumpPower = SPOOF_DETAILS and 50 or (hum and hum.JumpPower or 50),
                }
                for _, limb in next, {"Right Leg","Left Leg","Right Arm","Left Arm","Torso","Head"} do
                    local part = character and character:FindFirstChild(limb)
                    result[limb] = part and part.Size or Vector3.new(1,1,1)
                end
                return result
            end
        end
    end
end)

local function setStatus(message, color)
    print("[Aural] " .. tostring(message))
end

local oldGui = PlayerGui:FindFirstChild("Moscow") or PlayerGui:FindFirstChild("oblit hub lol") or PlayerGui:FindFirstChild("oblits silent aim lol") or PlayerGui:FindFirstChild("MoscowKeybinds")
if oldGui then
    oldGui:Destroy()
end

function getHeldBall()
    local character = Player.Character
    if not character then return nil end

    local ball = character:FindFirstChild("Ball")
    if ball and ball:IsA("BasePart") and ball:FindFirstChild("ShootRequest") then
        return ball
    end

    local playerFolder = Workspace:FindFirstChild(Player.Name)
    if playerFolder then
        ball = playerFolder:FindFirstChild("Ball")
        if ball and ball:IsA("BasePart") and ball:FindFirstChild("ShootRequest") then
            return ball
        end
    end

    local hrp = character:FindFirstChild("HumanoidRootPart")
    if hrp then
        for _, child in next, Workspace:GetChildren() do
            if child.Name == "Ball" and child:IsA("BasePart") then
                local lastPlayer = child:FindFirstChild("LastPlayer")
                if lastPlayer and lastPlayer.Value == Player.Name and child:FindFirstChild("ShootRequest") then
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

    local powerUI = PlayerGui:FindFirstChild("PowerUI")
    local frame = powerUI and powerUI:FindFirstChild("PowerFrame")
    local label = frame and frame:FindFirstChild("PowerLabel")

    if not label then
        return nil
    end

    local power = tonumber(label.Text)
    if not power then return nil end
    return math.clamp(power, 10, 100) -- handler clamps power to [10, 100]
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

local FPS_BOOST_ENABLED = false
local fpsSeen = setmetatable({}, { __mode = "k" })
local fpsRestores = {}
local fpsConnections = {}

local function record(obj, prop, value)
    local ok, old = pcall(function() return obj[prop] end)
    if ok then
        table.insert(fpsRestores, { obj = obj, prop = prop, value = old })
    end
    pcall(function() obj[prop] = value end)
end

local function stripInstance(obj)
    if not FPS_BOOST_ENABLED then return end
    if fpsSeen[obj] then return end

    if obj:IsA("BasePart") then
        local character = obj:FindFirstAncestorOfClass("Model")
        if character and character:FindFirstChildOfClass("Humanoid") then
            return
        end
    end

    pcall(function()
        if obj:IsA("BasePart") then
            fpsSeen[obj] = true
            record(obj, "CastShadow", false)
            record(obj, "Reflectance", 0)
            record(obj, "Material", Enum.Material.SmoothPlastic)
        elseif obj:IsA("Decal") or obj:IsA("Texture") then
            fpsSeen[obj] = true
            record(obj, "Transparency", 1)
        elseif obj:IsA("SurfaceAppearance") then
            fpsSeen[obj] = true
            record(obj, "ColorMap", "")
        elseif obj:IsA("ParticleEmitter") then
            fpsSeen[obj] = true
            record(obj, "Enabled", false)
        elseif obj:IsA("Trail") or obj:IsA("Beam") then
            fpsSeen[obj] = true
            record(obj, "Enabled", false)
        elseif obj:IsA("Fire") or obj:IsA("Smoke") or obj:IsA("Sparkles") then
            fpsSeen[obj] = true
            record(obj, "Enabled", false)
        elseif obj:IsA("PostEffect") then
            fpsSeen[obj] = true
            record(obj, "Enabled", false)
        elseif obj:IsA("Sky") or obj:IsA("Atmosphere") or obj:IsA("Clouds") then
            fpsSeen[obj] = true
            record(obj, "Parent", nil)
        end
    end)
end

local function killAnimations(character)
    if not FPS_BOOST_ENABLED or not character then return end
    for _, d in next, character:GetDescendants() do
        if d:IsA("Animator") then
            pcall(function() d:Destroy() end)
        end
    end
end

local function setQuality(level)
    pcall(function()
        settings().Rendering.QualityLevel = level
    end)
end

local function applyFpsBoost()
    if FPS_BOOST_ENABLED then return end
    FPS_BOOST_ENABLED = true

    record(Lighting, "GlobalShadows", false)
    record(Lighting, "FogEnd", 1000000)
    record(Lighting, "ShadowSoftness", 0)
    record(Lighting, "EnvironmentDiffuseScale", 0)
    record(Lighting, "EnvironmentSpecularScale", 0)
    pcall(function() Lighting.Technology = Enum.Technology.Voxel end)
    setQuality(Enum.QualityLevel.Level01)

    pcall(function()
        local terrain = Workspace:FindFirstChildOfClass("Terrain")
        if terrain then
            terrain.Decoration = false
        end
    end)

    for _, obj in next, Workspace:GetDescendants() do
        stripInstance(obj)
    end
    for _, obj in next, Lighting:GetDescendants() do
        stripInstance(obj)
    end

    for _, other in next, Players:GetPlayers() do
        if other ~= Player and other.Character then
            killAnimations(other.Character)
        end
    end

    table.insert(fpsConnections, Workspace.DescendantAdded:Connect(stripInstance))
    table.insert(fpsConnections, Lighting.DescendantAdded:Connect(stripInstance))
    table.insert(fpsConnections, Players.PlayerAdded:Connect(function(other)
        other.CharacterAdded:Connect(killAnimations)
    end))
    table.insert(fpsConnections, Player.CharacterAdded:Connect(function(character)
        killAnimations(character)
    end))
end

local function restoreFps()
    FPS_BOOST_ENABLED = false

    for _, connection in next, fpsConnections do
        pcall(function() connection:Disconnect() end)
    end
    fpsConnections = {}

    for i = #fpsRestores, 1, -1 do
        local entry = fpsRestores[i]
        pcall(function() entry.obj[entry.prop] = entry.value end)
        fpsRestores[i] = nil
    end

    fpsSeen = setmetatable({}, { __mode = "k" })
    setQuality(Enum.QualityLevel.Automatic)
end

local function setFpsBoost(enabled)
    if enabled == FPS_BOOST_ENABLED then return end

    if enabled then
        applyFpsBoost()
        setStatus("FPS BOOST ON")
    else
        restoreFps()
        setStatus("FPS BOOST OFF")
    end
end

local function onCharacter(character)
    -- The game's ShootingClient reruns on respawn, so the cached closure is stale.
    _gamePowerFn  = nil
    _gamePowerIdx = nil
    _lastGcScan   = -math.huge
    restoreGameClickShot() -- the game's script is recreated on respawn; the poll loop rewraps the new connection
    lastHandSwitch = 0
    jumpShotPending = false
    jumpShotToken = jumpShotToken + 1
    setupAntiTravel()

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

local function getNearestPlayer(root)
    local nearest = nil
    local shortest = math.huge

    for _, other in next, Players:GetPlayers() do
        if other ~= Player and isOpponent(other) and other.Character then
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

local function pressH()
    task.spawn(function()
        -- Try PC keypress first
        if keypress and keyrelease then
            keypress(0x48)
            task.wait(0.05)
            keyrelease(0x48)
            return
        end

        -- Mobile: tap the hand switch button via SendTouchEvent if we have a ref
        if handSwitchButtonRef and handSwitchButtonRef.Parent then
            local abs = handSwitchButtonRef.AbsolutePosition
            local size = handSwitchButtonRef.AbsoluteSize
            local tapX = abs.X + size.X / 2
            local tapY = abs.Y + size.Y / 2
            VirtualInputManager:SendTouchEvent(0, Vector2.new(tapX, tapY), true)
            task.wait(0.05)
            VirtualInputManager:SendTouchEvent(0, Vector2.new(tapX, tapY), false)
            return
        end

        -- Fallback: SendKeyEvent (PC executors without keypress)
        VirtualInputManager:SendKeyEvent(true, Enum.KeyCode.H, false, game)
        task.wait(0.05)
        VirtualInputManager:SendKeyEvent(false, Enum.KeyCode.H, false, game)
    end)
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
local getNearestGoal

local function updateGuard(dt, root, hum)
    if getHeldBall() then
        hum.WalkSpeed = savedWalkSpeed or 16
        hum.AutoRotate = true
        guardPoint = nil
        lastGuardTarget = nil
        return true
    end

    local holder, ball = getBallHolder()
    local holderCharacter = holder and holder.Character
    local holderRoot = holderCharacter and holderCharacter:FindFirstChild("HumanoidRootPart")

    if not holderRoot or not ball then
        guardPoint = nil
        lastGuardTarget = nil
        hum.WalkSpeed = savedWalkSpeed or 16
        hum.AutoRotate = true
        return false
    end

    local target = holderRoot.Position
    local distance = (root.Position - target).Magnitude

    guardPoint = target
    hum.WalkSpeed = GUARD_WALK_SPEED
    hum.AutoRotate = true

    if not lastGuardTarget
        or (lastGuardTarget - target).Magnitude > 2
        or os.clock() - lastGuardMoveAt >= 0.2 then
        lastGuardTarget = target
        lastGuardMoveAt = os.clock()
        hum:MoveTo(target)
    end

    local yGap = holderRoot.Position.Y - root.Position.Y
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
        setStatus("GUARD ON")
    else
        guardPoint = nil
        lastGuardTarget = nil
        if hum then
            hum.WalkSpeed = savedWalkSpeed or 16
            hum.AutoRotate = true
            if root then hum:MoveTo(root.Position) end
        end
        setStatus("READY")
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
        -- FIX HJ-2: Check UseJumpPower to set the correct property for this rig type.
        -- R15 (UseJumpPower = false) uses JumpHeight; R6/legacy (UseJumpPower = true) uses JumpPower.
        -- Setting both to the same value previously caused the R6 default-slider no-op (JumpPower 50 = default 50).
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

    if enabled then
        setStatus("AUTO BODY ON")
    else
        setStatus("READY")
    end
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

-- LS-3: Resilient goal detection — name-agnostic.
-- Original code matched obj.Name == "Part" exactly; any game update renaming the
-- goal model's root part breaks the scan entirely. New approach:
--   1. Broad name table covers common basketball-game goal part names.
--   2. ANY BasePart with a "Chaching" child is registered regardless of its name.
--   3. Chaching-ancestor walk: when a "Chaching" Instance exists deeper in the
--      hierarchy, we climb UP the tree to find the nearest BasePart and register
--      that — catches models where Chaching is grandchild or deeper.
-- DEBUG_GOALS = true prints every match and a full BasePart dump if nothing found.
local GOAL_PART_NAMES = {
    ["Goal"]        = true,
    ["GoalPost"]    = true,
    ["GoalPart"]    = true,
    ["GoalSensor"]  = true,
    ["GoalModel"]   = true,
    ["Hoop"]        = true,
    ["HoopPart"]    = true,
    ["HoopSensor"]  = true,
    ["Basket"]      = true,
    ["BasketPart"]  = true,
    ["Net"]         = true,
    ["NetPart"]     = true,
    ["Rim"]         = true,
    ["RimPart"]     = true,
    ["Sensor"]      = true,
    ["ScoreSensor"] = true,
    ["ScorePart"]   = true,
    ["BackBoard"]   = true,
}

local Goals   = {}
local GoalSet = {}

local function registerGoal(obj)
    if not obj or not obj:IsA("BasePart") then return end
    if GoalSet[obj] then return end
    GoalSet[obj] = true
    table.insert(Goals, obj)
    if DEBUG_GOALS then
        print("[LS] Goal registered: " .. obj:GetFullName())
    end
end

-- Name-based check: covers known names AND any BasePart whose direct
-- child is named "Chaching" (name-agnostic Chaching-child detection).
local function addGoalByName(obj)
    if not obj:IsA("BasePart") then return end
    if GOAL_PART_NAMES[obj.Name] then
        registerGoal(obj)
    elseif obj:FindFirstChild("Chaching") then
        registerGoal(obj)
    end
end

-- Chaching-ancestor walk: given the "Chaching" Instance itself, climb UP
-- the workspace tree until we hit a BasePart — that's the goal target.
-- Handles Chaching nested at any depth inside the goal model.
local function addGoalFromChaching(chaching)
    local parent = chaching.Parent
    while parent and parent ~= Workspace and parent ~= game do
        if parent:IsA("BasePart") then
            registerGoal(parent)
            return
        end
        parent = parent.Parent
    end
end

-- Initial scan: name-based pass
for _, obj in next, Workspace:GetDescendants() do
    addGoalByName(obj)
end

-- Initial scan: Chaching-ancestor pass (catches renamed goal parts)
for _, obj in next, Workspace:GetDescendants() do
    if obj.Name == "Chaching" then
        addGoalFromChaching(obj)
    end
end

if DEBUG_GOALS then
    print("[LS] Goal scan done. Found: " .. #Goals)
    if #Goals == 0 then
        warn("[LS] No goals detected. BasePart dump:")
        for _, obj in next, Workspace:GetDescendants() do
            if obj:IsA("BasePart") then
                print("  " .. obj:GetFullName())
            end
        end
    end
end

table.insert(connections,
    Workspace.DescendantAdded:Connect(function(obj)
        addGoalByName(obj)
        if obj.Name == "Chaching" then
            addGoalFromChaching(obj)
        end
    end)
)

function getNearestGoal(root)
    local nearest = nil
    local shortestDistance = math.huge

    for i = #Goals, 1, -1 do
        local goal = Goals[i]
        if not goal.Parent then
            GoalSet[goal] = nil
            table.remove(Goals, i)
        else
            local distance = (root.Position - goal.Position).Magnitude
            if distance < shortestDistance then
                shortestDistance = distance
                nearest = goal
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

    -- 24 iterations for robust convergence across all shot distances.
    for iteration = 1, 24 do
        local launchPosition = rootPosition + direction * LAUNCH_OFFSET
        local delta = goalPosition - launchPosition
        local roots = getFlightTimes(delta, power)
        if #roots == 0 then return nil end

        -- roots[1] = shorter flight time (lower/flatter arc).
        -- roots[#roots] = longer flight time (higher arc).
        -- Both are valid zero-crossings of trajectoryError — the trajectory physically
        -- reaches the goal at each root time. Never blend between them: any intermediate
        -- time is NOT a root, trajectoryError ≠ 0 there, and no valid trajectory exists.
        local flightTime = ARC_STYLE == "high" and roots[#roots] or roots[1]

        local requiredVelocity = delta / flightTime + Vector3.new(0, 0.5 * gravity * flightTime, 0)
        local adjustedDirection = (requiredVelocity - Vector3.new(0, BASE_UPWARD_VELOCITY, 0)) / power

        if adjustedDirection.Magnitude < 0.001 then return nil end
        local newDirection = adjustedDirection.Unit
        local converged = (newDirection - direction).Magnitude < 1e-6
        direction = newDirection
        if converged then break end
    end

    -- Reconciliation pass: the last solver iteration updated `direction`, which shifts
    -- launchPosition, which changes delta and the roots for the final missDistance check.
    -- One extra direction update from the final delta/flightTime closes that seam and
    -- drives missDistance to near zero regardless of shot distance.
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

    -- Select the valid root that matches the requested arc style.
    -- roots[1] = low/flat arc, roots[#roots] = high arc. Both are correct trajectories.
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

-- FIX 2: getGoalTarget resolves the actual hoop center.
-- The score sensor ("Chaching") is physically positioned at the inside of the hoop
-- — its world position IS the hoop center. Using it directly eliminates the guess
-- work of a fixed GOAL_OFFSET. Falls back to goal.Position + GOAL_OFFSET when no
-- Chaching BasePart is discoverable on this goal.
local function getGoalTarget(goalPart)
    -- Direct child search (addGoalByName path: Chaching is a direct child of goalPart)
    local chaching = goalPart:FindFirstChild("Chaching")
    if not chaching then
        -- Recursive search (addGoalFromChaching path: Chaching is deeper in the hierarchy)
        chaching = goalPart:FindFirstChild("Chaching", true)
    end
    if chaching then
        if chaching:IsA("BasePart") then
            return chaching.Position + Vector3.new(0, 0.5, 0)
        elseif chaching:IsA("Model") and chaching.PrimaryPart then
            return chaching.PrimaryPart.Position + Vector3.new(0, 0.5, 0)
        end
    end
    -- Also search the parent model (addGoalFromChaching case: goalPart is an ancestor,
    -- Chaching lives elsewhere under the same model root)
    local parent = goalPart.Parent
    if parent then
        local chachingInParent = parent:FindFirstChild("Chaching", true)
        if chachingInParent and chachingInParent:IsA("BasePart") then
            return chachingInParent.Position + Vector3.new(0, 0.5, 0)
        end
    end
    -- Fallback: use goal part position + standard offset
    return goalPart.Position + GOAL_OFFSET
end

local function shootAtGoal()
    if cooldown or not running then return end
    markShotFired()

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

    local remote = ball:FindFirstChild("ShootRequest")
    if not remote or not remote:IsA("RemoteEvent") then
        setStatus("REMOTE MISSING")
        return
    end

    local power = getPower()
    if not power then
        setStatus("NO POWER")
        return
    end

    local goal = getNearestGoal(root)
    if not goal then
        setStatus("NO GOAL")
        return
    end

    -- FIX 2: Use getGoalTarget() for Chaching-based hoop-center resolution.
    local targetPosition = getGoalTarget(goal)

    -- FIX 3: Account for player movement during network transit.
    -- When the shot is processed server-side (~80 ms after firing), the player has moved.
    -- We offset the solved launch position forward by velocity × latency so the arc
    -- is computed for where the player will actually be, not where they were.
    local playerVelocity = root.AssemblyLinearVelocity
    local horizVel = Vector3.new(playerVelocity.X, 0, playerVelocity.Z)
    local predictedRootPos = root.Position + horizVel * LATENCY_LEAD


    -- allowedMiss is a convergence guard: how far the solved trajectory may deviate from
    -- the goal and still be considered a valid shot. Solver floating-point error grows
    -- with shot distance, so we scale the threshold rather than using a fixed 0.3 stud
    -- limit that rejects valid long-range solutions.
    --   ≤ 20 studs → 0.30  |  30 studs → 0.37  |  40 studs → 0.50  |  50 studs → 0.62
    local shootDistance = (targetPosition - root.Position).Magnitude
    local allowedMiss = math.max(0.3, shootDistance * 0.0125)

    -- Solve at the selected power first. If no arc reaches the goal (or the arc misses by more than
    -- allowedMiss), retry at 5-power steps up to 100 instead of silently dropping the shot.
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

    -- Assumption, not verified: the server reads BallPower for its own checks, so keep it in step
    -- with the power actually used. The handler's own u18 upvalue is not changed here.
    if usedPower ~= power and ballPowerRemote then
        pcall(function() ballPowerRemote:FireServer(usedPower) end)
    end

    -- FIX MP-2: Fire BallPower remote immediately before the shot remote, not just at ball acquisition.
    -- This closes the window where the server resets power between ball pickup and shot.
    if MAX_POWER_ENABLED and ball then
        syncMaxPowerToServer(ball)
    end

    cooldown = true

    -- The game's shooting() -> fireShot() sends six arguments:
    --   FireServer(origin, velocity, camera.CFrame, foreignCaller(), direction, token)
    -- foreignCaller() returns nil when every stack frame belongs to the game's own script,
    -- so a legitimate shot sends nil there. Direction is the unit vector the velocity was built from.
    -- token is "<SK attribute>:<server time ms>", built by nextShotToken() inside fireShotRemote().
    local camera = Workspace.CurrentCamera
    local cameraCFrame = camera and camera.CFrame
    local shotDirection = (solution.Velocity - Vector3.new(0, BASE_UPWARD_VELOCITY, 0)).Unit

    local success, err = fireShotRemote(remote, solution.Position, solution.Velocity, cameraCFrame, shotDirection)

    -- Mirror fireShot(): if the ball is still in the character 0.45s later and its Parent never
    -- changed, the server did not take the first shot, so send it once more.
    if success then
        local parentChanged = false
        local parentConn = ball:GetPropertyChangedSignal("Parent"):Connect(function()
            parentChanged = true
        end)
        task.delay(0.45, function()
            parentConn:Disconnect()
            if parentChanged or not running then return end
            if ball.Parent ~= Player.Character then return end
            fireShotRemote(remote, solution.Position, solution.Velocity, cameraCFrame, shotDirection)
        end)
    end

    if success then
        setStatus("SHOT SENT")
    else
        setStatus("REQUEST FAILED")
    end

    task.delay(0.5, function()
        cooldown = false
    end)
end

local function scheduleJumpShot()
    if not JUMP_SHOT_ENABLED then return end
    jumpShotToken = jumpShotToken + 1
    local token = jumpShotToken
    jumpShotPending = true
    task.delay(JUMP_SHOT_DELAY, function()
        if not running or not JUMP_SHOT_ENABLED then return end
        if token ~= jumpShotToken then return end
        if not jumpShotPending then return end
        jumpShotPending = false
        shootAtGoal()
    end)
end

local jumpConn = UIS.JumpRequest:Connect(function()
    scheduleJumpShot()
end)
table.insert(connections, jumpConn)

local stateConn = RunService.Stepped:Connect(function()
    local character = Player.Character
    if not character then return end
    local hum = character:FindFirstChildOfClass("Humanoid")
    if not hum then return end
    if hum:GetState() == Enum.HumanoidStateType.Jumping and not jumpShotPending then
        scheduleJumpShot()
    end
end)
table.insert(connections, stateConn)

local HttpService   = game:GetService("HttpService")
local CFG_INDEX     = "aural_hoopz_index.json"
local CFG_PREFIX    = "aural_hoopz_"
local CFG_SUFFIX    = ".json"
local CFG_AUTOLOAD  = "default"

local cfgDefaults = {
    MaxPower       = false,
    JumpShot       = false,
    JumpShotDelay  = 0.32,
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
    FpsBooster     = false,
    ClickToShoot   = false,
    ArcStyle       = "high",
}

local function getConfigNames()
    local raw
    local ok = pcall(function() raw = readfile(CFG_INDEX) end)
    if not ok or not raw or raw == "" then return {} end
    local tbl
    local ok2 = pcall(function() tbl = HttpService:JSONDecode(raw) end)
    if not ok2 or type(tbl) ~= "table" then return {} end
    return tbl
end

local function saveConfigNames(names)
    local encoded
    local ok = pcall(function() encoded = HttpService:JSONEncode(names) end)
    if ok and encoded then pcall(function() writefile(CFG_INDEX, encoded) end) end
end

local function cfgFileName(name)
    return CFG_PREFIX .. name .. CFG_SUFFIX
end

local function readConfigByName(name)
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

-- Initialize all settings from loaded config
MAX_POWER_ENABLED      = cfg.MaxPower
JUMP_SHOT_ENABLED      = cfg.JumpShot
JUMP_SHOT_DELAY        = cfg.JumpShotDelay
SPEED_VALUE            = cfg.SpeedValue
JUMP_VALUE             = cfg.JumpValue
FLY_SPEED              = cfg.FlySpeed
CLICK_TO_SHOOT_ENABLED = cfg.ClickToShoot
ARC_STYLE              = cfg.ArcStyle or "high"

-- Mobile shoot button: floating tap target that fires shootAtGoal() via SendTouchEvent
-- Visible only when UIS.TouchEnabled is true (mobile device)
local mobileShootGui = nil
local mobileShootButtonFrame = nil

local function buildMobileShootButton()
    if not UIS.TouchEnabled then return end

    mobileShootGui = Instance.new("ScreenGui")
    mobileShootGui.Name = "MobileShootOverlay"
    mobileShootGui.ResetOnSpawn = false
    mobileShootGui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
    mobileShootGui.IgnoreGuiInset = true
    mobileShootGui.Parent = PlayerGui

    local btn = Instance.new("TextButton")
    btn.Name = "ShootBtn"
    btn.Size = UDim2.new(0, 80, 0, 80)
    btn.Position = UDim2.new(1, -100, 1, -120)   -- bottom-right, above jump button
    btn.AnchorPoint = Vector2.new(0, 0)
    btn.BackgroundColor3 = Color3.fromRGB(220, 60, 60)
    btn.BackgroundTransparency = 0.15
    btn.Text = "🏀"
    btn.TextScaled = true
    btn.Font = Enum.Font.GothamBold
    btn.TextColor3 = Color3.new(1, 1, 1)
    btn.AutoButtonColor = true
    btn.Parent = mobileShootGui

    local corner = Instance.new("UICorner")
    corner.CornerRadius = UDim.new(1, 0)
    corner.Parent = btn

    mobileShootButtonFrame = btn

    -- Fire shootAtGoal() via SendTouchEvent passthrough on tap
    -- Using Activated (fires on tap-release) so it doesn't interfere with hold gestures
    btn.Activated:Connect(function()
        -- Tap the button's center via SendTouchEvent so the input chain is consistent
        local abs = btn.AbsolutePosition
        local sz  = btn.AbsoluteSize
        local cx  = abs.X + sz.X / 2
        local cy  = abs.Y + sz.Y / 2
        VirtualInputManager:SendTouchEvent(1, Vector2.new(cx, cy), true)
        task.wait(0.04)
        VirtualInputManager:SendTouchEvent(1, Vector2.new(cx, cy), false)
        shootAtGoal()
    end)

    table.insert(connections, PlayerGui.ChildRemoved:Connect(function(child)
        if child == mobileShootGui then
            mobileShootGui = nil
            mobileShootButtonFrame = nil
        end
    end))
end

task.defer(buildMobileShootButton)

-- FIX 1: Click to Shoot input connection ("click anywhere").
-- gameProcessed and the game's own GUI are deliberately not checked: a click over a transparent
-- overlay or a ToolUI button still shoots. Only the menu-open and off-screen guards remain, plus
-- isOverOwnUi() so clicking this script's own windows while holding the ball never shoots.
-- The game's own click shot is taken out of the path by applyGameClickShot() near the top of the
-- file; this handler sends the aimed one.
-- GUI names: AuralToggleGui is created in this file; BlossomGui / Blossom are the names
-- updateToggleVisual() already looks for. Those two are not verified against the Blossom library.
local OWN_GUI_NAMES = { "AuralToggleGui", "BlossomGui", "Blossom" }

local OWN_GUI_SET = {}
for _, name in ipairs(OWN_GUI_NAMES) do OWN_GUI_SET[name] = true end

-- True if the point (x, y), in input.Position space, is over a visible, non-backdrop object of one of
-- this script's ScreenGuis. First choice is GetGuiObjectsAtPosition, the same hit-test the game's
-- blockedByGui() uses. gethui() may return a plain Folder, where that call errors, so those containers
-- fall back to a rectangle test on each visible GuiObject.
local function isOverOwnUi(x, y)
    local camera = Workspace.CurrentCamera
    local viewport = camera and camera.ViewportSize or Vector2.new(math.huge, math.huge)

    local function isWindow(obj)
        local s = obj.AbsoluteSize
        -- A near-fullscreen object is a backdrop, not a window; it must not eat every click.
        return not (s.X >= viewport.X * 0.9 and s.Y >= viewport.Y * 0.9)
    end

    local containers = { PlayerGui }
    if typeof(gethui) == "function" then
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
                    -- AbsolutePosition is relative to the screen for IgnoreGuiInset guis and to the
                    -- area under the topbar otherwise; input.Position is in the latter space.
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
    if not CLICK_TO_SHOOT_ENABLED then return end
    if not running then return end
    local isMouse = input.UserInputType == Enum.UserInputType.MouseButton1
    local isR2 = input.KeyCode == Enum.KeyCode.ButtonR2
    if not (isMouse or isR2) then return end
    if isTouchOnly() then return end

    if isMouse then
        if GuiService.MenuIsOpen or input.Position.Y < 0 then return end
        if isOverOwnUi(input.Position.X, input.Position.Y) then return end
    end

    -- Debounce (shootAtGoal's cooldown handles the main rate limit)
    local now = os.clock()
    if now - lastClickShot < 0.1 then return end
    lastClickShot = now

    if not getHeldBall() then return end
    shootAtGoal()
end)
table.insert(connections, clickToShootConn)

local Window = Blossom.new({ Title = "Aural Hub", Script = "auralphenom.lua", Build = "basketball" })

-- Toggle button: draggable floating button to open/close the Blossom window
local ToggleScreenGui = Instance.new("ScreenGui")
ToggleScreenGui.Name = "AuralToggleGui"
ToggleScreenGui.ResetOnSpawn = false
ToggleScreenGui.DisplayOrder = 101
ToggleScreenGui.IgnoreGuiInset = true
ToggleScreenGui.Parent = (typeof(gethui) == "function" and gethui()) or PlayerGui

local ToggleButton = Instance.new("ImageButton")
ToggleButton.Name = "ToggleButton"
ToggleButton.Size = UDim2.fromOffset(55, 55)
ToggleButton.Position = UDim2.new(0, 20, 0.5, -27)
ToggleButton.BackgroundColor3 = Color3.fromRGB(35, 35, 35)
ToggleButton.Image = "rbxassetid://85594717889924"
ToggleButton.ScaleType = Enum.ScaleType.Fit
ToggleButton.Parent = ToggleScreenGui

local ToggleCorner = Instance.new("UICorner")
ToggleCorner.CornerRadius = UDim.new(0, 12)
ToggleCorner.Parent = ToggleButton

local ToggleStroke = Instance.new("UIStroke")
ToggleStroke.Thickness = 1.5
ToggleStroke.Transparency = 0.2
ToggleStroke.Parent = ToggleButton

local DRAG_THRESHOLD = 8
local activeInput, dragStart, startPosition, moved = nil, nil, nil, false

local function updateToggleVisual()
    local vis = false
    pcall(function()
        local mainGui = PlayerGui:FindFirstChild("BlossomGui") or PlayerGui:FindFirstChild("Blossom")
        if mainGui then vis = mainGui.Enabled end
    end)
    ToggleButton.BackgroundColor3 = vis
        and Color3.fromRGB(60, 60, 60) or Color3.fromRGB(35, 35, 35)
end
updateToggleVisual()

task.spawn(function()
    while ToggleScreenGui.Parent do
        updateToggleVisual()
        task.wait(0.2)
    end
end)

ToggleButton.InputBegan:Connect(function(input)
    if activeInput then return end
    if input.UserInputType ~= Enum.UserInputType.Touch
        and input.UserInputType ~= Enum.UserInputType.MouseButton1 then return end
    activeInput = input
    moved = false
    dragStart = input.Position
    startPosition = ToggleButton.Position
end)

UIS.InputChanged:Connect(function(input)
    if input ~= activeInput then return end
    local delta = input.Position - dragStart
    if not moved and delta.Magnitude >= DRAG_THRESHOLD then moved = true end
    if moved then
        ToggleButton.Position = UDim2.new(
            startPosition.X.Scale, startPosition.X.Offset + delta.X,
            startPosition.Y.Scale, startPosition.Y.Offset + delta.Y
        )
    end
end)

UIS.InputEnded:Connect(function(input)
    if input ~= activeInput then return end
    activeInput = nil
    if not moved then
        pcall(function() Window:Toggle() end)
        updateToggleVisual()
    end
end)

table.insert(connections, PlayerGui.ChildRemoved:Connect(function(child)
    if child and child.Name == "AuralToggleGui" then
        ToggleScreenGui = nil
    end
end))

local ShootTab    = Window:Tab({ Name = "Shoot",    Icon = "target" })
local MoveTab     = Window:Tab({ Name = "Movement", Icon = "zap"    })
local SettingsTab = Window:Tab({ Name = "Settings", Icon = "gear"   })

local ShootSection  = ShootTab:Section({ Name = "Shot",   Icon = "target",    Side = 1 })
local ShootSection2 = ShootTab:Section({ Name = "Tuning", Icon = "sliders",   Side = 2 })

ShootSection:Button({ Name = "Shoot at Goal", Callback = function()
    shootAtGoal()
end })
ShootSection:Divider()
ShootSection:Toggle({ Name = "Max Power", Default = cfg.MaxPower, Callback = function(state)
    MAX_POWER_ENABLED = state
    cfg.MaxPower = state
    if state then
        local ball = getHeldBall()
        if ball then syncMaxPowerToServer(ball) end
    end
end })
ShootSection:Toggle({ Name = "Jump Shot", Default = cfg.JumpShot, Callback = function(state)
    JUMP_SHOT_ENABLED = state
    cfg.JumpShot = state
    if not state then
        jumpShotPending = false
        jumpShotToken = jumpShotToken + 1
    end
end })
ShootSection:Toggle({ Name = "Click to Shoot", Default = cfg.ClickToShoot, Callback = function(state)
    CLICK_TO_SHOOT_ENABLED = state
    cfg.ClickToShoot = state
    applyGameClickShot()
end })

-- CHANGE 6: ShootSection2 — added Arc Style dropdown before Jump Shot Delay slider
ShootSection2:Dropdown({
    Name     = "Arc Style",
    Options  = { "High Arc", "Low Arc" },
    Default  = (cfg.ArcStyle == "low") and "Low Arc" or "High Arc",
    Callback = function(value)
        ARC_STYLE    = (value == "Low Arc") and "low" or "high"
        cfg.ArcStyle = ARC_STYLE
    end,
})
ShootSection2:Slider({ Name = "Jump Shot Delay", Min = 0.05, Max = 1.5, Default = cfg.JumpShotDelay, Decimals = 2, Suffix = "s", Callback = function(value)
    JUMP_SHOT_DELAY = value
    cfg.JumpShotDelay = value
end })

local BodySection    = MoveTab:Section({ Name = "Body",         Icon = "smile",     Side = 1 })
local GuardSection   = MoveTab:Section({ Name = "Guard",        Icon = "shield",    Side = 2 })
local SpeedSection   = MoveTab:Section({ Name = "Speed",        Icon = "zap",       Side = 1 })
local JumpSection    = MoveTab:Section({ Name = "Jump",         Icon = "arrow-up",  Side = 2 })
local NoclipSection  = MoveTab:Section({ Name = "Noclip / Fly", Icon = "wind",      Side = 1 })
local TravelSection  = MoveTab:Section({ Name = "Anti-Travel",  Icon = "globe",     Side = 2 })

-- FIX 5: Keybind parameter removed — all toggles start unassigned.
-- User assigns keys via the UI; blank keybinds never fire accidentally.
BodySection:Toggle({ Name = "Auto Body", Default = cfg.AutoBody, Callback = function(state)
    setAutoBody(state)
    cfg.AutoBody = state
end })
local handSwitchBtn = BodySection:Button({ Name = "Manual Hand Switch", Callback = function()
    pressH()
end })
-- Store a ref to the button's GuiObject so mobile pressH() can tap it
task.defer(function()
    -- Blossom buttons expose their frame via .Frame or the returned object itself
    if handSwitchBtn then
        local frame = handSwitchBtn.Frame or handSwitchBtn
        if typeof(frame) == "Instance" and frame:IsA("GuiObject") then
            handSwitchButtonRef = frame
        else
            -- Walk PlayerGui to find the button by name as fallback
            task.delay(1, function()
                for _, gui in next, PlayerGui:GetDescendants() do
                    if gui:IsA("TextButton") and gui.Text == "Manual Hand Switch" then
                        handSwitchButtonRef = gui
                        break
                    end
                end
            end)
        end
    end
end)

GuardSection:Toggle({ Name = "Auto Guard", Default = cfg.AutoGuard, Callback = function(state)
    setAutoGuard(state)
    cfg.AutoGuard = state
end })

SpeedSection:Toggle({ Name = "Speed Hack", Default = cfg.SpeedHack, Callback = function(state)
    setSpeed(state)
    cfg.SpeedHack = state
end })
SpeedSection:Slider({ Name = "Speed Value", Min = 16, Max = 100, Default = cfg.SpeedValue, Decimals = 0, Suffix = " stds/s", Callback = function(value)
    SPEED_VALUE = value
    cfg.SpeedValue = value
end })

JumpSection:Toggle({ Name = "High Jump", Default = cfg.HighJump, Callback = function(state)
    setJump(state)
    cfg.HighJump = state
end })
JumpSection:Slider({ Name = "Jump Height", Min = 7, Max = 200, Default = cfg.JumpValue, Decimals = 0, Suffix = " stds", Callback = function(value)
    JUMP_VALUE = value
    cfg.JumpValue = value
end })

NoclipSection:Toggle({ Name = "Noclip", Default = cfg.Noclip, Callback = function(state)
    setNoclip(state)
    cfg.Noclip = state
end })
NoclipSection:Toggle({ Name = "Fly", Default = cfg.Fly, Callback = function(state)
    setFly(state)
    cfg.Fly = state
end })
NoclipSection:Slider({ Name = "Fly Speed", Min = 10, Max = 150, Default = cfg.FlySpeed, Decimals = 0, Suffix = " stds/s", Callback = function(value)
    FLY_SPEED = value
    cfg.FlySpeed = value
end })

TravelSection:Toggle({ Name = "Enabled", Default = cfg.AntiTravel, Callback = function(state)
    ANTI_TRAVEL_ENABLED = state
    cfg.AntiTravel = state
    setupAntiTravel()
    setStatus(state and "ANTI-TRAVEL ENABLED" or "ANTI-TRAVEL DISABLED")
end })

local CfgSection = SettingsTab:Section({ Name = "Config",      Icon = "save", Side = 1 })
local FpsSection = SettingsTab:Section({ Name = "Performance", Icon = "gear", Side = 2 })

FpsSection:Toggle({ Name = "FPS Booster", Default = cfg.FpsBooster, Callback = function(state)
    setFpsBoost(state)
    cfg.FpsBooster = state
end })

local function applyConfig(loaded)
    cfg = loaded
    MAX_POWER_ENABLED      = cfg.MaxPower
    JUMP_SHOT_ENABLED      = cfg.JumpShot
    JUMP_SHOT_DELAY        = cfg.JumpShotDelay
    SPEED_VALUE            = cfg.SpeedValue
    JUMP_VALUE             = cfg.JumpValue
    FLY_SPEED              = cfg.FlySpeed
    CLICK_TO_SHOOT_ENABLED = cfg.ClickToShoot
    ARC_STYLE              = cfg.ArcStyle or "high"
    setSpeed(cfg.SpeedHack)
    setJump(cfg.HighJump)
    setNoclip(cfg.Noclip)
    setFly(cfg.Fly)
    setAutoBody(cfg.AutoBody)
    setAutoGuard(cfg.AutoGuard)
    setFpsBoost(cfg.FpsBooster)
    ANTI_TRAVEL_ENABLED = cfg.AntiTravel
    setupAntiTravel()
end

local cfgDropdown = nil
local selectedCfgName = nil

local function refreshDropdown()
    if not cfgDropdown then return end
    local names = getConfigNames()
    if #names == 0 then names = { "(none)" } end
    cfgDropdown:SetOptions(names)
end

local CFG_SLOTS = { "default", "slot2", "slot3", "slot4", "slot5" }
selectedCfgName = "default"

cfgDropdown = CfgSection:Dropdown({
    Name     = "Config Slot",
    Options  = (function()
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
        return #merged > 0 and merged or {"default"}
    end)(),
    Default  = "default",
    Callback = function(value)
        selectedCfgName = value
    end,
})

CfgSection:Button({ Name = "Save to Slot", Callback = function()
    local name = selectedCfgName or "default"
    writeConfigByName(name, cfg)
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
    if #merged == 0 then merged = {"default"} end
    cfgDropdown:SetOptions(merged)
    setStatus("SAVED: " .. name)
end })

CfgSection:Button({ Name = "Load Slot", Callback = function()
    local name = selectedCfgName
    if not name then setStatus("SELECT A SLOT") return end
    local loaded = readConfigByName(name)
    if not loaded then setStatus("SLOT EMPTY: " .. name) return end
    applyConfig(loaded)
    setStatus("LOADED: " .. name)
end })

CfgSection:Button({ Name = "Delete Slot", Callback = function()
    local name = selectedCfgName
    if not name or name == "default" then setStatus("CANT DELETE DEFAULT") return end
    deleteConfigByName(name)
    selectedCfgName = "default"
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
    if #merged == 0 then merged = {"default"} end
    cfgDropdown:SetOptions(merged)
    setStatus("DELETED: " .. name)
end })

task.defer(function()
    if cfg.AutoBody    then setAutoBody(true)   end
    if cfg.SpeedHack   then setSpeed(true)       end
    if cfg.HighJump    then setJump(true)        end
    if cfg.Noclip      then setNoclip(true)      end
    if cfg.Fly         then setFly(true)         end
    if cfg.AutoGuard   then setAutoGuard(true)   end
    if cfg.FpsBooster  then setFpsBoost(true)    end
    if cfg.AntiTravel  then
        ANTI_TRAVEL_ENABLED = true
        setupAntiTravel()
    end
end)

local function cleanup()
    if not running then return end
    running = false
    restoreGameClickShot()

    for _, connection in next, connections do
        connection:Disconnect()
    end

    if Blossom then
        pcall(function() Window:Destroy() end)
    end

    if mobileShootGui then
        pcall(function() mobileShootGui:Destroy() end)
        mobileShootGui = nil
        mobileShootButtonFrame = nil
    end

    if ToggleScreenGui then
        pcall(function() ToggleScreenGui:Destroy() end)
        ToggleScreenGui = nil
    end

    restoreFps()

    local character = Player.Character
    local root = character and character:FindFirstChild("HumanoidRootPart")
    local hum = character and character:FindFirstChildOfClass("Humanoid")
    if hum then
        hum.AutoRotate = true
        if savedWalkSpeed  then hum.WalkSpeed = savedWalkSpeed end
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
    SPEED_ENABLED = false
    JUMP_ENABLED = false
    NOCLIP_ENABLED = false
    FLY_ENABLED = false

    if _G.__moscowCleanup == cleanup then
        _G.__moscowCleanup = nil
    end
end

_G.__moscowCleanup = cleanup

setFpsBoost(false)