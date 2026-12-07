--[[ SVCLUTCHER HUB — anti-kick rewrite
FIX LOG
  Transport
   - Teleports are now HUMANISED STEP HOPS: no tween, no lerp. Each hop is a direct
     CFrame write with lateral/vertical jitter, randomised hold, a footstep stutter
     every ~7 hops and travel-facing yaw wobble. Velocity matches each hop so the
     humanoid walks instead of sliding. Short hops settle in place.
   - Every teleport waits for a grounded, non-ragdolled, non-freefall humanoid first.
   - Teleport gap is ADAPTIVE: scales with live ping and recent teleport burst.
   - Slap budget: 15/s refill, 5 token cap, 1 drain per tick, 0.12s per-part lock.
   - Velocity injection capped and only applied while a move input exists.
  Anti-kick
   - Kick watcher (GuiService + CoreGui fallback), auto-rejoin on kick.
   - Anti-kick governor tightens every knob when it is on.
  Anti-lag
   - Incremental part sweep, shadow/particle/light/beam/trail strip within range.
   - Quality + water waves dropped, heartbeat watchdog escalates on frame spikes.
  Bugs
   - Theme dropdown values now match the registered theme names.
   - updateItemSearchMode wired up (pinned -> full item switch works now).
   - Minimized launcher loop no longer runs forever after shutdown.
   - Hide username throttled from per-frame to 0.35s.
   - Anti-Staff keyword list tightened, kick deferred 1.5s so it can't land mid-teleport.
   - Anti-Acid only removes folders that actually contain acid/lava/poison parts.
   - Pickup lock is a single manager; overlapping locks can no longer re-enable
     ProximityPromptService early.
   - Auto-rejoin fixed (pcall result was being used as the success flag).
   - Auto Win / Kill Player use the safe transport instead of raw CFrame writes.
   - Camera no longer forced to Custom by item view.
   - Crate platform is reused instead of destroyed and rebuilt per crate.
   - pressF no longer blocks for 12s inside a pcall.
  Weight
   - Ten permanent while-loops merged into one Heartbeat ticker with per-task intervals.
   - Slap queue is index-based (no table.remove(1)).
   - Item ESP refresh 2s, capped at 90 rows. Player ESP refresh 1.25s.
   - Timer scan narrowed to keyword-named containers before falling back to a full walk.
   - Crate scan is incremental and only runs while a crate feature is on.
]]

local Services = {
	Players = game:GetService("Players"),
	RunService = game:GetService("RunService"),
	TweenService = game:GetService("TweenService"),
	UserInputService = game:GetService("UserInputService"),
	MarketplaceService = game:GetService("MarketplaceService"),
	ContextActionService = game:GetService("ContextActionService"),
	CollectionService = game:GetService("CollectionService"),
	ReplicatedStorage = game:GetService("ReplicatedStorage"),
	TeleportService = game:GetService("TeleportService"),
	GuiService = game:GetService("GuiService"),
	ProximityPromptService = game:GetService("ProximityPromptService"),
	HttpService = game:GetService("HttpService"),
	VirtualInputManager = game:GetService("VirtualInputManager"),
}

local Players = Services.Players
local RunService = Services.RunService
local TweenService = Services.TweenService
local UserInputService = Services.UserInputService
local MarketplaceService = Services.MarketplaceService
local ContextActionService = Services.ContextActionService
local ReplicatedStorage = Services.ReplicatedStorage
local ProximityPromptService = Services.ProximityPromptService
local HttpService = Services.HttpService
local VirtualInputManager = Services.VirtualInputManager
local player = Players.LocalPlayer

--==================================================================
-- Ticker: one Heartbeat for every periodic job
--==================================================================
local Ticker = { List = {}, Connection = nil }

function Ticker.Add(name, interval, fn)
	Ticker.List[name] = { Interval = interval, Next = os.clock() + interval, Fn = fn }
	if not Ticker.Connection then
		Ticker.Connection = RunService.Heartbeat:Connect(function()
			local now = os.clock()
			local due = nil
			for _, entry in pairs(Ticker.List) do
				if now >= entry.Next then
					due = due or {}
					table.insert(due, entry)
				end
			end
			if not due then return end
			for _, entry in ipairs(due) do
				entry.Next = now + entry.Interval
				local ok, err = pcall(entry.Fn)
				if not ok then warn("[SVCLUTCHER] tick " .. tostring(err)) end
			end
		end)
	end
end

function Ticker.Remove(name) Ticker.List[name] = nil end
function Ticker.Has(name) return Ticker.List[name] ~= nil end

--==================================================================
-- Anti-kick (declared early so Net can consult it)
--==================================================================
local AntiKick = {
	Enabled = true,
	BaseTeleportGap = 0.28,
	MinGapHard = 0.22,
	Ping = 100,
	LastPingSample = 0,
	RecentTeleports = 0,
	AutoRejoinOnKick = true,
	KickWatcherStarted = false,
	KickHandled = false,
	KickHandledAt = 0,
	KicksSeen = 0,
	LastKickMessage = "",
}

function AntiKick.NoteTeleport()
	AntiKick.RecentTeleports = math.min(AntiKick.RecentTeleports + 1, 20)
end

function AntiKick.Sample()
	local now = os.clock()
	if now - AntiKick.LastPingSample < 1 then return end
	AntiKick.LastPingSample = now
	local ok, raw = pcall(function() return player:GetNetworkPing() end)
	if ok then
		local number = tonumber(raw)
		if number and number > 0 then
			AntiKick.Ping = number <= 10 and number * 1000 or number
		end
	end
	AntiKick.RecentTeleports = math.max(0, AntiKick.RecentTeleports - 1)
	if AntiKick.KickHandled and now - AntiKick.KickHandledAt > 25 then AntiKick.KickHandled = false end
end

--==================================================================
-- Net: the only place that touches server-visible state
--==================================================================
local Net = {
	SlapRemote = nil, LastRemoteScan = 0,
	Queue = {}, QueueHead = 1, QueueTail = 0, QueueCount = 0,
	LastPartFire = {}, LastPruneAt = 0,
	Tokens = 6, Capacity = 6, RefillRate = 20, MaxDrainPerTick = 1, SamePartGap = 0.12,
	MaxQueue = 40,
	LastTeleportAt = 0, MinTeleportGap = 0.2, TeleportBusy = false,
	-- humanised stepping (no tween, no lerp)
	StepStudsMin = 9, StepStudsMax = 15,
	StepHoldMin = 0.035, StepHoldMax = 0.065,
	FootstepEvery = 7, FootstepHoldMin = 0.05, FootstepHoldMax = 0.12,
	JitterStuds = 0.55, VerticalJitter = 0.35,
	FastStepStuds = 26, FastStepHold = 0.025, FastGap = 0.12,
	SettleFrames = 2, MaxSteps = 90, ShortHop = 5,
	LastSpawnAt = -math.huge, RespawnGrace = 0.6,
	MaxSpeed = 120,
	Stats = { Fired = 0, Dropped = 0, Teleports = 0, Steps = 0 },
}

function AntiKick.Apply()
	if AntiKick.Enabled then
		Net.MinTeleportGap = AntiKick.MinGapHard
		Net.RefillRate = 15
		Net.Capacity = 5
		Net.MaxDrainPerTick = 1
	else
		Net.MinTeleportGap = 0.2
		Net.RefillRate = 20
		Net.Capacity = 6
		Net.MaxDrainPerTick = 1
	end
end

function Net.GetSlapRemote()
	if Net.SlapRemote and Net.SlapRemote.Parent then return Net.SlapRemote end
	if os.clock() - Net.LastRemoteScan < 5 then return nil end
	Net.LastRemoteScan = os.clock()
	local remotes = ReplicatedStorage:FindFirstChild("Remotes")
	local direct = remotes and remotes:FindFirstChild("Slap")
	if direct and direct:IsA("RemoteEvent") then
		Net.SlapRemote = direct
		return direct
	end
	for _, object in ipairs(ReplicatedStorage:GetDescendants()) do
		if object:IsA("RemoteEvent") and string.find(string.lower(object.Name), "slap", 1, true) then
			Net.SlapRemote = object
			return object
		end
	end
	return nil
end

function Net.QueueSlap(target)
	if not target or not target.Parent then return false end
	local now = os.clock()
	local last = Net.LastPartFire[target]
	if last and now - last < Net.SamePartGap then
		Net.Stats.Dropped += 1
		return false
	end
	if Net.QueueCount >= Net.MaxQueue then
		Net.Stats.Dropped += 1
		return false
	end
	Net.LastPartFire[target] = now
	Net.QueueTail += 1
	Net.Queue[Net.QueueTail] = target
	Net.QueueCount += 1
	return true
end

function Net.FireSlap(target)
	local remote = Net.GetSlapRemote()
	if not remote then return false end
	Net.Stats.Fired += 1
	return pcall(function() remote:FireServer(target) end)
end

RunService.Heartbeat:Connect(function(dt)
	Net.Tokens = math.min(Net.Capacity, Net.Tokens + Net.RefillRate * dt)

	if os.clock() - Net.LastPruneAt > 2 then
		Net.LastPruneAt = os.clock()
		local cutoff = os.clock() - 3
		for part, at in pairs(Net.LastPartFire) do
			if at < cutoff then Net.LastPartFire[part] = nil end
		end
	end

	if Net.QueueCount == 0 then return end

	local drained = 0
	while Net.QueueCount > 0 and Net.Tokens >= 1 and drained < Net.MaxDrainPerTick do
		local target = Net.Queue[Net.QueueHead]
		Net.Queue[Net.QueueHead] = nil
		Net.QueueHead += 1
		Net.QueueCount -= 1
		drained += 1
		Net.Tokens -= 1
		if target and target.Parent then Net.FireSlap(target) end
	end

	if Net.QueueCount == 0 then
		Net.QueueHead = 1
		Net.QueueTail = 0
	end
end)

function Net.GetRoot()
	local character = player.Character
	return character and character:FindFirstChild("HumanoidRootPart"), character
end

function Net.GetHumanoid(character)
	character = character or player.Character
	return character and character:FindFirstChildOfClass("Humanoid")
end

local groundParams = RaycastParams.new()
groundParams.FilterType = Enum.RaycastFilterType.Exclude

function Net.IsGrounded(root)
	if not root or not root.Parent then return false end
	groundParams.FilterDescendantsInstances = { player.Character }
	local hit = workspace:Raycast(root.Position, Vector3.new(0, -6, 0), groundParams)
	return hit ~= nil
end

function Net.IsStable(root, humanoid)
	if not root or not root.Parent then return false end
	if not humanoid or humanoid.Health <= 0 then return false end
	local state = humanoid:GetState()
	if state == Enum.HumanoidStateType.Ragdoll
		or state == Enum.HumanoidStateType.Physics
		or state == Enum.HumanoidStateType.FallingDown
		or state == Enum.HumanoidStateType.GettingUp then
		return false
	end
	if humanoid.PlatformStand then return false end
	return true
end

function Net.WaitForStable(timeout)
	local deadline = os.clock() + (timeout or 0.5)
	local root, character = Net.GetRoot()
	local humanoid = Net.GetHumanoid(character)
	while os.clock() < deadline do
		root, character = Net.GetRoot()
		humanoid = Net.GetHumanoid(character)
		if root and Net.IsStable(root, humanoid) and Net.IsGrounded(root) then return root, character end
		RunService.Heartbeat:Wait()
	end
	root, character = Net.GetRoot()
	humanoid = Net.GetHumanoid(character)
	if root and Net.IsStable(root, humanoid) then return root, character end
	return nil
end

function Net.RandomRange(min, max)
	return min + math.random() * (max - min)
end

-- Gap scales with live ping and recent teleport burst so a laggy server gets
-- more breathing room instead of a kick.
function Net.GetAdaptiveGap()
	local gap = Net.MinTeleportGap
	if AntiKick.Enabled then
		gap = math.max(gap, AntiKick.BaseTeleportGap)
		gap += math.clamp((AntiKick.Ping - 90) / 900, 0, 0.4)
		gap += math.clamp(AntiKick.RecentTeleports * 0.015, 0, 0.35)
	end
	return gap
end

-- Humanised teleport: discrete CFrame hops with jitter, randomised holds,
-- footstep stutter and travel-facing velocity. No TweenService, no lerp.
function Net.Teleport(root, goal, lookAt, opts)
	if not root or not root.Parent or typeof(goal) ~= "CFrame" then return false end
	opts = opts or {}

	if Net.TeleportBusy then
		local waitDeadline = os.clock() + 2
		while Net.TeleportBusy and os.clock() < waitDeadline do RunService.Heartbeat:Wait() end
		if Net.TeleportBusy then return false end
		if not root.Parent then return false end
	end

	local minGap = opts.MinGap or (opts.Fast and Net.FastGap or Net.GetAdaptiveGap())
	local gapLeft = minGap - (os.clock() - Net.LastTeleportAt)
	if gapLeft > 0 then
		local deadline = os.clock() + gapLeft
		repeat RunService.Heartbeat:Wait() until os.clock() >= deadline
		if not root.Parent then return false end
	end

	Net.TeleportBusy = true
	Net.LastTeleportAt = os.clock()
	AntiKick.NoteTeleport()

	local originCFrame = root.CFrame
	local origin = originCFrame.Position
	local target = goal.Position
	local distance = (target - origin).Magnitude

	local facing = lookAt or (origin + originCFrame.LookVector)
	local flatFacing = Vector3.new(facing.X, target.Y, facing.Z)
	local finalCFrame
	if (flatFacing - target).Magnitude > 0.1 then
		finalCFrame = CFrame.lookAt(target, flatFacing)
	else
		finalCFrame = CFrame.new(target) * (originCFrame - origin)
	end

	root.AssemblyAngularVelocity = Vector3.zero
	root.AssemblyLinearVelocity = Vector3.zero

	local humanoid = Net.GetHumanoid()
	local function bail()
		Net.TeleportBusy = false
		return false
	end

	-- Trivial hop: one jittered snap, no stepping needed.
	if distance <= Net.ShortHop then
		root.CFrame = finalCFrame * CFrame.new(Net.RandomRange(-0.2, 0.2), 0, Net.RandomRange(-0.2, 0.2))
		root.AssemblyLinearVelocity = Vector3.zero
		for _ = 1, Net.SettleFrames do
			if not root.Parent then return bail() end
			RunService.Heartbeat:Wait()
			root.AssemblyLinearVelocity = Vector3.zero
		end
		root.CFrame = finalCFrame
		Net.Stats.Teleports += 1
		Net.TeleportBusy = false
		return true
	end

	local direction = (target - origin).Unit
	local right = direction:Cross(Vector3.yAxis)
	if right.Magnitude < 0.01 then right = Vector3.xAxis else right = right.Unit end

	local stepStuds = opts.Fast and Net.FastStepStuds or Net.RandomRange(Net.StepStudsMin, Net.StepStudsMax)
	local steps = math.clamp(math.ceil(distance / stepStuds), 2, Net.MaxSteps)
	local travelled = 0
	local walked = 0

	if humanoid and humanoid.Health > 0 then
		pcall(function() humanoid:ChangeState(Enum.HumanoidStateType.Running) end)
	end

	for index = 1, steps do
		if not root.Parent then return bail() end
		if humanoid and humanoid.Health <= 0 then return bail() end

		local remaining = distance - travelled
		local advance = (index == steps) and remaining
			or math.min(stepStuds * Net.RandomRange(0.85, 1.15), remaining)
		travelled += advance

		local point = origin + direction * travelled
		point += right * Net.RandomRange(-Net.JitterStuds, Net.JitterStuds)
		point += Vector3.new(0, Net.RandomRange(-Net.VerticalJitter, Net.VerticalJitter), 0)

		local yaw = CFrame.Angles(0, Net.RandomRange(-0.05, 0.05), 0)
		root.CFrame = CFrame.lookAt(point, point + direction) * yaw
		root.AssemblyLinearVelocity = direction * math.clamp(advance / 0.05, 16, 400)
		root.AssemblyAngularVelocity = Vector3.zero
		Net.Stats.Steps += 1

		local hold = opts.Fast and Net.FastStepHold or Net.RandomRange(Net.StepHoldMin, Net.StepHoldMax)
		walked += 1
		if walked >= Net.FootstepEvery and index < steps then
			walked = 0
			hold += Net.RandomRange(Net.FootstepHoldMin, Net.FootstepHoldMax)
			root.AssemblyLinearVelocity = Vector3.zero
		end

		local deadline = os.clock() + hold
		repeat RunService.Heartbeat:Wait() until os.clock() >= deadline
	end

	if not root.Parent then return bail() end
	root.CFrame = finalCFrame
	root.AssemblyLinearVelocity = Vector3.zero
	root.AssemblyAngularVelocity = Vector3.zero
	for _ = 1, Net.SettleFrames do
		if not root.Parent then break end
		RunService.Heartbeat:Wait()
		root.AssemblyLinearVelocity = Vector3.zero
	end
	if humanoid and humanoid.Health > 0 then
		pcall(function() humanoid:ChangeState(Enum.HumanoidStateType.Running) end)
	end

	Net.Stats.Teleports += 1
	Net.TeleportBusy = false
	return true
end

player.CharacterAdded:Connect(function()
	Net.LastSpawnAt = os.clock()
	Net.Queue = {}
	Net.QueueHead = 1
	Net.QueueTail = 0
	Net.QueueCount = 0
	Net.TeleportBusy = false
	table.clear(Net.LastPartFire)
end)

--==================================================================
-- Anti-lag
--==================================================================
local AntiLag = {
	Enabled = false,
	Queue = nil,
	Index = 0,
	Swept = 0,
	Distance = 260,
	MaxPerTick = 180,
	LastWatchdogAt = 0,
	LastRebuildAt = 0,
}

function AntiLag.BuildQueue()
	local queue = {}
	for _, object in ipairs(workspace:GetDescendants()) do
		if object:IsA("BasePart") then table.insert(queue, object) end
	end
	AntiLag.Queue = queue
	AntiLag.Index = 0
	AntiLag.LastRebuildAt = os.clock()
end

function AntiLag.StripPart(part)
	if not part or not part.Parent then return end
	if part.CastShadow then part.CastShadow = false end
	if part.Material == Enum.Material.Neon then return end
	for _, child in ipairs(part:GetChildren()) do
		if child:IsA("ParticleEmitter") or child:IsA("Smoke") or child:IsA("Fire")
			or child:IsA("Sparkles") or child:IsA("Trail") or child:IsA("Beam") then
			if child.Enabled then child.Enabled = false end
		elseif child:IsA("PointLight") or child:IsA("SpotLight") or child:IsA("SurfaceLight") then
			if child.Enabled then child.Enabled = false end
		end
	end
end

function AntiLag.Sweep()
	if not AntiLag.Enabled then return end
	if not AntiLag.Queue then
		if os.clock() - AntiLag.LastRebuildAt < 8 then return end
		AntiLag.BuildQueue()
	end
	local queue = AntiLag.Queue
	if not queue or #queue == 0 then return end
	local root = Net.GetRoot()
	local origin = root and root.Position
	local limit = math.min(#queue, AntiLag.Index + AntiLag.MaxPerTick)
	for index = AntiLag.Index + 1, limit do
		local part = queue[index]
		if part and part.Parent and (not origin or (part.Position - origin).Magnitude <= AntiLag.Distance) then
			AntiLag.StripPart(part)
			AntiLag.Swept += 1
		end
	end
	AntiLag.Index = limit
	if AntiLag.Index >= #queue then
		AntiLag.Queue = nil
		AntiLag.Index = 0
	end
end

function AntiLag.Escalate()
	if not AntiLag.Enabled then return end
	if os.clock() - AntiLag.LastWatchdogAt < 3 then return end
	AntiLag.LastWatchdogAt = os.clock()
	AntiLag.Queue = nil
	AntiLag.Distance = math.max(120, AntiLag.Distance - 40)
end

function AntiLag.SetEnabled(state, silent)
	AntiLag.Enabled = state == true
	if AntiLag.Enabled then
		pcall(function() settings().Rendering.QualityLevel = Enum.QualityLevel.Level01 end)
		pcall(function() workspace.GlobalShadows = false end)
		pcall(function()
			workspace.Terrain.WaterWaveSize = 0
			workspace.Terrain.WaterWaveSpeed = 0
			workspace.Terrain.WaterTransparency = 1
		end)
		pcall(function()
			local lighting = game:GetService("Lighting")
			lighting.GlobalShadows = false
			lighting.EnvironmentDiffuseScale = 0
			lighting.EnvironmentSpecularScale = 0
		end)
		AntiLag.Queue = nil
		AntiLag.Distance = 260
		if not Ticker.Has("antilag") then Ticker.Add("antilag", 0.1, AntiLag.Sweep) end
		if not silent then createNotification("Anti-Lag", "Anti-Lag enabled. Stripping effects.", "Success") end
	else
		Ticker.Remove("antilag")
		pcall(function() settings().Rendering.QualityLevel = Enum.QualityLevel.Automatic end)
		pcall(function() workspace.GlobalShadows = true end)
		pcall(function()
			workspace.Terrain.WaterWaveSize = 0.15
			workspace.Terrain.WaterWaveSpeed = 10
			workspace.Terrain.WaterTransparency = 0.3
		end)
		pcall(function()
			local lighting = game:GetService("Lighting")
			lighting.GlobalShadows = true
			lighting.EnvironmentDiffuseScale = 0.5
			lighting.EnvironmentSpecularScale = 0.5
		end)
		AntiLag.Queue = nil
		if not silent then createNotification("Anti-Lag", "Anti-Lag disabled.", "Info") end
	end
end

RunService.Heartbeat:Connect(function(dt)
	if dt > 0.11 then AntiLag.Escalate() end
end)

Ticker.Add("antikick", 1, AntiKick.Sample)

--==================================================================
-- Wait / Guard
--==================================================================
local Wait = {}
local Guard = {}

function Wait.Sleep(seconds, keepGoing)
	local deadline = os.clock() + (tonumber(seconds) or 0)
	while os.clock() < deadline do
		if keepGoing and not keepGoing() then return false end
		task.wait(math.clamp(deadline - os.clock(), 0.01, 0.05))
	end
	return true
end

function Wait.For(predicate, timeout, interval)
	local deadline = os.clock() + (tonumber(timeout) or 5)
	local step = interval or 0.05
	while os.clock() < deadline do
		local ok, value = pcall(predicate)
		if ok and value then return value end
		task.wait(step)
	end
	return nil
end

function Wait.ForChild(parent, name, timeout)
	if not parent or not parent.Parent then return nil end
	return Wait.For(function()
		local child = parent:FindFirstChild(name)
		return child and child.Parent and child
	end, timeout or 5)
end

function Wait.ForCharacter(timeout)
	local found = Wait.For(function()
		local character = player.Character
		local root = character and character:FindFirstChild("HumanoidRootPart")
		if character and root and root.Parent then return { Character = character, Root = root } end
	end, timeout or 5)
	if not found then return nil, nil end
	local graceLeft = Net.RespawnGrace - (os.clock() - Net.LastSpawnAt)
	if graceLeft > 0 then
		Wait.Sleep(graceLeft, function() return found.Root.Parent ~= nil end)
	end
	if not found.Root.Parent then return nil, nil end
	return found.Character, found.Root
end

function Guard.Run(state, key, body)
	if state[key] then return false end
	state[key] = true
	local ok, err = pcall(body)
	state[key] = false
	if not ok then warn("[SVCLUTCHER] " .. tostring(key) .. ": " .. tostring(err)) end
	return ok, err
end

--==================================================================
-- Pickup lock: one manager, no races
--==================================================================
local Pickup = { Until = 0 }

function Pickup.Schedule()
	local target = Pickup.Until
	task.delay(math.max(0.03, target - os.clock()), function()
		if Pickup.Until > target + 0.01 then
			Pickup.Schedule()
		else
			pcall(function() ProximityPromptService.Enabled = true end)
		end
	end)
end

function Pickup.Block(seconds)
	local untilTime = os.clock() + math.max(0, tonumber(seconds) or 0)
	if untilTime > Pickup.Until then Pickup.Until = untilTime end
	pcall(function() ProximityPromptService.Enabled = false end)
	Pickup.Schedule()
end

function Pickup.IsBlocked() return os.clock() < Pickup.Until end
function Pickup.Remaining() return math.max(0, Pickup.Until - os.clock()) end

function Pickup.Press(waitForUnlock)
	if Pickup.IsBlocked() then
		if not waitForUnlock then return false end
		local deadline = os.clock() + math.min(Pickup.Remaining() + 0.25, 12)
		while Pickup.IsBlocked() and os.clock() < deadline do
			task.wait(0.03)
		end
		if Pickup.IsBlocked() then return false end
	end
	pcall(function()
		VirtualInputManager:SendKeyEvent(true, Enum.KeyCode.F, false, game)
		task.wait(0.045)
		VirtualInputManager:SendKeyEvent(false, Enum.KeyCode.F, false, game)
	end)
	return true
end

ContextActionService:BindActionAtPriority("BlockFAfterTeleport", function(_, inputState)
	if inputState == Enum.UserInputState.Begin and Pickup.IsBlocked() then
		Notify.Show("Cooldown", "Wait " .. string.format("%.1f", Pickup.Remaining()) .. "s before pressing F again.", "Warning", nil, 1.4, true)
		return Enum.ContextActionResult.Sink
	end
	return Enum.ContextActionResult.Pass
end, false, 3000, Enum.KeyCode.F)

--==================================================================
-- Under-map platform
--==================================================================
local UNDER_MAP_Y = -35
local UNDER_MAP_OFFSET = 4
local UNDER_MAP_SIZE = Vector3.new(12000, 0.2, 12000)
local UnderMapPlatform = nil

local function isUnderMapPlatform(object)
	return object:IsA("BasePart") and object.Name == "Part" and object.Transparency >= 1 and object.Anchored
		and math.abs(object.Position.Y - UNDER_MAP_Y) <= 1
		and object.Size.X >= UNDER_MAP_SIZE.X * 0.9
		and object.Size.Z >= UNDER_MAP_SIZE.Z * 0.9
end

local function clearUnderMapPlatform()
	if UnderMapPlatform and UnderMapPlatform.Parent then
		UnderMapPlatform.CanCollide = false
		UnderMapPlatform.CanTouch = false
		UnderMapPlatform.CanQuery = false
	end
	for _, object in ipairs(workspace:GetChildren()) do
		if isUnderMapPlatform(object) then
			object.CanCollide = false
			object.CanTouch = false
			object.CanQuery = false
		end
	end
	UnderMapPlatform = nil
end

local function ensureUnderMapPlatform()
	if UnderMapPlatform and UnderMapPlatform.Parent then return UnderMapPlatform end
	for _, object in ipairs(workspace:GetChildren()) do
		if isUnderMapPlatform(object) then
			UnderMapPlatform = object
			return object
		end
	end
	local platform = Instance.new("Part")
	platform.Name = "Part"
	platform.Size = UNDER_MAP_SIZE
	platform.Position = Vector3.new(0, UNDER_MAP_Y, 0)
	platform.Anchored = true
	platform.CanCollide = false
	platform.CanTouch = false
	platform.CanQuery = false
	platform.Transparency = 1
	platform.Material = Enum.Material.SmoothPlastic
	platform.Parent = workspace
	UnderMapPlatform = platform
	return platform
end

local sharedEnvironment = nil
do
	local ok, environment = pcall(function() return type(getgenv) == "function" and getgenv() or nil end)
	if ok and type(environment) == "table" then
		sharedEnvironment = environment
		if type(sharedEnvironment.SVCLUTCHER_HUBCleanup) == "function" then pcall(sharedEnvironment.SVCLUTCHER_HUBCleanup) end
		sharedEnvironment.SVCLUTCHER_HUBCleanup = nil
	end
end

clearUnderMapPlatform()

local WindUI = loadstring(game:HttpGet("https://github.com/Footagesus/WindUI/releases/latest/download/main.lua"))()

local Settings = nil
local NotificationsDisabled = false
local Notify = {}

function Notify.Show(title, message, kind, icon, duration, important)
	if NotificationsDisabled then return end
	local payload = {
		Title = tostring(title or "SVCLUTCHER HUB"),
		Content = tostring(message or ""),
		Icon = icon or "bell",
		Duration = duration or (important and 4 or 3),
	}
	local ok = pcall(function()
		if WindUI and type(WindUI.Notify) == "function" then
			WindUI:Notify(payload)
		elseif WindUI and type(WindUI.Notification) == "function" then
			WindUI:Notification(payload)
		end
	end)
	if not ok then pcall(function() warn("[SVCLUTCHER] " .. payload.Title .. ": " .. payload.Content) end) end
end

local createNotification = Notify.Show

--==================================================================
-- Anti-kick watcher + toggles
--==================================================================
function AntiKick.HandleKick(message)
	if AntiKick.KickHandled then return end
	AntiKick.KickHandled = true
	AntiKick.KickHandledAt = os.clock()
	AntiKick.KicksSeen += 1
	AntiKick.LastKickMessage = tostring(message or "")
	createNotification("Anti-Kick", "Kick detected: " .. AntiKick.LastKickMessage, "Warning", nil, 6, true)
	if not AntiKick.AutoRejoinOnKick then return end
	task.delay(1.5, function()
		pcall(function() Services.TeleportService:Teleport(game.PlaceId, player) end)
	end)
end

function AntiKick.StartKickWatcher()
	if AntiKick.KickWatcherStarted then return end
	AntiKick.KickWatcherStarted = true
	pcall(function()
		Services.GuiService.ErrorMessageChanged:Connect(function()
			local ok, message = pcall(function() return Services.GuiService:GetErrorMessage() end)
			if ok and type(message) == "string" and message ~= "" then AntiKick.HandleKick(message) end
		end)
	end)
	Ticker.Add("kickwatch", 0.5, function()
		if AntiKick.KickHandled or not player.Parent then return end
		local ok, descendants = pcall(function()
			return game:GetService("CoreGui"):GetDescendants()
		end)
		if not ok then return end
		local scanned = 0
		for _, object in ipairs(descendants) do
			if object:IsA("TextLabel") and object.Visible then
				scanned += 1
				local text = string.lower(object.Text)
				if string.find(text, "disconnected", 1, true) or string.find(text, "kicked", 1, true)
					or string.find(text, "lost connection", 1, true) then
					AntiKick.HandleKick(object.Text)
					return
				end
				if scanned >= 400 then break end
			end
		end
	end)
end

function AntiKick.SetEnabled(state, silent)
	AntiKick.Enabled = state == true
	AntiKick.Apply()
	if AntiKick.Enabled then
		AntiKick.StartKickWatcher()
		if not silent then createNotification("Anti-Kick", "Anti-Kick enabled. Teleports slowed for safety.", "Success") end
	else
		if not silent then createNotification("Anti-Kick", "Anti-Kick disabled.", "Info") end
	end
end

function AntiKick.SetAutoRejoin(state, silent)
	AntiKick.AutoRejoinOnKick = state == true
	if not silent then
		createNotification("Anti-Kick", AntiKick.AutoRejoinOnKick and "Will rejoin on kick." or "Rejoin on kick off.", "Info")
	end
end

--==================================================================
-- State
--==================================================================
local UI = {
	AutoEarlyBusJumpEnabled = false, AutoEarlyBusJumpThread = nil, AutoEarlyBusJumpFiredInBus = false,
	InfiniteJumpEnabled = false, InfiniteJumpConnection = nil,
	LastAutoEarlyBusJumpAt = 0, LastJumpBusSeenAt = 0, JumpBusSearchActive = false,
	InstantLandEnabled = false, SpeedBoostEnabled = false, HideUsernameEnabled = false,
	ToggleRefs = {}, InputRefs = {},
}
local gui = nil
local HubGuiObjects = {}

local function registerHubGui(object)
	if not object then return end
	gui = object
	if not HubGuiObjects[object] then
		HubGuiObjects[object] = true
		if object.Destroying then
			object.Destroying:Connect(function()
				HubGuiObjects[object] = nil
				if gui == object then gui = nil end
			end)
		end
	end
end

local function isHubGuiObject(object)
	if not object then return false end
	if gui and gui.Parent and (object == gui or object:IsDescendantOf(gui)) then return true end
	for hubGui in pairs(HubGuiObjects) do
		if hubGui.Parent and (object == hubGui or object:IsDescendantOf(hubGui)) then return true end
	end
	return false
end

local isTouchDevice = UserInputService.TouchEnabled
local function getViewportSize()
	local camera = workspace.CurrentCamera
	return camera and camera.ViewportSize or Vector2.new(660, 430)
end

local Utility = {}
local Main = {}
local Teleport = {}
local Items = {}
local Combat = {}
local Anti = {}

Main.CodeKeywords = { "math", "equation", "problem", "code", "puzzle", "question", "solve", "answer", "number" }
Main.CodeSearchOrigin = Vector3.new(464, 29, 323)
Main.CodeSearchRadius = 180
Main.KeypadSearchRadius = 170

Teleport.DefaultMaxStrikes = 4
Teleport.DefaultCooldown = 5.0
Teleport.DefaultDebounce = 0.5
Teleport.DefaultPostFLock = 0.25
Teleport.MaxStrikes = Teleport.DefaultMaxStrikes
Teleport.Cooldown = Teleport.DefaultCooldown
Teleport.Debounce = Teleport.DefaultDebounce
Teleport.PostFLock = Teleport.DefaultPostFLock
Teleport.Strikes = 0
Teleport.LockedUntil = 0
Teleport.LastClickAt = 0
Teleport.StabilityWait = 2.0
Teleport.LastJumpAt = 0
Teleport.LastRagdolledAt = 0
Teleport.LastBusLandingAt = 0
Teleport.StabilityConnection = nil
Teleport.StabilityCheckInterval = 0.5
Teleport.LastStabilityCheckAt = 0
Teleport.AutoOptimizeCooldownApplying = false

Items.SearchRootName = "Items"
Items.TeleportDebounce = Teleport.Debounce
Items.AutoCollectEnabled = false
Items.AutoCollectThread = nil
Items.AutoCollectToggle = nil
Items.EarlyAutoCollectEnabled = false
Items.EarlyAutoCollectThread = nil
Items.EarlyAutoCollectToggle = nil
Items.EarlyAutoCollectNotInLobby = false
Items.EarlyAutoCollectPauseUntil = 0
Items.FullPriorityCollectUnlocked = true
Items.MovementPaused = false
Items.AutoPickupEnabled = false
Items.AutoPickupToggle = nil
Items.AutoPickupPart = nil
Items.AutoPickupFollowConnection = nil
Items.AutoPickupTouchConnection = nil
Items.AutoPickupTouchEndedConnection = nil
Items.AutoPickupTouching = {}
Items.Burst = { Until = 0, Object = nil, Part = nil, Name = nil }
Items.Crates = {}
Items.KnownCrates = {}
Items.CratePartCache = {}
Items.CrateFireCache = {}
Items.CrateUsedCache = {}
Items.CrateFireCacheInterval = 0.4
Items.CrateUsedCacheInterval = 0.1
Items.CrateWatcherConnections = {}
Items.CrateWatcherRoot = nil
Items.CrateCollectPart = nil
Items.CollectCratesBusy = false
Items.CollectCratesSlapInterval = 0.1
Items.FastCollectCratesEnabled = false
Items.FastCollectCratesInterval = 0.12
Items.FastCollectCratesBox = nil
Items.FastCollectCratesBoxSize = Vector3.new(20, 20, 20)
Items.CrateAuraEnabled = false
Items.CrateAuraInterval = 0.09
Items.LastCrateNotificationAt = 0
Items.AutoBombBusEnabled = false
Items.AutoGotoCrateEnabled = false
Items.GetAllItemsEnabled = false
Items.CollectCratesMaxRuntime = 180

local Speed = { Enabled = false, Value = 32, Min = 16, Max = 120, Step = 2, Connection = nil }
local SpeedBoostAmount = 0

function Speed.Apply(dt)
	if not Speed.Enabled then return end
	if Net.TeleportBusy then return end
	if os.clock() - Net.LastTeleportAt < 0.15 then return end
	local root, character = Net.GetRoot()
	local humanoid = Net.GetHumanoid(character)
	if not root or not humanoid or humanoid.Health <= 0 or not root.Parent then return end
	if Items.MovementPaused or humanoid.PlatformStand then return end
	local state = humanoid:GetState()
	if state == Enum.HumanoidStateType.Ragdoll or state == Enum.HumanoidStateType.Physics
		or state == Enum.HumanoidStateType.FallingDown then return end
	local direction = humanoid.MoveDirection
	if direction.Magnitude <= 0.01 then return end
	direction = Vector3.new(direction.X, 0, direction.Z).Unit
	local targetSpeed = math.min(Speed.Value + SpeedBoostAmount, Net.MaxSpeed)
	local target = direction * targetSpeed
	local velocity = root.AssemblyLinearVelocity
	local blend = math.clamp((dt or 0.016) * 12, 0, 1)
	root.AssemblyLinearVelocity = Vector3.new(
		velocity.X + (target.X - velocity.X) * blend,
		velocity.Y,
		velocity.Z + (target.Z - velocity.Z) * blend
	)
end

function Speed.Release()
	local root = Net.GetRoot()
	if not root then return end
	local velocity = root.AssemblyLinearVelocity
	root.AssemblyLinearVelocity = Vector3.new(0, velocity.Y, 0)
end

function Speed.SetEnabled(state, silent)
	Speed.Enabled = state == true
	if Speed.Enabled then
		if not Speed.Connection then Speed.Connection = RunService.RenderStepped:Connect(Speed.Apply) end
		if not silent then createNotification("Walk Speed", "Speed on at " .. tostring(Speed.Value) .. " (WalkSpeed stays 16).", "Success") end
	else
		if Speed.Connection then
			Speed.Connection:Disconnect()
			Speed.Connection = nil
		end
		Speed.Release()
		if not silent then createNotification("Walk Speed", "Speed disabled.") end
	end
end

function Speed.SetValue(value, silent)
	Speed.Value = math.clamp(tonumber(value) or Speed.Value, Speed.Min, Speed.Max)
	if Speed.Enabled and not silent then
		createNotification("Walk Speed", "Speed set to " .. tostring(math.floor(Speed.Value + 0.5)) .. ".")
	end
end

Teleport.Locations = {
	{ Name = "Acid", Position = Vector3.new(-113, 14, -625) },
	{ Name = "Barn", Position = Vector3.new(477, 87, 318) },
	{ Name = "Beach", Position = Vector3.new(-463, 13, -702) },
	{ Name = "Bob Cave", Position = Vector3.new(315, 49, -576) },
	{ Name = "Bone Pit", Position = Vector3.new(-344, -150, -414) },
	{ Name = "Bunker", Position = Vector3.new(464, 29, 323) },
	{ Name = "Crystal", Position = Vector3.new(488, -50, -272) },
	{ Name = "Forest", Position = Vector3.new(7, 18, 4) },
	{ Name = "Lighthouse", Position = Vector3.new(113, 14, -625) },
	{ Name = "Saloon", Position = Vector3.new(-576, 17, -188) },
	{ Name = "School", Position = Vector3.new(494, 47, -322) },
	{ Name = "Shop", Position = Vector3.new(-575, 13, -481) },
	{ Name = "Towers", Position = Vector3.new(-31, 93, 428) },
	{ Name = "Tunnels", Position = Vector3.new(-561, -35, -234) },
	{ Name = "Volcano", Position = Vector3.new(-304, -26, 379) },
	{ Name = "Watch Tower", Position = Vector3.new(78, 124, 101) },
}

function Utility.NormalizeName(text) return string.lower(tostring(text):gsub("\226\128\153", "'")) end

function Utility.GetObjectCFrame(object)
	if object:IsA("BasePart") then return object.CFrame end
	if object:IsA("Model") then return object:GetPivot() end
	if object:IsA("Tool") then
		local handle = object:FindFirstChild("Handle")
		if handle and handle:IsA("BasePart") then return handle.CFrame end
	end
	local part = object:FindFirstChildWhichIsA("BasePart", true)
	return part and part.CFrame or nil
end

--==================================================================
-- Main: barn code
--==================================================================
function Main.IsCodeRelevantName(text)
	local lower = string.lower(tostring(text))
	for _, word in ipairs(Main.CodeKeywords) do
		if string.find(lower, word, 1, true) then return true end
	end
	return string.find(lower, "barn", 1, true) ~= nil
end

function Main.GetPuzzleSearchRoots()
	local roots, seen = {}, {}
	local function addRoot(object)
		if object and not seen[object] then
			seen[object] = true
			table.insert(roots, object)
		end
	end
	local map = workspace:FindFirstChild("Map")
	if map then
		for _, object in ipairs(map:GetChildren()) do
			if Main.IsCodeRelevantName(object.Name) then addRoot(object) end
		end
	end
	local ok, parts = pcall(function() return workspace:GetPartBoundsInRadius(Main.CodeSearchOrigin, Main.CodeSearchRadius) end)
	if ok and parts then
		for _, part in ipairs(parts) do
			local object = part
			local chosen = nil
			while object and object ~= workspace do
				if (object:IsA("Folder") or object:IsA("Model")) and Main.IsCodeRelevantName(object.Name) then
					chosen = object
					break
				end
				object = object.Parent
			end
			addRoot(chosen or part)
		end
	end
	return roots
end

function Main.GetCodePieceFromAssetName(name)
	local text = tostring(name)
	local exact = string.match(text, "^%s*(%d+)%s*$")
	if exact and #exact <= 4 then return exact end
	return string.match(text, "^%s*[Nn]umber%s*(%d)%s*$") or string.match(text, "^%s*[Dd]igit%s*(%d)%s*$")
end

function Main.GetPuzzleCode()
	local found, ids = {}, {}
	local function isRelevant(object)
		local full = string.lower(object:GetFullName())
		for _, word in ipairs(Main.CodeKeywords) do
			if string.find(full, word) then return true end
		end
		return false
	end
	for _, root in ipairs(Main.GetPuzzleSearchRoots()) do
		for _, object in ipairs(root:GetDescendants()) do
			local image = nil
			if object:IsA("ImageLabel") or object:IsA("ImageButton") then
				image = object.Image
			elseif object:IsA("Decal") or object:IsA("Texture") then
				image = object.Texture
			end
			if image and image ~= "" and isRelevant(object) then
				local id = tonumber(string.match(image, "%d+"))
				if id and not found[id] then
					found[id] = true
					table.insert(ids, id)
				end
			end
		end
	end
	local code = ""
	for _, id in ipairs(ids) do
		local ok, info = pcall(function() return MarketplaceService:GetProductInfo(id) end)
		if ok and info and info.Name then
			local piece = Main.GetCodePieceFromAssetName(info.Name)
			if piece then code = code .. piece end
		end
	end
	return code
end

function Main.GetBarnKeypadButtonText(object)
	local text = tostring(object.Name or "")
	local scanned = 0
	for _, descendant in ipairs(object:GetDescendants()) do
		if descendant:IsA("TextLabel") or descendant:IsA("TextButton") or descendant:IsA("TextBox") then
			text ..= " " .. tostring(descendant.Text)
		end
		scanned += 1
		if scanned >= 120 then break end
	end
	return string.lower(text)
end

function Main.TextMatchesDigit(text, digit)
	text = string.lower(tostring(text or ""))
	digit = tostring(digit)
	return text == digit
		or string.find(text, "number%s*" .. digit) ~= nil
		or string.find(text, "digit%s*" .. digit) ~= nil
		or string.find(text, "button%s*" .. digit) ~= nil
		or string.find(text, "key%s*" .. digit) ~= nil
		or string.find(text, "%f[%d]" .. digit .. "%f[%D]") ~= nil
end

function Main.IsBarnSubmitButton(object, text)
	text = string.lower(tostring(text or object.Name or ""))
	for _, word in ipairs({ "green", "enter", "submit", "confirm", "accept", "check" }) do
		if string.find(text, word, 1, true) then return true end
	end
	if object:IsA("BasePart") then
		local color = object.Color
		return color.G > 0.45 and color.G > color.R * 1.3 and color.G > color.B * 1.3
	end
	return false
end

function Main.GetBarnKeypadSearchObjects()
	local objects, seen = {}, {}
	local function add(object)
		if object and object.Parent and not seen[object] then
			seen[object] = true
			table.insert(objects, object)
		end
	end
	local ok, parts = pcall(function() return workspace:GetPartBoundsInRadius(Main.CodeSearchOrigin, Main.KeypadSearchRadius) end)
	if ok and parts then
		for _, part in ipairs(parts) do
			add(part)
			local current = part.Parent
			local depth = 0
			while current and current ~= workspace and depth < 4 do
				add(current)
				current = current.Parent
				depth += 1
			end
		end
	end
	return objects
end

function Main.FindBarnKeypadButton(target, isSubmit)
	local bestObject, bestScore = nil, -1
	for _, object in ipairs(Main.GetBarnKeypadSearchObjects()) do
		local text = Main.GetBarnKeypadButtonText(object)
		local full = string.lower(object:GetFullName())
		local score = -1
		if isSubmit then
			if Main.IsBarnSubmitButton(object, text) then score = 25 end
		elseif Main.TextMatchesDigit(text, target) then
			score = 25
		end
		if score > 0 then
			if string.find(full, "keypad", 1, true) then score += 8 end
			if string.find(full, "button", 1, true) then score += 5 end
			if string.find(full, "barn", 1, true) then score += 4 end
			if object:IsA("BasePart") then score += 2 end
			if score > bestScore then
				bestScore = score
				bestObject = object
			end
		end
	end
	return bestObject
end

function Main.ActivateBarnKeypadButton(button)
	if not button or not button.Parent then return false end
	local clicked = false
	for _, descendant in ipairs(button:GetDescendants()) do
		if descendant:IsA("ClickDetector") and type(fireclickdetector) == "function" then
			pcall(function() fireclickdetector(descendant) clicked = true end)
		elseif descendant:IsA("ProximityPrompt") then
			pcall(function()
				if type(fireproximityprompt) == "function" then
					fireproximityprompt(descendant)
				else
					descendant:InputHoldBegin()
					task.wait(math.max(descendant.HoldDuration, 0.05))
					descendant:InputHoldEnd()
				end
				clicked = true
			end)
		end
	end
	if button:IsA("ClickDetector") and type(fireclickdetector) == "function" then
		pcall(function() fireclickdetector(button) clicked = true end)
	elseif button:IsA("ProximityPrompt") then
		pcall(function()
			if type(fireproximityprompt) == "function" then
				fireproximityprompt(button)
			else
				button:InputHoldBegin()
				task.wait(math.max(button.HoldDuration, 0.05))
				button:InputHoldEnd()
			end
			clicked = true
		end)
	elseif button:IsA("BasePart") and type(firetouchinterest) == "function" then
		local root = Net.GetRoot()
		if root then
			pcall(function()
				firetouchinterest(root, button, 0)
				task.wait(0.04)
				firetouchinterest(root, button, 1)
				clicked = true
			end)
		end
	end
	return clicked
end

function Main.EnterBarnKeypadCode(code)
	code = tostring(code or ""):gsub("%D", "")
	if code == "" then return false end
	local pressed = 0
	for digit in string.gmatch(code, "%d") do
		if not Main.ActivateBarnKeypadButton(Main.FindBarnKeypadButton(digit, false)) then return false end
		pressed += 1
		task.wait(0.09)
	end
	if not Main.ActivateBarnKeypadButton(Main.FindBarnKeypadButton(nil, true)) then return false end
	return pressed == #code
end

function Main.GetCountdownNumber(text)
	text = tostring(text or "")
	local exact = string.match(text, "^%s*(%d+)%s*$")
	if exact then return tonumber(exact) end
	local minutes, seconds = string.match(text, "^%s*(%d+)%s*:%s*(%d+)%s*$")
	if minutes and seconds then return tonumber(minutes) * 60 + tonumber(seconds) end
	return nil
end

function Main.GetTimerCandidateScore(object, number)
	if not number or number < 0 or number > 600 then return -1 end
	local score = 0
	local fullName = string.lower(object:GetFullName())
	local text = string.lower(tostring(object.Text))
	for _, word in ipairs({ "timer", "time", "countdown", "count", "start", "starting", "bus", "round", "match" }) do
		if string.find(fullName, word, 1, true) then score += 10 end
		if string.find(text, word, 1, true) then score += 8 end
	end
	if object.Visible then score += 2 end
	if string.match(tostring(object.Text), "^%s*%d+%s*$") then score += 3 end
	return score
end

Main.TimerScanInterval = 0.35

function Main.FindSlapRoyaleTimer()
	local now = os.clock()
	local cached = Main.TimerCachedObject
	if cached and cached.Parent
		and (cached:IsA("TextLabel") or cached:IsA("TextButton") or cached:IsA("TextBox")) then
		local number = Main.GetCountdownNumber(cached.Text)
		if number then
			Main.TimerLastScanAt = now
			Main.TimerCachedNumber = number
			return number, cached
		end
	end
	if Main.TimerLastScanAt and now - Main.TimerLastScanAt < Main.TimerScanInterval then
		return Main.TimerCachedNumber, Main.TimerCachedObject
	end
	Main.TimerLastScanAt = now

	local bestObject, bestNumber, bestScore = nil, nil, -1
	local playerGui = player:FindFirstChild("PlayerGui")
	if not playerGui then return nil, nil end

	-- narrow pass first
	local containers = {}
	for _, descendant in ipairs(playerGui:GetDescendants()) do
		local name = string.lower(descendant.Name)
		if (descendant:IsA("Frame") or descendant:IsA("ScreenGui"))
			and (string.find(name, "timer", 1, true) or string.find(name, "count", 1, true)
				or string.find(name, "round", 1, true) or string.find(name, "bus", 1, true)) then
			table.insert(containers, descendant)
		end
	end
	local function consider(object)
		if not (object:IsA("TextLabel") or object:IsA("TextButton") or object:IsA("TextBox")) then return end
		local number = Main.GetCountdownNumber(object.Text)
		local score = Main.GetTimerCandidateScore(object, number)
		if score > bestScore then
			bestObject = object
			bestNumber = number
			bestScore = score
		end
	end
	if #containers > 0 then
		for _, container in ipairs(containers) do
			for _, object in ipairs(container:GetDescendants()) do consider(object) end
		end
	end
	if bestScore < 20 then
		for _, object in ipairs(playerGui:GetDescendants()) do consider(object) end
	end

	Main.TimerCachedObject = bestObject
	Main.TimerCachedNumber = bestNumber
	return bestNumber, bestObject
end

--==================================================================
-- Teleport gates
--==================================================================
function Teleport.GetCooldownLeft() return math.max(0, math.ceil(Teleport.LockedUntil - os.clock())) end
function Teleport.IsLocked() return os.clock() < Teleport.LockedUntil end

function Teleport.ResetStrikesIfReady()
	if Teleport.LastClickAt == 0 or os.clock() - Teleport.LastClickAt >= Teleport.Cooldown then
		Teleport.Strikes = 0
		Teleport.LockedUntil = 0
	end
end

function Teleport.IsLocalRagdolled(character, humanoid)
	if not character or not humanoid then return false end
	for _, statusName in ipairs({ "Ragdoll", "Ragdolled", "IsRagdolled", "Knocked", "KnockedDown", "Downed" }) do
		if character:GetAttribute(statusName) == true or humanoid:GetAttribute(statusName) == true then return true end
		local statusObject = character:FindFirstChild(statusName, true) or humanoid:FindFirstChild(statusName, true)
		if statusObject then
			if statusObject:IsA("BoolValue") then
				if statusObject.Value == true then return true end
			else
				return true
			end
		end
	end
	local state = humanoid:GetState()
	return humanoid.PlatformStand or state == Enum.HumanoidStateType.Ragdoll
		or state == Enum.HumanoidStateType.Physics or state == Enum.HumanoidStateType.FallingDown
end

function Teleport.UpdateLocalStability()
	local root, character = Net.GetRoot()
	local humanoid = Net.GetHumanoid(character)
	local now = os.clock()
	if not humanoid or not root or humanoid.Health <= 0 then
		Teleport.LastRagdolledAt = now
		return
	end
	local state = humanoid:GetState()
	if state == Enum.HumanoidStateType.Jumping or state == Enum.HumanoidStateType.Freefall then Teleport.LastJumpAt = now end
	if Teleport.IsLocalRagdolled(character, humanoid) then Teleport.LastRagdolledAt = now end
end

function Teleport.StartStabilityWatcher()
	if Teleport.StabilityConnection then return end
	Teleport.StabilityConnection = RunService.Heartbeat:Connect(function()
		local now = os.clock()
		if now - Teleport.LastStabilityCheckAt < Teleport.StabilityCheckInterval then return end
		Teleport.LastStabilityCheckAt = now
		Teleport.UpdateLocalStability()
	end)
end

function Teleport.StopStabilityWatcher()
	if Teleport.StabilityConnection then
		Teleport.StabilityConnection:Disconnect()
		Teleport.StabilityConnection = nil
	end
end

Teleport.StartStabilityWatcher()

function Teleport.CanPassStabilityGate()
	local now = os.clock()
	local waitTime = Teleport.StabilityWait
	local jumpLeft = waitTime - (now - Teleport.LastJumpAt)
	if jumpLeft > 0 then
		Notify.Show("Teleport", "Wait after jumping. " .. tostring(math.ceil(jumpLeft)) .. "s.", "Warning", nil, 1.6, true)
		return false
	end
	local ragdollLeft = waitTime - (now - (Teleport.LastRagdolledAt or now))
	if ragdollLeft > 0 then
		Notify.Show("Teleport", "Recovering from ragdoll. " .. tostring(math.ceil(ragdollLeft)) .. "s.", "Warning", nil, 1.6, true)
		return false
	end
	local busLeft = waitTime - (now - (Teleport.LastBusLandingAt or 0))
	if busLeft > 0 then
		Notify.Show("Teleport", "Wait after bus landing. " .. tostring(math.ceil(busLeft)) .. "s.", "Warning", nil, 1.6, true)
		return false
	end
	return true
end

function Teleport.GetWaitBeforeTeleport(debounceOverride)
	local now = os.clock()
	if Teleport.IsLocked() then return math.max(0, Teleport.LockedUntil - now) end
	local debounce = tonumber(debounceOverride or Teleport.Debounce) or 0
	if Teleport.LastClickAt ~= 0 then return math.max(0, debounce - (now - Teleport.LastClickAt)) end
	return 0
end

function Teleport.CanTeleport(debounceOverride, ignoreStability, silent)
	if not ignoreStability and not Teleport.CanPassStabilityGate() then return false end
	if Teleport.IsLocked() then
		if not silent then Notify.Show("Cooldown", "Wait " .. tostring(Teleport.GetCooldownLeft()) .. "s.", "Warning", nil, 2.2, true) end
		return false
	end
	local now = os.clock()
	local debounce = tonumber(debounceOverride or Teleport.Debounce) or 0
	if Teleport.LastClickAt ~= 0 then
		local left = debounce - (now - Teleport.LastClickAt)
		if left > 0 then
			if not silent then Notify.Show("Cooldown", "Wait " .. tostring(math.max(1, math.ceil(left))) .. "s.", "Warning", nil, 2.2, true) end
			return false
		end
	end
	Teleport.ResetStrikesIfReady()
	return true
end

function Teleport.AddStrike()
	Teleport.LastClickAt = os.clock()
	Teleport.Strikes += 1
	if Teleport.Strikes >= Teleport.MaxStrikes then
		Teleport.LockedUntil = os.clock() + Teleport.Cooldown
		Teleport.Strikes = 0
	end
end

function Teleport.AddFixedStrike(maxStrikes, cooldown)
	Teleport.LastClickAt = os.clock()
	Teleport.Strikes += 1
	if Teleport.Strikes >= (maxStrikes or Teleport.DefaultMaxStrikes) then
		Teleport.LockedUntil = os.clock() + (cooldown or Teleport.DefaultCooldown)
		Teleport.Strikes = 0
	end
end

function Teleport.StartFBlock(duration)
	Pickup.Block(duration or Teleport.PostFLock)
end

function Teleport.StartBusLandingLock(duration)
	local lockDuration = duration or Teleport.StabilityWait
	Teleport.LastBusLandingAt = os.clock()
	Teleport.LockedUntil = math.max(Teleport.LockedUntil, os.clock() + lockDuration)
	Pickup.Block(lockDuration)
end

--==================================================================
-- Teleport geometry
--==================================================================
function Teleport.GetGroundCFrame(position, excludeInstances, stayClose)
	local params = RaycastParams.new()
	params.FilterType = Enum.RaycastFilterType.Exclude
	params.FilterDescendantsInstances = excludeInstances or {}
	local overlapParams = OverlapParams.new()
	overlapParams.FilterType = Enum.RaycastFilterType.Exclude
	overlapParams.FilterDescendantsInstances = excludeInstances or {}
	local function hasRoom(candidate)
		local touching = workspace:GetPartBoundsInBox(CFrame.new(candidate + Vector3.new(0, 2, 0)), Vector3.new(4, 5, 4), overlapParams)
		for _, part in ipairs(touching) do
			if part.CanCollide and part.Transparency < 0.95 then return false end
		end
		return true
	end
	local offsets = stayClose and {
		Vector3.zero, Vector3.new(2, 0, 0), Vector3.new(-2, 0, 0), Vector3.new(0, 0, 2), Vector3.new(0, 0, -2),
		Vector3.new(3, 0, 3), Vector3.new(-3, 0, 3), Vector3.new(3, 0, -3), Vector3.new(-3, 0, -3),
	} or {
		Vector3.zero, Vector3.new(6, 0, 0), Vector3.new(-6, 0, 0), Vector3.new(0, 0, 6), Vector3.new(0, 0, -6),
		Vector3.new(8, 0, 8), Vector3.new(-8, 0, 8), Vector3.new(8, 0, -8), Vector3.new(-8, 0, -8),
	}
	for _, offset in ipairs(offsets) do
		local result = workspace:Raycast(position + offset + Vector3.new(0, 6, 0), Vector3.new(0, -90, 0), params)
		local candidate = result and (result.Position + Vector3.new(0, 4, 0)) or (position + offset + Vector3.new(0, 4, 0))
		if hasRoom(candidate) then return CFrame.new(candidate) end
	end
	return CFrame.new(position + Vector3.new(0, 4, 0))
end

function Teleport.GetItemCFrame(itemPart, excludeInstances)
	local position = itemPart.Position
	local params = RaycastParams.new()
	params.FilterType = Enum.RaycastFilterType.Exclude
	params.FilterDescendantsInstances = excludeInstances or {}
	local overlapParams = OverlapParams.new()
	overlapParams.FilterType = Enum.RaycastFilterType.Exclude
	overlapParams.FilterDescendantsInstances = excludeInstances or {}
	local function hasRoom(candidate)
		local touching = workspace:GetPartBoundsInBox(CFrame.new(candidate + Vector3.new(0, 1.8, 0)), Vector3.new(2.8, 4.4, 2.8), overlapParams)
		for _, part in ipairs(touching) do
			if part ~= itemPart and part.CanCollide and part.Transparency < 0.95 then return false end
		end
		return true
	end
	local function canSeeItem(candidate)
		local itemFocus = position + Vector3.new(0, 1, 0)
		local viewPosition = candidate + Vector3.new(0, 1.6, 0)
		local direction = itemFocus - viewPosition
		if direction.Magnitude <= 0.1 then return true end
		local result = workspace:Raycast(viewPosition, direction, params)
		return not result or (result.Position - itemFocus).Magnitude <= 1.5
	end
	local roofResult = workspace:Raycast(position + Vector3.new(0, 0.5, 0), Vector3.new(0, 7, 0), params)
	local hasRoof = roofResult and roofResult.Instance and roofResult.Instance.CanCollide and roofResult.Instance.Transparency < 0.95
	local centerOffsets = { Vector3.zero, Vector3.new(1, 0, 0), Vector3.new(-1, 0, 0), Vector3.new(0, 0, 1), Vector3.new(0, 0, -1) }
	local roofOffsets = {
		Vector3.new(0.8, 0, 0), Vector3.new(-0.8, 0, 0), Vector3.new(0, 0, 0.8), Vector3.new(0, 0, -0.8),
		Vector3.new(1.4, 0, 1.4), Vector3.new(-1.4, 0, 1.4), Vector3.new(1.4, 0, -1.4), Vector3.new(-1.4, 0, -1.4),
		Vector3.new(2, 0, 0), Vector3.new(-2, 0, 0), Vector3.new(0, 0, 2), Vector3.new(0, 0, -2),
	}
	local sideOffsets = {
		Vector3.new(3, 0, 0), Vector3.new(-3, 0, 0), Vector3.new(0, 0, 3), Vector3.new(0, 0, -3),
		Vector3.new(4, 0, 4), Vector3.new(-4, 0, 4), Vector3.new(4, 0, -4), Vector3.new(-4, 0, -4),
	}
	local searchOffsets = hasRoof and roofOffsets or centerOffsets
	local rayStart = math.min((itemPart.Size.Y / 2) + 1.5, 4)
	if not hasRoof then
		local result = workspace:Raycast(position + Vector3.new(0, rayStart, 0), Vector3.new(0, -35, 0), params)
		if result and result.Position.Y <= position.Y + 0.6 and position.Y - result.Position.Y <= 18 then
			local candidate = result.Position + Vector3.new(0, 4, 0)
			if hasRoom(candidate) then return CFrame.new(candidate) end
		end
	end
	for _, offset in ipairs(searchOffsets) do
		local result = workspace:Raycast(position + offset + Vector3.new(0, rayStart, 0), Vector3.new(0, -35, 0), params)
		if result and result.Position.Y <= position.Y + 0.6 and position.Y - result.Position.Y <= 18 then
			local candidate = result.Position + Vector3.new(0, 4, 0)
			if hasRoom(candidate) and (not hasRoof or canSeeItem(candidate)) then return CFrame.new(candidate) end
		end
	end
	for _, offset in ipairs(searchOffsets) do
		local result = workspace:Raycast(position + offset + Vector3.new(0, 1.5, 0), Vector3.new(0, -20, 0), params)
		if result and math.abs(result.Position.Y - position.Y) <= 12 then
			local candidate = result.Position + Vector3.new(0, 4, 0)
			if hasRoom(candidate) and (not hasRoof or canSeeItem(candidate)) then return CFrame.new(candidate) end
		end
	end
	for _, offset in ipairs(searchOffsets) do
		local candidate = position + offset + Vector3.new(0, 4, 0)
		if hasRoom(candidate) and (not hasRoof or canSeeItem(candidate)) then return CFrame.new(candidate) end
	end
	if hasRoof then
		for _, offset in ipairs(sideOffsets) do
			local result = workspace:Raycast(position + offset + Vector3.new(0, 1.5, 0), Vector3.new(0, -20, 0), params)
			if result and math.abs(result.Position.Y - position.Y) <= 12 then
				local candidate = result.Position + Vector3.new(0, 4, 0)
				if hasRoom(candidate) and canSeeItem(candidate) then return CFrame.new(candidate) end
			end
		end
	end
	return CFrame.new(position + Vector3.new(0, 4, 0))
end

function Teleport.ToLocation(locationName, position, forceTeleport)
	if forceTeleport then
		Teleport.LockedUntil = 0
		Teleport.LastClickAt = 0
		Teleport.Strikes = 0
	elseif not Teleport.CanTeleport() then
		return
	end
	if typeof(position) == "CFrame" then position = position.Position end
	if typeof(position) ~= "Vector3" then
		for _, location in ipairs(Teleport.Locations) do
			if location.Name == locationName then
				position = location.Position
				break
			end
		end
	end
	if typeof(position) ~= "Vector3" then
		createNotification("Teleport", "Unknown location: " .. tostring(locationName), "Error")
		return
	end
	local character, root = Net.WaitForStable(0.6)
	if not character or not root then
		character, root = Wait.ForCharacter(6)
	end
	if not character or not root then
		createNotification("Teleport", "Could not find your character.", "Error")
		return
	end
	Net.Teleport(root, Teleport.GetGroundCFrame(position, { character }))
	if not forceTeleport then
		Teleport.AddStrike()
		Teleport.StartFBlock()
	end
	createNotification("Teleport", "Teleported to " .. locationName)
end

--==================================================================
-- Bus helpers
--==================================================================
function Teleport.GetBusCandidateFromObject(object)
	local current = object
	local candidate = nil
	while current and current ~= workspace do
		local name = Utility.NormalizeName(current.Name)
		if string.find(name, "bus", 1, true) and (current:IsA("Model") or current:IsA("BasePart")) then candidate = current end
		current = current.Parent
	end
	return candidate
end

function Teleport.GetBusParts(candidate)
	local parts = {}
	if not candidate or not candidate.Parent then return parts end
	if candidate:IsA("BasePart") then
		table.insert(parts, candidate)
		return parts
	end
	for _, object in ipairs(candidate:GetDescendants()) do
		if object:IsA("BasePart") then table.insert(parts, object) end
	end
	return parts
end

function Teleport.GetObjectWorldPosition(object)
	if object:IsA("BasePart") then return object.Position end
	if object:IsA("Model") then
		local ok, pivot = pcall(function() return object:GetPivot() end)
		if ok and pivot then return pivot.Position end
	end
	return nil
end

function Teleport.IsSchoolHouseBusCandidate(candidate)
	local position = Teleport.GetObjectWorldPosition(candidate)
	return position and (position - Vector3.new(494, 47, -322)).Magnitude <= 220
end

function Teleport.FindSchoolBusTopTarget()
	local root = Net.GetRoot()
	local seen = {}
	local bestCandidate, bestParts, bestDistance = nil, nil, math.huge
	for _, object in ipairs(workspace:GetDescendants()) do
		local candidate = Teleport.GetBusCandidateFromObject(object)
		if candidate and candidate.Parent and not seen[candidate] and not Teleport.IsSchoolHouseBusCandidate(candidate) then
			seen[candidate] = true
			local parts = Teleport.GetBusParts(candidate)
			local position = Teleport.GetObjectWorldPosition(candidate)
			if #parts > 0 and position then
				local distance = root and (root.Position - position).Magnitude or 0
				if distance < bestDistance then
					bestDistance = distance
					bestCandidate = candidate
					bestParts = parts
				end
			end
		end
	end
	return bestCandidate, bestParts
end

function Teleport.MakeBusCollidable(parts)
	for _, part in ipairs(parts or {}) do
		if part and part.Parent then
			pcall(function()
				part.CanCollide = true
				part.CustomPhysicalProperties = PhysicalProperties.new(0.7, 1, 0, 100, 0)
			end)
		end
	end
end

function Teleport.GetBusTopCFrame(candidate, parts)
	local topPart, topY = nil, -math.huge
	for _, part in ipairs(parts or {}) do
		if part and part.Parent then
			local partTopY = part.Position.Y + (part.Size.Y * 0.5)
			if partTopY > topY then
				topY = partTopY
				topPart = part
			end
		end
	end
	if not topPart then return nil end
	local targetPosition = topPart.Position + Vector3.new(0, (topPart.Size.Y * 0.5) + 5, 0)
	local platformPosition = Vector3.new(topPart.Position.X, topY + 0.15, topPart.Position.Z)
	if candidate and candidate:IsA("Model") then
		local ok, boxCFrame, boxSize = pcall(function() return candidate:GetBoundingBox() end)
		if ok and boxCFrame and boxSize then
			targetPosition = Vector3.new(boxCFrame.Position.X, boxCFrame.Position.Y + (boxSize.Y * 0.5) + 5, boxCFrame.Position.Z)
			platformPosition = Vector3.new(boxCFrame.Position.X, boxCFrame.Position.Y + (boxSize.Y * 0.5) + 0.15, boxCFrame.Position.Z)
		end
	end
	return CFrame.new(targetPosition), CFrame.new(platformPosition), topPart
end

function Teleport.ToSchoolBusTop()
	if not Teleport.CanTeleport(Teleport.DefaultDebounce) then return end
	local character, root = Net.WaitForStable(0.6)
	if not character or not root then
		character, root = Wait.ForCharacter(6)
	end
	if not character or not root then
		createNotification("School Bus", "Could not find your character.", "Error")
		return
	end
	local bus, parts = Teleport.FindSchoolBusTopTarget()
	local targetCFrame = Teleport.GetBusTopCFrame(bus, parts)
	if not bus or not targetCFrame then
		createNotification("School Bus", "No bus outside the schoolhouse.", "Warning")
		return
	end
	Teleport.MakeBusCollidable(parts)
	Net.Teleport(root, targetCFrame)
	Teleport.AddFixedStrike(Teleport.DefaultMaxStrikes, Teleport.DefaultCooldown)
	Teleport.StartFBlock()
	createNotification("School Bus", "On top of the bus.", "Success")
end

--==================================================================
-- Item search
--==================================================================
local itemNames = {
	"Apple", "Bandage", "Boba", "Bomb", "Bull's Essence", "Cube of Ice", "First Aid Kit",
	"Forcefield Crystal", "Frog Potion", "Gravitation Shard", "Healing Potion", "Lightning Potion",
	"Potion of Strength", "Speed Potion", "Sphere of Fury", "Tomahawk", "True Power", "Bombs",
}
local autoCollectPriority = {
	"True Power", "Potion of Strength", "Bull's Essence", "Boba", "Speed Potion",
	"Sphere of Fury", "First Aid Kit", "Apple", "Forcefield Crystal", "Lightning Potion",
}
local permanentUseItems = { "Potion of Strength", "Bull's Essence", "Boba", "Speed Potion", "Frog Potion" }
local healingItems = { "First Aid Kit", "Healing Potion", "Apple", "Bandage" }
local priorityHotbarItems = { "True Power", "Gravitation Shard", "Lightning Potion", "Forcefield Crystal", "Tomahawk" }
local backpackSortItems = { "First Aid Kit", "Healing Potion", "Apple", "Bandage", "Sphere of Fury", "Cube of Ice", "Bomb", "Bombs" }

local itemNameAliases = { ["Bull's Essence"] = { "Bull's essence" }, ["Sphere of Fury"] = { "Sphere of fury" } }

local normalizeName = Utility.NormalizeName

local function matchesItem(toolName, itemList)
	if not toolName or not itemList then return false end
	local normalized = normalizeName(toolName)
	for _, itemName in ipairs(itemList) do
		if normalized == normalizeName(itemName) then return true end
	end
	return false
end

local function strictItemNameMatches(candidateName, wantedName)
	if candidateName == wantedName or normalizeName(candidateName) == normalizeName(wantedName) then return true end
	local aliases = itemNameAliases[wantedName]
	if aliases then
		for _, alias in ipairs(aliases) do
			if candidateName == alias or normalizeName(candidateName) == normalizeName(alias) then return true end
		end
	end
	return false
end

function Items.GetSearchRoot()
	local exact = workspace:FindFirstChild(Items.SearchRootName)
	if exact then return exact end
	local wanted = string.lower(Items.SearchRootName)
	for _, child in ipairs(workspace:GetChildren()) do
		if string.lower(child.Name) == wanted then return child end
	end
	return nil
end

Items.SearchCache = {}
Items.SearchChildrenCache = {}
Items.SearchCacheBusy = false
Items.LastSearchCacheAt = 0
Items.SearchCacheCooldown = 60
Items.SearchCacheDirty = true
Items.SearchCacheRoot = nil
Items.SearchCacheRootConnections = {}

function Items.MarkSearchCacheDirty() Items.SearchCacheDirty = true end

function Items.ClearSearchRootConnections()
	for _, connection in ipairs(Items.SearchCacheRootConnections) do connection:Disconnect() end
	Items.SearchCacheRootConnections = {}
end

function Items.WatchSearchRoot(root)
	if Items.SearchCacheRoot == root then return end
	Items.ClearSearchRootConnections()
	Items.SearchCacheRoot = root
	if not root then return end
	table.insert(Items.SearchCacheRootConnections, root.ChildAdded:Connect(Items.MarkSearchCacheDirty))
	table.insert(Items.SearchCacheRootConnections, root.ChildRemoved:Connect(Items.MarkSearchCacheDirty))
end

function Items.RebuildSearchCache()
	if Items.SearchCacheBusy then return end
	Items.SearchCacheBusy = true
	local ok, err = pcall(function()
		local root = Items.GetSearchRoot()
		Items.WatchSearchRoot(root)
		if not root then
			Items.SearchCache = {}
			Items.SearchChildrenCache = {}
			Items.LastSearchCacheAt = os.clock()
			Items.SearchCacheDirty = false
			return
		end
		local children = root:GetChildren()
		local results = {}
		local lookup = Items.SearchNameLookup
		for _, object in ipairs(children) do
			if not lookup or lookup[normalizeName(object.Name)] then table.insert(results, object) end
		end
		Items.SearchCache = results
		Items.SearchChildrenCache = children
		Items.LastSearchCacheAt = os.clock()
		Items.SearchCacheDirty = false
	end)
	Items.SearchCacheBusy = false
	if not ok then warn("[SVCLUTCHER] search cache: " .. tostring(err)) end
end

function Items.GetSearchDescendants()
	if Items.SearchCacheDirty or os.clock() - Items.LastSearchCacheAt > Items.SearchCacheCooldown then Items.RebuildSearchCache() end
	return Items.SearchCache
end

function Items.GetSearchChildren()
	if Items.SearchCacheDirty or os.clock() - Items.LastSearchCacheAt > Items.SearchCacheCooldown then Items.RebuildSearchCache() end
	return Items.SearchChildrenCache
end

function getFullCollectibleSearchPool() return Items.GetSearchChildren() end

function getStrictItemMatchObject(object, wantedName)
	local current = object
	while current and current ~= workspace do
		if strictItemNameMatches(current.Name, wantedName) then return current end
		current = current.Parent
	end
	return nil
end

local function itemNameMatches(object, wantedName) return getStrictItemMatchObject(object, wantedName) ~= nil end

function Items.FindManualItem(itemName)
	local root = Net.GetRoot()
	if not root then return nil, nil end
	local closestObject, closestPart, closestDistance = nil, nil, math.huge
	for _, object in ipairs(Items.GetSearchDescendants()) do
		local matchObject = getStrictItemMatchObject(object, itemName)
		if matchObject then
			local part = matchObject:IsA("BasePart") and matchObject or matchObject:FindFirstChildWhichIsA("BasePart", true)
			if part and part.Parent and part:IsDescendantOf(workspace) and part.Transparency < 0.95
				and part.Size.X > 0 and part.Size.Y > 0 and part.Size.Z > 0 then
				local distance = (root.Position - part.Position).Magnitude
				if distance < closestDistance then
					closestDistance = distance
					closestObject = matchObject
					closestPart = part
				end
			end
		end
	end
	return closestObject, closestPart
end

function Items.TeleportTo(itemName)
	if not Teleport.CanTeleport(Items.TeleportDebounce) then return end
	local character, root = Net.WaitForStable(0.5)
	if not character or not root then
		character, root = Wait.ForCharacter(5)
	end
	if not character or not root then
		createNotification("Items", "Could not find your character.", "Error")
		return
	end
	local itemObject, itemPart = Items.FindManualItem(itemName)
	if not itemObject or not itemPart then
		createNotification("Items", itemName .. " is not available.")
		return
	end
	Wait.Sleep(0.06)
	if not itemObject.Parent or not itemPart.Parent or itemPart.Transparency >= 0.95 then
		createNotification("Items", itemName .. " vanished before teleporting.")
		return
	end
	Net.Teleport(root, Teleport.GetItemCFrame(itemPart, { character, itemObject }), itemPart.Position)
	Teleport.AddStrike()
	Teleport.StartFBlock()
	createNotification("Items", "Teleported to " .. itemName)
end

--==================================================================
-- Movement pause
--==================================================================
local movementSave = nil

local function setMovementPaused(paused)
	local character = player.Character
	local humanoid = Net.GetHumanoid(character)
	Items.MovementPaused = paused == true
	if not humanoid then return end
	if paused then
		if not movementSave or movementSave.Character ~= character then
			movementSave = {
				Character = character, WalkSpeed = humanoid.WalkSpeed, JumpPower = humanoid.JumpPower,
				JumpHeight = humanoid.JumpHeight, AutoRotate = humanoid.AutoRotate,
			}
		end
		humanoid.WalkSpeed = 0
		humanoid.JumpPower = 0
		humanoid.JumpHeight = 0
		humanoid.AutoRotate = false
	elseif movementSave then
		if movementSave.Character == character then
			humanoid.WalkSpeed = movementSave.WalkSpeed
			humanoid.JumpPower = movementSave.JumpPower
			humanoid.JumpHeight = movementSave.JumpHeight
			humanoid.AutoRotate = movementSave.AutoRotate
		end
		movementSave = nil
	end
end

--==================================================================
-- Crates
--==================================================================
function Items.GetCratePart(crate)
	if not crate or not crate.Parent or not crate:IsDescendantOf(workspace) then return nil end
	if crate:IsA("BasePart") then
		Items.CratePartCache[crate] = crate
		return crate
	end
	local cached = Items.CratePartCache[crate]
	if cached and cached.Parent and cached:IsDescendantOf(crate) then return cached end
	local part = crate:IsA("Model") and (crate.PrimaryPart or crate:FindFirstChildWhichIsA("BasePart", true))
		or crate:FindFirstChildWhichIsA("BasePart", true)
	if part then Items.CratePartCache[crate] = part end
	return part
end

function Items.GetShipmentCratesRoot()
	local shipments = workspace:FindFirstChild("Shipments")
	return shipments and shipments:FindFirstChild("Crates")
end

function Items.GetShipmentCrates()
	local root = Items.GetShipmentCratesRoot()
	local crates = {}
	if not root then return crates end
	for _, object in ipairs(root:GetChildren()) do
		if object.Name == "Crate" then table.insert(crates, object) end
	end
	return crates
end

function Items.GetCrateRoot(object)
	local cratesRoot = Items.GetShipmentCratesRoot()
	if cratesRoot and object and object:IsDescendantOf(cratesRoot) then
		local current = object
		while current and current ~= cratesRoot do
			if current.Name == "Crate" and Items.GetCratePart(current) then return current end
			current = current.Parent
		end
	end
	return nil
end

function Items.RefreshCrates()
	local live = {}
	for _, crate in ipairs(Items.Crates) do
		if Items.GetCratePart(crate) then
			table.insert(live, crate)
		else
			Items.KnownCrates[crate] = nil
			Items.CratePartCache[crate] = nil
			Items.CrateFireCache[crate] = nil
			Items.CrateUsedCache[crate] = nil
		end
	end
	Items.Crates = live
end

function Items.TrackCrate(crate)
	local crateRoot = Items.GetCrateRoot(crate)
	if not crateRoot then return end
	if Items.KnownCrates[crateRoot] then return end
	Items.KnownCrates[crateRoot] = true
	Items.CratePartCache[crateRoot] = Items.GetCratePart(crateRoot)
	Items.CrateFireCache[crateRoot] = nil
	Items.CrateUsedCache[crateRoot] = nil
	table.insert(Items.Crates, crateRoot)
	local now = os.clock()
	if now - Items.LastCrateNotificationAt >= 3 then
		Items.LastCrateNotificationAt = now
		createNotification("Meteor Crate", "Crate detected.", "Info")
	end
end

function Items.ScanCratesNow()
	local root = Items.GetShipmentCratesRoot()
	if not root then return end
	for _, object in ipairs(root:GetChildren()) do
		if object.Name == "Crate" then Items.TrackCrate(object) end
	end
	Items.RefreshCrates()
end

function Items.ClearCrateWatcher()
	for _, connection in ipairs(Items.CrateWatcherConnections) do
		pcall(function() connection:Disconnect() end)
	end
	table.clear(Items.CrateWatcherConnections)
	table.clear(Items.Crates)
	table.clear(Items.KnownCrates)
	table.clear(Items.CratePartCache)
	table.clear(Items.CrateFireCache)
	table.clear(Items.CrateUsedCache)
	Items.CrateWatcherRoot = nil
end

function Items.StartCrateWatcher()
	local root = Items.GetShipmentCratesRoot()
	if not root then
		task.spawn(function()
			for _ = 1, 300 do
				task.wait(1)
				root = Items.GetShipmentCratesRoot()
				if root then
					Items.StartCrateWatcher()
					return
				end
			end
		end)
		return
	end
	if Items.CrateWatcherRoot == root then return end
	Items.CrateWatcherRoot = root
	table.insert(Items.CrateWatcherConnections, root.ChildAdded:Connect(function(object)
		if object.Name ~= "Crate" then return end
		task.defer(function() Items.TrackCrate(object) end)
		task.delay(0.3, function() Items.TrackCrate(object) end)
	end))
	table.insert(Items.CrateWatcherConnections, root.ChildRemoved:Connect(function(object)
		Items.KnownCrates[object] = nil
		Items.CratePartCache[object] = nil
		Items.CrateFireCache[object] = nil
		Items.CrateUsedCache[object] = nil
		Items.RefreshCrates()
	end))
	task.spawn(Items.ScanCratesNow)
end

function Items.IsActiveCrateFireObject(object)
	if not object then return false end
	local objectName = normalizeName(object.Name)
	if object:IsA("Fire") and object.Enabled ~= false then return true end
	if object:IsA("ParticleEmitter") and object.Enabled ~= false then
		return string.find(objectName, "fire") or string.find(objectName, "flame") or string.find(objectName, "burn")
			or string.find(objectName, "smoke") or string.find(objectName, "ember")
	end
	if object:IsA("PointLight") or object:IsA("SpotLight") or object:IsA("SurfaceLight") then
		return object.Enabled ~= false and (string.find(objectName, "fire") or string.find(objectName, "flame") or string.find(objectName, "burn"))
	end
	return false
end

function Items.CrateHasActiveFire(crate)
	if not crate or not crate.Parent then return false end
	local now = os.clock()
	local cached = Items.CrateFireCache[crate]
	if cached and now - cached.At < Items.CrateFireCacheInterval then return cached.Value end
	local hasFire = Items.IsActiveCrateFireObject(crate)
	if not hasFire then
		for _, object in ipairs(crate:GetDescendants()) do
			if Items.IsActiveCrateFireObject(object) then
				hasFire = true
				break
			end
		end
	end
	Items.CrateFireCache[crate] = { At = now, Value = hasFire }
	return hasFire
end

function Items.IsCrateUsedUp(crate)
	if not crate or not crate.Parent or not crate:IsDescendantOf(workspace) then return true end
	local now = os.clock()
	local cached = Items.CrateUsedCache[crate]
	if cached and now - cached.At < Items.CrateUsedCacheInterval then return cached.Value end
	local usedUp = false
	local durability = crate:GetAttribute("Durability") or crate:GetAttribute("Health") or crate:GetAttribute("HP") or crate:GetAttribute("Uses")
	if type(durability) == "number" and durability <= 0 then usedUp = true end
	local part = Items.GetCratePart(crate)
	if not part or not part.Parent then
		Items.CrateUsedCache[crate] = { At = now, Value = true }
		return true
	end
	if not usedUp then
		local found = false
		for _, object in ipairs(crate:GetDescendants()) do
			if object:IsA("BasePart") and object.Parent and object.Size.X > 0 and object.Size.Y > 0 and object.Size.Z > 0 then
				found = true
				break
			end
		end
		usedUp = not found
	end
	Items.CrateUsedCache[crate] = { At = now, Value = usedUp }
	return usedUp
end

function Items.CanSlapCrate(cratePart)
	if not cratePart or not cratePart.Parent then return false end
	local crateRoot = Items.GetCrateRoot(cratePart) or cratePart
	return not (Items.CrateHasActiveFire(crateRoot) or Items.CrateHasActiveFire(cratePart))
end

function Items.SlapCrate(cratePart)
	if not cratePart or not cratePart.Parent or not Items.CanSlapCrate(cratePart) then return false end
	return Net.QueueSlap(cratePart)
end

function Items.FindNearestCrate()
	Items.ScanCratesNow()
	local root = Net.GetRoot()
	local nearestCrate, nearestPart, nearestDistance = nil, nil, math.huge
	for _, crate in ipairs(Items.Crates) do
		local part = Items.GetCratePart(crate)
		if part then
			local distance = root and (root.Position - part.Position).Magnitude or 0
			if distance < nearestDistance then
				nearestDistance = distance
				nearestCrate = crate
				nearestPart = part
			end
		end
	end
	return nearestCrate, nearestPart
end

function Items.TeleportToCrate()
	if not Teleport.CanTeleport(Items.TeleportDebounce) then return end
	local character, root = Net.WaitForStable(0.5)
	if not character or not root then return end
	local _, part = Items.FindNearestCrate()
	if not part then return end
	Net.Teleport(root, CFrame.new(part.Position + Vector3.new(0, (part.Size.Y / 2) + 4, 0)))
	Teleport.AddStrike()
	Teleport.StartFBlock()
end

function Items.ClearCrateCollectPart()
	if Items.CrateCollectPart then
		pcall(function() Items.CrateCollectPart:Destroy() end)
		Items.CrateCollectPart = nil
	end
end

function Items.GetCrateUnderMapCFrame(cratePart)
	local center = cratePart.Position
	local bottomY = cratePart.Position.Y - (cratePart.Size.Y / 2)
	return CFrame.new(Vector3.new(center.X, bottomY - 4, center.Z), cratePart.Position)
end

function Items.EnsureCrateCollectPart(targetCFrame)
	local part = Items.CrateCollectPart
	if not part or not part.Parent then
		part = Instance.new("Part")
		part.Name = "Part"
		part.Size = Vector3.new(64, 6, 64)
		part.Anchored = true
		part.CanCollide = true
		part.CanTouch = false
		part.CanQuery = false
		part.Transparency = 1
		part.Parent = workspace
		Items.CrateCollectPart = part
	end
	part.CFrame = CFrame.new(targetCFrame.Position - Vector3.new(0, 6, 0))
	return part
end

function Items.TeleportUnderCrate(crate)
	if not crate or not crate.Parent then return false end
	local character, root = Net.WaitForStable(0.4)
	if not character or not root then return false end
	local part = Items.GetCratePart(crate)
	if not part then return false end
	local targetCFrame = Items.GetCrateUnderMapCFrame(part)
	if not Items.EnsureCrateCollectPart(targetCFrame) then return false end
	return Net.Teleport(root, targetCFrame, part.Position)
end

function Items.GetCrateCollectTargets()
	Items.ScanCratesNow()
	local targets, seen = {}, {}
	for _, crate in ipairs(Items.GetShipmentCrates()) do
		if crate and crate.Parent and not seen[crate] then
			seen[crate] = true
			table.insert(targets, crate)
		end
	end
	for _, crate in ipairs(Items.Crates) do
		if crate and crate.Parent and not seen[crate] and Items.GetCratePart(crate) then
			seen[crate] = true
			table.insert(targets, crate)
		end
	end
	return targets
end

function Items.CollectSingleCrate(crate)
	local startedAt = os.clock()
	while not Items.IsCrateUsedUp(crate) and Items.CollectCratesBusy do
		if os.clock() - startedAt > 8 then break end
		local part = Items.GetCratePart(crate)
		if not part then break end
		if not Items.CrateHasActiveFire(crate) then Items.SlapCrate(part) end
		task.wait(Items.CollectCratesSlapInterval)
	end
end

function Items.CollectCrates()
	if Items.CollectCratesBusy then
		createNotification("Collect Crates", "Already collecting.", "Info")
		return
	end
	Items.CollectCratesBusy = true
	Items.StartCrateWatcher()
	setMovementPaused(true)
	task.spawn(function()
		local deadline = os.clock() + Items.CollectCratesMaxRuntime
		local ok, err = pcall(function()
			local targets = Items.GetCrateCollectTargets()
			if #targets == 0 then
				createNotification("Collect Crates", "No crates found.", "Warning")
				return
			end
			createNotification("Collect Crates", "Collecting " .. tostring(#targets) .. " crate(s).", "Info")
			local current = nil
			local function moveTo(crate)
				if not crate or not crate.Parent or not Items.GetCratePart(crate) then return false end
				if Items.TeleportUnderCrate(crate) then
					current = crate
					return true
				end
				return false
			end
			for _, crate in ipairs(targets) do
				if not Items.CollectCratesBusy or os.clock() > deadline then break end
				if crate and crate.Parent and not Items.IsCrateUsedUp(crate) then
					setMovementPaused(true)
					if moveTo(crate) then
						while Items.CrateHasActiveFire(crate) and Items.CollectCratesBusy and os.clock() < deadline do
							task.wait(0.12)
						end
						Items.CollectSingleCrate(crate)
					end
				end
			end
		end)
		Items.CollectCratesBusy = false
		setMovementPaused(false)
		if ok then
			Items.MoveUnderMapAfterCrates()
			createNotification("Collect Crates", "Finished.", "Success")
		else
			Items.ClearCrateCollectPart()
			createNotification("Collect Crates", "Stopped: " .. tostring(err), "Error")
		end
	end)
end

function Items.MoveUnderMapAfterCrates()
	Items.ClearCrateCollectPart()
	local character, root = Wait.ForCharacter(5)
	if not character or not root then return false end
	local platform = ensureUnderMapPlatform()
	platform.CanCollide = true
	Anti.HideUnderMapEnabled = true
	if UI.ToggleRefs.HideUnderMap then UI.ToggleRefs.HideUnderMap.Set(true, false) end
	local target = CFrame.new(root.Position.X, platform.Position.Y + (platform.Size.Y * 0.5) + UNDER_MAP_OFFSET, root.Position.Z)
	Net.Teleport(root, target)
	return true
end

--==================================================================
-- Auto pickup
--==================================================================
local function getLiveItemPart(object)
	if not object or not object.Parent or not object:IsDescendantOf(workspace) then return nil end
	local part = object:IsA("BasePart") and object or object:FindFirstChildWhichIsA("BasePart", true)
	if not part or not part.Parent then return nil end
	if part.Transparency >= 0.95 or part.Size.X <= 0 or part.Size.Y <= 0 or part.Size.Z <= 0 then return nil end
	local characterModel = part:FindFirstAncestorOfClass("Model")
	if characterModel and Players:GetPlayerFromCharacter(characterModel) then return nil end
	return part
end

local function isSameItemStillThere(itemObject, itemPart, wantedName)
	if not itemObject or not itemPart or not itemObject.Parent or not itemPart.Parent then return false end
	if not itemNameMatches(itemObject, wantedName) then return false end
	if itemObject:GetAttribute("Collected") == true or itemObject:GetAttribute("PickedUp") == true
		or itemObject:GetAttribute("Available") == false or itemObject:GetAttribute("Enabled") == false then
		return false
	end
	if not itemPart:IsDescendantOf(workspace) or itemPart.Transparency >= 0.95
		or itemPart.Size.X <= 0 or itemPart.Size.Y <= 0 or itemPart.Size.Z <= 0 then
		return false
	end
	local characterModel = itemPart:FindFirstAncestorOfClass("Model")
	if characterModel and Players:GetPlayerFromCharacter(characterModel) then return false end
	return true
end

function Items.IsPartInsideAutoPickupZone(itemPart, root)
	if not itemPart or not itemPart.Parent or not root then return false end
	local localPosition = root.CFrame:PointToObjectSpace(itemPart.Position)
	local halfItem = itemPart.Size * 0.5
	local halfZone = 15
	return math.abs(localPosition.X) <= halfZone + halfItem.X
		and math.abs(localPosition.Y) <= halfZone + halfItem.Y
		and math.abs(localPosition.Z) <= halfZone + halfItem.Z
end

function Items.ClearAutoPickupPart()
	if Items.AutoPickupFollowConnection then
		Items.AutoPickupFollowConnection:Disconnect()
		Items.AutoPickupFollowConnection = nil
	end
	if Items.AutoPickupTouchConnection then
		Items.AutoPickupTouchConnection:Disconnect()
		Items.AutoPickupTouchConnection = nil
	end
	if Items.AutoPickupTouchEndedConnection then
		Items.AutoPickupTouchEndedConnection:Disconnect()
		Items.AutoPickupTouchEndedConnection = nil
	end
	if Items.AutoPickupPart then
		pcall(function() Items.AutoPickupPart:Destroy() end)
		Items.AutoPickupPart = nil
	end
	Items.AutoPickupTouching = {}
end

function Items.EnsureAutoPickupPart()
	local root = Net.GetRoot()
	if not root then
		Items.ClearAutoPickupPart()
		return nil
	end
	if Items.AutoPickupPart and Items.AutoPickupPart.Parent then return Items.AutoPickupPart end
	local part = Instance.new("Part")
	part.Name = "Part"
	part.Size = Vector3.new(30, 30, 30)
	part.Transparency = 1
	part.Anchored = true
	part.CanCollide = false
	part.CanQuery = false
	part.CanTouch = true
	part.CFrame = root.CFrame
	part.Parent = workspace
	Items.AutoPickupPart = part
	Items.AutoPickupTouchConnection = part.Touched:Connect(function(hit)
		for _, object in ipairs(Items.GetSearchDescendants()) do
			local itemPart = getLiveItemPart(object)
			if itemPart and (hit == itemPart or hit:IsDescendantOf(object) or itemPart:IsDescendantOf(hit)) then
				for _, itemName in ipairs(itemNames) do
					if itemNameMatches(object, itemName) then
						Items.AutoPickupTouching[object] = { Object = object, Part = itemPart, Name = itemName }
						return
					end
				end
			end
		end
	end)
	Items.AutoPickupTouchEndedConnection = part.TouchEnded:Connect(function(hit)
		for object in pairs(Items.AutoPickupTouching) do
			local itemPart = getLiveItemPart(object)
			if not itemPart or hit == itemPart or hit:IsDescendantOf(object) then
				Items.AutoPickupTouching[object] = nil
			end
		end
	end)
	Items.AutoPickupFollowConnection = RunService.Heartbeat:Connect(function()
		local current = Net.GetRoot()
		if current and part.Parent then part.CFrame = current.CFrame end
	end)
	return part
end

function Items.AutoPickupTick()
	if not Items.AutoPickupEnabled then return end
	Items.EnsureAutoPickupPart()
	local root = Net.GetRoot()
	if not root then return end
	local anyInRange = false
	for object, entry in pairs(Items.AutoPickupTouching) do
		local itemPart = getLiveItemPart(object)
		if not itemPart or not isSameItemStillThere(object, itemPart, entry.Name) or not Items.IsPartInsideAutoPickupZone(itemPart, root) then
			Items.AutoPickupTouching[object] = nil
		else
			anyInRange = true
			entry.Part = itemPart
			if isTouchDevice then Pickup.Press(false) end
		end
	end
	if anyInRange and not isTouchDevice then Pickup.Press(false) end
end

function Items.SetAutoPickup(state, silent)
	Items.AutoPickupEnabled = state == true
	if Items.AutoPickupEnabled then
		Items.EnsureAutoPickupPart()
		if not Ticker.Has("autopickup") then Ticker.Add("autopickup", 0.2, Items.AutoPickupTick) end
		if not silent then createNotification("Auto pick up", "Auto pick up enabled.", "Success") end
	else
		Ticker.Remove("autopickup")
		Items.ClearAutoPickupPart()
		if not silent then createNotification("Auto pick up", "Auto pick up disabled.") end
	end
end

--==================================================================
-- Pickup burst (single state, no per-item threads)
--==================================================================
function Items.StartBurst(itemObject, itemPart, itemName, duration)
	Items.Burst = { Until = os.clock() + (duration or 1.2), Object = itemObject, Part = itemPart, Name = itemName }
end

function Items.BurstTick()
	local burst = Items.Burst
	if burst.Until <= 0 then return end
	if os.clock() >= burst.Until then
		burst.Until = 0
		return
	end
	if not isSameItemStillThere(burst.Object, burst.Part, burst.Name) then
		burst.Until = 0
		return
	end
	Pickup.Press(false)
end

--==================================================================
-- Priority collect
--==================================================================
Items.PermanentCollectStopOrder = { "True Power", "Potion of Strength", "Bull's Essence", "Boba", "Speed Potion" }
Items.PriorityCollectRestoreAutoPermanent = { Auto = false, Early = false }

local autoPermanentEnabled = false
local autoPermanentToggle = nil
local autoPermanentThread = nil
local lastAutoPermanentUseAt = 0
local AUTO_PERMANENT_USE_DEBOUNCE = 0.06
local runAutoUsePermanentItems = nil
local toolUseBusy = false
local lastToolUseAt = 0
local TOOL_USE_SPACING = 0.32
local autoSortEnabled = false
local autoSortBusy = false
local autoSortQueued = false
local autoSortSuppressUntil = 0
local autoSortKnownTools = {}
local autoSortConnections = {}

local visitedPositions = {}
local ignoredTargets = {}
local AUTO_COLLECT_POSITION_RADIUS = 7

local function isItemMarkedGone(object)
	if not object then return true end
	local now = os.clock()
	if ignoredTargets[object] and ignoredTargets[object] > now then return true end
	local current = object
	while current and current ~= workspace do
		if ignoredTargets[current] and ignoredTargets[current] > now then return true end
		current = current.Parent
	end
	return object:GetAttribute("Collected") == true or object:GetAttribute("PickedUp") == true
		or object:GetAttribute("Available") == false or object:GetAttribute("Enabled") == false
end

local function isVisitedPosition(position)
	for _, visited in ipairs(visitedPositions) do
		if (visited - position).Magnitude <= AUTO_COLLECT_POSITION_RADIUS then return true end
	end
	return false
end

local function ignoreTarget(itemObject, itemPart, itemPosition)
	local untilTime = os.clock() + 8
	if itemObject then ignoredTargets[itemObject] = untilTime end
	if itemPart then ignoredTargets[itemPart] = untilTime end
	local position = itemPosition or (itemPart and itemPart.Position)
	if position then table.insert(visitedPositions, position) end
	Items.SearchCacheDirty = true
end

local searchPoolCache, searchPoolCacheAt = {}, 0
local function getCollectibleSearchPool()
	if os.clock() - searchPoolCacheAt <= 0.06 then return searchPoolCache end
	searchPoolCache = Items.GetSearchDescendants()
	searchPoolCacheAt = os.clock()
	return searchPoolCache
end

local primaryCollectOrder = autoCollectPriority
local pinnedItemOrder = primaryCollectOrder
local searchAllItemsUnlocked = false

local function setItemSearchTargets(itemList)
	Items.SearchNameLookup = {}
	for _, itemName in ipairs(itemList) do
		Items.SearchNameLookup[normalizeName(itemName)] = true
		local aliases = itemNameAliases[itemName]
		if aliases then
			for _, alias in ipairs(aliases) do Items.SearchNameLookup[normalizeName(alias)] = true end
		end
	end
	Items.SearchCache = {}
	Items.LastSearchCacheAt = 0
	Items.SearchCacheDirty = true
	Items.RebuildSearchCache()
end

local function getPinnedCollectionProgress()
	local totalPinned, leftPinned = 0, 0
	for _, itemName in ipairs(pinnedItemOrder) do
		local total, left = 0, 0
		for _, object in ipairs(getCollectibleSearchPool()) do
			if itemNameMatches(object, itemName) then
				total += 1
				if getLiveItemPart(object) then left += 1 end
			end
		end
		totalPinned += total
		leftPinned += left
	end
	if totalPinned <= 0 then return 1 end
	return (totalPinned - leftPinned) / totalPinned
end

function Items.UpdateItemSearchMode()
	if searchAllItemsUnlocked then return end
	if getPinnedCollectionProgress() >= 1 then
		searchAllItemsUnlocked = true
		setItemSearchTargets(itemNames)
		createNotification("Items", "Priority items done. Searching all items.", "Success")
	end
end

setItemSearchTargets(itemNames)

local function findLiveItemByName(wantedName, allowVisited)
	local root = Net.GetRoot()
	if not root then return nil end
	local closestObject, closestPart, closestDistance = nil, nil, math.huge
	for _, object in ipairs(getCollectibleSearchPool()) do
		if itemNameMatches(object, wantedName) and not isItemMarkedGone(object) then
			local part = getLiveItemPart(object)
			if part and (allowVisited or not isVisitedPosition(part.Position)) then
				local distance = (root.Position - part.Position).Magnitude
				if distance < closestDistance then
					closestDistance = distance
					closestObject = object
					closestPart = part
				end
			end
		end
	end
	if closestObject and closestPart then
		return wantedName, closestPart.Position, closestObject, closestPart
	end
	return nil
end

local function findNextCollectTarget()
	for pass = 1, 2 do
		local allowVisited = pass == 2
		for _, wantedName in ipairs(primaryCollectOrder) do
			local itemName, position, object, part = findLiveItemByName(wantedName, allowVisited)
			if itemName and object and part then return itemName, position, object, part end
		end
	end
	return nil
end

function Items.StopPriorityCollect(mode, message, notInLobby)
	local isEarly = mode ~= "Auto"
	local title = isEarly and "Early Auto Collect" or "Auto collect"
	if isEarly then
		Items.EarlyAutoCollectEnabled = false
	else
		Items.AutoCollectEnabled = false
	end
	setMovementPaused(false)
	if notInLobby then Items.EarlyAutoCollectNotInLobby = true end
	if isEarly then
		if Items.EarlyAutoCollectToggle then Items.EarlyAutoCollectToggle.Set(false, false) end
	elseif Items.AutoCollectToggle then
		Items.AutoCollectToggle.Set(false, false)
	end
	if message then createNotification(title, message) end
end

local function resetPriorityCollect(mode)
	local isEarly = mode ~= "Auto"
	primaryCollectOrder = isEarly and Items.PermanentCollectStopOrder or autoCollectPriority
	pinnedItemOrder = primaryCollectOrder
	searchAllItemsUnlocked = true
	setItemSearchTargets(primaryCollectOrder)
	visitedPositions = {}
	ignoredTargets = {}
	Items.EarlyAutoCollectPauseUntil = 0
end

function Items.RunPriorityCollect(mode)
	local isEarly = mode ~= "Auto"
	local title = isEarly and "Early Auto Collect" or "Auto collect"
	setMovementPaused(true)

	if isEarly then
		local waitDeadline = os.clock() + 120
		local sawTimer = false
		while Items.EarlyAutoCollectEnabled and os.clock() < waitDeadline do
			local number = Main.FindSlapRoyaleTimer()
			if number then
				sawTimer = true
				if number <= 3 then break end
			elseif sawTimer then
				break
			end
			task.wait(0.1)
		end
		if Items.EarlyAutoCollectEnabled then
			Items.EarlyAutoCollectPauseUntil = os.clock() + 11
			setMovementPaused(false)
			createNotification(title, "Round started. Pausing 11s.", "Info")
		end
	end

	local function enabled() return isEarly and Items.EarlyAutoCollectEnabled or Items.AutoCollectEnabled end
	if not enabled() then
		setMovementPaused(false)
		return
	end

	createNotification(title, isEarly and "Timer hit 3. Collecting." or "Collecting.", "Success")
	local runtimeDeadline = os.clock() + 600
	local emptyCount = 0

	while enabled() and os.clock() < runtimeDeadline do
		if isEarly and os.clock() < Items.EarlyAutoCollectPauseUntil then
			setMovementPaused(false)
			task.wait(0.08)
			continue
		end
		setMovementPaused(true)

		local teleportWait = Teleport.GetWaitBeforeTeleport(Items.TeleportDebounce)
		if teleportWait > 0 then
			task.wait(math.clamp(teleportWait, 0.1, 0.4))
			continue
		end
		if not Teleport.CanTeleport(Items.TeleportDebounce, true, true) then
			task.wait(0.12)
			continue
		end

		local itemName, position, itemObject, itemPart = findNextCollectTarget()
		if not itemName then
			if Items.SearchCacheBusy then
				emptyCount = 0
				task.wait(0.06)
				continue
			end
			emptyCount += 1
			if emptyCount >= 8 then
				Items.StopPriorityCollect(mode, "Priority list finished.")
				break
			end
			task.wait(0.1)
			continue
		end
		emptyCount = 0

		if not isSameItemStillThere(itemObject, itemPart, itemName) then
			ignoreTarget(itemObject, itemPart, position)
			task.wait(0.05)
			continue
		end

		local character, root = Net.WaitForStable(0.35)
		if root then
			ignoreTarget(itemObject, itemPart, position)
			Net.Teleport(root, Teleport.GetItemCFrame(itemPart, { character, itemObject }), itemPart.Position)
			Teleport.AddStrike()
			Teleport.StartFBlock(Teleport.PostFLock)
			Items.StartBurst(itemObject, itemPart, itemName, 1.2)
			createNotification(title, "Collected " .. itemName)
		end
		task.wait(0.35)
	end

	setMovementPaused(false)
end

function Items.SetAutoCollect(state, silent)
	if state then
		if Items.AutoCollectEnabled then return end
		if Items.EarlyAutoCollectEnabled then
			if not silent then createNotification("Auto collect", "Turn Early Auto Collect off first.", "Warning") end
			task.defer(function() if Items.AutoCollectToggle then Items.AutoCollectToggle.Set(false, false) end end)
			return
		end
		if autoPermanentEnabled then
			autoPermanentEnabled = false
			if autoPermanentToggle then autoPermanentToggle.Set(false, false) end
		end
		Items.AutoCollectEnabled = true
		resetPriorityCollect("Auto")
		if not silent then createNotification("Auto collect", "Starting priority collection.", "Info") end
		if not Items.AutoCollectThread then
			Items.AutoCollectThread = task.spawn(function()
				Items.RunPriorityCollect("Auto")
				Items.AutoCollectThread = nil
			end)
		end
	else
		Items.AutoCollectEnabled = false
		setMovementPaused(false)
		if not silent then createNotification("Auto collect", "Auto collect disabled.") end
	end
end

function Items.SetEarlyAutoCollect(state, silent)
	if state then
		if Items.EarlyAutoCollectNotInLobby then
			if not silent then createNotification("Early Auto Collect", "Not in lobby.", "Warning") end
			task.defer(function() if Items.EarlyAutoCollectToggle then Items.EarlyAutoCollectToggle.Set(false, false) end end)
			return
		end
		if UI.IsLocalPlayerInBus and UI.IsLocalPlayerInBus() then
			if not silent then createNotification("Early Auto Collect", "You are in the bus.", "Warning") end
			task.defer(function() if Items.EarlyAutoCollectToggle then Items.EarlyAutoCollectToggle.Set(false, false) end end)
			return
		end
		local timer = Main.FindSlapRoyaleTimer()
		if not timer then
			if not silent then createNotification("Early Auto Collect", "No countdown detected.", "Warning") end
			task.defer(function() if Items.EarlyAutoCollectToggle then Items.EarlyAutoCollectToggle.Set(false, false) end end)
			return
		end
		if timer <= 3 then
			if not silent then createNotification("Early Auto Collect", "Activate before 3s left.", "Warning") end
			task.defer(function() if Items.EarlyAutoCollectToggle then Items.EarlyAutoCollectToggle.Set(false, false) end end)
			return
		end
		if Items.EarlyAutoCollectEnabled then return end
		if Items.AutoCollectEnabled then
			if not silent then createNotification("Early Auto Collect", "Turn Auto collect off first.", "Warning") end
			task.defer(function() if Items.EarlyAutoCollectToggle then Items.EarlyAutoCollectToggle.Set(false, false) end end)
			return
		end
		if UI.ToggleRefs.EarlyBusJump then UI.ToggleRefs.EarlyBusJump.Set(true, false) end
		if UI.SetAutoEarlyBusJump then UI.SetAutoEarlyBusJump(true, true) end
		if autoPermanentEnabled then
			autoPermanentEnabled = false
			if autoPermanentToggle then autoPermanentToggle.Set(false, false) end
		end
		Items.EarlyAutoCollectEnabled = true
		resetPriorityCollect("Early")
		if not silent then createNotification("Early Auto Collect", "Waiting for countdown.", "Info") end
		if not Items.EarlyAutoCollectThread then
			Items.EarlyAutoCollectThread = task.spawn(function()
				Items.RunPriorityCollect("Early")
				Items.EarlyAutoCollectThread = nil
			end)
		end
	else
		Items.EarlyAutoCollectEnabled = false
		setMovementPaused(false)
		if not silent then createNotification("Early Auto Collect", "Early Auto Collect disabled.") end
	end
end

--==================================================================
-- Tools
--==================================================================
local function getInventoryTools()
	local tools = {}
	local character = player.Character
	local backpack = player:FindFirstChild("Backpack")
	if character then
		for _, tool in ipairs(character:GetChildren()) do
			if tool:IsA("Tool") then table.insert(tools, tool) end
		end
	end
	if backpack then
		for _, tool in ipairs(backpack:GetChildren()) do
			if tool:IsA("Tool") then table.insert(tools, tool) end
		end
	end
	return tools
end

local function getItemOrderRank(toolName, itemList)
	for index, itemName in ipairs(itemList) do
		if normalizeName(toolName) == normalizeName(itemName) then return index end
	end
	return nil
end

local function isLikelyGloveTool(tool)
	local name = normalizeName(tool.Name)
	if string.find(name, "glove") or string.find(name, "slap") then return true end
	return not matchesItem(tool.Name, itemNames)
end

local function getToolSortRank(tool)
	if isLikelyGloveTool(tool) then return math.huge end
	local name = normalizeName(tool.Name)
	if name == normalizeName("True Power") then return 20 end
	if name == normalizeName("Tomahawk") then return 21 end
	if name == normalizeName("Gravitation Shard") then return 22 end
	local permanentRank = getItemOrderRank(tool.Name, permanentUseItems)
	if permanentRank then return 30 + permanentRank end
	local priorityRank = getItemOrderRank(tool.Name, priorityHotbarItems)
	if priorityRank then return 50 + priorityRank end
	local backpackRank = getItemOrderRank(tool.Name, backpackSortItems)
	if backpackRank then return 120 + backpackRank end
	for index, itemName in ipairs(itemNames) do
		if name == normalizeName(itemName) then return 60 + index end
	end
	return 80
end

local function hasInventoryItemNamed(toolName)
	local function scan(container)
		if not container then return false end
		for _, child in ipairs(container:GetChildren()) do
			if child:IsA("Tool") and normalizeName(child.Name) == normalizeName(toolName) then return true end
		end
		return false
	end
	return scan(player:FindFirstChild("Backpack")) or scan(player.Character)
end

local function sortInventory(showNotification)
	if autoSortBusy then return end
	local backpack = player:FindFirstChild("Backpack")
	if not backpack then
		if showNotification ~= false then createNotification("Inventory", "Backpack not found.", "Error") end
		return
	end
	autoSortBusy = true
	autoSortSuppressUntil = os.clock() + 2
	local tools = {}
	local holder = Instance.new("Folder")
	holder.Name = "Part"
	for _, tool in ipairs(backpack:GetChildren()) do
		if tool:IsA("Tool") and not isLikelyGloveTool(tool) then
			table.insert(tools, tool)
			tool.Parent = holder
		end
	end
	table.sort(tools, function(left, right)
		local leftRank = getToolSortRank(left)
		local rightRank = getToolSortRank(right)
		if leftRank == rightRank then return left.Name < right.Name end
		return leftRank < rightRank
	end)
	for _, tool in ipairs(tools) do
		tool.Parent = backpack
		task.wait()
	end
	holder:Destroy()
	autoSortBusy = false
	autoSortSuppressUntil = os.clock() + 2
	for _, tool in ipairs(getInventoryTools()) do autoSortKnownTools[tool] = true end
	if showNotification ~= false then
		createNotification("Auto Sort", "Sorted: glove first, priority next.", "Success")
	end
end

local function refreshKnownAutoSortTools()
	autoSortKnownTools = {}
	for _, tool in ipairs(getInventoryTools()) do autoSortKnownTools[tool] = true end
end

local function queueAutoSort(child, allowKnownTool)
	if not autoSortEnabled or autoSortBusy or autoSortQueued or os.clock() < autoSortSuppressUntil then return end
	if child and not child:IsA("Tool") then return end
	if child and autoSortKnownTools[child] and not allowKnownTool then return end
	if child then autoSortKnownTools[child] = true end
	autoSortQueued = true
	task.delay(0.6, function()
		autoSortQueued = false
		if autoSortEnabled and not autoSortBusy and os.clock() >= autoSortSuppressUntil then sortInventory(false) end
	end)
end

local function clearAutoSortConnections()
	for _, connection in ipairs(autoSortConnections) do connection:Disconnect() end
	autoSortConnections = {}
end

local function hookAutoSort()
	clearAutoSortConnections()
	refreshKnownAutoSortTools()
	local backpack = player:FindFirstChild("Backpack")
	if backpack then
		table.insert(autoSortConnections, backpack.ChildAdded:Connect(function(child) queueAutoSort(child, false) end))
		table.insert(autoSortConnections, backpack.ChildRemoved:Connect(function(child)
			if not child or not child:IsA("Tool") or not matchesItem(child.Name, itemNames) then return end
			local removedName = child.Name
			task.delay(0.15, function()
				if autoSortEnabled and not hasInventoryItemNamed(removedName) then queueAutoSort(child, true) end
			end)
		end))
	end
	local character = player.Character
	if character then
		table.insert(autoSortConnections, character.ChildRemoved:Connect(function(child)
			if child and child:IsA("Tool") and matchesItem(child.Name, itemNames) then queueAutoSort(child, true) end
		end))
	end
end

local function setAutoSort(state, silent)
	autoSortEnabled = state == true
	if autoSortEnabled then
		sortInventory(false)
		hookAutoSort()
		if not silent then createNotification("Auto Sort", "Auto Sort enabled.", "Success") end
	else
		clearAutoSortConnections()
		if not silent then createNotification("Auto Sort", "Auto Sort disabled.") end
	end
end

local function useTool(tool, fastMode)
	if toolUseBusy then return false end
	local now = os.clock()
	local spacing = fastMode and AUTO_PERMANENT_USE_DEBOUNCE or TOOL_USE_SPACING
	if now - lastToolUseAt < spacing then return false end
	local character, root = Wait.ForCharacter(4)
	local humanoid = Net.GetHumanoid(character)
	if not humanoid or not tool or not tool:IsA("Tool") or humanoid.Health <= 0 then return false end
	toolUseBusy = true
	local used = false
	local backpack = player:FindFirstChild("Backpack")
	pcall(function()
		humanoid.PlatformStand = false
		humanoid.Sit = false
		humanoid.AutoRotate = true
		humanoid:ChangeState(Enum.HumanoidStateType.Running)
		if root then
			root.AssemblyAngularVelocity = Vector3.zero
			root.AssemblyLinearVelocity = Vector3.zero
		end
		if backpack and tool.Parent == backpack then
			humanoid:EquipTool(tool)
			Wait.For(function() return tool.Parent == character end, 0.6, 0.02)
		end
		if tool.Parent == character then
			used = pcall(function()
				tool:Activate()
				if fastMode then
					task.wait(0.03)
					tool:Activate()
				end
			end)
			task.wait(fastMode and 0.03 or 0.3)
			if root then
				root.AssemblyAngularVelocity = Vector3.zero
				root.AssemblyLinearVelocity = Vector3.zero
			end
			humanoid.PlatformStand = false
			humanoid.Sit = false
			if humanoid:GetState() ~= Enum.HumanoidStateType.Running then
				humanoid:ChangeState(Enum.HumanoidStateType.Running)
			end
			lastToolUseAt = os.clock()
		end
	end)
	toolUseBusy = false
	return used and tool.Parent == character
end

local function findMatchingTool(itemList)
	for _, tool in ipairs(getInventoryTools()) do
		if matchesItem(tool.Name, itemList) then return tool end
	end
	return nil
end

function Items.GetMatchingInventoryTools(itemList)
	local tools = {}
	for _, tool in ipairs(getInventoryTools()) do
		if matchesItem(tool.Name, itemList) then table.insert(tools, tool) end
	end
	return tools
end

function Items.ToolIsInInventory(tool)
	local character = player.Character
	local backpack = player:FindFirstChild("Backpack")
	return tool and tool.Parent
		and ((character and tool:IsDescendantOf(character)) or (backpack and tool:IsDescendantOf(backpack)))
end

function Items.UseAllMatchingTools(itemList, label, pluralName)
	task.spawn(function()
		if #Items.GetMatchingInventoryTools(itemList) == 0 then
			createNotification(label, "No " .. pluralName .. " found.", "Warning")
			return
		end
		local usedCount = 0
		local failed = 0
		local deadline = os.clock() + 15
		for _ = 1, 80 do
			if os.clock() > deadline then break end
			local tool = findMatchingTool(itemList)
			if not tool then break end
			local used = false
			for _ = 1, 12 do
				if not tool.Parent or not matchesItem(tool.Name, itemList) or not Items.ToolIsInInventory(tool) then
					used = true
					break
				end
				useTool(tool, true)
				for _ = 1, 5 do
					if not tool.Parent or not matchesItem(tool.Name, itemList) or not Items.ToolIsInInventory(tool) then
						used = true
						break
					end
					task.wait(0.025)
				end
				if used then break end
				task.wait(0.035)
			end
			if used then
				usedCount += 1
				failed = 0
				task.wait(0.04)
			else
				failed += 1
				local humanoid = Net.GetHumanoid()
				if humanoid then pcall(function() humanoid:UnequipTools() end) end
				if failed >= 2 then break end
				task.wait(0.08)
			end
		end
		if usedCount > 0 then
			createNotification(label, "Used " .. tostring(usedCount) .. " " .. pluralName .. ".", "Success")
		else
			createNotification(label, "Could not use any " .. pluralName .. ".", "Warning")
		end
	end)
end

function Items.UseSpheres() Items.UseAllMatchingTools({ "Sphere of Fury" }, "Use Spheres", "Sphere(s) of Fury") end
function Items.UseCubes() Items.UseAllMatchingTools({ "Cube of Ice" }, "Use Cubes", "Cube(s) of Ice") end
function Items.UseAllItems() Items.UseAllMatchingTools(itemNames, "Use All Items", "item(s)") end

function Items.DropTool(tool)
	if not tool or not tool:IsA("Tool") or not tool.Parent then return false end
	local character = Wait.ForCharacter(4)
	local humanoid = Net.GetHumanoid(character)
	if not humanoid then return false end
	pcall(function() tool.CanBeDropped = true end)
	if tool.Parent ~= character then
		pcall(function() humanoid:EquipTool(tool) end)
		Wait.For(function() return tool.Parent == character end, 0.4, 0.02)
	end
	if tool.Parent ~= character then return false end
	local ok = pcall(function()
		VirtualInputManager:SendKeyEvent(true, Enum.KeyCode.Backspace, false, game)
		task.wait(0.02)
		VirtualInputManager:SendKeyEvent(false, Enum.KeyCode.Backspace, false, game)
	end)
	if not ok then return false end
	for _ = 1, 4 do
		if not Items.ToolIsInInventory(tool) then return true end
		task.wait(0.01)
	end
	return not Items.ToolIsInInventory(tool)
end

function Items.DropMatchingTools(itemList, label, pluralName)
	task.spawn(function()
		local tools = Items.GetMatchingInventoryTools(itemList)
		if #tools == 0 then
			createNotification(label, "No " .. pluralName .. " found.", "Warning")
			return
		end
		local dropped = 0
		local deadline = os.clock() + 20
		for _, tool in ipairs(tools) do
			if os.clock() > deadline then break end
			if tool and tool.Parent and matchesItem(tool.Name, itemList) then
				if Items.DropTool(tool) then dropped += 1 end
				task.wait(0.02)
			end
		end
		if dropped > 0 then
			createNotification(label, "Dropped " .. tostring(dropped) .. " " .. pluralName .. ".", "Success")
		else
			createNotification(label, "Could not drop any " .. pluralName .. ".", "Warning")
		end
	end)
end

function Items.DropAllItems() Items.DropMatchingTools(itemNames, "Drop All Items", "item(s)") end
function Items.DropAllPermanents() Items.DropMatchingTools(permanentUseItems, "Drop Permanent Items", "permanent item(s)") end

function Items.GetTemporaryDropItems()
	local temp = {}
	for _, itemName in ipairs(itemNames) do
		if not matchesItem(itemName, permanentUseItems) then table.insert(temp, itemName) end
	end
	return temp
end

function Items.DropTempItems() Items.DropMatchingTools(Items.GetTemporaryDropItems(), "Drop Temp Items", "temporary item(s)") end

local function tryAutoHeal()
	local now = os.clock()
	if not autoHealEnabled or toolUseBusy or now - lastToolUseAt < TOOL_USE_SPACING then return end
	local humanoid = Net.GetHumanoid()
	if not humanoid or humanoid.Health <= 0 then return end
	local threshold = math.max(30, humanoid.MaxHealth * 0.45)
	if humanoid.Health > threshold or now - lastAutoHealUseAt < 0.15 then return end
	local tool = findMatchingTool(healingItems)
	if tool then
		lastAutoHealUseAt = now
		if not useTool(tool) then lastAutoHealUseAt = os.clock() end
	end
end

local autoHealEnabled = false
local autoHealConnection = nil
local lastAutoHealUseAt = 0

local function hookAutoHealCharacter()
	if autoHealConnection then
		autoHealConnection:Disconnect()
		autoHealConnection = nil
	end
	local humanoid = Net.GetHumanoid()
	if humanoid then autoHealConnection = humanoid.HealthChanged:Connect(tryAutoHeal) end
end

function Items.SetAutoHeal(state, silent)
	autoHealEnabled = state == true
	if autoHealEnabled then
		hookAutoHealCharacter()
		if not Ticker.Has("autoheal") then Ticker.Add("autoheal", 0.5, tryAutoHeal) end
		if not silent then createNotification("Auto Heal", "Auto Heal enabled.", "Success") end
	else
		Ticker.Remove("autoheal")
		if autoHealConnection then
			autoHealConnection:Disconnect()
			autoHealConnection = nil
		end
		if not silent then createNotification("Auto Heal", "Auto Heal disabled.") end
	end
end

local function tryAutoUsePermanentItem()
	if not autoPermanentEnabled or toolUseBusy or os.clock() - lastAutoPermanentUseAt < AUTO_PERMANENT_USE_DEBOUNCE then return end
	local tool = findMatchingTool(permanentUseItems)
	if not tool then return end
	lastAutoPermanentUseAt = os.clock()
	if not useTool(tool, true) then lastAutoPermanentUseAt = os.clock() end
end

local function setAutoPermanentItems(state, silent)
	if state == true and (Items.AutoCollectEnabled or Items.EarlyAutoCollectEnabled) then
		autoPermanentEnabled = false
		lastAutoPermanentUseAt = 0
		if autoPermanentToggle then autoPermanentToggle.Set(false, false) end
		if not silent then createNotification("Auto Use", "Off while collecting.", "Info") end
		return
	end
	autoPermanentEnabled = state == true
	if autoPermanentEnabled then
		lastAutoPermanentUseAt = 0
		if not Ticker.Has("autopermanent") then Ticker.Add("autopermanent", 0.15, tryAutoUsePermanentItem) end
		if not silent then createNotification("Auto Use", "Auto Use Permanent Items enabled.", "Success") end
	else
		Ticker.Remove("autopermanent")
		if not silent then createNotification("Auto Use", "Auto Use Permanent Items disabled.") end
	end
end

function Items.SetAutoPermanentItems(state, silent) setAutoPermanentItems(state, silent) end
function Items.SetAutoSort(state, silent) setAutoSort(state, silent) end

--==================================================================
-- Combat
--==================================================================
Combat = {
	HitboxSize = 10, HitboxMinSize = 10, HitboxMaxSize = 20, HitboxTransparency = 0.7,
	HitboxColor = Color3.fromRGB(0, 170, 255), HitboxExpanded = false, HitboxVisible = true,
	SavedHitboxes = {}, HitboxConnection = nil, HitboxCharacterConnections = {}, HitboxStatusConnections = {},
	HitboxRefreshInterval = 0.5, LastHitboxRefresh = 0,
	AutoGloveTapEnabled = false, AutoGloveTapThread = nil, AutoGloveTapDebounce = 0.2,
	LastAutoGloveTap = 0, SlapAuraEnabled = false, SlapAuraThread = nil,
	SlapAuraRange = 20, SlapAuraInterval = 0.5, SlapAuraRangePart = nil,
	AutoWinEnabled = false, AutoWinMode = "One at a time", KillTargetPlayer = nil,
	KillTeleportEnabled = false, KillTargetDropdown = nil,
	GloveTpSlapEnabled = false, GloveTpSlapConnections = {}, GloveTpSlapCharacterConnections = {},
	GloveTpSlapCharacterAddedConnection = nil, LastGloveTpSlap = 0, GloveTpSlapBusy = false,
	GloveTpSlapInternalActivate = false, GloveTpSlapHoldTime = 0.5, GloveTpSlapDebounce = 1,
	AntiSlapEnabled = false, AntiSlapConnections = {}, AntiSlapBoxFolder = nil,
	AntiSlapEnabledAt = 0, AntiSlapActiveUntil = 0, LastAntiSlapCheckAt = 0,
	AntiSlapCheckInterval = 0.4, GloveSizeScale = 1, GloveSizeMin = 1, GloveSizeMax = 8,
	GloveSizeStep = 0.25, GloveSizeOriginals = {}, GloveSizeConnections = {},
	GloveSizeCharacterAddedConnection = nil,
}
Combat.KnownItemToolLookup = {}
for _, itemName in ipairs(itemNames) do Combat.KnownItemToolLookup[normalizeName(itemName)] = true end

function Combat.IsKnownItemToolName(toolName)
	return toolName ~= nil and Combat.KnownItemToolLookup[normalizeName(toolName)] == true
end

function Combat.GetEnemyRoot(otherPlayer)
	if otherPlayer == player then return nil end
	local character = otherPlayer.Character
	return character and character:FindFirstChild("HumanoidRootPart")
end

function Combat.GetPlayerHumanoid(targetPlayer)
	local character = targetPlayer.Character
	return character and character:FindFirstChildOfClass("Humanoid")
end

function Combat.SaveOriginalHitbox(otherPlayer, root)
	if Combat.SavedHitboxes[otherPlayer] then return end
	Combat.SavedHitboxes[otherPlayer] = {
		Size = root.Size, Transparency = root.Transparency, Color = root.Color,
		Material = root.Material, CanCollide = root.CanCollide,
	}
end

function Combat.ApplyHitbox(otherPlayer)
	local root = Combat.GetEnemyRoot(otherPlayer)
	if not root then return end
	local humanoid = Combat.GetPlayerHumanoid(otherPlayer)
	if not humanoid or humanoid.Health <= 0 then
		Combat.ResetHitbox(otherPlayer)
		return
	end
	if Combat.IsRagdolledTarget(otherPlayer.Character, humanoid, otherPlayer) then
		Combat.ResetHitbox(otherPlayer)
		return
	end
	Combat.SaveOriginalHitbox(otherPlayer, root)
	local size = Vector3.new(Combat.HitboxSize, Combat.HitboxSize, Combat.HitboxSize)
	if root.Size ~= size then root.Size = size end
	if Combat.HitboxVisible then
		if root.Transparency ~= Combat.HitboxTransparency then root.Transparency = Combat.HitboxTransparency end
		if root.Material ~= Enum.Material.Neon then
			root.Material = Enum.Material.Neon
			root.Color = Combat.HitboxColor
		end
	elseif root.Transparency ~= 1 then
		root.Transparency = 1
	end
	if root.CanCollide then root.CanCollide = false end
end

function Combat.ResetHitbox(otherPlayer)
	local root = Combat.GetEnemyRoot(otherPlayer)
	local saved = Combat.SavedHitboxes[otherPlayer]
	if root and saved then
		root.Size = saved.Size
		root.Transparency = saved.Transparency
		root.Color = saved.Color
		root.Material = saved.Material
		root.CanCollide = saved.CanCollide
	end
	Combat.SavedHitboxes[otherPlayer] = nil
end

function Combat.ClearPlayerHitboxRefresh(otherPlayer)
	if Combat.HitboxCharacterConnections[otherPlayer] then
		pcall(function() Combat.HitboxCharacterConnections[otherPlayer]:Disconnect() end)
		Combat.HitboxCharacterConnections[otherPlayer] = nil
	end
	if Combat.HitboxStatusConnections[otherPlayer] then
		for _, connection in ipairs(Combat.HitboxStatusConnections[otherPlayer]) do
			pcall(function() connection:Disconnect() end)
		end
		Combat.HitboxStatusConnections[otherPlayer] = nil
	end
end

function Combat.RefreshPlayerHitboxForRagdoll(otherPlayer)
	if not otherPlayer or otherPlayer == player then return end
	local character = otherPlayer.Character
	local humanoid = Combat.GetPlayerHumanoid(otherPlayer)
	if not character or not humanoid or humanoid.Health <= 0 then
		Combat.ResetHitbox(otherPlayer)
		return
	end
	if Combat.IsRagdolledTarget(character, humanoid, otherPlayer) then
		Combat.ResetHitbox(otherPlayer)
		return
	end
	if Combat.HitboxExpanded then Combat.ApplyHitbox(otherPlayer) end
end

function Combat.HookPlayerHitboxStatus(otherPlayer, character)
	if not otherPlayer or otherPlayer == player or not character then return end
	if Combat.HitboxStatusConnections[otherPlayer] then
		for _, connection in ipairs(Combat.HitboxStatusConnections[otherPlayer]) do
			pcall(function() connection:Disconnect() end)
		end
	end
	local humanoid = character:FindFirstChildOfClass("Humanoid")
	local connections = {}
	Combat.HitboxStatusConnections[otherPlayer] = connections
	local function refreshSoon()
		task.defer(function() Combat.RefreshPlayerHitboxForRagdoll(otherPlayer) end)
	end
	if humanoid then table.insert(connections, humanoid.StateChanged:Connect(refreshSoon)) end
	for _, statusName in ipairs({ "Ragdoll", "Ragdolled", "IsRagdolled", "Knocked", "KnockedDown", "Downed" }) do
		table.insert(connections, otherPlayer:GetAttributeChangedSignal(statusName):Connect(refreshSoon))
		table.insert(connections, character:GetAttributeChangedSignal(statusName):Connect(refreshSoon))
		if humanoid then table.insert(connections, humanoid:GetAttributeChangedSignal(statusName):Connect(refreshSoon)) end
	end
	table.insert(connections, character.ChildAdded:Connect(refreshSoon))
	table.insert(connections, character.ChildRemoved:Connect(refreshSoon))
	refreshSoon()
end

function Combat.StartHitboxLoop()
	if Combat.HitboxConnection then return end
	Combat.HitboxConnection = RunService.Heartbeat:Connect(function()
		if not Combat.HitboxExpanded then return end
		local now = os.clock()
		if now - Combat.LastHitboxRefresh < Combat.HitboxRefreshInterval then return end
		Combat.LastHitboxRefresh = now
		for _, otherPlayer in ipairs(Players:GetPlayers()) do
			local humanoid = Combat.GetPlayerHumanoid(otherPlayer)
			if humanoid and humanoid.Health > 0 then
				Combat.ApplyHitbox(otherPlayer)
			else
				Combat.ResetHitbox(otherPlayer)
			end
		end
	end)
end

function Combat.StopHitboxLoop()
	if Combat.HitboxConnection then
		Combat.HitboxConnection:Disconnect()
		Combat.HitboxConnection = nil
	end
	for _, otherPlayer in ipairs(Players:GetPlayers()) do Combat.ResetHitbox(otherPlayer) end
end

function Combat.RefreshHitboxes()
	if Combat.HitboxExpanded then
		Combat.StartHitboxLoop()
		for _, otherPlayer in ipairs(Players:GetPlayers()) do
			local humanoid = Combat.GetPlayerHumanoid(otherPlayer)
			if humanoid and humanoid.Health > 0 then
				Combat.ApplyHitbox(otherPlayer)
			else
				Combat.ResetHitbox(otherPlayer)
			end
		end
	else
		Combat.StopHitboxLoop()
	end
end

function Combat.GetEquippedTool()
	local character = player.Character
	if not character then return nil end
	for _, child in ipairs(character:GetChildren()) do
		if child:IsA("Tool") then return child end
	end
	return nil
end

function Combat.HasTruthyStatus(object, statusNames)
	if not object then return false end
	for _, statusName in ipairs(statusNames) do
		if object:GetAttribute(statusName) == true then return true end
		local statusObject = object:FindFirstChild(statusName)
		if statusObject then
			if statusObject:IsA("BoolValue") then
				if statusObject.Value == true then return true end
			else
				return true
			end
		end
	end
	return false
end

function Combat.IsRagdolledTarget(character, humanoid, targetPlayer)
	local statuses = { "Ragdoll", "Ragdolled", "IsRagdolled", "Knocked", "KnockedDown", "Downed", "Stunned" }
	if Combat.HasTruthyStatus(targetPlayer, statuses) or Combat.HasTruthyStatus(character, statuses) or Combat.HasTruthyStatus(humanoid, statuses) then
		return true
	end
	if humanoid.PlatformStand or humanoid:GetState() == Enum.HumanoidStateType.Ragdoll then return true end
	local state = humanoid:GetState()
	return state == Enum.HumanoidStateType.FallingDown or state == Enum.HumanoidStateType.Physics
		or state == Enum.HumanoidStateType.GettingUp
end

function Combat.GetValidPlayerTarget(targetPlayer)
	if not targetPlayer or targetPlayer == player then return nil, nil, nil end
	local character = targetPlayer.Character
	if not character then return nil, nil, nil end
	local humanoid = character:FindFirstChildOfClass("Humanoid")
	local root = character:FindFirstChild("HumanoidRootPart")
	if not humanoid or not root or humanoid.Health <= 0 then return nil, nil, nil end
	if Combat.IsRagdolledTarget(character, humanoid, targetPlayer) then return nil, nil, nil end
	return character, humanoid, root
end

function Combat.IsGlovePart(object)
	if not object or not object:IsA("BasePart") then return false end
	local name = normalizeName(object.Name)
	return string.find(name, "glove") or string.find(name, "hand") or string.find(name, "handle")
end

function Combat.GetAutoTapHitboxSize(root)
	if not root then return Vector3.new(Combat.HitboxSize, Combat.HitboxSize, Combat.HitboxSize) end
	return Vector3.new(
		math.max(root.Size.X, Combat.HitboxSize),
		math.max(root.Size.Y, Combat.HitboxSize),
		math.max(root.Size.Z, Combat.HitboxSize)
	)
end

function Combat.GetAutoTapOverlapParams(parts)
	local params = OverlapParams.new()
	params.FilterDescendantsInstances = parts
	local ok = pcall(function() params.FilterType = Enum.RaycastFilterType.Include end)
	if not ok then pcall(function() params.FilterType = Enum.RaycastFilterType.Whitelist end) end
	return params
end

function Combat.GetEquippedGloveParts(tool)
	local parts = {}
	if not Combat.IsEquippedGloveTool(tool) then return parts end
	for _, object in ipairs(tool:GetDescendants()) do
		if object:IsA("BasePart") then table.insert(parts, object) end
	end
	return parts
end

function Combat.GetCharacterGloveParts(character)
	local parts, seen = {}, {}
	if not character then return parts end
	for _, child in ipairs(character:GetChildren()) do
		if child:IsA("Tool") and not Combat.IsKnownItemToolName(child.Name) then
			for _, object in ipairs(child:GetDescendants()) do
				if object:IsA("BasePart") and not seen[object] then
					seen[object] = true
					table.insert(parts, object)
				end
			end
		end
	end
	for _, object in ipairs(character:GetDescendants()) do
		if Combat.IsGlovePart(object) and not seen[object] then
			seen[object] = true
			table.insert(parts, object)
		end
	end
	return parts
end

function Combat.IsPartInsideHitbox(part, hitboxRoot, hitboxSize, padding)
	if not part or not part.Parent or not hitboxRoot or not hitboxRoot.Parent then return false end
	local localPosition = hitboxRoot.CFrame:PointToObjectSpace(part.Position)
	local halfSize = hitboxSize * 0.5
	local partPadding = padding or (math.max(part.Size.X, part.Size.Y, part.Size.Z) * 0.5)
	return math.abs(localPosition.X) <= halfSize.X + partPadding
		and math.abs(localPosition.Y) <= halfSize.Y + partPadding
		and math.abs(localPosition.Z) <= halfSize.Z + partPadding
end

function Combat.ArePartsInsideHitbox(parts, hitboxRoot)
	if #parts == 0 or not hitboxRoot then return false end
	local hitboxSize = Combat.GetAutoTapHitboxSize(hitboxRoot)
	local padding = 2
	for _, part in ipairs(parts) do
		if part and part.Parent then
			local size = part.Size
			padding = math.max(padding, math.max(size.X, size.Y, size.Z) * 0.5)
		end
	end
	local ok, touching = pcall(function()
		return workspace:GetPartBoundsInBox(hitboxRoot.CFrame, hitboxSize + Vector3.new(padding * 2, padding * 2, padding * 2), Combat.GetAutoTapOverlapParams(parts))
	end)
	if ok and touching and #touching > 0 then return true end
	for _, part in ipairs(parts) do
		if Combat.IsPartInsideHitbox(part, hitboxRoot, hitboxSize, padding) then return true end
	end
	return false
end

function Combat.IsTargetInAutoTapRange(root, targetRoot)
	if not root or not targetRoot then return false end
	local targetSize = Combat.GetAutoTapHitboxSize(targetRoot)
	local targetRadius = math.max(targetSize.X, targetSize.Y, targetSize.Z) * 0.5
	local localRadius = math.max(root.Size.X, root.Size.Y, root.Size.Z) * 0.5
	local gloveReach = math.max(6, (Combat.GloveSizeScale or 1) * 4)
	local trigger = targetRadius + localRadius + gloveReach
	local offset = root.Position - targetRoot.Position
	return offset:Dot(offset) <= trigger * trigger
end

function Combat.FindAutoGloveTapTarget()
	local tool = Combat.GetEquippedTool()
	local gloveParts = Combat.GetEquippedGloveParts(tool)
	if #gloveParts == 0 then return nil end
	local root = Net.GetRoot()
	for _, targetPlayer in ipairs(Players:GetPlayers()) do
		local targetCharacter, _, targetRoot = Combat.GetValidPlayerTarget(targetPlayer)
		if targetRoot then
			if Combat.ArePartsInsideHitbox(gloveParts, targetRoot) then return targetPlayer end
			if root and Combat.IsTargetInAutoTapRange(root, targetRoot) then return targetPlayer end
		end
	end
	return nil
end

function Combat.TapEquippedGlove()
	local now = os.clock()
	if now - Combat.LastAutoGloveTap < Combat.AutoGloveTapDebounce then return false end
	if Net.Tokens < 1 then return false end
	local tool = Combat.GetEquippedTool()
	if not Combat.IsEquippedGloveTool(tool) then return false end
	Net.Tokens -= 1
	Combat.LastAutoGloveTap = now
	return pcall(function() tool:Activate() end)
end

function Combat.SetAutoGloveTap(state, silent)
	Combat.AutoGloveTapEnabled = state == true
	if Combat.AutoGloveTapEnabled then
		if not Ticker.Has("autoslap") then
			Ticker.Add("autoslap", 0.25, function()
				if Combat.FindAutoGloveTapTarget() then Combat.TapEquippedGlove() end
			end)
		end
		if not silent then createNotification("Auto Slap", "Auto Slap enabled.", "Success") end
	else
		Ticker.Remove("autoslap")
		if not silent then createNotification("Auto Slap", "Auto Slap disabled.") end
	end
end

function Combat.GetSlapRemote() return Net.GetSlapRemote() end

function Combat.CanUseSlapAuraTarget(targetPlayer)
	if targetPlayer == player then return nil end
	local localCharacter = player.Character
	local localRoot = localCharacter and localCharacter:FindFirstChild("HumanoidRootPart")
	local targetCharacter = targetPlayer.Character
	local targetRoot = targetCharacter and targetCharacter:FindFirstChild("HumanoidRootPart")
	if not localCharacter or not localRoot or not targetCharacter or not targetRoot then return nil end
	if targetCharacter:FindFirstChild("Dead") then return nil end
	if targetCharacter:GetAttribute("inBus") == true or localCharacter:GetAttribute("inBus") == true then return nil end
	if targetCharacter:GetAttribute("inMatch") ~= true or localCharacter:GetAttribute("inMatch") ~= true then return nil end
	if localCharacter:GetAttribute("Ragdolled") ~= false then return nil end
	if (localRoot.Position - targetRoot.Position).Magnitude > Combat.SlapAuraRange then return nil end
	return targetRoot
end

function Combat.SetSlapAura(state, silent)
	Combat.SlapAuraEnabled = state == true
	if Combat.SlapAuraEnabled then
		if not Ticker.Has("slapaura") then
			Ticker.Add("slapaura", Combat.SlapAuraInterval, function()
				for _, targetPlayer in ipairs(Players:GetPlayers()) do
					local targetRoot = Combat.CanUseSlapAuraTarget(targetPlayer)
					if targetRoot then Net.QueueSlap(targetRoot) end
				end
			end)
		end
		if not silent then createNotification("Slap Aura", "Slap Aura enabled.", "Success") end
	else
		Ticker.Remove("slapaura")
		if not silent then createNotification("Slap Aura", "Slap Aura disabled.") end
	end
end

function Combat.SetSlapAuraSpeed(mode)
	Combat.SlapAuraInterval = mode == "Fast (May get you kicked)" and 0.28 or 0.5
	if Combat.SlapAuraEnabled then
		Ticker.Remove("slapaura")
		Combat.SetSlapAura(true, true)
	end
end

function Combat.IsEquippedGloveTool(tool)
	local character = player.Character
	if not character or not tool or not tool:IsA("Tool") or tool.Parent ~= character then return false end
	if Combat.IsKnownItemToolName(tool.Name) then return false end
	local toolName = normalizeName(tool.Name)
	if string.find(toolName, "glove") or string.find(toolName, "slap") then return true end
	for _, object in ipairs(tool:GetDescendants()) do
		local objectName = normalizeName(object.Name)
		if string.find(objectName, "glove") or string.find(objectName, "slap") then return true end
	end
	for _, object in ipairs(tool:GetDescendants()) do
		if object:IsA("BasePart") then return true end
	end
	return false
end

function Combat.TeleportToNearestPlayerOnGloveSlap(tool)
	local now = os.clock()
	if Combat.GloveTpSlapBusy or now - Combat.LastGloveTpSlap < Combat.GloveTpSlapDebounce then return end
	if not Combat.IsEquippedGloveTool(tool) then
		createNotification("Glove TP Slap", "Equip a glove first.", "Warning")
		return
	end
	Combat.GloveTpSlapBusy = true
	Combat.LastGloveTpSlap = now
	local teleported = Combat.TeleportToNearestPlayer()
	if not teleported then
		task.delay(Combat.GloveTpSlapDebounce, function() Combat.GloveTpSlapBusy = false end)
		return
	end
	task.delay(Combat.GloveTpSlapHoldTime, function()
		if Combat.GloveTpSlapEnabled and Combat.IsEquippedGloveTool(tool) then
			Combat.GloveTpSlapInternalActivate = true
			pcall(function() tool:Activate() end)
			task.delay(0.1, function() Combat.GloveTpSlapInternalActivate = false end)
		end
	end)
	task.delay(Combat.GloveTpSlapDebounce, function() Combat.GloveTpSlapBusy = false end)
end

function Combat.ClearGloveTpSlapHooks()
	for tool, connection in pairs(Combat.GloveTpSlapConnections) do
		if connection then connection:Disconnect() end
		Combat.GloveTpSlapConnections[tool] = nil
	end
	for _, connection in ipairs(Combat.GloveTpSlapCharacterConnections) do connection:Disconnect() end
	Combat.GloveTpSlapCharacterConnections = {}
end

function Combat.HookGloveTpSlapTool(tool)
	if not Combat.IsEquippedGloveTool(tool) or Combat.GloveTpSlapConnections[tool] then return end
	Combat.GloveTpSlapConnections[tool] = tool.Activated:Connect(function()
		if Combat.GloveTpSlapEnabled and not Combat.GloveTpSlapInternalActivate then
			Combat.TeleportToNearestPlayerOnGloveSlap(tool)
		end
	end)
end

function Combat.RefreshGloveTpSlapHooks()
	Combat.ClearGloveTpSlapHooks()
	local character = player.Character
	if not character then return end
	for _, child in ipairs(character:GetChildren()) do Combat.HookGloveTpSlapTool(child) end
	table.insert(Combat.GloveTpSlapCharacterConnections, character.ChildAdded:Connect(function(child)
		task.defer(function()
			if Combat.GloveTpSlapEnabled then Combat.HookGloveTpSlapTool(child) end
		end)
	end))
	table.insert(Combat.GloveTpSlapCharacterConnections, character.ChildRemoved:Connect(function(child)
		local connection = Combat.GloveTpSlapConnections[child]
		if connection then
			connection:Disconnect()
			Combat.GloveTpSlapConnections[child] = nil
		end
	end))
end

function Combat.StartGloveTpSlap()
	ContextActionService:BindActionAtPriority("GloveTpSlapClickBlock", function(_, inputState, inputObject)
		if inputState ~= Enum.UserInputState.Begin or not Combat.GloveTpSlapEnabled or Combat.GloveTpSlapInternalActivate then
			return Enum.ContextActionResult.Pass
		end
		if inputObject and inputObject.Position then
			local playerGui = player:FindFirstChildOfClass("PlayerGui")
			local ok, objects = pcall(function()
				return playerGui and playerGui:GetGuiObjectsAtPosition(inputObject.Position.X, inputObject.Position.Y)
			end)
			if ok and objects then
				for _, object in ipairs(objects) do
					if isHubGuiObject(object) then return Enum.ContextActionResult.Pass end
				end
			end
		end
		local tool = Combat.GetEquippedTool()
		if not Combat.IsEquippedGloveTool(tool) then return Enum.ContextActionResult.Pass end
		Combat.TeleportToNearestPlayerOnGloveSlap(tool)
		return Enum.ContextActionResult.Sink
	end, false, 4000, Enum.UserInputType.MouseButton1, Enum.KeyCode.ButtonR2)
	if not Combat.GloveTpSlapCharacterAddedConnection then
		Combat.GloveTpSlapCharacterAddedConnection = player.CharacterAdded:Connect(function()
			task.wait(0.25)
			if Combat.GloveTpSlapEnabled then Combat.RefreshGloveTpSlapHooks() end
		end)
	end
	Combat.RefreshGloveTpSlapHooks()
end

function Combat.StopGloveTpSlap()
	ContextActionService:UnbindAction("GloveTpSlapClickBlock")
	if Combat.GloveTpSlapCharacterAddedConnection then
		Combat.GloveTpSlapCharacterAddedConnection:Disconnect()
		Combat.GloveTpSlapCharacterAddedConnection = nil
	end
	Combat.ClearGloveTpSlapHooks()
end

function Combat.SetGloveTpSlap(state, silent)
	Combat.GloveTpSlapEnabled = state == true
	if Combat.GloveTpSlapEnabled then
		Combat.StartGloveTpSlap()
		if not silent then createNotification("Glove TP Slap", "Glove TP Slap enabled.", "Success") end
	else
		Combat.StopGloveTpSlap()
		if not silent then createNotification("Glove TP Slap", "Glove TP Slap disabled.") end
	end
end

-- Anti-ragdoll cage
function Combat.CreateAntiSlapPart(folder, cframe, size)
	local part = Instance.new("Part")
	part.Name = "Part"
	part.Size = size
	part.CFrame = cframe
	part.Anchored = true
	part.CanCollide = true
	part.CanTouch = false
	part.CanQuery = false
	part.Transparency = 1
	part.Parent = folder
	return part
end

function Combat.SpawnAntiSlapBox()
	if Combat.AntiSlapBoxFolder and not Combat.AntiSlapBoxFolder.Parent then Combat.AntiSlapBoxFolder = nil end
	if not Combat.AntiSlapEnabled or Combat.AntiSlapBoxFolder then return end
	local root = Net.GetRoot()
	if not root then return end
	local folder = Instance.new("Folder")
	folder.Name = "Part"
	folder.Parent = workspace
	Combat.AntiSlapBoxFolder = folder
	local center = root.CFrame
	local innerWidth, innerHeight, innerDepth, thickness = 8, 8, 8, 40
	local outerWidth = innerWidth + thickness * 2
	local outerHeight = innerHeight + thickness * 2
	local outerDepth = innerDepth + thickness * 2
	Combat.CreateAntiSlapPart(folder, center * CFrame.new(0, -(innerHeight / 2 + thickness / 2), 0), Vector3.new(outerWidth, thickness, outerDepth))
	Combat.CreateAntiSlapPart(folder, center * CFrame.new(0, innerHeight / 2 + thickness / 2, 0), Vector3.new(outerWidth, thickness, outerDepth))
	Combat.CreateAntiSlapPart(folder, center * CFrame.new(innerWidth / 2 + thickness / 2, 0, 0), Vector3.new(thickness, outerHeight, outerDepth))
	Combat.CreateAntiSlapPart(folder, center * CFrame.new(-(innerWidth / 2 + thickness / 2), 0, 0), Vector3.new(thickness, outerHeight, outerDepth))
	Combat.CreateAntiSlapPart(folder, center * CFrame.new(0, 0, innerDepth / 2 + thickness / 2), Vector3.new(outerWidth, outerHeight, thickness))
	Combat.CreateAntiSlapPart(folder, center * CFrame.new(0, 0, -(innerDepth / 2 + thickness / 2)), Vector3.new(outerWidth, outerHeight, thickness))
end

function Combat.ClearAntiSlapBox()
	if Combat.AntiSlapBoxFolder then
		Combat.AntiSlapBoxFolder:Destroy()
		Combat.AntiSlapBoxFolder = nil
	end
end

function Combat.IsLocalAntiSlapRagdolled(character, humanoid)
	if not character or not humanoid or humanoid.Health <= 0 then return false end
	local state = humanoid:GetState()
	if state == Enum.HumanoidStateType.Running or state == Enum.HumanoidStateType.RunningNoPhysics
		or state == Enum.HumanoidStateType.Landed or state == Enum.HumanoidStateType.Climbing
		or state == Enum.HumanoidStateType.Swimming or state == Enum.HumanoidStateType.Seated then
		return false
	end
	local statuses = { "Ragdoll", "Ragdolled", "IsRagdolled" }
	if Combat.HasTruthyStatus(player, statuses) or Combat.HasTruthyStatus(character, statuses) or Combat.HasTruthyStatus(humanoid, statuses) then
		return true
	end
	if state == Enum.HumanoidStateType.Ragdoll then return true end
	if state == Enum.HumanoidStateType.Physics or state == Enum.HumanoidStateType.FallingDown then
		for _, object in ipairs(character:GetDescendants()) do
			if string.find(string.lower(object.Name), "ragdoll", 1, true) then return true end
		end
	end
	return false
end

function Combat.UpdateAntiSlapBox(character, humanoid)
	local root = character and character:FindFirstChild("HumanoidRootPart")
	local isRagdolled = Combat.AntiSlapEnabled and Combat.IsLocalAntiSlapRagdolled(character, humanoid)
	local now = os.clock()
	local state = humanoid and humanoid:GetState()
	local recovered = state == Enum.HumanoidStateType.Running or state == Enum.HumanoidStateType.RunningNoPhysics
		or state == Enum.HumanoidStateType.Landed or state == Enum.HumanoidStateType.Climbing
		or state == Enum.HumanoidStateType.Swimming or state == Enum.HumanoidStateType.Seated
	if recovered then Combat.AntiSlapActiveUntil = 0 end
	if not recovered and isRagdolled then
		Combat.AntiSlapActiveUntil = math.max(Combat.AntiSlapActiveUntil, now + 1)
	end
	local shouldBox = not recovered and (isRagdolled or now < Combat.AntiSlapActiveUntil)
	if shouldBox then
		Combat.SpawnAntiSlapBox()
	else
		Combat.ClearAntiSlapBox()
		Combat.AntiSlapActiveUntil = 0
	end
end

function Combat.ClearAntiSlapConnections()
	for _, connection in ipairs(Combat.AntiSlapConnections) do connection:Disconnect() end
	Combat.AntiSlapConnections = {}
end

function Combat.HookAntiSlapCharacter()
	Combat.ClearAntiSlapConnections()
	local character = player.Character
	local humanoid = Net.GetHumanoid(character)
	if not character or not humanoid then return end
	Combat.ClearAntiSlapBox()
	Combat.AntiSlapActiveUntil = 0
	table.insert(Combat.AntiSlapConnections, humanoid.StateChanged:Connect(function()
		Combat.UpdateAntiSlapBox(character, humanoid)
	end))
	for _, statusName in ipairs({ "Ragdoll", "Ragdolled", "IsRagdolled" }) do
		table.insert(Combat.AntiSlapConnections, character:GetAttributeChangedSignal(statusName):Connect(function()
			Combat.UpdateAntiSlapBox(character, humanoid)
		end))
		table.insert(Combat.AntiSlapConnections, humanoid:GetAttributeChangedSignal(statusName):Connect(function()
			Combat.UpdateAntiSlapBox(character, humanoid)
		end))
	end
end

function Combat.SetAntiSlap(state, silent)
	Combat.AntiSlapEnabled = state == true
	if Combat.AntiSlapEnabled then
		Combat.AntiSlapEnabledAt = os.clock()
		Combat.AntiSlapActiveUntil = 0
		Combat.HookAntiSlapCharacter()
		if not Ticker.Has("antislap") then
			Ticker.Add("antislap", Combat.AntiSlapCheckInterval, function()
				if not Combat.AntiSlapEnabled then return end
				local character = player.Character
				local humanoid = Net.GetHumanoid(character)
				if not character or not humanoid then
					Combat.ClearAntiSlapBox()
					return
				end
				Combat.UpdateAntiSlapBox(character, humanoid)
			end)
		end
		if not silent then createNotification("Anti-Ragdoll", "Anti-Ragdoll enabled.", "Success") end
	else
		Ticker.Remove("antislap")
		Combat.ClearAntiSlapConnections()
		Combat.ClearAntiSlapBox()
		Combat.AntiSlapActiveUntil = 0
		if not silent then createNotification("Anti-Ragdoll", "Anti-Ragdoll disabled.") end
	end
end

-- Player teleports
function Combat.GetPlayerGroundCFrame(targetRoot, character, targetCharacter)
	local exclude = { character }
	if targetCharacter then table.insert(exclude, targetCharacter) end
	local look = targetRoot.CFrame.LookVector
	local right = targetRoot.CFrame.RightVector
	local velocity = targetRoot.AssemblyLinearVelocity or Vector3.zero
	local horizontal = Vector3.new(velocity.X, 0, velocity.Z)
	local predicted = targetRoot.Position
	if horizontal.Magnitude > 1 then
		predicted += horizontal.Unit * math.min(horizontal.Magnitude * 0.25, 5)
	end
	local candidates = {
		predicted + (right * 2.2), predicted - (right * 2.2), predicted - (look * 2),
		predicted + (look * 1.5), predicted, targetRoot.Position + (right * 2), targetRoot.Position,
	}
	for _, candidate in ipairs(candidates) do
		local ground = Teleport.GetGroundCFrame(candidate, exclude, true)
		if (ground.Position - targetRoot.Position).Magnitude <= 7 then return ground end
	end
	return Teleport.GetGroundCFrame(targetRoot.Position, exclude, true)
end

function Combat.TeleportToPlayer(targetPlayer)
	if not Teleport.CanTeleport() then return false end
	local character, root = Net.WaitForStable(0.4)
	if not character or not root then
		character, root = Wait.ForCharacter(5)
	end
	local targetCharacter, _, targetRoot = Combat.GetValidPlayerTarget(targetPlayer)
	if not character or not root then
		createNotification("Players", "Could not find your character.", "Error")
		return false
	end
	if not targetRoot then
		createNotification("Players", "Target unavailable.", "Warning")
		return false
	end
	local targetCFrame = Combat.GetPlayerGroundCFrame(targetRoot, character, targetCharacter)
	Net.Teleport(root, targetCFrame)
	Teleport.AddStrike()
	Teleport.StartFBlock()
	createNotification("Players", "Teleported to " .. targetPlayer.Name)
	return true
end

function Combat.TeleportToLowestHealthPlayer()
	local lowest, lowestHealth = nil, math.huge
	for _, targetPlayer in ipairs(Players:GetPlayers()) do
		local _, humanoid, targetRoot = Combat.GetValidPlayerTarget(targetPlayer)
		if humanoid and targetRoot and humanoid.Health < lowestHealth then
			lowestHealth = humanoid.Health
			lowest = targetPlayer
		end
	end
	if lowest then
		Combat.TeleportToPlayer(lowest)
	else
		createNotification("Players", "No valid target.")
	end
end

function Combat.TeleportToNearestPlayer()
	local root = Net.GetRoot()
	if not root then
		createNotification("Players", "Could not find your character.", "Error")
		return false
	end
	local nearest, nearestDistance = nil, math.huge
	for _, targetPlayer in ipairs(Players:GetPlayers()) do
		local _, humanoid, targetRoot = Combat.GetValidPlayerTarget(targetPlayer)
		if humanoid and targetRoot then
			local distance = (root.Position - targetRoot.Position).Magnitude
			if distance < nearestDistance then
				nearestDistance = distance
				nearest = targetPlayer
			end
		end
	end
	if nearest then return Combat.TeleportToPlayer(nearest) end
	createNotification("Players", "No valid nearest player.")
	return false
end

-- Glove size
function Combat.GetGloveParts(tool)
	local parts = {}
	if not tool then return parts end
	local handle = tool:FindFirstChild("Handle")
	if handle and handle:IsA("BasePart") then table.insert(parts, handle) end
	for _, object in ipairs(tool:GetDescendants()) do
		if object:IsA("BasePart") and object ~= handle then table.insert(parts, object) end
	end
	return parts
end

function Combat.SaveGloveOriginal(part)
	if Combat.GloveSizeOriginals[part] then return end
	local meshes = {}
	for _, child in ipairs(part:GetChildren()) do
		if child:IsA("SpecialMesh") then meshes[child] = child.Scale end
	end
	Combat.GloveSizeOriginals[part] = { Size = part.Size, Meshes = meshes }
end

function Combat.RestoreGloveSize()
	for part, original in pairs(Combat.GloveSizeOriginals) do
		if part and part.Parent and original then
			pcall(function() part.Size = original.Size end)
			for mesh, scale in pairs(original.Meshes or {}) do
				if mesh and mesh.Parent then pcall(function() mesh.Scale = scale end) end
			end
		end
	end
	Combat.GloveSizeOriginals = {}
end

function Combat.ApplyGloveSize()
	local scale = Combat.GloveSizeScale
	Combat.RestoreGloveSize()
	Combat.GloveSizeScale = scale
	local character = player.Character
	local tool = character and character:FindFirstChildOfClass("Tool")
	if not tool then return false end
	local parts = Combat.GetGloveParts(tool)
	for _, part in ipairs(parts) do
		Combat.SaveGloveOriginal(part)
		local original = Combat.GloveSizeOriginals[part]
		if original then
			pcall(function() part.Size = original.Size * Combat.GloveSizeScale end)
			for mesh, meshScale in pairs(original.Meshes or {}) do
				if mesh and mesh.Parent then pcall(function() mesh.Scale = meshScale * Combat.GloveSizeScale end) end
			end
		end
	end
	return #parts > 0
end

function Combat.SetGloveSizeScale(newScale, showNotification)
	local stepped = math.floor((newScale / Combat.GloveSizeStep) + 0.5) * Combat.GloveSizeStep
	Combat.GloveSizeScale = math.clamp(stepped, Combat.GloveSizeMin, Combat.GloveSizeMax)
	local applied = Combat.ApplyGloveSize()
	if showNotification and not applied then
		createNotification("Glove Size", "Equip your glove first.", "Warning")
	end
end

function Combat.ClearGloveSizeHooks()
	for _, connection in ipairs(Combat.GloveSizeConnections) do
		if connection then pcall(function() connection:Disconnect() end) end
	end
	Combat.GloveSizeConnections = {}
end

function Combat.HookGloveSizeCharacter(character)
	Combat.ClearGloveSizeHooks()
	if not character then return end
	table.insert(Combat.GloveSizeConnections, character.ChildAdded:Connect(function(child)
		if child:IsA("Tool") then
			task.wait(0.05)
			Combat.ApplyGloveSize()
		end
	end))
	table.insert(Combat.GloveSizeConnections, character.ChildRemoved:Connect(function(child)
		if child:IsA("Tool") then
			local scale = Combat.GloveSizeScale
			Combat.RestoreGloveSize()
			Combat.GloveSizeScale = scale
		end
	end))
end

function Combat.RefreshGloveSizeHooks()
	Combat.HookGloveSizeCharacter(player.Character)
	if not Combat.GloveSizeCharacterAddedConnection then
		Combat.GloveSizeCharacterAddedConnection = player.CharacterAdded:Connect(function(character)
			task.wait(0.25)
			Combat.HookGloveSizeCharacter(character)
			Combat.ApplyGloveSize()
		end)
	end
end

Combat.RefreshGloveSizeHooks()

--==================================================================
-- Anti module
--==================================================================
Anti = {
	HideUnderMapEnabled = false, StaffEnabled = false, StaffNotifyOnly = false,
	AntiAcidEnabled = false, AntiLavaEnabled = false, AcidLavaEnabled = false, AcidLavaParts = {},
	AntiCubeOfDeathEnabled = false, RemoveZoneEffectEnabled = false, DeleteAllSeatsEnabled = false,
	ZoneCenterPushEnabled = false, ZoneCenterPushForce = 1, StaffConnections = {},
	StaffKeywords = {
		"recording", "record", "screen record", "screenrec", "screenshot", "screen shot",
		"proof", "evidence", "clip it", "caught", "exposed", "shadowplay", "geforce", "obs",
		"staff", "moderator", "reported", "ticket", "grava", "gravando", "prova", "aufnahme", "beweis",
	},
}

function Anti.EnableAcidLava()
	local covers = {
		{ CFrame = CFrame.new(-113, 16, -625), Size = Vector3.new(155, 1, 155) },
		{ CFrame = CFrame.new(-304, -21, 379), Size = Vector3.new(190, 1, 190) },
	}
	Anti.AcidLavaEnabled = true
	for index, cover in ipairs(covers) do
		local part = Anti.AcidLavaParts[index]
		if not part or not part.Parent then
			part = Instance.new("Part")
			part.Name = "Part"
			part.Anchored = true
			part.Transparency = 1
			part.CanTouch = false
			part.CanQuery = false
			part.Material = Enum.Material.SmoothPlastic
			part.Parent = workspace
			Anti.AcidLavaParts[index] = part
		end
		part.Size = cover.Size
		part.CFrame = cover.CFrame
		part.CanCollide = true
	end
	return #covers
end

function Anti.DisableAcidLava()
	Anti.AcidLavaEnabled = false
	for _, part in ipairs(Anti.AcidLavaParts) do
		if part and part.Parent then
			part.CanCollide = false
			part.CanTouch = false
			part.CanQuery = false
		end
	end
end

function Anti.SetAcidLava(state)
	if state then
		createNotification("Anti-Acid & Lava", "Enabled " .. tostring(Anti.EnableAcidLava()) .. " covers.", "Success")
	else
		Anti.DisableAcidLava()
		createNotification("Anti-Acid & Lava", "Disabled.")
	end
end

function Anti.ClearStaffConnections()
	for _, connection in ipairs(Anti.StaffConnections) do connection:Disconnect() end
	Anti.StaffConnections = {}
end

function Anti.GetStaffKeyword(message)
	local lower = string.lower(tostring(message or ""))
	for _, keyword in ipairs(Anti.StaffKeywords) do
		if string.find(lower, keyword, 1, true) then return keyword end
	end
	return nil
end

function Anti.HandleStaffChat(speaker, message)
	if not Anti.StaffEnabled or speaker == player then return end
	local keyword = Anti.GetStaffKeyword(message)
	if not keyword then return end
	local text = "Staff signal from " .. (speaker and speaker.Name or "?") .. ": " .. tostring(message)
	if Anti.StaffNotifyOnly then
		createNotification("Anti-Staff", text, "Warning", nil, 5, true)
		return
	end
	createNotification("Anti-Staff", text .. " — leaving in 1.5s.", "Warning", nil, 5, true)
	-- deferred so the kick can never land mid-teleport
	task.delay(1.5, function()
		if not Anti.StaffEnabled or Anti.StaffNotifyOnly then return end
		pcall(function() player:Kick("Anti-Staff [" .. keyword .. "] " .. text) end)
	end)
end

function Anti.HookStaffPlayer(targetPlayer)
	if not targetPlayer or targetPlayer == player then return end
	table.insert(Anti.StaffConnections, targetPlayer.Chatted:Connect(function(message)
		Anti.HandleStaffChat(targetPlayer, message)
	end))
end

function Anti.SetStaffEnabled(state, silent)
	Anti.StaffEnabled = state == true
	Anti.ClearStaffConnections()
	if Anti.StaffEnabled then
		for _, targetPlayer in ipairs(Players:GetPlayers()) do Anti.HookStaffPlayer(targetPlayer) end
		table.insert(Anti.StaffConnections, Players.PlayerAdded:Connect(function(targetPlayer)
			Anti.HookStaffPlayer(targetPlayer)
		end))
		if not silent then createNotification("Anti-Staff", "Anti-Staff enabled.", "Success") end
	elseif not silent then
		createNotification("Anti-Staff", "Anti-Staff disabled.")
	end
end

function Anti.GetGroundReturnCFrame(root)
	local character = player.Character
	local params = RaycastParams.new()
	params.FilterType = Enum.RaycastFilterType.Exclude
	local exclude = {}
	if character then table.insert(exclude, character) end
	if UnderMapPlatform then table.insert(exclude, UnderMapPlatform) end
	params.FilterDescendantsInstances = exclude
	local result = workspace:Raycast(Vector3.new(root.Position.X, 320, root.Position.Z), Vector3.new(0, -520, 0), params)
	if result and result.Position.Y > -80 and result.Position.Y < 260 then
		return CFrame.new(root.Position.X, result.Position.Y + UNDER_MAP_OFFSET, root.Position.Z)
	end
	return CFrame.new(root.Position.X, 30 + UNDER_MAP_OFFSET, root.Position.Z)
end

function Anti.SetHideUnderMap(state, silent)
	local root = Net.GetRoot()
	if not root then
		if not silent then createNotification("Hide under map", "Could not find your character.", "Error") end
		return
	end
	if state and movementSave then
		if not silent then createNotification("Hide under map", "Wait for the movement lock to end.", "Warning") end
		task.defer(function() if UI.ToggleRefs.HideUnderMap then UI.ToggleRefs.HideUnderMap.Set(false, false) end end)
		return
	end
	local target
	if state then
		local platform = ensureUnderMapPlatform()
		platform.CanCollide = true
		Anti.HideUnderMapEnabled = true
		target = CFrame.new(root.Position.X, platform.Position.Y + (platform.Size.Y * 0.5) + UNDER_MAP_OFFSET, root.Position.Z)
		if not silent then createNotification("Hide under map", "Moved under the map.", "Success") end
	else
		local platform = UnderMapPlatform
		Anti.HideUnderMapEnabled = false
		target = Anti.GetGroundReturnCFrame(root)
		if not silent then createNotification("Hide under map", "Moved above ground.", "Info") end
		if platform and platform.Parent then
			platform.CanCollide = false
			platform.CanTouch = false
			platform.CanQuery = false
		end
	end
	Net.Teleport(root, target)
end

-- Acid: only folders that actually hold acid/lava/poison parts
local DANGER_NAMES = { acid = true, lava = true, poison = true, toxic = true, magma = true }
local SAFE_FOLDERS = {
	Colliders = true, Effects = true, IgnoreList = true, InteractableEvents = true, Items = true,
	Map = true, MapBounds = true, Shipments = true, Lobby = true, Halloween = true, SoundRegions = true,
	Part = true, ["Rubbled Remains"] = true,
}

function Anti.IsDangerFolder(object)
	if not object:IsA("Folder") or SAFE_FOLDERS[object.Name] then return false end
	local name = string.lower(object.Name)
	if DANGER_NAMES[name] then return true end
	for _, child in ipairs(object:GetChildren()) do
		if child:IsA("BasePart") and DANGER_NAMES[string.lower(child.Name)] then return true end
	end
	return false
end

function Anti.AntiAcidTick()
	for _, object in ipairs(workspace:GetChildren()) do
		if object:IsA("Folder") and not SAFE_FOLDERS[object.Name] and Anti.IsDangerFolder(object) then
			for _, child in ipairs(object:GetChildren()) do child:Destroy() end
			object:Destroy()
		end
	end
end

function Anti.SetAntiAcid(state, silent)
	Anti.AntiAcidEnabled = state == true
	if Anti.AntiAcidEnabled then
		if not Ticker.Has("antiacid") then Ticker.Add("antiacid", 0.6, Anti.AntiAcidTick) end
	else
		Ticker.Remove("antiacid")
	end
	if not silent then
		createNotification("Anti Acid", Anti.AntiAcidEnabled and "Anti Acid enabled." or "Anti Acid disabled.", Anti.AntiAcidEnabled and "Success" or "Info")
	end
end

function Anti.SetAntiLava(state, silent)
	Anti.AntiLavaEnabled = state == true
	if Anti.AntiLavaEnabled then
		if not Ticker.Has("antilava") then
			Ticker.Add("antilava", 0.7, function()
				local map = workspace:FindFirstChild("Map") or workspace
				for _, object in ipairs(map:GetDescendants()) do
					if object:IsA("BasePart") and object.Name == "Lava" then object:Destroy() end
				end
			end)
		end
	else
		Ticker.Remove("antilava")
	end
	if not silent then
		createNotification("Anti Lava", Anti.AntiLavaEnabled and "Anti Lava enabled." or "Anti Lava disabled.", Anti.AntiLavaEnabled and "Success" or "Info")
	end
end

function Anti.SetAntiCubeOfDeath(state, silent)
	Anti.AntiCubeOfDeathEnabled = state == true
	if Anti.AntiCubeOfDeathEnabled then
		if not Ticker.Has("antideath") then
			Ticker.Add("antideath", 0.7, function()
				local rubble = workspace:FindFirstChild("Rubbled Remains")
				if not rubble then return end
				for _, object in ipairs(rubble:GetDescendants()) do
					if object.Name == "Cube of Death" or object.Name == "Death" then object:Destroy() end
				end
			end)
		end
	else
		Ticker.Remove("antideath")
	end
	if not silent then
		createNotification("Anti Cube of Death", Anti.AntiCubeOfDeathEnabled and "Enabled." or "Disabled.", "Info")
	end
end

function Anti.SetRemoveZoneEffect(state, silent)
	Anti.RemoveZoneEffectEnabled = state == true
	if Anti.RemoveZoneEffectEnabled then
		if not Ticker.Has("antizonefx") then
			Ticker.Add("antizonefx", 2, function()
				for _, object in ipairs(workspace:GetDescendants()) do
					if object.Name == "ZoneEffects" then object:Destroy() end
				end
			end)
		end
	else
		Ticker.Remove("antizonefx")
	end
	if not silent then
		createNotification("Remove Zone Effect", Anti.RemoveZoneEffectEnabled and "Enabled." or "Disabled.", "Info")
	end
end

function Anti.SetDeleteAllSeats(state, silent)
	Anti.DeleteAllSeatsEnabled = state == true
	if Anti.DeleteAllSeatsEnabled then
		if not Ticker.Has("antiseats") then
			Ticker.Add("antiseats", 3, function()
				for _, object in ipairs(workspace:GetDescendants()) do
					if object:IsA("Seat") or object:IsA("VehicleSeat") then object:Destroy() end
				end
			end)
		end
	else
		Ticker.Remove("antiseats")
	end
	if not silent then
		createNotification("Delete All Seats", Anti.DeleteAllSeatsEnabled and "Enabled." or "Disabled.", "Info")
	end
end

function Anti.SetZoneCenterPush(state, silent)
	Anti.ZoneCenterPushEnabled = state == true
	if Anti.ZoneCenterPushEnabled then
		if not workspace:FindFirstChild("Zone1", true) then
			Anti.ZoneCenterPushEnabled = false
			createNotification("Zone Center Push", "Zone1 not found.", "Warning")
			if UI.ToggleRefs.ZoneCenterPush then UI.ToggleRefs.ZoneCenterPush.Set(false, false) end
			return
		end
		if not Ticker.Has("zonepush") then
			Ticker.Add("zonepush", 0.1, function()
				local zone = workspace:FindFirstChild("Zone1", true)
				local character = player.Character
				local humanoid = Net.GetHumanoid(character)
				local root = character and character:FindFirstChild("HumanoidRootPart")
				if not zone or not humanoid or not root or humanoid.Health <= 0 then return end
				if character:GetAttribute("inZone") ~= true then return end
				local offset = zone.Position - root.Position
				local direction = Vector3.new(offset.X, 0, offset.Z)
				if direction.Magnitude < 0.1 then return end
				direction = direction.Unit
				local speed = math.min(Anti.ZoneCenterPushForce * 0.5, 70)
				local velocity = root.AssemblyLinearVelocity
				root.AssemblyLinearVelocity = Vector3.new(direction.X * speed, velocity.Y, direction.Z * speed)
			end)
		end
		if not silent then createNotification("Zone Center Push", "Enabled. Force starts at 1.", "Success") end
	else
		Ticker.Remove("zonepush")
		if not silent then createNotification("Zone Center Push", "Disabled.") end
	end
end

function Anti.SetZoneCenterPushForce(value)
	Anti.ZoneCenterPushForce = tonumber(value) or 1
end

--==================================================================
-- Preferences
--==================================================================
local PREFERENCES_FOLDER = "SVCLUTCHER_HUB"
local PREFERENCES_FILE = PREFERENCES_FOLDER .. "/preferences.json"
local PREFERENCES_FALLBACK = PREFERENCES_FOLDER .. "_preferences.json"
local Preferences = { Toggles = {}, Sliders = {}, Dropdowns = {}, Inputs = {}, Theme = "Matrix", TeleportMenuOpen = false, TeleportMenuTab = "Items" }
local preferencesSaveQueued = false

local function ensurePreferenceTables()
	if type(Preferences.Toggles) ~= "table" then Preferences.Toggles = {} end
	if type(Preferences.Sliders) ~= "table" then Preferences.Sliders = {} end
	if type(Preferences.Dropdowns) ~= "table" then Preferences.Dropdowns = {} end
	if type(Preferences.Inputs) ~= "table" then Preferences.Inputs = {} end
	if type(Preferences.Theme) ~= "string" or Preferences.Theme == "" then Preferences.Theme = "Matrix" end
	if Preferences.TeleportMenuTab ~= "Items" and Preferences.TeleportMenuTab ~= "Players" and Preferences.TeleportMenuTab ~= "Locations" then
		Preferences.TeleportMenuTab = "Items"
	end
end

local function loadPreferences()
	if type(readfile) ~= "function" or type(isfile) ~= "function" then return end
	local encoded = nil
	for _, fileName in ipairs({ PREFERENCES_FILE, PREFERENCES_FALLBACK }) do
		local ok, exists = pcall(isfile, fileName)
		if ok and exists then
			local readOk, contents = pcall(readfile, fileName)
			if readOk and type(contents) == "string" and contents ~= "" then
				encoded = contents
				break
			end
		end
	end
	if type(encoded) ~= "string" or encoded == "" then return end
	local decodeOk, decoded = pcall(function() return HttpService:JSONDecode(encoded) end)
	if decodeOk and type(decoded) == "table" then
		for key, value in pairs(decoded) do
			if Preferences[key] == nil or type(Preferences[key]) == type(value) then Preferences[key] = value end
		end
	end
	ensurePreferenceTables()
end

local function savePreferences()
	ensurePreferenceTables()
	if type(writefile) ~= "function" then return end
	local encoded = HttpService:JSONEncode(Preferences)
	local saved = false
	local ok = pcall(function()
		if type(makefolder) == "function" then
			local ready = false
			if type(isfolder) == "function" then
				local existsOk, exists = pcall(isfolder, PREFERENCES_FOLDER)
				ready = existsOk and exists == true
			end
			if not ready then pcall(makefolder, PREFERENCES_FOLDER) end
		end
		writefile(PREFERENCES_FILE, encoded)
		saved = true
	end)
	if not ok or not saved then pcall(function() writefile(PREFERENCES_FALLBACK, encoded) end) end
end

local function queueSavePreferences()
	if preferencesSaveQueued then return end
	preferencesSaveQueued = true
	task.delay(0.3, function()
		preferencesSaveQueued = false
		savePreferences()
	end)
end

local function getSavedToggle(key, defaultValue)
	local saved = Preferences.Toggles[key]
	if saved == nil then return defaultValue == true end
	return saved == true
end

local function getSavedSlider(key, defaultValue)
	return tonumber(Preferences.Sliders[key]) or defaultValue
end

local function getSavedDropdown(key, defaultValue, values)
	local saved = Preferences.Dropdowns[key]
	if saved ~= nil then
		local text = tostring(saved)
		for _, value in ipairs(values or {}) do
			if tostring(value) == text then return saved end
		end
	end
	return defaultValue
end

loadPreferences()
ensurePreferenceTables()
Preferences.Toggles.HideUnderMap = false
queueSavePreferences()

Teleport.CustomSettingDefinitions = {
	CustomStrikes = { Default = Teleport.DefaultMaxStrikes, Min = 1, Max = 50, Integer = true },
	CustomTPDebounce = { Default = Teleport.DefaultDebounce, Min = 0, Max = 7 },
	CustomFLock = { Default = Teleport.DefaultPostFLock, Min = 0, Max = 60 },
}

function Teleport.GetCustomSettingValue(key)
	ensurePreferenceTables()
	local definition = Teleport.CustomSettingDefinitions[key]
	if not definition then return nil end
	local number = tonumber(Preferences.Inputs[key])
	if not number then return definition.Default end
	number = math.clamp(number, definition.Min, definition.Max)
	if definition.Integer then number = math.floor(number + 0.5) end
	return number
end

function Teleport.HasCustomSetting(key)
	ensurePreferenceTables()
	return tonumber(Preferences.Inputs[key]) ~= nil
end

function Teleport.GetCustomFLockDuration(defaultDuration)
	if Teleport.HasCustomSetting("CustomFLock") then
		return Teleport.GetCustomSettingValue("CustomFLock") or Teleport.DefaultPostFLock
	end
	return tonumber(defaultDuration) or Teleport.PostFLock or Teleport.DefaultPostFLock
end

function Teleport.ApplyCustomSettings()
	Teleport.MaxStrikes = Teleport.GetCustomSettingValue("CustomStrikes") or Teleport.DefaultMaxStrikes
	Teleport.Debounce = Teleport.GetCustomSettingValue("CustomTPDebounce") or Teleport.DefaultDebounce
	Teleport.PostFLock = Teleport.GetCustomSettingValue("CustomFLock") or Teleport.DefaultPostFLock
	Items.TeleportDebounce = Teleport.Debounce
end

function Teleport.SetCustomSetting(key, rawValue, skipSave)
	ensurePreferenceTables()
	local definition = Teleport.CustomSettingDefinitions[key]
	if not definition then return false end
	local text = tostring(rawValue or ""):gsub("^%s+", ""):gsub("%s+$", "")
	local changed = false
	if text == "" then
		changed = Preferences.Inputs[key] ~= nil
		Preferences.Inputs[key] = nil
	else
		local number = tonumber(text)
		if not number then return false end
		number = math.clamp(number, definition.Min, definition.Max)
		if definition.Integer then number = math.floor(number + 0.5) end
		local savedText = tostring(number)
		changed = Preferences.Inputs[key] ~= savedText
		Preferences.Inputs[key] = savedText
	end
	Teleport.ApplyCustomSettings()
	if changed and not skipSave then queueSavePreferences() end
	return true
end

function Teleport.ResetCustomSettings(skipSave)
	ensurePreferenceTables()
	Preferences.Inputs.CustomStrikes = nil
	Preferences.Inputs.CustomTPDebounce = nil
	Preferences.Inputs.CustomFLock = nil
	Teleport.ApplyCustomSettings()
	if not skipSave then queueSavePreferences() end
end

Teleport.ApplyCustomSettings()

function Teleport.ReadCurrentPing()
	local samples = {}
	for _ = 1, 5 do
		local ok, raw = pcall(function() return player:GetNetworkPing() end)
		local number = tonumber(raw)
		if ok and number and number > 0 then
			local ms = number <= 10 and (number * 1000) or number
			if ms >= 1 and ms <= 500 then table.insert(samples, ms) end
		end
		task.wait(0.04)
	end
	if #samples == 0 then return nil end
	table.sort(samples)
	return samples[math.ceil(#samples / 2)]
end

function Teleport.GetOptimizedSettings(ping)
	ping = tonumber(ping) or 131
	if ping <= 80 then return { FLock = 0.25, TPDebounce = 0.5, MaxStrikes = 4 } end
	if ping <= 130 then return { FLock = 0.25, TPDebounce = 0.35, MaxStrikes = 5 } end
	return { FLock = 0.55, TPDebounce = 1, MaxStrikes = 4 }
end

function Teleport.RunAutoOptimizeCooldownSettings(silent)
	if Teleport.AutoOptimizeCooldownApplying then return end
	Teleport.AutoOptimizeCooldownApplying = true
	task.spawn(function()
		local ok, err = pcall(function()
			if not game:IsLoaded() then game.Loaded:Wait() end
			local settings = Teleport.GetOptimizedSettings(Teleport.ReadCurrentPing() or 131)
			Teleport.SetCustomSetting("CustomStrikes", settings.MaxStrikes, true)
			Teleport.SetCustomSetting("CustomTPDebounce", settings.TPDebounce, true)
			Teleport.SetCustomSetting("CustomFLock", settings.FLock, true)
			queueSavePreferences()
			task.defer(function() if UI.SyncCustomSettingInputVisuals then UI.SyncCustomSettingInputVisuals() end end)
			if not silent then createNotification("Cooldown settings", "Optimized for your ping.", "Success") end
		end)
		Teleport.AutoOptimizeCooldownApplying = false
		if not ok then warn("[SVCLUTCHER] ping optimize: " .. tostring(err)) end
	end)
end

--==================================================================
-- Themes
--==================================================================
pcall(function()
	WindUI:AddTheme({ Name = "Neon Orchid", Toggle = "#33C759", Accent = "#CC33FF", Outline = "#FF66DD", Text = "#FFF5FB", PlaceholderText = "#D4A0C6", Background = "#180D18", Dialog = "#241524", Icon = "#FF99DD" })
	WindUI:AddTheme({ Name = "¿?¿?", Toggle = "#33C759", Accent = "#6644CC", Outline = "#8866EE", Text = "#E6E0F8", PlaceholderText = "#8878B0", Background = "#06040E", Dialog = "#0E0A1A", Icon = "#6644CC" })
	WindUI:AddTheme({ Name = "☆☆☆☆", Toggle = "#33C759", Accent = "#FF6B35", Outline = "#FF9966", Text = "#FFF4EE", PlaceholderText = "#D4A888", Background = "#140A06", Dialog = "#22120A", Icon = "#FF6B35" })
	WindUI:AddTheme({ Name = "Matrix", Toggle = "#33C759", Accent = "#00FF41", Outline = "#33FF66", Text = "#E0FFE8", PlaceholderText = "#66CC77", Background = "#000A02", Dialog = "#001405", Icon = "#00FF41" })
	WindUI:AddTheme({ Name = "Cyber Lime", Toggle = "#33C759", Accent = "#B6FF00", Outline = "#D4FF66", Text = "#F4FFE0", PlaceholderText = "#A8CC77", Background = "#0A0E00", Dialog = "#141C00", Icon = "#B6FF00" })
	WindUI:AddTheme({ Name = "OPTIMISED TERMINAL", Toggle = "#33C759", Accent = "#39FF14", Outline = "#7CFF66", Text = "#F0FFF0", PlaceholderText = "#88CC88", Background = "#020A02", Dialog = "#041404", Icon = "#39FF14" })
end)

local WindUIWindow = WindUI:CreateWindow({
	Title = "♡☆《《SVCLUTCHER_HUB》》☆♡",
	Icon = "terminal",
	Author = "CREDITS TO PUMPKIN HUB FOR THE NEW FEATURES",
	Folder = "SVCLUTCHER_HUB",
	Size = UDim2.fromOffset(580, 460),
	ToggleKey = Enum.KeyCode.T,
	Transparent = true,
	Theme = Preferences.Theme or "Matrix",
	SideBarWidth = 200,
})

local TabMain = WindUIWindow:Tab({ Title = "☆《《MAIN T3RM!N@L》》☆", Icon = "terminal" })
local TabItems = WindUIWindow:Tab({ Title = "《《ITEMS=COLLECT》》", Icon = "box" })
local TabTeleports = WindUIWindow:Tab({ Title = "《《GOTO_FUNC》》", Icon = "map-pin" })
local TabCombat = WindUIWindow:Tab({ Title = "《《C0MB@T=FUNC》》", Icon = "swords" })
local TabBETA = WindUIWindow:Tab({ Title = "《FIXED_BETA=OPFUNC》", Icon = "bug" })
local TabSafety = WindUIWindow:Tab({ Title = "《《SECURITY》》", Icon = "shield" })
local TabSettings = WindUIWindow:Tab({ Title = "《《SETTINGS》》", Icon = "wrench" })

local _windToggles = {}
local _windSliders = {}
local _windDropdowns = {}
local TOGGLE_ON_COLOR = Color3.fromRGB(57, 255, 20)

local function safeTask(fn, ...)
	if type(fn) ~= "function" then return end
	local args = table.pack(...)
	task.spawn(function()
		local ok, err = pcall(function() fn(table.unpack(args, 1, args.n)) end)
		if not ok then createNotification("SVCLUTCHER HUB", tostring(err), "Error", nil, 5, true) end
	end)
end

local function waitForStartupCharacterReady(timeout)
	local deadline = os.clock() + (timeout or 6)
	while os.clock() < deadline do
		local root = Net.GetRoot()
		if root then return true end
		task.wait(0.1)
	end
	return false
end

local function unwrapDropdownValue(value)
	if type(value) == "table" then return value.Value or value.Title or value.Name or value[1] end
	return value
end

local function normalizeToggleValue(value, fallback)
	if type(value) == "table" then
		local nested = value.Value
		if nested == nil then nested = value.State end
		if nested == nil then nested = value.Checked end
		if nested ~= nil then return normalizeToggleValue(nested, fallback) end
		return fallback == true
	end
	if type(value) == "string" then
		local lowered = string.lower(value)
		if lowered == "true" or lowered == "on" or lowered == "enabled" then return true end
		if lowered == "false" or lowered == "off" or lowered == "disabled" then return false end
	end
	if value == nil then return fallback == true end
	return value == true
end

local function trySetControl(control, value)
	if not control then return end
	local desired = value == true
	if type(control.Set) == "function" then pcall(control.Set, control, desired) end
	pcall(function() if type(control.Value) ~= "function" then control.Value = desired end end)
	pcall(function() if type(control.State) ~= "function" then control.State = desired end end)
	pcall(function() if type(control.Checked) ~= "function" then control.Checked = desired end end)
end

local function AddButton(tab, title, desc, icon, callback)
	return tab:Button({
		Title = title,
		Desc = desc,
		Icon = icon or "",
		Callback = function() safeTask(callback) end,
	})
end

local function AddToggle(tab, title, desc, default, callback, key)
	local prefKey = key or title
	local ref = { Value = getSavedToggle(prefKey, default), Control = nil }
	local suppress = false
	local toggleReady = false
	local syncVisual = nil
	local toggle = tab:Toggle({
		Title = title,
		Desc = desc,
		Color = TOGGLE_ON_COLOR,
		Value = ref.Value,
		Default = ref.Value,
		Callback = function(value)
			if suppress or not toggleReady then return end
			local nextValue = normalizeToggleValue(value, ref.Value)
			if nextValue == ref.Value then return end
			ref.Value = nextValue
			Preferences.Toggles[prefKey] = ref.Value
			queueSavePreferences()
			if syncVisual then syncVisual() end
			safeTask(callback, ref.Value)
		end,
	})
	ref.Control = toggle
	syncVisual = function()
		suppress = true
		trySetControl(toggle, ref.Value)
		suppress = false
		task.delay(0.1, function()
			suppress = true
			trySetControl(toggle, ref.Value)
			suppress = false
		end)
	end
	task.defer(function()
		toggleReady = true
		syncVisual()
		if ref.Value then
			task.spawn(function()
				waitForStartupCharacterReady(6)
				if ref.Value then safeTask(callback, true) end
			end)
		end
	end)
	function ref.Set(value, fireCallback, ...)
		ref.Value = normalizeToggleValue(value, ref.Value)
		Preferences.Toggles[prefKey] = ref.Value
		queueSavePreferences()
		syncVisual()
		if fireCallback ~= false then safeTask(callback, ref.Value, ...) end
	end
	function ref.Get() return ref.Value end
	function ref.Sync() syncVisual() end
	_windToggles[title] = ref
	if key then UI.ToggleRefs[key] = ref end
	return toggle, ref
end

local function syncAllToggleVisuals()
	for _, ref in pairs(_windToggles) do
		if type(ref) == "table" and type(ref.Sync) == "function" then ref.Sync() end
	end
end

local function AddSlider(tab, title, desc, minValue, maxValue, defaultValue, step, callback, key)
	local prefKey = key or title
	local savedDefault = math.clamp(getSavedSlider(prefKey, defaultValue), minValue, maxValue)
	local sliderReady = false
	local slider = tab:Slider({
		Title = title,
		Desc = desc,
		Step = step or 1,
		Value = { Min = minValue, Max = maxValue, Default = savedDefault },
		Callback = function(value)
			if not sliderReady then return end
			local numeric = tonumber(value) or savedDefault
			Preferences.Sliders[prefKey] = numeric
			queueSavePreferences()
			safeTask(callback, numeric)
		end,
	})
	task.defer(function()
		sliderReady = true
		if Preferences.Sliders[prefKey] ~= nil then safeTask(callback, savedDefault, true) end
	end)
	_windSliders[title] = slider
	return slider
end

function UI.SetInputVisual(input, value)
	if input and type(input.Set) == "function" then pcall(function() input:Set(tostring(value or "")) end) end
end

function UI.AddInput(tab, title, desc, placeholder, callback, key)
	local prefKey = key or title
	local saved = Preferences.Inputs[prefKey]
	local inputReady = false
	local input = tab:Input({
		Title = title,
		Desc = desc,
		Value = saved ~= nil and tostring(saved) or "",
		InputIcon = "hash",
		Type = "Input",
		Placeholder = tostring(placeholder or ""),
		Callback = function(value)
			if not inputReady then return end
			safeTask(callback, value)
		end,
	})
	task.defer(function() inputReady = true end)
	UI.InputRefs[prefKey] = input
	return input
end

function UI.SyncCustomSettingInputVisuals()
	UI.SetInputVisual(UI.InputRefs.CustomStrikes, Preferences.Inputs.CustomStrikes)
	UI.SetInputVisual(UI.InputRefs.CustomTPDebounce, Preferences.Inputs.CustomTPDebounce)
	UI.SetInputVisual(UI.InputRefs.CustomFLock, Preferences.Inputs.CustomFLock)
end

local function AddDropdown(tab, title, desc, values, defaultValue, callback, key)
	local prefKey = key or title
	local savedDefault = getSavedDropdown(prefKey, defaultValue, values)
	local ready = false
	local dropdown = tab:Dropdown({
		Title = title,
		Desc = desc,
		Values = values,
		Value = savedDefault,
		Callback = function(value)
			if not ready then return end
			local selected = unwrapDropdownValue(value)
			Preferences.Dropdowns[prefKey] = selected
			queueSavePreferences()
			safeTask(callback, selected)
		end,
	})
	task.defer(function() ready = true end)
	_windDropdowns[title] = dropdown
	return dropdown
end

function Combat.SetHitboxSize(newSize)
	Combat.HitboxSize = math.clamp(newSize, Combat.HitboxMinSize, Combat.HitboxMaxSize)
	if Combat.HitboxExpanded then Combat.RefreshHitboxes() end
end

function Combat.SetHitboxExpanded(state)
	Combat.HitboxExpanded = state == true
	Combat.RefreshHitboxes()
end

function Combat.SetHitboxVisible(state)
	Combat.HitboxVisible = state == true
	Combat.RefreshHitboxes()
end

--==================================================================
-- Main actions
--==================================================================
function Main.GetCodeGoBarn()
	Teleport.ToLocation("Bunker", Main.CodeSearchOrigin, true)
	Notify.Show("Code", "Searching...", "Info", nil, 2.2, true)
	task.spawn(function()
		local code = Wait.For(function()
			local found = Main.GetPuzzleCode()
			return found ~= "" and found
		end, 3) or ""
		Notify.Show("Code Found", code ~= "" and code or "No code found.", code ~= "" and "Success" or "Info", nil, 4, true)
		if code ~= "" then
			Wait.Sleep(0.2)
			if Main.EnterBarnKeypadCode(code) then
				Notify.Show("Barn Keypad", "Entered " .. code .. ".", "Success", nil, 3.5, true)
			else
				Notify.Show("Barn Keypad", "Found code, could not press every key.", "Warning", nil, 4, true)
			end
		end
	end)
end

function Main.GetBarnKeypadButtonTextSafe(object) return Main.GetBarnKeypadButtonText(object) end

--==================================================================
-- Early bus jump
--==================================================================
UI.JumpBusExitSent = false
UI.JumpBusTrackedObject = nil
UI.LastSlapRoyaleTimerNumber = nil
UI.LastSlapRoyaleTimerZeroAt = -math.huge
UI.JumpBusSearchStartedAt = 0
UI.JumpBusTimerSeen = false
UI.BusSearchCache = {}
UI.LastBusSearchAt = 0

function UI.FireRemoteAction(label, remoteName, ...)
	local remotes = ReplicatedStorage:FindFirstChild("Remotes")
	local remote = remotes and remotes:FindFirstChild(remoteName)
	if remote and remote:IsA("RemoteEvent") then
		local ok, err = pcall(function(...) remote:FireServer(...) end, ...)
		if ok then
			createNotification(label, remoteName .. " sent.", "Success")
			return true
		end
		createNotification(label, "Failed: " .. tostring(err), "Error")
		return false
	end
	createNotification(label, remoteName .. " not found.", "Error")
	return false
end

function UI.FireEarlyBusJump()
	local success = UI.FireRemoteAction("Early Bus Jump", "BusJumping", true)
	if success then
		UI.JumpBusExitSent = true
		UI.LastAutoEarlyBusJumpAt = os.clock()
		Pickup.Block(10)
		Teleport.AddFixedStrike(Teleport.DefaultMaxStrikes, Teleport.DefaultCooldown)
	end
	return success
end

function UI.RefreshJumpBusTimerWindow()
	local number = Main.FindSlapRoyaleTimer()
	local now = os.clock()
	if number then
		UI.JumpBusTimerSeen = true
		if number <= 5 or (UI.LastSlapRoyaleTimerNumber and UI.LastSlapRoyaleTimerNumber > 0 and number <= 0) then
			UI.LastSlapRoyaleTimerZeroAt = now
		end
		UI.LastSlapRoyaleTimerNumber = number
	elseif UI.LastSlapRoyaleTimerNumber and UI.LastSlapRoyaleTimerNumber <= 5 then
		UI.LastSlapRoyaleTimerZeroAt = now
		UI.LastSlapRoyaleTimerNumber = nil
	else
		UI.LastSlapRoyaleTimerNumber = nil
	end
end

function UI.IsJumpBusDetectionActive()
	UI.RefreshJumpBusTimerWindow()
	if UI.JumpBusExitSent then return true end
	if UI.JumpBusSearchActive ~= true then return false end
	local now = os.clock()
	if now - (UI.LastSlapRoyaleTimerZeroAt or -math.huge) <= 7 then return true end
	return not UI.JumpBusTimerSeen and now - (UI.JumpBusSearchStartedAt or 0) <= 12
end

function UI.GetBusCandidates(rootPosition)
	if os.clock() - (UI.LastBusSearchAt or 0) < 0.65 then return UI.BusSearchCache or {} end
	local results = {}
	if UI.IsJumpBusDetectionActive() and rootPosition then
		local seen = {}
		local ok, nearby = pcall(function()
			return workspace:GetPartBoundsInBox(CFrame.new(rootPosition), Vector3.new(180, 130, 180))
		end)
		if ok then
			for _, part in ipairs(nearby) do
				local candidate = Teleport.GetBusCandidateFromObject(part)
				if candidate and not seen[candidate] then
					seen[candidate] = true
					table.insert(results, candidate)
				end
			end
		end
	end
	UI.BusSearchCache = results
	UI.LastBusSearchAt = os.clock()
	return results
end

function UI.IsPointNearObjectBounds(point, object)
	if object:IsA("BasePart") then
		local localPoint = object.CFrame:PointToObjectSpace(point)
		local half = (object.Size * 0.5) + Vector3.new(14, 14, 14)
		return math.abs(localPoint.X) <= half.X and math.abs(localPoint.Y) <= half.Y and math.abs(localPoint.Z) <= half.Z
	end
	if object:IsA("Model") then
		local ok, cframe, size = pcall(function() return object:GetBoundingBox() end)
		if ok then
			local localPoint = cframe:PointToObjectSpace(point)
			local half = (size * 0.5) + Vector3.new(18, 18, 18)
			return math.abs(localPoint.X) <= half.X and math.abs(localPoint.Y) <= half.Y and math.abs(localPoint.Z) <= half.Z
		end
	end
	return false
end

function UI.IsLocalPlayerInBus()
	local root = Net.GetRoot()
	if not root then return false end
	if UI.JumpBusTrackedObject and UI.JumpBusTrackedObject.Parent then
		if UI.IsPointNearObjectBounds(root.Position, UI.JumpBusTrackedObject) then
			UI.LastJumpBusSeenAt = os.clock()
			return true
		end
		if UI.JumpBusExitSent then return false end
	end
	for _, busObject in ipairs(UI.GetBusCandidates(root.Position)) do
		if busObject.Parent and UI.IsPointNearObjectBounds(root.Position, busObject) then
			UI.LastJumpBusSeenAt = os.clock()
			UI.JumpBusTrackedObject = busObject
			return true
		end
	end
	return false
end

function UI.RunAutoEarlyBusJump()
	if UI.AutoEarlyBusJumpThread then return end
	UI.JumpBusSearchActive = true
	UI.JumpBusExitSent = false
	UI.JumpBusTrackedObject = nil
	UI.JumpBusSearchStartedAt = os.clock()
	UI.JumpBusTimerSeen = false
	UI.LastSlapRoyaleTimerNumber = nil
	UI.LastSlapRoyaleTimerZeroAt = -math.huge
	UI.AutoEarlyBusJumpThread = task.spawn(function()
		while UI.AutoEarlyBusJumpEnabled do
			local inBus = UI.IsLocalPlayerInBus()
			if inBus and not UI.AutoEarlyBusJumpFiredInBus and os.clock() - (UI.LastAutoEarlyBusJumpAt or 0) >= 1 then
				if UI.FireEarlyBusJump() then
					UI.AutoEarlyBusJumpFiredInBus = true
					UI.LastAutoEarlyBusJumpAt = os.clock()
				end
			elseif not inBus and not UI.JumpBusExitSent then
				UI.AutoEarlyBusJumpFiredInBus = false
			end
			task.wait(0.15)
		end
		UI.AutoEarlyBusJumpThread = nil
		UI.AutoEarlyBusJumpFiredInBus = false
		UI.JumpBusSearchActive = false
		UI.JumpBusTimerSeen = false
	end)
end

function UI.SetAutoEarlyBusJump(state, silent)
	UI.AutoEarlyBusJumpEnabled = state == true
	if UI.AutoEarlyBusJumpEnabled then
		UI.JumpBusSearchActive = true
		UI.JumpBusExitSent = false
		UI.JumpBusTrackedObject = nil
		UI.AutoEarlyBusJumpFiredInBus = false
		UI.JumpBusSearchStartedAt = os.clock()
		UI.JumpBusTimerSeen = false
		UI.LastSlapRoyaleTimerNumber = nil
		UI.LastSlapRoyaleTimerZeroAt = -math.huge
		UI.RunAutoEarlyBusJump()
		if not silent then createNotification("Early Bus Jump", "Auto bus jump enabled.", "Success") end
	else
		UI.JumpBusSearchActive = false
		UI.JumpBusExitSent = false
		UI.JumpBusTrackedObject = nil
		UI.AutoEarlyBusJumpFiredInBus = false
		UI.JumpBusTimerSeen = false
		if not silent then createNotification("Early Bus YEET", "Auto bus jump disabled.") end
	end
end

--==================================================================
-- ESP
--==================================================================
local function ensureGuiFolder(folder, name)
	if folder and folder.Parent then return folder end
	local playerGui = player and player:FindFirstChildOfClass("PlayerGui")
	local newFolder = Instance.new("Folder")
	newFolder.Name = name or "Part"
	newFolder.Parent = playerGui or game:GetService("CoreGui")
	return newFolder
end

local ESP = { Enabled = false, Connections = {}, Folder = nil, Billboards = {}, Highlights = {}, UpdateInterval = 1.25 }

function ESP.EnsureFolder()
	ESP.Folder = ensureGuiFolder(ESP.Folder, "Part")
	return ESP.Folder
end

function ESP.GetStatValue(targetPlayer, statNames)
	local leaderstats = targetPlayer:FindFirstChild("leaderstats")
	if leaderstats then
		for _, statName in ipairs(statNames) do
			local stat = leaderstats:FindFirstChild(statName)
			if stat and stat:IsA("ValueBase") then return stat.Value end
		end
	end
	for _, statName in ipairs(statNames) do
		local attribute = targetPlayer:GetAttribute(statName)
		if attribute ~= nil then return attribute end
	end
	local character = targetPlayer.Character
	if character then
		for _, statName in ipairs(statNames) do
			local attribute = character:GetAttribute(statName)
			if attribute ~= nil then return attribute end
		end
	end
	return "?"
end

function ESP.GetSpeed(targetPlayer)
	local speed = ESP.GetStatValue(targetPlayer, { "Speed", "WalkSpeed" })
	if speed ~= "?" then return speed end
	local humanoid = Combat.GetPlayerHumanoid(targetPlayer)
	if humanoid then return math.floor(humanoid.WalkSpeed) end
	return "?"
end

function ESP.Remove(targetPlayer)
	local billboard = ESP.Billboards[targetPlayer]
	if billboard then billboard:Destroy() end
	ESP.Billboards[targetPlayer] = nil
	local highlight = ESP.Highlights[targetPlayer]
	if highlight then highlight:Destroy() end
	ESP.Highlights[targetPlayer] = nil
end

function ESP.Create(targetPlayer)
	if targetPlayer == player then return end
	ESP.Remove(targetPlayer)
	local character = targetPlayer.Character
	local head = character and character:FindFirstChild("Head")
	local humanoid = character and character:FindFirstChildOfClass("Humanoid")
	if not character or not head or not humanoid or humanoid.Health <= 0 then return end

	local highlight = Instance.new("Highlight")
	highlight.Name = "Part"
	highlight.FillColor = Color3.fromRGB(0, 170, 255)
	highlight.OutlineColor = Color3.fromRGB(255, 255, 255)
	highlight.FillTransparency = 0.75
	highlight.OutlineTransparency = 0
	highlight.DepthMode = Enum.HighlightDepthMode.AlwaysOnTop
	highlight.Parent = character
	ESP.Highlights[targetPlayer] = highlight

	local billboard = Instance.new("BillboardGui")
	billboard.Name = "Part"
	billboard.Size = UDim2.fromOffset(360, 170)
	billboard.StudsOffset = Vector3.new(0, 5.2, 0)
	billboard.AlwaysOnTop = true
	billboard.MaxDistance = 10000
	billboard.Adornee = head
	billboard.Parent = ESP.EnsureFolder()
	ESP.Billboards[targetPlayer] = billboard

	local label = Instance.new("TextLabel")
	label.Name = "Part"
	label.Size = UDim2.fromScale(1, 1)
	label.BackgroundTransparency = 1
	label.TextColor3 = Color3.fromRGB(255, 255, 255)
	label.TextStrokeTransparency = 0.15
	label.TextStrokeColor3 = Color3.fromRGB(0, 0, 0)
	label.Font = Enum.Font.GothamBlack
	label.TextSize = 28
	label.TextWrapped = true
	label.RichText = true
	label.Parent = billboard

	task.spawn(function()
		while ESP.Enabled and billboard.Parent do
			local live = targetPlayer.Character
			local liveHumanoid = live and live:FindFirstChildOfClass("Humanoid")
			if not liveHumanoid or liveHumanoid.Health <= 0 then
				ESP.Remove(targetPlayer)
				break
			end
			label.Text = '<font color="rgb(255,255,255)">' .. targetPlayer.Name .. '</font>'
				.. '\n<font color="rgb(80,255,120)">Health: ' .. tostring(math.floor(liveHumanoid.Health) .. "/" .. math.floor(liveHumanoid.MaxHealth)) .. '</font>'
				.. '\n<font color="rgb(80,170,255)">Kills: ' .. tostring(ESP.GetStatValue(targetPlayer, { "Kills", "Kill", "KOs" })) .. '</font>'
				.. '\n<font color="rgb(255,80,80)">Strength: ' .. tostring(ESP.GetStatValue(targetPlayer, { "Power", "Strength", "Slaps" })) .. '</font>'
				.. '\n<font color="rgb(255,235,70)">Speed: ' .. tostring(ESP.GetSpeed(targetPlayer)) .. '</font>'
			task.wait(ESP.UpdateInterval)
		end
	end)
end

function ESP.Refresh()
	for _, targetPlayer in ipairs(Players:GetPlayers()) do
		if ESP.Enabled then
			if not ESP.Billboards[targetPlayer] then ESP.Create(targetPlayer) end
		else
			ESP.Remove(targetPlayer)
		end
	end
end

function ESP.ClearConnections()
	for _, connection in ipairs(ESP.Connections) do connection:Disconnect() end
	ESP.Connections = {}
end

function ESP.Enable()
	if ESP.Enabled then return end
	ESP.Enabled = true
	ESP.EnsureFolder()
	ESP.Refresh()
	for _, targetPlayer in ipairs(Players:GetPlayers()) do
		table.insert(ESP.Connections, targetPlayer.CharacterAdded:Connect(function()
			task.wait(0.5)
			if ESP.Enabled then ESP.Create(targetPlayer) end
		end))
	end
	table.insert(ESP.Connections, Players.PlayerAdded:Connect(function(targetPlayer)
		table.insert(ESP.Connections, targetPlayer.CharacterAdded:Connect(function()
			task.wait(0.5)
			if ESP.Enabled then ESP.Create(targetPlayer) end
		end))
	end))
	table.insert(ESP.Connections, Players.PlayerRemoving:Connect(function(targetPlayer) ESP.Remove(targetPlayer) end))
end

function ESP.Disable()
	ESP.Enabled = false
	ESP.ClearConnections()
	for _, targetPlayer in ipairs(Players:GetPlayers()) do ESP.Remove(targetPlayer) end
	if ESP.Folder then
		for _, item in ipairs(ESP.Folder:GetChildren()) do item:Destroy() end
	end
end

function UI.SetPlayerStatsESP(state, silent)
	if state then
		ESP.Enable()
		if not silent then createNotification("ESP", "Player Stats ESP enabled.", "Success") end
	else
		ESP.Disable()
		if not silent then createNotification("ESP", "Player Stats ESP disabled.") end
	end
end

--==================================================================
-- Item ESP
--==================================================================
local ItemESP = { Enabled = false, Folder = nil, Rows = {}, RefreshDelay = 2, MaxDistance = 700, MaxRows = 90, KnownNameLookup = {} }

ItemESP.ColorLookup = {
	[normalizeName("True Power")] = Color3.fromRGB(255, 255, 255),
	[normalizeName("Potion of Strength")] = Color3.fromRGB(255, 72, 86),
	[normalizeName("Bull's Essence")] = Color3.fromRGB(255, 72, 86),
	[normalizeName("Sphere of Fury")] = Color3.fromRGB(255, 72, 86),
	[normalizeName("Speed Potion")] = Color3.fromRGB(255, 226, 82),
	[normalizeName("Boba")] = Color3.fromRGB(255, 226, 82),
	[normalizeName("Frog Potion")] = Color3.fromRGB(92, 170, 255),
	[normalizeName("Healing Potion")] = Color3.fromRGB(98, 255, 142),
	[normalizeName("First Aid Kit")] = Color3.fromRGB(98, 255, 142),
	[normalizeName("Apple")] = Color3.fromRGB(98, 255, 142),
	[normalizeName("Bandage")] = Color3.fromRGB(98, 255, 142),
	[normalizeName("Forcefield Crystal")] = Color3.fromRGB(96, 245, 255),
	[normalizeName("Cube of Ice")] = Color3.fromRGB(96, 245, 255),
	[normalizeName("Gravitation Shard")] = Color3.fromRGB(190, 116, 255),
	[normalizeName("Lightning Potion")] = Color3.fromRGB(190, 116, 255),
	[normalizeName("Bomb")] = Color3.fromRGB(255, 145, 72),
	[normalizeName("Bombs")] = Color3.fromRGB(255, 145, 72),
	[normalizeName("Tomahawk")] = Color3.fromRGB(255, 145, 72),
}
for _, itemName in ipairs(itemNames) do ItemESP.KnownNameLookup[normalizeName(itemName)] = itemName end

function ItemESP.GetColor(itemName) return ItemESP.ColorLookup[normalizeName(itemName)] or Color3.fromRGB(235, 245, 255) end

function ItemESP.ClearObject(object)
	local row = ItemESP.Rows[object]
	if not row then return end
	if row.Highlight then row.Highlight:Destroy() end
	if row.Billboard then row.Billboard:Destroy() end
	ItemESP.Rows[object] = nil
end

function ItemESP.Clear()
	for object in pairs(ItemESP.Rows) do ItemESP.ClearObject(object) end
	if ItemESP.Folder then
		ItemESP.Folder:Destroy()
		ItemESP.Folder = nil
	end
end

function ItemESP.Refresh()
	if not ItemESP.Enabled then return end
	ItemESP.Folder = ensureGuiFolder(ItemESP.Folder, "Part")
	local root = Net.GetRoot()
	local origin = root and root.Position or nil
	local seen = {}
	local rows = 0
	for _, object in ipairs(getFullCollectibleSearchPool()) do
		if rows >= ItemESP.MaxRows then break end
		local itemName = ItemESP.KnownNameLookup[normalizeName(object.Name)]
		if itemName then
			local part = getLiveItemPart(object)
			if part and (not origin or (part.Position - origin).Magnitude <= ItemESP.MaxDistance) then
				seen[object] = true
				rows += 1
				local row = ItemESP.Rows[object]
				if not row then
					local color = ItemESP.GetColor(itemName)
					row = {}
					ItemESP.Rows[object] = row
					row.Highlight = Instance.new("Highlight")
					row.Highlight.Name = "Part"
					row.Highlight.DepthMode = Enum.HighlightDepthMode.AlwaysOnTop
					row.Highlight.FillTransparency = 0.72
					row.Highlight.OutlineTransparency = 0
					row.Highlight.FillColor = color
					row.Highlight.OutlineColor = color
					row.Highlight.Parent = ItemESP.Folder
					row.Billboard = Instance.new("BillboardGui")
					row.Billboard.Name = "Part"
					row.Billboard.Size = UDim2.fromOffset(240, 48)
					row.Billboard.StudsOffset = Vector3.new(0, 3.2, 0)
					row.Billboard.AlwaysOnTop = true
					row.Billboard.MaxDistance = ItemESP.MaxDistance
					row.Billboard.Parent = ItemESP.Folder
					row.Label = Instance.new("TextLabel")
					row.Label.Name = "Part"
					row.Label.Size = UDim2.fromScale(1, 1)
					row.Label.BackgroundTransparency = 1
					row.Label.Font = Enum.Font.GothamBlack
					row.Label.TextSize = 20
					row.Label.TextStrokeTransparency = 0.12
					row.Label.TextStrokeColor3 = Color3.fromRGB(0, 0, 0)
					row.Label.TextWrapped = true
					row.Label.TextColor3 = color
					row.Label.Text = itemName
					row.Label.Parent = row.Billboard
				end
				row.Highlight.Adornee = object:IsA("Model") and object or part
				row.Billboard.Adornee = part
			end
		end
	end
	for object in pairs(ItemESP.Rows) do
		if not seen[object] then ItemESP.ClearObject(object) end
	end
end

function ItemESP.SetEnabled(state)
	ItemESP.Enabled = state == true
	if ItemESP.Enabled then
		ItemESP.Refresh()
		if not Ticker.Has("itemesp") then Ticker.Add("itemesp", ItemESP.RefreshDelay, ItemESP.Refresh) end
	else
		Ticker.Remove("itemesp")
		ItemESP.Clear()
	end
end

function UI.SetItemESP(state, silent)
	ItemESP.SetEnabled(state == true)
	if not silent then
		createNotification("Item ESP", state and "Item ESP enabled." or "Item ESP disabled.", state and "Success" or "Info")
	end
end

--==================================================================
-- Hide username
--==================================================================
local hideUsernameOriginalTexts = {}
local hideUsernameConnections = {}

local function hideUsernameReplace(instance)
	if not UI.HideUsernameEnabled then return end
	if not (instance:IsA("TextLabel") or instance:IsA("TextButton") or instance:IsA("TextBox")) then return end
	local ok, text = pcall(function() return instance.Text end)
	if not ok or type(text) ~= "string" or not string.find(text, player.Name, 1, true) then return end
	if hideUsernameOriginalTexts[instance] == nil then hideUsernameOriginalTexts[instance] = text end
	pcall(function() instance.Text = string.gsub(text, player.Name, "...") end)
end

local function hideUsernameSweep()
	local playerGui = player:FindFirstChild("PlayerGui")
	local coreGui = game:GetService("CoreGui")
	for _, container in ipairs({ playerGui, coreGui }) do
		if container then
			local ok, descendants = pcall(function() return container:GetDescendants() end)
			if ok then
				for _, instance in ipairs(descendants) do hideUsernameReplace(instance) end
			end
		end
	end
end

function UI.SetHideUsername(state, silent)
	UI.HideUsernameEnabled = state == true
	if UI.HideUsernameEnabled then
		local playerGui = player:FindFirstChild("PlayerGui")
		local coreGui = game:GetService("CoreGui")
		for _, container in ipairs({ playerGui, coreGui }) do
			if container and not hideUsernameConnections[container] then
				local ok, connection = pcall(function()
					return container.DescendantAdded:Connect(function(instance)
						task.defer(function() hideUsernameReplace(instance) end)
					end)
				end)
				if ok then hideUsernameConnections[container] = connection end
			end
		end
		hideUsernameSweep()
		if not Ticker.Has("hideuser") then Ticker.Add("hideuser", 0.35, hideUsernameSweep) end
		if not silent then createNotification("Hide Username", "Hide Username enabled.", "Success") end
	else
		Ticker.Remove("hideuser")
		for container, connection in pairs(hideUsernameConnections) do
			connection:Disconnect()
			hideUsernameConnections[container] = nil
		end
		for instance, original in pairs(hideUsernameOriginalTexts) do
			if instance and instance.Parent then pcall(function() instance.Text = original end) end
		end
		table.clear(hideUsernameOriginalTexts)
		if not silent then createNotification("Hide Username", "Hide Username disabled.") end
	end
end

--==================================================================
-- Ported sections: instant land, aura range, auto win, kill, bomb, goto, get all, lab
--==================================================================
local function PortedSections()
	local instantLandTeleportCount = 0
	local instantLandLastTransparency = 1
	local instantLandCanCount = false

	local function InstantLandNow()
		if instantLandTeleportCount >= 1 then return end
		local root = Net.GetRoot()
		local crystal = workspace:FindFirstChild("CrystalBlue", true)
		if not root or not crystal then return end
		local params = RaycastParams.new()
		params.FilterType = Enum.RaycastFilterType.Exclude
		params.FilterDescendantsInstances = { player.Character }
		local result = workspace:Raycast(crystal.Position + Vector3.new(0, 40, 0), Vector3.new(0, -500, 0), params)
		local ground = result and (result.Position + Vector3.new(0, 3, 0)) or (crystal.Position + Vector3.new(0, 3, 0))
		root.CFrame = CFrame.new(ground, root.Position + root.CFrame.LookVector)
		instantLandTeleportCount += 1
		instantLandCanCount = false
		UI.InstantLandEnabled = false
		if UI.ToggleRefs.InstantLand then UI.ToggleRefs.InstantLand.Set(false, false) end
	end

	function UI.SetInstantLand(state, silent)
		UI.InstantLandEnabled = state == true
		if UI.InstantLandEnabled then
			instantLandTeleportCount = 0
			instantLandCanCount = false
			instantLandLastTransparency = 1
			if not silent then createNotification("Instant Landing", "Instant Landing enabled.", "Success") end
		elseif not silent then
			createNotification("Instant Landing", "Instant Landing disabled.")
		end
	end

	Ticker.Add("instantland", 0.1, function()
		if not UI.InstantLandEnabled then
			instantLandLastTransparency = 1
			return
		end
		local character = player.Character
		if instantLandTeleportCount >= 1 or not character then
			instantLandLastTransparency = 1
			return
		end
		local head = character:FindFirstChild("Head")
		if not head then
			instantLandLastTransparency = 1
			return
		end
		local transparency = head.Transparency
		if transparency == 1 then instantLandCanCount = true end
		if transparency == 0 and instantLandLastTransparency ~= 0 and instantLandCanCount then InstantLandNow() end
		instantLandLastTransparency = transparency
	end)

	player.CharacterAdded:Connect(function()
		instantLandTeleportCount = 0
		instantLandLastTransparency = 1
		instantLandCanCount = false
	end)

	task.spawn(function()
		local remotes = ReplicatedStorage:WaitForChild("Remotes", 20)
		local busJumping = remotes and remotes:WaitForChild("BusJumping", 20)
		if busJumping then
			busJumping.OnClientEvent:Connect(function()
				if UI.InstantLandEnabled then InstantLandNow() end
			end)
		end
	end)

	local function RemoveSlapAuraRange()
		if Combat.SlapAuraRangePart then
			Combat.SlapAuraRangePart:Destroy()
			Combat.SlapAuraRangePart = nil
		end
	end

	local function CreateSlapAuraRange()
		RemoveSlapAuraRange()
		local _, root = Wait.ForCharacter(10)
		if not root then return end
		local diameter = Combat.SlapAuraRange * 2
		local ball = Instance.new("Part")
		ball.Name = "Part"
		ball.Shape = Enum.PartType.Ball
		ball.Size = Vector3.new(diameter, diameter, diameter)
		ball.Color = Color3.fromRGB(0, 255, 0)
		ball.Transparency = 0.7
		ball.Material = Enum.Material.Neon
		ball.Anchored = false
		ball.CanCollide = false
		ball.CanTouch = false
		ball.CanQuery = false
		ball.CastShadow = false
		ball.Massless = true
		ball.CFrame = root.CFrame
		ball.Parent = workspace
		local weld = Instance.new("WeldConstraint")
		weld.Part0 = root
		weld.Part1 = ball
		weld.Parent = ball
		Combat.SlapAuraRangePart = ball
	end

	function Combat.SetSlapAuraRange(state, silent)
		if state then
			CreateSlapAuraRange()
			if not silent then createNotification("Slap Aura Range", "Range sphere shown.", "Success") end
		else
			RemoveSlapAuraRange()
			if not silent then createNotification("Slap Aura Range", "Range sphere removed.") end
		end
	end

	-- Auto win
	local autoWinTarget = nil
	local autoWinHitCount = 0
	local autoWinPauseUntil = 0
	local autoWinBusy = false
	local AUTO_WIN_INTERVAL = 2.5
	local AUTO_WIN_TARGETS_BEFORE_PAUSE = 5
	local AUTO_WIN_PAUSE_DURATION = 10

	local function AutoWinGetRoot(targetPlayer)
		local character = targetPlayer and targetPlayer.Character
		local humanoid = character and character:FindFirstChildOfClass("Humanoid")
		local root = character and character:FindFirstChild("HumanoidRootPart")
		if not humanoid or humanoid.Health <= 0 or not root then return nil end
		return root
	end

	local function AutoWinIsRagdolled(targetPlayer)
		local character = targetPlayer and targetPlayer.Character
		if not character then return true end
		local humanoid = character:FindFirstChildOfClass("Humanoid")
		if not humanoid or humanoid.Health <= 0 then return true end
		local ragdollValue = character:FindFirstChild("Ragdolled", true)
		if ragdollValue and ragdollValue:IsA("BoolValue") then return ragdollValue.Value end
		return humanoid.PlatformStand
	end

	local function AutoWinGetClosestPlayer(skipRagdolled)
		local root = Net.GetRoot()
		local humanoid = Net.GetHumanoid()
		if not humanoid or humanoid.Health <= 0 or not root then return nil end
		local closest, closestDistance = nil, math.huge
		for _, targetPlayer in ipairs(Players:GetPlayers()) do
			local targetRoot = targetPlayer ~= player and AutoWinGetRoot(targetPlayer)
			if targetRoot and not (skipRagdolled and AutoWinIsRagdolled(targetPlayer)) then
				local distance = (root.Position - targetRoot.Position).Magnitude
				if distance < closestDistance then
					closestDistance = distance
					closest = targetPlayer
				end
			end
		end
		return closest
	end

	local function AutoWinSnap(root, targetRoot)
		if autoWinBusy or Net.TeleportBusy then return end
		autoWinBusy = true
		task.spawn(function()
			Net.Teleport(root, targetRoot.CFrame * CFrame.new(3, 0, 0), nil, { Fast = true, MinGap = 0.15 })
			autoWinBusy = false
		end)
	end

	Ticker.Add("autowin", AUTO_WIN_INTERVAL, function()
		if not Combat.AutoWinEnabled or os.clock() < autoWinPauseUntil then return end
		local root = Net.GetRoot()
		local humanoid = Net.GetHumanoid()
		if not humanoid or humanoid.Health <= 0 or not root then return end
		if Combat.AutoWinMode == "One at a time" then
			if not autoWinTarget or not AutoWinGetRoot(autoWinTarget) then
				autoWinTarget = AutoWinGetClosestPlayer(false)
			end
			local targetRoot = AutoWinGetRoot(autoWinTarget)
			if targetRoot then AutoWinSnap(root, targetRoot) end
		else
			autoWinTarget = AutoWinGetClosestPlayer(true)
			local targetRoot = AutoWinGetRoot(autoWinTarget)
			if targetRoot and not AutoWinIsRagdolled(autoWinTarget) then
				AutoWinSnap(root, targetRoot)
				autoWinHitCount += 1
				if autoWinHitCount >= AUTO_WIN_TARGETS_BEFORE_PAUSE then
					autoWinHitCount = 0
					autoWinPauseUntil = os.clock() + AUTO_WIN_PAUSE_DURATION
					autoWinTarget = nil
				end
			end
		end
	end)

	function Combat.SetAutoWin(state, silent)
		Combat.AutoWinEnabled = state == true
		if not Combat.AutoWinEnabled then
			autoWinTarget = nil
			autoWinHitCount = 0
			autoWinPauseUntil = 0
		end
		if not silent then
			createNotification("Auto Win", Combat.AutoWinEnabled and "Auto Win enabled." or "Auto Win disabled.", Combat.AutoWinEnabled and "Success" or "Info")
		end
	end

	function Combat.SetAutoWinMode(mode)
		Combat.AutoWinMode = mode or "One at a time"
		autoWinTarget = nil
		autoWinHitCount = 0
		autoWinPauseUntil = 0
	end

	-- Kill player
	local killLoopRunning = false
	local killRagdollWaitCount = 0
	local KILL_MAX_RAGDOLL_WAITS = 5
	local KILL_RAGDOLL_COOLDOWN = 15
	local killTargetCharacterConnection = nil
	local killTargetDeathConnection = nil

	local function KillDisconnectTargetConnections()
		if killTargetCharacterConnection then
			killTargetCharacterConnection:Disconnect()
			killTargetCharacterConnection = nil
		end
		if killTargetDeathConnection then
			killTargetDeathConnection:Disconnect()
			killTargetDeathConnection = nil
		end
	end

	local function KillGetTargetRoot()
		local character = Combat.KillTargetPlayer and Combat.KillTargetPlayer.Character
		return character and character:FindFirstChild("HumanoidRootPart")
	end

	local function KillIsTargetRagdolled()
		local character = Combat.KillTargetPlayer and Combat.KillTargetPlayer.Character
		if not character then return false end
		if character:GetAttribute("Ragdolled") == true then return true end
		local ragdolled = character:FindFirstChild("Ragdolled", true)
		if ragdolled and ragdolled:IsA("BoolValue") and ragdolled.Value then return true end
		local humanoid = character:FindFirstChildOfClass("Humanoid")
		if humanoid then
			local state = humanoid:GetState()
			if state == Enum.HumanoidStateType.Ragdoll or state == Enum.HumanoidStateType.Physics then return true end
		end
		return false
	end

	local function KillIsTargetDead()
		local targetPlayer = Combat.KillTargetPlayer
		if not targetPlayer then return true end
		local character = targetPlayer.Character
		if not character then return false end
		local humanoid = character:FindFirstChildOfClass("Humanoid")
		return humanoid ~= nil and humanoid.Health <= 0
	end

	local function KillSetupCharacter(character)
		if not character then return end
		if killTargetDeathConnection then
			killTargetDeathConnection:Disconnect()
			killTargetDeathConnection = nil
		end
		local humanoid = character:WaitForChild("Humanoid", 5)
		if not humanoid then return end
		killTargetDeathConnection = humanoid.Died:Connect(function()
			Combat.KillTeleportEnabled = false
			killRagdollWaitCount = 0
			createNotification("Kill Player", (Combat.KillTargetPlayer and Combat.KillTargetPlayer.Name or "Target") .. " died. Teleport off.")
		end)
	end

	local function KillSetupTarget()
		KillDisconnectTargetConnections()
		local targetPlayer = Combat.KillTargetPlayer
		if not targetPlayer then return end
		if targetPlayer.Character then task.spawn(function() KillSetupCharacter(targetPlayer.Character) end) end
		killTargetCharacterConnection = targetPlayer.CharacterAdded:Connect(function(character)
			task.spawn(function() KillSetupCharacter(character) end)
		end)
	end

	local function KillWaitUntilUnragdolled()
		local deadline = os.clock() + 45
		while Combat.KillTeleportEnabled do
			if os.clock() > deadline then return false end
			if not Combat.KillTargetPlayer or not Combat.KillTargetPlayer.Parent then return false end
			if KillIsTargetDead() then
				Combat.KillTeleportEnabled = false
				killRagdollWaitCount = 0
				return false
			end
			if not KillGetTargetRoot() then
				task.wait(0.1)
			elseif not KillIsTargetRagdolled() then
				return true
			else
				killRagdollWaitCount += 1
				if killRagdollWaitCount >= KILL_MAX_RAGDOLL_WAITS then
					createNotification("Kill Player", "Ragdoll limit. Waiting 15s.")
					Wait.Sleep(KILL_RAGDOLL_COOLDOWN, function() return Combat.KillTeleportEnabled end)
					killRagdollWaitCount = 0
				else
					repeat
						task.wait(0.1)
					until not Combat.KillTeleportEnabled or KillIsTargetDead() or not KillIsTargetRagdolled()
				end
			end
		end
		return false
	end

	local function KillStartLoop()
		if killLoopRunning then return end
		killLoopRunning = true
		task.spawn(function()
			while Combat.KillTeleportEnabled do
				if not Combat.KillTargetPlayer or not Combat.KillTargetPlayer.Parent or KillIsTargetDead() then
					Combat.KillTeleportEnabled = false
					killRagdollWaitCount = 0
					break
				end
				if not KillWaitUntilUnragdolled() then break end
				local root = Net.GetRoot()
				local targetRoot = KillGetTargetRoot()
				if not root or not targetRoot then
					task.wait(0.1)
				else
					local original = root.CFrame
					Net.Teleport(root, targetRoot.CFrame, nil, { Fast = true })
					task.wait(0.45)
					if Combat.KillTeleportEnabled then
						local current = Net.GetRoot()
						if current then Net.Teleport(current, original, nil, { Fast = true }) end
					end
					task.wait(0.45)
				end
			end
			killLoopRunning = false
		end)
	end

	function Combat.SetKillPlayer(state)
		Combat.KillTeleportEnabled = state == true
		if not Combat.KillTeleportEnabled then
			killRagdollWaitCount = 0
			return
		end
		if not Combat.KillTargetPlayer or not Combat.KillTargetPlayer.Parent then
			Combat.KillTeleportEnabled = false
			createNotification("Kill Player", "Select a target first.")
			if UI.ToggleRefs.KillPlayer then UI.ToggleRefs.KillPlayer.Set(false, false) end
			return
		end
		if KillIsTargetDead() then
			Combat.KillTeleportEnabled = false
			createNotification("Kill Player", "Target is dead.")
			if UI.ToggleRefs.KillPlayer then UI.ToggleRefs.KillPlayer.Set(false, false) end
			return
		end
		killRagdollWaitCount = 0
		KillStartLoop()
	end

	function Combat.SetKillTarget(selectedName)
		KillDisconnectTargetConnections()
		Combat.KillTargetPlayer = selectedName and Players:FindFirstChild(selectedName) or nil
		killRagdollWaitCount = 0
		if Combat.KillTargetPlayer then
			KillSetupTarget()
			createNotification("Target", "Selected: " .. Combat.KillTargetPlayer.Name)
		else
			createNotification("Target", "Target cleared.")
		end
	end

	function Combat.GetKillTargetNames()
		local names = {}
		for _, targetPlayer in ipairs(Players:GetPlayers()) do
			if targetPlayer ~= player then table.insert(names, targetPlayer.Name) end
		end
		table.sort(names)
		if #names == 0 then table.insert(names, "(none)") end
		return names
	end

	function Combat.RefreshKillTargetList()
		if not Combat.KillTargetDropdown then return end
		pcall(function() Combat.KillTargetDropdown:Refresh(Combat.GetKillTargetNames()) end)
		if Combat.KillTargetPlayer and not Combat.KillTargetPlayer.Parent then
			KillDisconnectTargetConnections()
			Combat.KillTargetPlayer = nil
			Combat.KillTeleportEnabled = false
			killRagdollWaitCount = 0
		end
	end

	Players.PlayerAdded:Connect(function() task.wait(0.2) Combat.RefreshKillTargetList() end)
	Players.PlayerRemoving:Connect(function() task.wait(0.2) Combat.RefreshKillTargetList() end)

	-- Auto bomb bus
	Ticker.Add("autobomb", 0.1, function()
		if not Items.AutoBombBusEnabled then return end
		local character = player.Character
		local head = character and character:FindFirstChild("Head")
		if not head or head.Transparency ~= 1 then return end
		Wait.Sleep(10.3, function() return Items.AutoBombBusEnabled end)
		local current = player.Character
		local backpack = player:FindFirstChild("Backpack")
		local bomb = (current and current:FindFirstChild("Bomb")) or (backpack and backpack:FindFirstChild("Bomb"))
		if bomb and current then
			bomb.Parent = current
			pcall(function() bomb:Activate() end)
		end
	end)

	function Items.SetAutoBombBus(state, silent)
		Items.AutoBombBusEnabled = state == true
		if not silent then
			createNotification("Auto Bomb Bus", Items.AutoBombBusEnabled and "Auto Bomb Bus enabled." or "Auto Bomb Bus disabled.", Items.AutoBombBusEnabled and "Success" or "Info")
		end
	end

	-- Auto goto crate
	local autoGotoCrateRunning = false

	local function AutoGotoCratePosition(crate)
		if crate.PrimaryPart then return crate.PrimaryPart.Position end
		local ok, pivot = pcall(function() return crate:GetPivot() end)
		return ok and pivot.Position or nil
	end

	local function AutoGotoCrateIsBroken(crate)
		if not crate or not crate.Parent or crate.Name ~= "Crate" then return true end
		local health = crate:GetAttribute("Health")
		if typeof(health) == "number" and health <= 0 then return true end
		for _, descendant in ipairs(crate:GetDescendants()) do
			if descendant:IsA("BasePart") then return false end
		end
		return true
	end

	local function AutoGotoCrateClosest(cratesFolder)
		local root = Net.GetRoot()
		if not root then return nil end
		local closest, closestDistance = nil, math.huge
		for _, crate in ipairs(cratesFolder:GetChildren()) do
			if crate.Name == "Crate" then
				local position = AutoGotoCratePosition(crate)
				if position then
					local distance = (root.Position - position).Magnitude
					if distance < closestDistance then
						closestDistance = distance
						closest = crate
					end
				end
			end
		end
		return closest
	end

	function Items.SetAutoGotoCrate(state, silent)
		Items.AutoGotoCrateEnabled = state == true
		if not Items.AutoGotoCrateEnabled then
			Ticker.Remove("autogoto")
			if not silent then createNotification("Auto goto crate", "Auto goto crate disabled.") end
			return
		end
		local shipments = workspace:FindFirstChild("Shipments")
		local cratesFolder = shipments and shipments:FindFirstChild("Crates")
		if not cratesFolder then
			Items.AutoGotoCrateEnabled = false
			createNotification("Auto goto crate", "Shipments.Crates not found.")
			if UI.ToggleRefs.AutoGotoCrate then UI.ToggleRefs.AutoGotoCrate.Set(false, false) end
			return
		end
		if not autoGotoCrateRunning then
			autoGotoCrateRunning = true
			local targetCrate = nil
			Ticker.Add("autogoto", 0.2, function()
				if not Items.AutoGotoCrateEnabled or not cratesFolder.Parent then
					autoGotoCrateRunning = false
					return
				end
				if Net.TeleportBusy then return end
				local root = Net.GetRoot()
				if not root then return end
				if not targetCrate or AutoGotoCrateIsBroken(targetCrate) then
					targetCrate = AutoGotoCrateClosest(cratesFolder)
					local position = targetCrate and AutoGotoCratePosition(targetCrate)
					if position then
						Net.Teleport(root, CFrame.new(position + Vector3.new(0, 10, 0)), nil, { Fast = true, MinGap = 0.5 })
					end
				else
					local position = AutoGotoCratePosition(targetCrate)
					if position and (root.Position - position).Magnitude > 8 then
						Net.Teleport(root, CFrame.new(position + Vector3.new(0, 10, 0)), nil, { Fast = true, MinGap = 0.5 })
					end
				end
			end)
		end
		if not silent then createNotification("Auto goto crate", "Auto goto crate enabled.", "Success") end
	end

	-- Get all items
	local getAllItemsRunning = false
	local getAllItemsNoclipConnection = nil

	local function SetGetAllItemsNoclip(enabled)
		if getAllItemsNoclipConnection then
			getAllItemsNoclipConnection:Disconnect()
			getAllItemsNoclipConnection = nil
		end
		local character = player.Character
		if character then
			for _, object in ipairs(character:GetDescendants()) do
				if object:IsA("BasePart") then object.CanCollide = not enabled end
			end
		end
		if not enabled then return end
		getAllItemsNoclipConnection = RunService.Stepped:Connect(function()
			local current = Items.GetAllItemsEnabled and player.Character
			if not current then return end
			for _, object in ipairs(current:GetDescendants()) do
				if object:IsA("BasePart") and object.CanCollide then object.CanCollide = false end
			end
		end)
	end

	local function FindClosestGetAllTool()
		local root = Net.GetRoot()
		local itemsRoot = workspace:FindFirstChild("Items")
		if not root or not itemsRoot then return nil end
		local closest, closestDistance = nil, math.huge
		for _, tool in ipairs(itemsRoot:GetChildren()) do
			if tool:IsA("Tool") then
				local handle = tool:FindFirstChild("Handle")
				if handle and handle:IsA("BasePart") then
					local distance = (handle.Position - root.Position).Magnitude
					if distance < closestDistance then
						closestDistance = distance
						closest = tool
					end
				end
			end
		end
		return closest
	end

	local function TweenToGetAllTool(tool)
		local root = Net.GetRoot()
		local handle = tool and tool:FindFirstChild("Handle")
		if not root or not handle then return false end
		local tween = TweenService:Create(root, TweenInfo.new(0.1, Enum.EasingStyle.Linear), {
			CFrame = CFrame.new(handle.Position + Vector3.new(2, 0, 0), handle.Position),
		})
		tween:Play()
		local finished = false
		local connection = tween.Completed:Connect(function() finished = true end)
		local deadline = os.clock() + 1
		while not finished and os.clock() < deadline do
			if not Items.GetAllItemsEnabled or not tool.Parent then
				tween:Cancel()
				connection:Disconnect()
				return false
			end
			task.wait()
		end
		connection:Disconnect()
		return finished
	end

	local function GetAllPickup(tool)
		local handle = tool and tool:FindFirstChild("Handle")
		local id = handle and handle:GetAttribute("ItemId")
		if not id then return false end
		local remotes = ReplicatedStorage:FindFirstChild("Remotes")
		local itemRemote = remotes and remotes:FindFirstChild("Item")
		if itemRemote then itemRemote:FireServer(id) end
		local itemGui = handle:FindFirstChild("ItemGui")
		if itemGui then itemGui.Enabled = false end
		return true
	end

	function Items.SetGetAllItems(state, silent)
		Items.GetAllItemsEnabled = state == true
		if Items.GetAllItemsEnabled then
			SetGetAllItemsNoclip(true)
			if not getAllItemsRunning then
				getAllItemsRunning = true
				task.spawn(function()
					while Items.GetAllItemsEnabled do
						local countdown = Main.FindSlapRoyaleTimer()
						if countdown and countdown >= 1 and countdown <= 3 then
							local tool = FindClosestGetAllTool()
							if tool and TweenToGetAllTool(tool) then
								task.wait(0.2)
								if Items.GetAllItemsEnabled and tool.Parent then
									GetAllPickup(tool)
									task.wait(2)
								end
							else
								task.wait(0.1)
							end
						else
							task.wait(0.1)
						end
					end
					getAllItemsRunning = false
				end)
			end
			if not silent then createNotification("Get all items", "Get all items enabled.", "Success") end
		else
			SetGetAllItemsNoclip(false)
			if not silent then createNotification("Get all items", "Get all items disabled.") end
		end
	end

	player.CharacterAdded:Connect(function()
		task.wait(0.2)
		if Items.GetAllItemsEnabled then SetGetAllItemsNoclip(true) end
	end)

	-- Lobby hider
	function Teleport.ToLobbyHider()
		local character, root = Wait.ForCharacter(5)
		local lobby = workspace:FindFirstChild("Lobby")
		local ceiling = lobby and lobby:FindFirstChild("Ceiling")
		if not root or not ceiling then
			createNotification("Lobby Hider", "Could not find the lobby ceiling.", "Warning")
			return
		end
		local params = RaycastParams.new()
		params.FilterType = Enum.RaycastFilterType.Exclude
		params.FilterDescendantsInstances = { character }
		local result = workspace:Raycast(ceiling.Position + Vector3.new(0, 50, 0), Vector3.new(0, -600, 0), params)
		local top = result and (result.Position + Vector3.new(0, 4, 0)) or (ceiling.Position + Vector3.new(0, 50, 0))
		Net.Teleport(root, CFrame.new(top, root.Position + root.CFrame.LookVector))
		createNotification("Lobby Hider", "Hid above the lobby.", "Success")
	end

	-- Lab code
	local LabAssetCodes = {
		["9648755440"] = "8", ["9648765536"] = "2", ["9648723237"] = "3", ["9648718450"] = "6",
		["9648769161"] = "4", ["9648730082"] = "6", ["9648734698"] = "2", ["9648712563"] = "2",
		["9648742013"] = "7", ["9648745618"] = "3", ["9648715920"] = "6", ["9648752438"] = "2",
		["9648749145"] = "8", ["9648759883"] = "9", ["9648738553"] = "8",
	}

	local function LabGetCode()
		local map = workspace:FindFirstChild("Map")
		local codeBrick = map and map:FindFirstChild("CodeBrick")
		local surfaceGui = codeBrick and codeBrick:FindFirstChild("SurfaceGui")
		if not surfaceGui then return nil, "CodeBrick/SurfaceGui not found." end
		local templates = {}
		for _, object in ipairs(surfaceGui:GetChildren()) do
			if object.Name == "IMGTemplate" then table.insert(templates, object) end
		end
		if #templates ~= 4 then return nil, "Found " .. #templates .. " images instead of 4." end
		table.sort(templates, function(a, b)
			if math.abs(a.AbsolutePosition.X - b.AbsolutePosition.X) > 1 then
				return a.AbsolutePosition.X < b.AbsolutePosition.X
			end
			return a.AbsolutePosition.Y < b.AbsolutePosition.Y
		end)
		local result = {}
		for index, imageObject in ipairs(templates) do
			local image = tostring(imageObject.Image)
			local assetId = image:match("[?&]id=(%d+)") or image:match("rbxassetid://(%d+)") or image:match("(%d+)$")
			local digit = assetId and LabAssetCodes[assetId]
			if not digit then return nil, "Unknown image at " .. index .. ": " .. image end
			result[index] = digit
		end
		return table.concat(result), nil
	end

	local function LabGetKeypadButtons()
		local map = workspace:FindFirstChild("Map")
		local originOffice = map and map:FindFirstChild("OriginOffice")
		local codeDoor = originOffice and originOffice:FindFirstChild("CodeDoor")
		local door = codeDoor and codeDoor:FindFirstChild("Door")
		local keypad = door and door:FindFirstChild("Keypad")
		local buttonsFolder = keypad and keypad:FindFirstChild("Buttons")
		if not buttonsFolder then return nil, "Keypad Buttons not found." end
		return buttonsFolder, nil, door
	end

	local function LabFireClick(detector)
		if not detector or type(fireclickdetector) ~= "function" then return false end
		return (pcall(fireclickdetector, detector))
	end

	local function LabResetKeypad(buttonsFolder)
		local resetButton = buttonsFolder:FindFirstChild("Reset")
		return LabFireClick(resetButton and resetButton:FindFirstChildOfClass("ClickDetector"))
	end

	local function LabEnterCode(buttonsFolder, code)
		for index = 1, #code do
			local digit = code:sub(index, index)
			local button = buttonsFolder:FindFirstChild(digit)
			if not LabFireClick(button and button:FindFirstChildOfClass("ClickDetector")) then
				return false, "ClickDetector missing from button " .. digit .. "."
			end
			task.wait(0.15)
		end
		local enterButton = buttonsFolder:FindFirstChild("Enter")
		if not LabFireClick(enterButton and enterButton:FindFirstChildOfClass("ClickDetector")) then
			return false, "ClickDetector missing from Enter."
		end
		return true, nil
	end

	function Main.OpenLabAndTeleport()
		local code, codeError = LabGetCode()
		if not code then
			createNotification("Open Lab + Teleport", codeError or "Could not read the code.", "Warning")
			return
		end
		local buttonsFolder, keypadError, door = LabGetKeypadButtons()
		if not buttonsFolder then
			createNotification("Open Lab + Teleport", keypadError or "Keypad not found.", "Warning")
			return
		end
		local doorPart = door:IsA("BasePart") and door or door:FindFirstChildWhichIsA("BasePart", true)
		local character, root = Wait.ForCharacter(6)
		if not doorPart or not character or not root then
			createNotification("Open Lab + Teleport", "No door part or character root.", "Warning")
			return
		end
		Net.Teleport(root, CFrame.new(doorPart.Position + (-doorPart.CFrame.RightVector * 20)) * (root.CFrame - root.CFrame.Position))
		if not LabResetKeypad(buttonsFolder) then
			createNotification("Open Lab + Teleport", "Reset button missing.", "Warning")
			return
		end
		task.wait(0.2)
		local entered, enterError = LabEnterCode(buttonsFolder, code)
		if not entered then
			createNotification("Open Lab + Teleport", enterError or "Could not enter the code.", "Warning")
			return
		end
		createNotification("Code Entered [ " .. code .. " ]", "Reset, teleported, entered.", "Success")
	end

	function Main.OpenBunker()
		local code, codeError = LabGetCode()
		if not code then
			createNotification("Open Bunker", codeError or "Could not read the code.", "Warning")
			return
		end
		local buttonsFolder, keypadError = LabGetKeypadButtons()
		if not buttonsFolder then
			createNotification("Open Bunker", keypadError or "Keypad not found.", "Warning")
			return
		end
		if not LabResetKeypad(buttonsFolder) then
			createNotification("Open Bunker", "Reset button missing.", "Warning")
			return
		end
		task.wait(0.2)
		local entered, enterError = LabEnterCode(buttonsFolder, code)
		if not entered then
			createNotification("Open Bunker", enterError or "Could not enter the code.", "Warning")
			return
		end
		createNotification("Bunker Code Entered [ " .. code .. " ]", "Keypad reset and code entered.", "Success")
	end

	function Main.ShowLabCode()
		local code, codeError = LabGetCode()
		if not code then
			createNotification("Show Lab Code", codeError or "Could not read the code.", "Warning")
			return
		end
		createNotification("Lab Code: " .. code, "Disappears in 10s.", "Info", nil, 10, true)
	end

	function UI.SetMaxZoomOut(value)
		pcall(function() player.CameraMaxZoomDistance = tonumber(value) or 128 end)
	end

	function UI.SetSpeedBoost(state, silent)
		UI.SpeedBoostEnabled = state == true
		SpeedBoostAmount = UI.SpeedBoostEnabled and 12 or 0
		if not silent then
			createNotification("Speed Boost", UI.SpeedBoostEnabled and "Speed Boost enabled." or "Speed Boost disabled.", UI.SpeedBoostEnabled and "Success" or "Info")
		end
	end
end

PortedSections()

--==================================================================
-- Recommended settings
--==================================================================
function UI.GetRecommendedFeatureState(key)
	local map = {
		ExpandHitbox = Combat.HitboxExpanded, VisualizeHitboxes = Combat.HitboxVisible,
		SlapAura = Combat.SlapAuraEnabled, AutoCollect = Items.AutoCollectEnabled,
		AutoPermanentItems = autoPermanentEnabled, AutoPickup = Items.AutoPickupEnabled,
		AutoHeal = autoHealEnabled, EarlyAutoCollect = Items.EarlyAutoCollectEnabled,
		EarlyBusJump = UI.AutoEarlyBusJumpEnabled, InfiniteJump = UI.InfiniteJumpEnabled,
		AntiRagdoll = Combat.AntiSlapEnabled, AutoSort = autoSortEnabled, PlayerESP = ESP.Enabled,
		ItemESP = ItemESP.Enabled, AutoRejoin = UI.AutoRejoinEnabled, AutoSlap = Combat.AutoGloveTapEnabled,
		FastCollectCrates = Items.FastCollectCratesEnabled, CrateAura = Items.CrateAuraEnabled,
		AntiStaff = Anti.StaffEnabled, HideUnderMap = Anti.HideUnderMapEnabled,
		DisableNotifications = NotificationsDisabled, InstantLand = UI.InstantLandEnabled,
		SlapAuraRange = Combat.SlapAuraRangePart ~= nil, AutoWin = Combat.AutoWinEnabled,
		KillPlayer = Combat.KillTeleportEnabled, AutoBombBus = Items.AutoBombBusEnabled,
		AutoGotoCrate = Items.AutoGotoCrateEnabled, GetAllItems = Items.GetAllItemsEnabled,
		AntiAcid = Anti.AntiAcidEnabled, AntiLava = Anti.AntiLavaEnabled, AntiAcidLava = Anti.AcidLavaEnabled,
		AntiCubeOfDeath = Anti.AntiCubeOfDeathEnabled, RemoveZoneEffect = Anti.RemoveZoneEffectEnabled,
		DeleteAllSeats = Anti.DeleteAllSeatsEnabled, SpeedBoost = UI.SpeedBoostEnabled,
		ZoneCenterPush = Anti.ZoneCenterPushEnabled, HideUsername = UI.HideUsernameEnabled,
		WalkSpeed = Speed.Enabled, AntiKick = AntiKick.Enabled, AntiLag = AntiLag.Enabled,
		AntiKickRejoin = AntiKick.AutoRejoinOnKick,
	}
	local value = map[key]
	if value ~= nil then return value == true end
	local toggle = UI.ToggleRefs[key]
	if toggle and toggle.Get then return toggle.Get() == true end
	return nil
end

function UI.SetToggleByKey(key, value, fireCallback, options)
	options = options or {}
	local desired = value == true
	local attempts = 0
	local maxAttempts = options.MaxAttempts or 10
	local retryDelay = options.RetryDelay or 0.2
	local checkFeatureState = options.CheckFeatureState ~= false
	local function apply()
		attempts += 1
		local toggle = UI.ToggleRefs[key]
		if toggle and toggle.Set then
			toggle.Set(desired, fireCallback ~= false)
			if toggle.Sync then toggle.Sync() end
			if attempts < maxAttempts then
				task.delay(retryDelay, function()
					local latest = UI.ToggleRefs[key]
					if latest and checkFeatureState then
						local state = UI.GetRecommendedFeatureState(key)
						if (state ~= nil and state ~= desired) or (latest.Get and latest.Get() ~= desired) then
							apply()
							return
						end
					end
					if latest and latest.Sync then latest.Sync() end
				end)
			end
			return
		end
		if attempts < maxAttempts then task.delay(0.15, apply) end
	end
	apply()
end

function UI.SetRecommendedSettings(state, silent)
	local enabled = state == true
	local function setToggle(key, value, fireCallback, options)
		options = options or {}
		UI.SetToggleByKey(key, value, fireCallback, options)
	end
	setToggle("SlapAura", enabled)
	setToggle("AutoHeal", enabled)
	setToggle("AntiRagdoll", enabled)
	setToggle("AutoSort", enabled)
	setToggle("PlayerESP", enabled)
	setToggle("ItemESP", enabled)
	setToggle("AutoRejoin", enabled)
	setToggle("AntiKick", true, false, { CheckFeatureState = false })
	setToggle("AntiKickRejoin", true, false, { CheckFeatureState = false })
	if enabled then
		setToggle("EarlyBusJump", true, false, { CheckFeatureState = false })
		UI.SetAutoEarlyBusJump(true, true)
		UI.OpenTeleportMenu()
	else
		setToggle("EarlyBusJump", false, false, { CheckFeatureState = false })
		UI.SetAutoEarlyBusJump(false, true)
		UI.CloseTeleportSideMenu(false)
	end
	task.delay(0.3, syncAllToggleVisuals)
end

--==================================================================
-- Auto rejoin
--==================================================================
UI.AutoRejoinEnabled = false
UI.AutoRejoinConnections = {}
UI.AutoRejoinBusy = false
UI.AutoRejoinPlaceId = 9426795465

function UI.DisconnectAutoRejoin()
	for _, connection in ipairs(UI.AutoRejoinConnections) do
		if connection then pcall(function() connection:Disconnect() end) end
	end
	table.clear(UI.AutoRejoinConnections)
end

function UI.FetchServers(placeId, cursor)
	local url = "https://games.roblox.com/v1/games/" .. tostring(placeId) .. "/servers/Public?sortOrder=Desc&limit=100"
	if type(cursor) == "string" and cursor ~= "" then
		local encoded = cursor
		pcall(function() encoded = HttpService:UrlEncode(cursor) end)
		url = url .. "&cursor=" .. tostring(encoded)
	end
	local body = nil
	local ok, result = pcall(function() return game:HttpGet(url) end)
	if ok and type(result) == "string" and result ~= "" then
		body = result
	else
		local requestFunction = nil
		if type(syn) == "table" and type(syn.request) == "function" then
			requestFunction = syn.request
		elseif type(http) == "table" and type(http.request) == "function" then
			requestFunction = http.request
		elseif type(http_request) == "function" then
			requestFunction = http_request
		end
		if type(requestFunction) == "function" then
			local reqOk, response = pcall(function() return requestFunction({ Url = url, Method = "GET" }) end)
			if reqOk and type(response) == "table" then body = response.Body or response.body end
		end
	end
	if type(body) ~= "string" or body == "" then return nil end
	local decodeOk, decoded = pcall(function() return HttpService:JSONDecode(body) end)
	if decodeOk and type(decoded) == "table" then return decoded end
	return nil
end

function UI.GetFullestServer(placeId)
	local cursor = nil
	for _ = 1, 4 do
		local decoded = UI.FetchServers(placeId, cursor)
		if type(decoded) ~= "table" then break end
		local bestId, bestPlaying, bestMax = nil, -1, 0
		for _, server in ipairs(decoded.data or {}) do
			local id = tostring(server.id or "")
			local playing = tonumber(server.playing) or 0
			local maxPlayers = tonumber(server.maxPlayers) or 0
			if id ~= "" and id ~= game.JobId and playing < 30
				and (maxPlayers <= 0 or playing < maxPlayers) and playing > bestPlaying then
				bestId = id
				bestPlaying = playing
				bestMax = maxPlayers
			end
		end
		if bestId then return bestId, bestPlaying, bestMax end
		cursor = decoded.nextPageCursor
		if type(cursor) ~= "string" or cursor == "" then break end
	end
	return nil
end

function UI.TeleportAutoRejoin(reason)
	if UI.AutoRejoinBusy then return end
	UI.AutoRejoinBusy = true
	createNotification("Auto Rejoin", "Finding a server after " .. tostring(reason) .. ".", "Info")
	task.spawn(function()
		local ok, err = pcall(function()
			local placeId = tonumber(UI.AutoRejoinPlaceId) or game.PlaceId
			local serverId, playing, maxPlayers = UI.GetFullestServer(placeId)
			local joined = false
			if serverId then
				createNotification("Auto Rejoin", "Joining " .. tostring(playing) .. "/" .. tostring(maxPlayers) .. ".", "Info")
				joined = pcall(function() Services.TeleportService:TeleportToPlaceInstance(placeId, serverId, player) end)
			end
			if not joined then
				createNotification("Auto Rejoin", "Joining place " .. tostring(placeId) .. ".", "Info")
				pcall(function() Services.TeleportService:Teleport(placeId, player) end)
			end
			task.wait(3)
		end)
		UI.AutoRejoinBusy = false
		if not ok then warn("[SVCLUTCHER] auto rejoin: " .. tostring(err)) end
	end)
end

function UI.HookAutoRejoinCharacter(character)
	local humanoid = character and character:FindFirstChildOfClass("Humanoid")
	if not humanoid then return end
	table.insert(UI.AutoRejoinConnections, humanoid.Died:Connect(function()
		if UI.AutoRejoinEnabled then UI.TeleportAutoRejoin("death") end
	end))
end

function UI.SetAutoRejoin(state, silent)
	UI.AutoRejoinEnabled = state == true
	UI.DisconnectAutoRejoin()
	if UI.AutoRejoinEnabled then
		UI.AutoRejoinBusy = false
		UI.HookAutoRejoinCharacter(player.Character)
		table.insert(UI.AutoRejoinConnections, player.CharacterAdded:Connect(function(character)
			task.wait(0.3)
			if UI.AutoRejoinEnabled then UI.HookAutoRejoinCharacter(character) end
		end))
		pcall(function()
			table.insert(UI.AutoRejoinConnections, Services.GuiService.ErrorMessageChanged:Connect(function()
				if UI.AutoRejoinEnabled then UI.TeleportAutoRejoin("disconnect") end
			end))
		end)
		if not silent then createNotification("Auto Rejoin", "Auto rejoin enabled.", "Success") end
	else
		UI.AutoRejoinBusy = false
		if not silent then createNotification("Auto Rejoin", "Auto rejoin disabled.") end
	end
end

function UI.DoInfiniteJump()
	local humanoid = Net.GetHumanoid()
	if not humanoid or humanoid.Health <= 0 then return end
	pcall(function()
		humanoid.Jump = true
		humanoid:ChangeState(Enum.HumanoidStateType.Jumping)
	end)
end

function UI.SetInfiniteJump(state, silent)
	UI.InfiniteJumpEnabled = state == true
	if UI.InfiniteJumpEnabled then
		if not UI.InfiniteJumpConnection then
			UI.InfiniteJumpConnection = UserInputService.JumpRequest:Connect(function()
				if UI.InfiniteJumpEnabled then UI.DoInfiniteJump() end
			end)
		end
		if not silent then createNotification("Infinite rabbit", "Infinite Jump enabled.", "Success") end
	else
		if UI.InfiniteJumpConnection then
			UI.InfiniteJumpConnection:Disconnect()
			UI.InfiniteJumpConnection = nil
		end
		if not silent then createNotification("Infinite rabbit", "Infinite Jump disabled.") end
	end
end

--==================================================================
-- Teleport side menu
--==================================================================
;(function()
	local ItemTeleportNames = {
		"True Power", "Potion of Strength", "Bull's Essence", "Boba", "Speed Potion", "Frog Potion",
		"Sphere of Fury", "Tomahawk", "Gravitation Shard", "Healing Potion", "First Aid Kit", "Cube of Ice",
		"Bomb", "Bombs", "Bandage", "Apple", "Forcefield Crystal", "Lightning Potion", "Meteor Crate",
	}
	local GenericNames = {
		[""] = true, part = true, meshpart = true, union = true, handle = true, root = true,
		primarypart = true, humanoidrootpart = true, hitbox = true, touch = true, prompt = true,
		pickup = true, collectible = true, item = true, items = true, drops = true, loot = true,
	}

	local function addName(list, seen, name)
		name = tostring(name or "")
		if name == "" then return end
		local key = normalizeName(name)
		if seen[key] then return end
		seen[key] = true
		table.insert(list, name)
	end

	local function canonicalName(candidate)
		for _, itemName in ipairs(ItemTeleportNames) do
			if strictItemNameMatches(candidate, itemName) then return itemName end
		end
		return nil
	end

	local function goodDynamicName(name)
		local normalized = normalizeName(name)
		return not GenericNames[normalized] and normalized ~= ""
	end

	local function dynamicName(object)
		local current = object
		while current and current ~= workspace do
			local canonical = canonicalName(current.Name)
			if canonical then return canonical end
			current = current.Parent
		end
		local root = Items.GetSearchRoot()
		if root then
			current = object
			local top = nil
			while current and current ~= workspace and current ~= root do
				top = current
				current = current.Parent
			end
			if current == root and top and goodDynamicName(top.Name) then return top.Name end
		end
		current = object
		while current and current ~= workspace do
			if goodDynamicName(current.Name) then return current.Name end
			current = current.Parent
		end
		return nil
	end

	local function buildItemRows()
		local ordered, seen, extra, extraSeen, live = {}, {}, {}, {}, {}
		for _, itemName in ipairs(ItemTeleportNames) do addName(ordered, seen, itemName) end
		for _, itemName in ipairs(itemNames) do addName(ordered, seen, itemName) end
		for _, object in ipairs(Items.GetSearchChildren()) do
			local name = dynamicName(object)
			if name then
				local key = normalizeName(name)
				local matchObject = getStrictItemMatchObject(object, name) or object
				if getLiveItemPart(matchObject) or getLiveItemPart(object) then
					live[key] = true
					if not seen[key] and not extraSeen[key] then
						extraSeen[key] = true
						table.insert(extra, name)
					end
				end
			end
		end
		Items.RefreshCrates()
		if #Items.Crates > 0 then live[normalizeName("Meteor Crate")] = true end
		table.sort(extra, function(a, b) return string.lower(tostring(a)) < string.lower(tostring(b)) end)
		for _, name in ipairs(extra) do addName(ordered, seen, name) end
		return ordered, live
	end

	local function playerLabel(targetPlayer)
		if targetPlayer.DisplayName ~= targetPlayer.Name then
			return targetPlayer.DisplayName .. " (@" .. targetPlayer.Name .. ")"
		end
		return targetPlayer.Name
	end

	local Menu = { Gui = nil, Rows = nil, TabButtons = {}, ActiveTab = Preferences.TeleportMenuTab or "Items", Status = nil }
	local renderRows

	local function getRows(tabName)
		local rows = {}
		if tabName == "Items" then
			local order, live = buildItemRows()
			for _, name in ipairs(order) do
				if live[normalizeName(name)] then
					table.insert(rows, {
						Title = name,
						Callback = function()
							if name == "Meteor Crate" then
								Items.TeleportToCrate()
							else
								Items.TeleportTo(name)
							end
						end,
					})
				end
			end
		elseif tabName == "Players" then
			table.insert(rows, { Title = "G○T○ N€@R€$+ ENTITY", Callback = Combat.TeleportToNearestPlayer })
			table.insert(rows, { Title = "Teleport To L0WEST// ♡♡♡♡", Callback = Combat.TeleportToLowestHealthPlayer })
			for _, targetPlayer in ipairs(Players:GetPlayers()) do
				if targetPlayer ~= player then
					table.insert(rows, { Title = playerLabel(targetPlayer), Callback = function() Combat.TeleportToPlayer(targetPlayer) end })
				end
			end
		elseif tabName == "Locations" then
			for _, location in ipairs(Teleport.Locations) do
				table.insert(rows, { Title = location.Name, Callback = function() Teleport.ToLocation(location.Name, location.Position) end })
			end
		end
		return rows
	end

	local function corner(parent, radius)
		local c = Instance.new("UICorner")
		c.CornerRadius = UDim.new(0, radius or 8)
		c.Parent = parent
		return c
	end

	local function stroke(parent, color, transparency)
		local s = Instance.new("UIStroke")
		s.Color = color
		s.Thickness = 1
		s.Transparency = transparency or 0.25
		s.Parent = parent
		return s
	end

	local BG = Color3.fromRGB(3, 9, 5)
	local PANEL = Color3.fromRGB(7, 18, 11)
	local ROW = Color3.fromRGB(10, 24, 15)
	local ROW_HOVER = Color3.fromRGB(0, 44, 20)
	local ACCENT = Color3.fromRGB(0, 255, 65)
	local ACCENT_TEXT = Color3.fromRGB(0, 12, 4)
	local DIM = Color3.fromRGB(0, 150, 45)
	local TEXT = Color3.fromRGB(190, 255, 205)
	local FONT = Enum.Font.Code
	local TAB_LABELS = { Items = "《ITEMS》", Players = "《PLAYERS》", Locations = "《LOCATIONS》" }

	local function updateTabs()
		for tabName, button in pairs(Menu.TabButtons) do
			local active = tabName == Menu.ActiveTab
			button.Text = TAB_LABELS[tabName] or ("《" .. string.upper(tostring(tabName)) .. "》")
			button.BackgroundColor3 = active and ACCENT or PANEL
			button.TextColor3 = active and ACCENT_TEXT or DIM
			local s = button:FindFirstChildOfClass("UIStroke")
			if s then
				s.Color = active and ACCENT or DIM
				s.Transparency = active and 0.05 or 0.6
			end
		end
	end

	function renderRows()
		if not Menu.Rows then return end
		updateTabs()
		local rows = getRows(Menu.ActiveTab)
		local parts = { Menu.ActiveTab }
		for _, row in ipairs(rows) do table.insert(parts, tostring(row.Title)) end
		local signature = table.concat(parts, "|")
		if Menu.Status then
			Menu.Status.Text = string.format("> %s // %02d TARGETS // LINK OK", string.upper(Menu.ActiveTab), #rows)
		end
		if Menu.LastSignature == signature then return end
		Menu.LastSignature = signature
		for _, child in ipairs(Menu.Rows:GetChildren()) do
			if child:IsA("TextButton") then child:Destroy() end
		end
		local height = isTouchDevice and 44 or 36
		for index, row in ipairs(rows) do
			local button = Instance.new("TextButton")
			button.LayoutOrder = index
			button.Size = UDim2.new(1, 0, 0, height)
			button.BackgroundColor3 = ROW
			button.BackgroundTransparency = 0.15
			button.BorderSizePixel = 0
			button.AutoButtonColor = false
			button.Font = FONT
			button.Text = string.format("> [%02d] %s", index, string.upper(tostring(row.Title or "TELEPORT")))
			button.TextColor3 = TEXT
			button.TextSize = isTouchDevice and 13 or 12
			button.TextXAlignment = Enum.TextXAlignment.Left
			button.TextTruncate = Enum.TextTruncate.AtEnd
			button.Parent = Menu.Rows
			corner(button, 4)
			stroke(button, DIM, 0.7)
			local padding = Instance.new("UIPadding")
			padding.PaddingLeft = UDim.new(0, 10)
			padding.PaddingRight = UDim.new(0, 8)
			padding.Parent = button
			button.MouseEnter:Connect(function()
				button.BackgroundColor3 = ROW_HOVER
				button.BackgroundTransparency = 0
				button.TextColor3 = ACCENT
			end)
			button.MouseLeave:Connect(function()
				button.BackgroundColor3 = ROW
				button.BackgroundTransparency = 0.15
				button.TextColor3 = TEXT
			end)
			button.Activated:Connect(function()
				button.BackgroundColor3 = ACCENT
				button.TextColor3 = ACCENT_TEXT
				task.delay(0.12, function()
					if button.Parent then
						button.BackgroundColor3 = ROW_HOVER
						button.TextColor3 = ACCENT
					end
				end)
				safeTask(row.Callback)
			end)
		end
	end

	local function closeMenu(skipSave)
		if not skipSave then
			Preferences.TeleportMenuOpen = false
			queueSavePreferences()
		end
		if Menu.Gui then Menu.Gui:Destroy() end
		Menu.Gui = nil
		Menu.Rows = nil
		Menu.Status = nil
		Menu.TabButtons = {}
		Menu.LastSignature = nil
	end

	local function openMenu()
		local playerGui = player:FindFirstChildOfClass("PlayerGui")
		if not playerGui then return end
		if Menu.Gui and Menu.Gui.Parent then
			Menu.Gui.Enabled = true
			Preferences.TeleportMenuOpen = true
			queueSavePreferences()
			renderRows()
			return
		end
		closeMenu(true)
		local viewport = getViewportSize()
		local width = isTouchDevice and 290 or 322
		local height = math.clamp(viewport.Y - (isTouchDevice and 112 or 148), 320, isTouchDevice and 430 or 460)

		local screenGui = Instance.new("ScreenGui")
		screenGui.ResetOnSpawn = false
		screenGui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
		screenGui.Parent = playerGui

		local window = Instance.new("Frame")
		window.AnchorPoint = Vector2.new(1, 0.5)
		window.Position = UDim2.new(1, (isTouchDevice and -8 or -14) + 60, 0.5, 0)
		window.Size = UDim2.fromOffset(width, height)
		window.BackgroundColor3 = BG
		window.BackgroundTransparency = 1
		window.BorderSizePixel = 0
		window.Parent = screenGui
		corner(window, 6)
		stroke(window, ACCENT, 0.45)

		local header = Instance.new("Frame")
		header.Size = UDim2.new(1, 0, 0, 44)
		header.BackgroundColor3 = PANEL
		header.BackgroundTransparency = 0.1
		header.BorderSizePixel = 0
		header.Parent = window
		corner(header, 6)

		local title = Instance.new("TextLabel")
		title.Position = UDim2.fromOffset(10, 0)
		title.Size = UDim2.new(1, -50, 1, 0)
		title.BackgroundTransparency = 1
		title.Font = FONT
		title.Text = "《《T3LEP0RT_T3RM1N@L》》"
		title.TextColor3 = ACCENT
		title.TextSize = isTouchDevice and 15 or 14
		title.TextXAlignment = Enum.TextXAlignment.Left
		title.Parent = header

		local closeButton = Instance.new("TextButton")
		closeButton.AnchorPoint = Vector2.new(1, 0.5)
		closeButton.Position = UDim2.new(1, -8, 0.5, 0)
		closeButton.Size = UDim2.fromOffset(34, 28)
		closeButton.BackgroundColor3 = PANEL
		closeButton.BorderSizePixel = 0
		closeButton.AutoButtonColor = false
		closeButton.Font = FONT
		closeButton.Text = "[X]"
		closeButton.TextColor3 = DIM
		closeButton.TextSize = 13
		closeButton.Parent = header
		corner(closeButton, 4)
		stroke(closeButton, DIM, 0.6)
		closeButton.MouseEnter:Connect(function()
			closeButton.BackgroundColor3 = Color3.fromRGB(80, 0, 0)
			closeButton.TextColor3 = Color3.fromRGB(255, 110, 110)
		end)
		closeButton.MouseLeave:Connect(function()
			closeButton.BackgroundColor3 = PANEL
			closeButton.TextColor3 = DIM
		end)

		local tabBar = Instance.new("Frame")
		tabBar.Position = UDim2.fromOffset(10, 50)
		tabBar.Size = UDim2.new(1, -20, 0, 28)
		tabBar.BackgroundTransparency = 1
		tabBar.Parent = window
		local tabLayout = Instance.new("UIListLayout")
		tabLayout.FillDirection = Enum.FillDirection.Horizontal
		tabLayout.Padding = UDim.new(0, 5)
		tabLayout.Parent = tabBar

		for index, tabName in ipairs({ "Items", "Players", "Locations" }) do
			local tabButton = Instance.new("TextButton")
			tabButton.LayoutOrder = index
			tabButton.Size = UDim2.new(1 / 3, -4, 1, 0)
			tabButton.BackgroundColor3 = PANEL
			tabButton.BorderSizePixel = 0
			tabButton.AutoButtonColor = false
			tabButton.Font = FONT
			tabButton.Text = TAB_LABELS[tabName]
			tabButton.TextColor3 = DIM
			tabButton.TextSize = isTouchDevice and 12 or 11
			tabButton.TextTruncate = Enum.TextTruncate.AtEnd
			tabButton.Parent = tabBar
			corner(tabButton, 4)
			stroke(tabButton, DIM, 0.6)
			Menu.TabButtons[tabName] = tabButton
			tabButton.Activated:Connect(function()
				Menu.ActiveTab = tabName
				Preferences.TeleportMenuTab = tabName
				Menu.LastSignature = nil
				queueSavePreferences()
				renderRows()
			end)
		end

		local rows = Instance.new("ScrollingFrame")
		rows.Position = UDim2.fromOffset(10, 84)
		rows.Size = UDim2.new(1, -20, 1, -118)
		rows.BackgroundTransparency = 1
		rows.BorderSizePixel = 0
		rows.ScrollBarThickness = isTouchDevice and 6 or 4
		rows.ScrollBarImageColor3 = ACCENT
		rows.CanvasSize = UDim2.fromOffset(0, 0)
		rows.AutomaticCanvasSize = Enum.AutomaticSize.Y
		rows.ScrollingDirection = Enum.ScrollingDirection.Y
		rows.Parent = window
		local rowLayout = Instance.new("UIListLayout")
		rowLayout.Padding = UDim.new(0, 5)
		rowLayout.Parent = rows
		local rowPadding = Instance.new("UIPadding")
		rowPadding.PaddingBottom = UDim.new(0, 6)
		rowPadding.Parent = rows

		local footer = Instance.new("Frame")
		footer.AnchorPoint = Vector2.new(0, 1)
		footer.Position = UDim2.new(0, 10, 1, -8)
		footer.Size = UDim2.new(1, -20, 0, 18)
		footer.BackgroundTransparency = 1
		footer.Parent = window
		local status = Instance.new("TextLabel")
		status.Size = UDim2.fromScale(1, 1)
		status.BackgroundTransparency = 1
		status.Font = FONT
		status.Text = "> BOOTING..."
		status.TextColor3 = DIM
		status.TextSize = isTouchDevice and 12 or 11
		status.TextXAlignment = Enum.TextXAlignment.Left
		status.Parent = footer

		closeButton.Activated:Connect(function() closeMenu(false) end)

		Menu.Gui = screenGui
		Menu.Rows = rows
		Menu.Status = status
		Menu.ActiveTab = Preferences.TeleportMenuTab or "Items"
		Menu.LastSignature = nil
		Preferences.TeleportMenuOpen = true
		queueSavePreferences()
		registerHubGui(screenGui)
		renderRows()

		TweenService:Create(window, TweenInfo.new(0.26, Enum.EasingStyle.Quart, Enum.EasingDirection.Out), {
			Position = UDim2.new(1, isTouchDevice and -8 or -14, 0.5, 0),
			BackgroundTransparency = 0.06,
		}):Play()

		Ticker.Add("menuclock", 0.5, function()
			if not screenGui.Parent then
				Ticker.Remove("menuclock")
				return
			end
			title.Text = title.Text:find("_", 1, true) and "《《T3LEP0RT_T3RM1N@L》》" or "《《T3LEP0RT_T3RM1N@L》》 _"
		end)

		Ticker.Add("menurefresh", 3, function()
			if not screenGui.Parent then
				Ticker.Remove("menurefresh")
				return
			end
			if Menu.ActiveTab == "Items" then renderRows() end
		end)

		Players.PlayerAdded:Connect(function()
			if Menu.ActiveTab == "Players" then task.defer(renderRows) end
		end)
		Players.PlayerRemoving:Connect(function()
			if Menu.ActiveTab == "Players" then task.defer(renderRows) end
		end)
	end

	UI.OpenTeleportMenu = openMenu
	UI.CloseTeleportSideMenu = closeMenu
end)()

--==================================================================
-- Theme apply
--==================================================================
local function applyTheme(themeName, silent)
	themeName = tostring(themeName or "Matrix")
	local ok = pcall(function()
		if WindUIWindow and type(WindUIWindow.SetTheme) == "function" then
			WindUIWindow:SetTheme(themeName)
		elseif WindUI and type(WindUI.SetTheme) == "function" then
			WindUI:SetTheme(themeName)
		end
	end)
	if not ok then
		if not silent then createNotification("Theme", "Theme setter unavailable.", "Warning") end
		return
	end
	Preferences.Theme = themeName
	queueSavePreferences()
	if not silent then createNotification("Theme", "Theme: " .. themeName, "Success") end
end

--==================================================================
-- Tabs
--==================================================================
AddButton(TabMain, "Get Code + Go Barn", "GOTO LAB ENTERS CODE", "hash", Main.GetCodeGoBarn)
AddButton(TabMain, "Open Lab + Teleport", "READS CODE, TELEPORTS LEFT OF DOOR, ENTERS IT", "door-open", Main.OpenLabAndTeleport)
AddButton(TabMain, "Open Bunker", "READS CODE AND ENTERS IT NO TELEPORT", "door-closed", Main.OpenBunker)
AddButton(TabMain, "Show Lab Code", "SHOWS THE CODE FOR 10 SECONDS", "eye", Main.ShowLabCode)
AddButton(TabMain, "Open Teleport Menu", "GOTO = ALL U KNOW WHAT THIS DOES", "map", function() UI.OpenTeleportMenu() end)
AddToggle(TabMain, "Early Bus YEET", "YEETS U OUT OF BUS LIKE A MAD TRUCK DRIVER", false, UI.SetAutoEarlyBusJump, "EarlyBusJump")
AddToggle(TabMain, "Infinite yeet", "Lets you jump INFINITE", false, UI.SetInfiniteJump, "InfiniteJump")
AddToggle(TabMain, "Instant Landing", "SNAPS U TO THE CRYSTAL THE SECOND U LAND", false, UI.SetInstantLand, "InstantLand")
AddToggle(TabMain, "Walk Speed", "Velocity speed, WalkSpeed stays 16 so nothing flags", false, Speed.SetEnabled, "WalkSpeed")
AddSlider(TabMain, "Walk Speed Value", "How fast velocity speed pushes u", Speed.Min, Speed.Max, Speed.Value, Speed.Step, Speed.SetValue, "WalkSpeedValue")
AddToggle(TabMain, "Player Stats ESP", "ESP = ENABLED", false, UI.SetPlayerStatsESP, "PlayerESP")
AddToggle(TabMain, "Item ESP", "ESP ENABLED", false, UI.SetItemESP, "ItemESP")
AddToggle(TabMain, "Auto Rejoin", "Rejoins after death or disconnect", false, UI.SetAutoRejoin, "AutoRejoin")
AddToggle(TabMain, "mr ducks his settings", "Slap Aura, ESP, anti-ragdoll, sorting, rejoin, and item menu", false, UI.SetRecommendedSettings, "RecommendedSettings")

local _, autoCollectRef = AddToggle(TabItems, "Auto collect", "GETS ITEMS AFTER U JUMPED", false, Items.SetAutoCollect, "AutoCollect")
Items.AutoCollectToggle = autoCollectRef
local _, autoPickupRef = AddToggle(TabItems, "Auto pick up", "AUTO PICK UP ARE U DUMMY?", true, Items.SetAutoPickup, "AutoPickup")
Items.AutoPickupToggle = autoPickupRef
AddToggle(TabItems, "Auto Heal", "AUTO HEAL U KNOW BRO", false, Items.SetAutoHeal, "AutoHeal")
AddToggle(TabItems, "Auto Sort", "WELL THIS IS BETA", false, Items.SetAutoSort, "AutoSort")
local _, permanentRef = AddToggle(TabItems, "Auto Use Permanent Items", "Uses permanent ITEMS ARE U DUMB", true, Items.SetAutoPermanentItems, "AutoPermanentItems")
autoPermanentToggle = permanentRef

AddButton(TabItems, "Use Spheres", "Uses all Sphere of Fury tools ARE U DUMB?", "circle", Items.UseSpheres)
AddButton(TabItems, "Use Cubes", "Uses all Cube of Ice tools in your inventory USELESSSS", "box", Items.UseCubes)
AddButton(TabItems, "Use All Items", "CHOMP CHOMP CHOMP CHOMP WELL I HAD MY DINNER", "zap", Items.UseAllItems)
AddButton(TabItems, "Drop All Items", "IM HUNGRY", "trash-2", Items.DropAllItems)
AddButton(TabItems, "Drop Permanent Items", "NOO I DONT WANT THAT", "trash-2", Items.DropAllPermanents)
AddButton(TabItems, "Drop Temp Items", "Drops non-permanent held items quickly USELESS", "trash", Items.DropTempItems)
AddButton(TabItems, "Meteor Crate", "Teleports to nearest meteor crate USELESS", "box", Items.TeleportToCrate)
AddToggle(TabItems, "Auto goto crate", "SITS ON THE CLOSEST CRATE UNTIL IT BREAKS", false, Items.SetAutoGotoCrate, "AutoGotoCrate")
AddToggle(TabItems, "Auto Bomb Bus", "DROPS A BOMB 10 SECONDS INTO THE BUS", false, Items.SetAutoBombBus, "AutoBombBus")
AddToggle(TabItems, "Get all items", "TWEENS TO EVERY ITEM NO NOCLIP CAN CLIP GROUND", false, Items.SetGetAllItems, "GetAllItems")

AddButton(TabTeleports, "Teleport On School Bus", "Teleports you on top of the school bus HEHEHEHEHEEEE", "bus-front", Teleport.ToSchoolBusTop)
AddButton(TabTeleports, "Lobby Hider", "STICKS U ABOVE THE LOBBY CEILING", "home", Teleport.ToLobbyHider)

AddSlider(TabCombat, "Hitbox Size", "Adjust hitbox size (10-20) THE WORD SAYS IT", Combat.HitboxMinSize, Combat.HitboxMaxSize, Combat.HitboxSize, 1, Combat.SetHitboxSize)
AddToggle(TabCombat, "Expand Hitbox", "Applies expanded hitbox to players BRUHHHH", false, Combat.SetHitboxExpanded, "ExpandHitbox")
AddToggle(TabCombat, "Visualize Hitboxes", "Shows neon hitbox preview OOH SHINYY", Combat.HitboxVisible, Combat.SetHitboxVisible, "VisualizeHitboxes")
AddToggle(TabCombat, "Slap Aura", "WELL U DEAD BUDDY", false, Combat.SetSlapAura, "SlapAura")
AddToggle(TabCombat, "Slap Aura Range", "GREEN BALL SO U CAN SEE THE RANGE", false, Combat.SetSlapAuraRange, "SlapAuraRange")
AddDropdown(TabCombat, "Slap Aura Speed", "Safe or fast, fast may get u kicked", { "Safe", "Fast (May get you kicked)" }, "Safe", Combat.SetSlapAuraSpeed, "SlapAuraSpeed")
AddToggle(TabCombat, "Auto Slap", "auto clicker 3.0", false, Combat.SetAutoGloveTap, "AutoSlap")
AddButton(TabCombat, "Teleport To Lowest Health", "he knew he fucked up", "heart-pulse", Combat.TeleportToLowestHealthPlayer)
AddButton(TabCombat, "Teleport To Nearest", "cooked 2.0", "crosshair", Combat.TeleportToNearestPlayer)
AddToggle(TabCombat, "Auto Win", "SITS ON PLAYERS AND SLAPS THEM FOR U", false, Combat.SetAutoWin, "AutoWin")
AddDropdown(TabCombat, "Auto Win Mode", "One at a time or slap all", { "One at a time", "Slap All" }, "One at a time", Combat.SetAutoWinMode, "AutoWinMode")
Combat.KillTargetDropdown = AddDropdown(TabCombat, "Target", "PICK WHO KILL PLAYER GOES AFTER", Combat.GetKillTargetNames(), "(none)", Combat.SetKillTarget, "KillTarget")
AddToggle(TabCombat, "Kill Player (Can cause kicks)", "TELEPORTS ON THE TARGET OVER AND OVER", false, Combat.SetKillPlayer, "KillPlayer")

AddButton(TabBETA, "Collect Crates", "Teleports under each crate and collects them in order USELESS", "box", Items.CollectCrates)
AddToggle(TabBETA, "Auto collect crates", "Rapidly slaps tracked meteor crates USELESS", false, function(state, silent)
	Items.FastCollectCratesEnabled = state == true
	if state then
		Items.StartCrateWatcher()
		if not Ticker.Has("fastcrates") then
			Ticker.Add("fastcrates", Items.FastCollectCratesInterval, function()
				if Items.CollectCratesBusy then return end
				local root = Net.GetRoot()
				if not root then return end
				Items.ScanCratesNow()
				for _, crate in ipairs(Items.Crates) do
					local part = Items.GetCratePart(crate)
					if part and (part.Position - root.Position).Magnitude <= 60 then Items.SlapCrate(part) end
				end
			end)
		end
		if not silent then createNotification("Auto collect crates", "Enabled.", "Success") end
	else
		Ticker.Remove("fastcrates")
		if not silent then createNotification("Auto collect crates", "Disabled.") end
	end
end, "FastCollectCrates")
AddToggle(TabBETA, "Crate Aura", "Slaps nearby meteor crates without teleporting USELESS", false, function(state, silent)
	Items.CrateAuraEnabled = state == true
	if state then
		Items.StartCrateWatcher()
		if not Ticker.Has("crateaura") then
			Ticker.Add("crateaura", Items.CrateAuraInterval, function()
				local root = Net.GetRoot()
				if not root then return end
				for _, crate in ipairs(Items.Crates) do
					local part = Items.GetCratePart(crate)
					if part and (part.Position - root.Position).Magnitude <= 26 then Items.SlapCrate(part) end
				end
			end)
		end
		if not silent then createNotification("Crate Aura", "Enabled.", "Success") end
	else
		Ticker.Remove("crateaura")
		if not silent then createNotification("Crate Aura", "Disabled.") end
	end
end, "CrateAura")
local _, earlyCollectRef = AddToggle(TabBETA, "Early Auto Collect", "10 9 8 7 6 5 4 SLOOOOORP OOH DELICIOUS ITEMS", false, Items.SetEarlyAutoCollect, "EarlyAutoCollect")
Items.EarlyAutoCollectToggle = earlyCollectRef

AddButton(TabSafety, "Auto optimize cooldown settings", "Checks ping and updates cooldown settings", "gauge", function() Teleport.RunAutoOptimizeCooldownSettings() end)
AddToggle(TabSafety, "Anti-Kick (recommended)", "Slows teleports to match your ping and rejoins if kicked", true, AntiKick.SetEnabled, "AntiKick")
AddToggle(TabSafety, "Auto rejoin on kick", "Rejoins automatically when the kick watcher fires", true, AntiKick.SetAutoRejoin, "AntiKickRejoin")
AddToggle(TabSafety, "Anti-Lag", "Strips shadows, particles, lights and beams nearby, drops render quality", false, AntiLag.SetEnabled, "AntiLag")
AddToggle(TabSafety, "Anti-Staff", "Leaves when recording keywords detected FUCKING TENCELL", false, Anti.SetStaffEnabled, "AntiStaff")
AddToggle(TabSafety, "Hide under map", "Hides your character below the map DUMMY", false, Anti.SetHideUnderMap, "HideUnderMap")
AddToggle(TabSafety, "Anti-Ragdoll / Anti-Slap", "Invisible cage on knockback ANTI RAGGDOLL", false, Combat.SetAntiSlap, "AntiRagdoll")
AddToggle(TabSafety, "Anti Acid", "DELETES ACID FOLDERS SO IT CANT KILL U", false, Anti.SetAntiAcid, "AntiAcid")
AddToggle(TabSafety, "Anti Lava", "DELETES EVERY LAVA PART", false, Anti.SetAntiLava, "AntiLava")
AddToggle(TabSafety, "Anti-Acid & Lava covers", "INVISIBLE FLOOR OVER ACID AND VOLCANO", false, Anti.SetAcidLava, "AntiAcidLava")
AddToggle(TabSafety, "Anti Cube of Death", "DELETES CUBE OF DEATH PARTS", false, Anti.SetAntiCubeOfDeath, "AntiCubeOfDeath")
AddToggle(TabSafety, "Remove Zone Effect", "DELETES ZONE EFFECTS SO U CAN SEE", false, Anti.SetRemoveZoneEffect, "RemoveZoneEffect")
AddToggle(TabSafety, "Delete All Seats", "DELETES EVERY SEAT IN THE GAME", false, Anti.SetDeleteAllSeats, "DeleteAllSeats")
AddToggle(TabSafety, "Speed Boost", "EXTRA MOVEMENT WHILE U WALK", false, UI.SetSpeedBoost, "SpeedBoost")
AddToggle(TabSafety, "Zone Center Push (Use after storm has appeared)", "PUSHES U TOWARD ZONE1 SO U DONT DIE", false, Anti.SetZoneCenterPush, "ZoneCenterPush")
AddSlider(TabSafety, "Center Push Force", "How hard it pushes u", 1, 100, 1, 1, Anti.SetZoneCenterPushForce, "CenterPushForce")
AddToggle(TabSafety, "Hide Username", "REPLACES UR NAME WITH ... IN GUIS", false, UI.SetHideUsername, "HideUsername")

AddButton(TabSettings, "Reset to default settings?", "Resets custom strikes, teleport debounce, and F lock", "rotate-ccw", function()
	Teleport.ResetCustomSettings()
	UI.SyncCustomSettingInputVisuals()
	createNotification("Settings", "Custom teleport settings reset.", "Success")
end)

UI.AddInput(TabSettings, "Custom strikes", "Teleports before the strike cooldown", Teleport.DefaultMaxStrikes, function(value)
	if not Teleport.SetCustomSetting("CustomStrikes", value) then
		createNotification("Settings", "Custom strikes needs a number.", "Warning")
	end
end, "CustomStrikes")

UI.AddInput(TabSettings, "Custom TP Debounce", "Seconds before teleporting to another object", Teleport.DefaultDebounce, function(value)
	if not Teleport.SetCustomSetting("CustomTPDebounce", value) then
		createNotification("Settings", "Custom TP Debounce needs a number.", "Warning")
	end
end, "CustomTPDebounce")

UI.AddInput(TabSettings, "Custom F Lock", "Seconds before F works again after teleporting", Teleport.DefaultPostFLock, function(value)
	if not Teleport.SetCustomSetting("CustomFLock", value) then
		createNotification("Settings", "Custom F Lock needs a number.", "Warning")
	end
end, "CustomFLock")

AddToggle(TabSettings, "Disable Notifications", "Disables normal notifications", false, function(state)
	NotificationsDisabled = state == true
end, "DisableNotifications")

AddSlider(TabSettings, "Max Zoom Out Distance (Use after landing)", "How far u can zoom out", 1, 2000, 128, 100, UI.SetMaxZoomOut, "MaxZoomOutDistance")

AddDropdown(TabSettings, "Theme", "Change the color theme", {
	"Dark", "Light", "Rose", "Crimson", "Plant", "Indigo", "Sky", "Violet", "Amber",
	"Neon Orchid", "Cyber Lime", "Solar Flare", "Ocean Sync", "Rose Terminal", "Midnight Purple",
	"Sakura", "Arctic", "Ember", "Toxic", "Phantom", "Cotton Candy", "Void", "Sunset",
	"Matrix", "OPTIMISED TERMINAL", "¿?¿?", "☆☆☆☆",
}, Preferences.Theme or "Matrix", applyTheme, "Theme")

--==================================================================
-- Startup
--==================================================================
Ticker.Add("burst", 0.07, Items.BurstTick)

AntiKick.Apply()
AntiKick.StartKickWatcher()

task.defer(UI.SyncCustomSettingInputVisuals)
task.delay(0.4, UI.SyncCustomSettingInputVisuals)
task.defer(syncAllToggleVisuals)
task.delay(0.4, syncAllToggleVisuals)
task.defer(function() applyTheme(Preferences.Theme, true) end)

task.defer(function()
	Anti.HideUnderMapEnabled = false
	if UI.ToggleRefs.HideUnderMap then UI.ToggleRefs.HideUnderMap.Set(false, false) end
end)

if Preferences.TeleportMenuOpen then task.defer(function() UI.OpenTeleportMenu() end) end

--==================================================================
-- Cleanup + export
--==================================================================
function Items.CleanupAutomation()
	autoPermanentEnabled = false
	autoHealEnabled = false
	autoSortEnabled = false
	Items.AutoPickupEnabled = false
	Items.AutoCollectEnabled = false
	Items.EarlyAutoCollectEnabled = false
	Items.CollectCratesBusy = false
	Items.FastCollectCratesEnabled = false
	Items.CrateAuraEnabled = false
	setMovementPaused(false)
	clearAutoSortConnections()
	Items.ClearAutoPickupPart()
	Items.ClearCrateCollectPart()
	Items.ClearCrateWatcher()
	Items.Burst.Until = 0
	pcall(function() ProximityPromptService.Enabled = true end)
	if autoHealConnection then
		autoHealConnection:Disconnect()
		autoHealConnection = nil
	end
end

if sharedEnvironment then
	sharedEnvironment.SVCLUTCHER_HUBCleanup = function()
		pcall(function() Items.CleanupAutomation() end)
		pcall(function() Combat.SetAutoGloveTap(false, true) end)
		pcall(function() Combat.SetSlapAura(false, true) end)
		pcall(function() Combat.SetHitboxExpanded(false) end)
		pcall(function() Combat.SetAntiSlap(false, true) end)
		pcall(function() UI.SetPlayerStatsESP(false, true) end)
		pcall(function() UI.SetItemESP(false, true) end)
		pcall(function() UI.SetAutoRejoin(false, true) end)
		pcall(function() UI.SetInfiniteJump(false, true) end)
		pcall(function() Speed.SetEnabled(false, true) end)
		pcall(function() Anti.SetStaffEnabled(false, true) end)
		pcall(function() Anti.SetAcidLava(false) end)
		pcall(function() Anti.SetHideUnderMap(false, true) end)
		pcall(function() UI.CloseTeleportSideMenu(true) end)
		pcall(function() clearUnderMapPlatform() end)
		pcall(function() UI.SetInstantLand(false, true) end)
		pcall(function() Combat.SetSlapAuraRange(false, true) end)
		pcall(function() Combat.SetAutoWin(false, true) end)
		pcall(function() Combat.SetKillPlayer(false) end)
		pcall(function() Items.SetAutoBombBus(false, true) end)
		pcall(function() Items.SetAutoGotoCrate(false, true) end)
		pcall(function() Items.SetGetAllItems(false, true) end)
		pcall(function() Anti.SetAntiAcid(false, true) end)
		pcall(function() Anti.SetAntiLava(false, true) end)
		pcall(function() Anti.SetAntiCubeOfDeath(false, true) end)
		pcall(function() Anti.SetRemoveZoneEffect(false, true) end)
		pcall(function() Anti.SetDeleteAllSeats(false, true) end)
		pcall(function() UI.SetSpeedBoost(false, true) end)
		pcall(function() Anti.SetZoneCenterPush(false, true) end)
		pcall(function() UI.SetHideUsername(false, true) end)
		pcall(function() AntiLag.SetEnabled(false, true) end)
		pcall(function() Combat.ClearAntiSlapBox() end)
		pcall(function() Combat.StopGloveTpSlap() end)
		pcall(function() Combat.StopHitboxLoop() end)
		pcall(function() ESP.Disable() end)
		pcall(function() ItemESP.SetEnabled(false) end)
		pcall(function()
			if Ticker.Connection then
				Ticker.Connection:Disconnect()
				Ticker.Connection = nil
			end
			table.clear(Ticker.List)
		end)
		pcall(function()
			if WindUIWindow and type(WindUIWindow.Destroy) == "function" then WindUIWindow:Destroy() end
		end)
	end

	sharedEnvironment.SVCLUTCHER_HUB = {
		Window = WindUIWindow,
		Notify = Notify,
		UI = UI,
		Main = Main,
		Items = Items,
		Teleport = Teleport,
		Combat = Combat,
		Anti = Anti,
		AntiKick = AntiKick,
		AntiLag = AntiLag,
		Speed = Speed,
		Net = Net,
		Preferences = Preferences,
		Toggles = _windToggles,
		Sliders = _windSliders,
		Dropdowns = _windDropdowns,
	}
end
