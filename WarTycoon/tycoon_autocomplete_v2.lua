--[[
	War Tycoon - base auto-complete script with GUI (placeId 4639625707) - v2
	v2: panel built with WindUI (https://github.com/Footagesus/WindUI). It has eight tabs:
	"Auto Farm" (all controls and status), "Auto Boat Help" (boat toggles, boat status, shield
	options), "Auto Vehicle Help" (ground vehicle toggles, vehicle status and the same options
	for ground vehicles), "Auto Tank Help" (tank spawn toggle, tank dropdown, tank status and
	the same options for tanks at the Tank Garage), "Auto Plane Help" (plane spawn toggle, plane
	dropdown, plane status and the shield toggle; the plane is not driven), 	"Auto Steal Part
	Crates" (steal the Part Crates of other bases and drop them in your own factory for parts),
	"Misc" (Auto Collect, ESP for Cosmic Fragments, Player ESP, FPS Boost) and "Auto Kill Help"
	(teleport after death: far from the base or a default place, or TP to a player).
	The old script (tycoon_autocomplete.lua) stays as it is; this file is the v2 copy.
	Built from the earlier session's reversed findings:

	* Income pool: player attribute "CashToCollect". Touching a CashCollector's
	  "Collector" part moves CashToCollect into leaderstats.Cash and resets the attribute to 0.
	* Manual pump income: ReplicatedStorage.Packages.Knit.Services.BaseService.RF.ManualPumpStroke
	  :InvokeServer(pumpModel, true) adds cash to CashToCollect. The server rate-limits rapid calls,
	  so strokes are spaced out (about 0.5 s).
	* Buying: there is no "buy" remote. Each button in ty.UnpurchasedButtons is bought when the
	  character touches its invisible "Gradient" part (Touched is handled server-side).
	  A direct teleport onto the pad does not fire Touched reliably, so we nudge/slide the
	  character onto the pad or walk onto it. On success the server destroys the button model.
	* UnpurchasedButtons only contains buttons whose dependencies are already met. Each button has
	  attributes: Price, ButtonType ("Cash", "Gamepass", "Medal", ...), MoneyGiver,
	  CountsTowardCompletion, Gamepass, Dependencies, optionally TimeGateExpiresAt.
	* Pump upgrade: BaseService.RF.BuyButtonUpgrade("PumpMultiplier") returns true and deducts
	  Cash (costs 100, 500, 2000, ... up to 10 levels).
	* Buttons of type Gamepass / Medal / Operation / Upgrade are skipped (cannot be bought with Cash).
* Auto Rebirth: when nothing is left to buy or unlock at the current Rebirths count, the panel
  calls BaseService.RF.RequestRebirth:InvokeServer() (needs the player inside the base and Cash
  >= Rebirths.GetCost(Rebirths + 1)). After a successful rebirth the script keeps running and
  buys for the next rebirth.
* Auto Spawn Boats (Auto Help tab): the base Dock (button "Dock Path") has a BoatSpawner part with
  a ShipSpawner prompt. The Spawn button of that UI fires MountService RE.SpawnMount(boatName);
  the boat appears in Workspace["Game Systems"]["Boat Workspace"] (Owner attribute = player).
  The script teleports to the BoatSpawner part and fires SpawnMount; after a respawn it does it
  again. Boats: MountSpawnerContent.Ship (13 boats: Barracuda, Jetski, ...). The base must have
  Dock Path: without it the server ignores SpawnMount (checked live). A new base after a Rebirth
  has no Dock Path until the button is bought, so the panel shows "Dock Path is not in your base".
]]

local Players = game:GetService("Players")
local ReplicatedStorage = game:GetService("ReplicatedStorage")
local RunService = game:GetService("RunService")
local UserInputService = game:GetService("UserInputService")
local TweenService = game:GetService("TweenService")
local PathfindingService = game:GetService("PathfindingService")
local CollectionService = game:GetService("CollectionService")

local lp = Players.LocalPlayer

-- Stop any older copy of this script and remove an older panel.
getgenv().TycoonAutoStop = true
if getgenv().TycoonAutoUI and getgenv().TycoonAutoUI.destroy then
	pcall(getgenv().TycoonAutoUI.destroy)
end

local CONFIG = {
	pumpInterval = 0.5,     -- seconds between pump strokes
	strokesPerCycle = 6,    -- pump strokes per loop iteration
	collectWait = 0.2,      -- wait after touching a collector
	upgrades = true,        -- buy PumpMultiplier upgrades when no button is buyable
	doneAfterIdle = 15,     -- stop when only non-Cash buttons remain for this long
	walkTimeout = 40,       -- max seconds for one pathfinding walk
	walkRetries = 3,        -- path recomputes before giving up
	unreachableSkip = 25,   -- seconds to skip a button with no path
	stuckSkip = 15,         -- seconds to skip a button that could not be reached
	unreachableRetry = 30,  -- seconds until a walk-failed button gets another chance
}

-- Buttons / collectors that could not be reached are skipped until os.clock() passes this time.
local skipUntil = {}
local collectorSkip = {}
-- Walk mode: failed reach counts, and until when a walk-failed button is given up on.
local reachFails = {}
local unreachable = {}
-- Read-only view of the skip tables, handy when testing from the console.
getgenv().TycoonAutoDebug = { skipUntil = skipUntil, collectorSkip = collectorSkip, unreachable = unreachable, reachFails = reachFails }

local TELEPORT_SIDES = {
	Vector3.new(3.2, 0, 0),
	Vector3.new(-3.2, 0, 0),
	Vector3.new(0, 0, 3.2),
	Vector3.new(0, 0, -3.2),
}

local AGENT_PARAMS = {
	AgentRadius = 2,
	AgentHeight = 5,
	AgentCanJump = true,
	AgentJumpHeight = 7,
	AgentMaxSlopeAngle = 60,
	WaypointSpacing = 3,
}

-- Choices made in the panel survive a script reload or auto re-run.
local saved = getgenv().TycoonAutoSaved
if type(saved) ~= "table" then
	saved = {}
	getgenv().TycoonAutoSaved = saved
end

local State = {
	running = false,
	buyMode = (saved.buyMode == "teleport" or saved.buyMode == "stand") and saved.buyMode or "walk", -- "walk", "teleport" or "stand"
	walkSpeed = tonumber(saved.walkSpeed) or 16, -- character WalkSpeed set from the panel
	anchor = nil,       -- CFrame the Stand mode returns to
	autoRebirth = saved.autoRebirth and true or false, -- rebirth automatically when the base is complete
	autoRespawn = saved.autoRespawn ~= false, -- respawn right after death (skip the kill cam)
	autoRepair = saved.autoRepair ~= false, -- repair broken base generators (ElectricalBoxes)
	autoBoat = saved.autoBoat == true, -- spawn the chosen boat at the Dock boat spawner (Auto Help tab)
	sitInBoat = saved.sitInBoat ~= false, -- Auto Help tab: after Auto Spawn Boats spawns the boat, stay in the seat (do not go back to the dock)
	autoDock = saved.autoDock == true, -- Auto Help tab: Auto Farm that buys only the boat dock buttons
	boatStatus = "Off", -- Auto Help tab: what Auto Spawn Boats is doing (or why it waits)
	boat = (type(saved.boat) == "string" and saved.boat ~= "") and saved.boat or "Jetski", -- boat for Auto Spawn Boats
	autoVehicle = saved.autoVehicle == true, -- Auto Vehicle Help tab: spawn the chosen ground vehicle at the Vehicle Garage
	vehicleSit = saved.vehicleSit ~= false, -- Auto Vehicle Help tab: sit in the driver seat of the spawned vehicle and stay there
	autoGarage = saved.autoGarage == true, -- Auto Vehicle Help tab: Auto Farm that buys only the vehicle garage buttons
	vehicleStatus = "Off", -- Auto Vehicle Help tab: what Auto Spawn Vehicles is doing (or why it waits)
	vehicle = (type(saved.vehicle) == "string" and saved.vehicle ~= "") and saved.vehicle or "MRZR Buggy", -- ground vehicle for Auto Spawn Vehicles
	vehicleSpeed = math.clamp(tonumber(saved.vehicleSpeed) or 20, 5, 100), -- Auto Vehicle Help tab: speed cap while it drives out (studs/s)
	autoTank = saved.autoTank == true, -- Auto Tank Help tab: spawn the chosen tank at the Tank Garage
	tankSit = saved.tankSit ~= false, -- Auto Tank Help tab: sit in the tank's driver seat and stay there
	tank = (type(saved.tank) == "string" and saved.tank ~= "") and saved.tank or "M4 Sherman", -- tank for Auto Spawn Tanks
	tankStatus = "Off", -- Auto Tank Help tab: what Auto Spawn Tanks is doing (or why it waits)
	tankSpeed = math.clamp(tonumber(saved.tankSpeed) or 20, 5, 100), -- Auto Tank Help tab: speed cap while the tank drives out (studs/s)
	autoPlane = saved.autoPlane == true, -- Auto Plane Help tab: spawn the chosen plane at the Plane Hangar
	plane = (type(saved.plane) == "string" and saved.plane ~= "") and saved.plane or "P-51 Mustang", -- plane for Auto Spawn Planes
	planeStatus = "Off", -- Auto Plane Help tab: what Auto Spawn Planes is doing (or why it waits)
	shieldOff = saved.shieldOff ~= false, -- Auto Help tab: turn the base shield off while Auto Spawn Boats or Auto Buy Dock is on
	shieldStatus = "Off", -- Auto Help tab: what the shield toggle is doing (or why it waits)
	cramOff = saved.cramOff == true, -- Auto Plane Help tab: turn the base C-RAM off while Auto Spawn Planes is on
	cramStatus = "Off", -- Auto Plane Help tab: what the C-RAM toggle is doing (or why it waits)
	autoResetDowned = saved.autoResetDowned ~= false, -- Auto Help tab: reset the character at once when downed
	autoKillHelp = saved.autoKillHelp == true, -- Auto Kill Help tab: after respawn, teleport to the default place (far from the base when none is set)
	tpPlayer = saved.tpPlayer == true, -- Auto Kill Help tab: TP to the chosen player after death (and stay with them) instead of the default place
	tpPlayerName = (type(saved.tpPlayerName) == "string") and saved.tpPlayerName or "", -- Auto Kill Help tab: player to TP to
	tpDefaultPlace = (type(saved.tpDefaultPlace) == "string") and saved.tpDefaultPlace or "", -- Auto Kill Help tab: "x, y, z" default place ("" = automatic far-from-base spot)
	killHelpStatus = "Off", -- Auto Kill Help tab: what Auto Kill Help is doing
	autoCollect = saved.autoCollect == true, -- Misc tab: teleport to every Cosmic Fragment and pick it up
	collectStatus = "Off", -- Misc tab: what Auto Collect is doing
	autoStealCrates = saved.autoStealCrates == true, -- Auto Steal Part Crates tab: steal foreign Part Crates and drop them in the own factory for parts
	stealOwner = (type(saved.stealOwner) == "string") and saved.stealOwner or "", -- Auto Steal Part Crates tab: crate Owner to steal from ("" = any base)
	stealKind = (saved.stealKind == "Air" or saved.stealKind == "Land" or saved.stealKind == "Naval") and saved.stealKind or "Any", -- Auto Steal Part Crates tab: crate kind ("Any" = all)
	stealStatus = "Off", -- Auto Steal Part Crates tab: what it is doing (or why it waits)
	espFragments = saved.espFragments == true, -- Misc tab: highlight the Cosmic Fragments
	espStatus = "Off", -- Misc tab: what the ESP is doing
	espPlayers = saved.espPlayers == true, -- Misc tab: Player ESP (box, health bar, display name and distance of the other players)
	playerEspStatus = "Off", -- Misc tab: what Player ESP is showing
	fpShadows = saved.fpShadows == true, -- Misc tab: FPS Boost - no shadows (parts and lights)
	fpLights = saved.fpLights == true, -- Misc tab: FPS Boost - no lights (PointLight, SpotLight, SurfaceLight)
	fpTextures = saved.fpTextures == true, -- Misc tab: FPS Boost - hide decals and textures
	fpParticles = saved.fpParticles == true, -- Misc tab: FPS Boost - no particles, trails, beams, highlights
	fpPost = saved.fpPost == true, -- Misc tab: FPS Boost - no post-processing effects
	fpTerrain = saved.fpTerrain == true, -- Misc tab: FPS Boost - low water (no waves, speed, reflection)
	fpRender = saved.fpRender == true, -- Misc tab: FPS Boost - stop 3D rendering (freeze the game view)
	fpStatus = "FPS 0 | All off", -- Misc tab: FPS Boost status (FPS now + active changes)
	rebirthing = false, -- a RequestRebirth call is in progress
	action = "Idle",
	destroyed = false,
}

-- Auto Spawn Boats: the chosen boat must be spawned now (switch on, boat changed, respawn).
local boatNeed, boatRetryAt = saved.autoBoat == true, 0

-- Shield: retry time after a failed try, and a flag so only one prompt move runs at a time.
local shieldRetryAt, shieldBusy = 0, false

---------------------------------------------------------------------------
-- Game helpers
---------------------------------------------------------------------------

local function getChar()
	local char = lp.Character
	if not char then
		return nil
	end
	local hrp = char:FindFirstChild("HumanoidRootPart")
	local hum = char:FindFirstChildOfClass("Humanoid")
	if not hrp or not hum or hum.Health <= 0 then
		return nil
	end
	return char, hrp, hum
end

local function getCash()
	local ls = lp:FindFirstChild("leaderstats")
	local c = ls and ls:FindFirstChild("Cash")
	return c and c.Value or 0
end

local function getCtc()
	return lp:GetAttribute("CashToCollect") or 0
end

local function getTycoon()
	local root = workspace:FindFirstChild("Tycoon")
	root = root and root:FindFirstChild("Tycoons")
	if not root then
		return nil
	end
	for _, model in ipairs(root:GetChildren()) do
		if model:GetAttribute("Owner") == lp.Name then
			return model
		end
	end
	local byName = root:FindFirstChild(lp.Name)
	if byName then
		return byName
	end
	local team = lp.Team
	if team then
		return root:FindFirstChild(team.Name)
	end
	return nil
end

local function getBaseService()
	local ok, svc = pcall(function()
		return ReplicatedStorage.Packages.Knit.Services.BaseService
	end)
	if ok then
		return svc
	end
	return nil
end

local function getRemote(svc, folderName, remoteName)
	if not svc then
		return nil
	end
	local folder = svc:FindFirstChild(folderName)
	return folder and folder:FindFirstChild(remoteName)
end

-- All cash collector parts of the base (CashGiverMain1..N -> CashCollector -> Collector).
local function findCollectors(ty)
	local list = {}
	local ess = ty:FindFirstChild("Essentials")
	if not ess then
		return list
	end
	for _, d in ipairs(ess:GetDescendants()) do
		if d:IsA("BasePart") and d.Name == "Collector" then
			local anc = d.Parent
			local hit = false
			for _ = 1, 3 do
				if anc == nil then
					break
				end
				if string.find(anc.Name, "Cash") then
					hit = true
					break
				end
				anc = anc.Parent
			end
			if hit then
				table.insert(list, d)
			end
		end
	end
	return list
end

-- Walk or teleport onto a collector part to move CashToCollect into Cash.
-- walkTo is declared below, so this forward declaration is filled in before first use.
local walkTo

local function collectCash(ty)
	if getCtc() <= 0 then
		return 0
	end
	local before = getCash()
	for _, part in ipairs(findCollectors(ty)) do
		if getCtc() <= 0 then
			break
		end
		local skipped = collectorSkip[part] ~= nil and os.clock() < collectorSkip[part]
		if State.buyMode == "walk" and not skipped then
			local function collected()
				return getCtc() <= 0
			end
			-- A touch only fires when the character walks INTO the collector from outside it.
			-- Step out past its edge (about 3.2 studs from the center), then walk back into it.
			local sides = { Vector3.new(0, 0, -5.5), Vector3.new(5.5, 0, 0), Vector3.new(0, 0, 5.5), Vector3.new(-5.5, 0, 0) }
			local startSide = sides[1]
			local _, hrp0 = getChar()
			if hrp0 then
				local away = Vector3.new(hrp0.Position.X - part.Position.X, 0, hrp0.Position.Z - part.Position.Z)
				if away.Magnitude > 0.1 then
					startSide = away.Unit * 5.5
				end
			end
			local approach = part.Position + startSide
			State.action = "Walking to collector"
			walkTo(Vector3.new(approach.X, part.Position.Y - 0.7, approach.Z), collected)
			if not collected() then
				for _, off in ipairs(sides) do
					if collected() or not State.running then
						break
					end
					local char, hrp, hum = getChar()
					if not hrp or not hum then
						break
					end
					-- Step out past the edge of the collector.
					local side = part.Position + off
					hum:MoveTo(Vector3.new(side.X, hrp.Position.Y, side.Z))
					local t0 = os.clock()
					while os.clock() - t0 < 2.5 and State.running and not collected() do
						task.wait(0.1)
						local _, h2 = getChar()
						if h2 and Vector3.new(h2.Position.X - side.X, 0, h2.Position.Z - side.Z).Magnitude < 1.2 then
							break
						end
					end
					if collected() then
						break
					end
					-- Walk back into the collector so the touch fires.
					char, hrp, hum = getChar()
					if not hrp or not hum then
						break
					end
					hum:MoveTo(part.Position + Vector3.new(0, 1.0, 0))
					t0 = os.clock()
					while os.clock() - t0 < 2.0 and State.running and not collected() do
						task.wait(0.1)
					end
				end
			end
			if not collected() then
				collectorSkip[part] = os.clock() + 30
			end
		elseif State.buyMode == "teleport" or State.buyMode == "stand" then
			-- Lift off and land again so touching the collector always fires a fresh Touched event.
			for _ = 1, 3 do
				if getCtc() <= 0 or not State.running then
					break
				end
				local char, hrp = getChar()
				if not hrp then
					break
				end
				hrp.AssemblyLinearVelocity = Vector3.zero
				hrp.CFrame = CFrame.new(part.Position + Vector3.new(0, 6, 0))
				task.wait(0.12)
				char, hrp = getChar()
				if not hrp then
					break
				end
				hrp.AssemblyLinearVelocity = Vector3.zero
				hrp.CFrame = CFrame.new(part.Position)
				task.wait(CONFIG.collectWait)
			end
		end
	end
	return getCash() - before
end

-- Manual pump: a pump pays only while the player is its Operator. Walk (or teleport) up to the
-- pump, fire its "ManualPump" ProximityPrompt (the server then sets the pump's Operator
-- attribute to us), stroke through BaseService.RF.ManualPumpStroke and leave with
-- BaseService.RE.ManualPumpLeave. Without the prompt step every stroke returns nil.
local dryUntil = {}

local function findPumps(ty)
	local list = {}
	local po = ty:FindFirstChild("PurchasedObjects")
	if not po then
		return list
	end
	for _, c in ipairs(po:GetChildren()) do
		if string.match(c.Name, "^Pump%d+$") then
			table.insert(list, c)
		end
	end
	return list
end

-- Best owned pump that is not drying out: the highest BaseCash wins.
local function pickPump(ty)
	local now = os.clock()
	local best, bestPay = nil, -1
	for _, p in ipairs(findPumps(ty)) do
		if not (dryUntil[p] and now < dryUntil[p]) then
			local pay = tonumber(p:GetAttribute("BaseCash")) or 0
			if pay > bestPay then
				best, bestPay = p, pay
			end
		end
	end
	return best
end

local function pumpPrompt(pump)
	for _, d in ipairs(pump:GetDescendants()) do
		if d:IsA("ProximityPrompt") and d.Name == "ManualPump" then
			return d
		end
	end
	return nil
end

-- World position of the pump handle (the prompt sits on an attachment inside the handle).
local function pumpSpot(prompt)
	local parent = prompt.Parent
	if parent and parent:IsA("Attachment") then
		return parent.WorldPosition
	end
	if parent and parent:IsA("BasePart") then
		return parent.Position
	end
	return nil
end

local function leavePump(svc, pump)
	local leave = getRemote(svc, "RE", "ManualPumpLeave")
	if leave then
		pcall(function()
			leave:FireServer(pump)
		end)
	end
end

-- Get next to the pump and fire its prompt so the server makes us the Operator.
local function enterPump(pump)
	if pump:GetAttribute("Operator") == lp.UserId then
		return true
	end
	local prompt = pumpPrompt(pump)
	local spot = prompt and pumpSpot(prompt)
	if not prompt or not spot or type(fireproximityprompt) ~= "function" then
		return false
	end
	local function closeEnough()
		local _, hrp = getChar()
		return hrp ~= nil and (hrp.Position - spot).Magnitude <= 8
	end
	if State.buyMode == "walk" then
		if not closeEnough() then
			State.action = "Walking to pump"
			walkTo(Vector3.new(spot.X, spot.Y - 0.7, spot.Z), closeEnough)
		end
	else
		local _, hrp = getChar()
		if not hrp then
			return false
		end
		hrp.AssemblyLinearVelocity = Vector3.zero
		hrp.CFrame = CFrame.new(spot + Vector3.new(0, 3, 0))
		task.wait(0.3)
	end
	if not closeEnough() then
		return false
	end
	pcall(function()
		fireproximityprompt(prompt)
	end)
	local t0 = os.clock()
	while os.clock() - t0 < 1.5 and State.running do
		if pump:GetAttribute("Operator") == lp.UserId then
			return true
		end
		task.wait(0.1)
	end
	return pump:GetAttribute("Operator") == lp.UserId
end

-- Operate one pump for a number of strokes, then leave it. Returns the CashToCollect gained.
local function pumpStrokes(ty, svc, pump, count)
	local stroke = getRemote(svc, "RF", "ManualPumpStroke")
	if not stroke or not pump then
		return 0
	end
	if not enterPump(pump) then
		return 0
	end
	local c0 = getCtc()
	for _ = 1, count do
		if not State.running then
			break
		end
		if pump:GetAttribute("Operator") ~= lp.UserId and not enterPump(pump) then
			break
		end
		local ok, res = pcall(function()
			return stroke:InvokeServer(pump, true)
		end)
		if ok and type(res) == "table" and res.Dry then
			-- The pump pressure tank is empty: let it refill before using it again.
			dryUntil[pump] = os.clock() + 25
			break
		end
		task.wait(CONFIG.pumpInterval)
	end
	leavePump(svc, pump)
	return getCtc() - c0
end

local function doStrokes(ty, svc, count)
	return pumpStrokes(ty, svc, pickPump(ty), count)
end

---------------------------------------------------------------------------
-- Auto Repair: broken ElectricalBoxes (Power Generator, pumps, ...)
---------------------------------------------------------------------------

-- Repair tries that did not work: box -> os.clock() time until we try it again.
local repairCooldown = {}

-- The repair ProximityPrompt of a broken ElectricalBox: a "RepairPrompt" child (a prompt
-- itself or an ObjectValue pointing at one), or the first ProximityPrompt in the box.
local function repairPromptOf(box)
	local ref = box:FindFirstChild("RepairPrompt")
	if ref then
		if ref:IsA("ProximityPrompt") then
			return ref
		end
		if ref:IsA("ObjectValue") and ref.Value then
			return ref.Value
		end
	end
	for _, d in ipairs(box:GetDescendants()) do
		if d:IsA("ProximityPrompt") then
			return d
		end
	end
	return nil
end

-- Broken ElectricalBoxes in our base, most important first: the Power Generator (without it
-- the whole base has no power), then pumps and money givers, then the rest (doors, ...).
-- Inside a group the nearest one wins.
local function brokenBoxes(ty)
	local list = {}
	local _, hrp = getChar()
	local pos = hrp and hrp.Position
	for _, d in ipairs(CollectionService:GetTagged("ElectricalBox")) do
		if d:IsDescendantOf(ty) and d:GetAttribute("Broken") == true then
			local owner = d.Parent
			local oname = owner and owner.Name or ""
			local tier = 2
			if oname == "Power Generator" then
				tier = 0
			elseif string.match(oname, "^Pump%d+$") or string.find(oname, "CashGiver") or string.find(oname, "MoneyGiver") then
				tier = 1
			end
			local boxPos = d:GetPivot().Position
			local dist = pos and (boxPos - pos).Magnitude or 0
			list[#list + 1] = {
				box = d,
				name = oname ~= "" and oname or "ElectricalBox",
				cost = tonumber(d:GetAttribute("RepairCost")) or 0,
				rank = tier * 1e9 + dist,
				pos = boxPos,
			}
		end
	end
	table.sort(list, function(a, b)
		return a.rank < b.rank
	end)
	return list
end

-- Any broken ElectricalBox left in our base?
local function hasBrokenBox(ty)
	for _, d in ipairs(CollectionService:GetTagged("ElectricalBox")) do
		if d:IsDescendantOf(ty) and d:GetAttribute("Broken") == true then
			return true
		end
	end
	return false
end

-- Go to a broken box and repair it (costs RepairCost Cash). Same as the game's repair
-- button: the box prompt must be enabled and Cash must cover the cost.
local function repairBox(ty, item)
	local box = item.box
	local prompt = repairPromptOf(box)
	if not prompt or not prompt.Enabled or getCash() < item.cost then
		return false
	end
	local spot = item.pos
	local function near()
		local _, hrp = getChar()
		return hrp ~= nil and (hrp.Position - spot).Magnitude <= 8
	end
	State.action = "Repairing " .. item.name
	if State.buyMode == "walk" then
		if not near() then
			walkTo(Vector3.new(spot.X, spot.Y - 0.7, spot.Z), near)
		end
	else
		local _, hrp = getChar()
		if hrp and not near() then
			hrp.AssemblyLinearVelocity = Vector3.zero
			hrp.CFrame = CFrame.new(spot + Vector3.new(0, 3, 0))
			task.wait(0.25)
		end
	end
	if not near() then
		return false
	end
	prompt = repairPromptOf(box)
	if not prompt or not prompt.Enabled then
		return false
	end
	-- Like pressing E on the box, then (if that did nothing) the repair remote the
	-- game's Repair screen button uses.
	if type(fireproximityprompt) == "function" then
		pcall(function()
			fireproximityprompt(prompt)
		end)
	end
	local t0 = os.clock()
	while os.clock() - t0 < 1.2 and box.Parent ~= nil and box:GetAttribute("Broken") == true do
		task.wait(0.1)
	end
	if box:GetAttribute("Broken") == true then
		local remotes = ReplicatedStorage:FindFirstChild("Remotes")
		local ev = remotes and remotes:FindFirstChild("RepairObject")
		if ev and ev:IsA("RemoteEvent") then
			pcall(function()
				ev:FireServer(prompt)
			end)
		end
		t0 = os.clock()
		while os.clock() - t0 < 2 and box.Parent ~= nil and box:GetAttribute("Broken") == true do
			task.wait(0.1)
		end
	end
	return box.Parent ~= nil and box:GetAttribute("Broken") ~= true
end

-- Repair the first broken box we can afford right now. Returns true when it did work.
local function autoRepair(ty, svc)
	if not State.autoRepair then
		return false
	end
	local now = os.clock()
	for _, item in ipairs(brokenBoxes(ty)) do
		local box = item.box
		local waitUntil = repairCooldown[box]
		if not (waitUntil and now < waitUntil) and getCash() >= item.cost then
			local prompt = repairPromptOf(box)
			if prompt and prompt.Enabled then
				if repairBox(ty, item) then
					repairCooldown[box] = nil
					State.lastBuyAt = os.clock()
					print("[TycoonAuto] repaired " .. item.name)
					return true
				end
				repairCooldown[box] = os.clock() + 10
				return false
			end
		end
	end
	return false
end

-- Rank of a button: money givers first (more income), then free Rebirth unlocks, then the
-- rest (guns, decor, ...). Inside each group the nearest button wins, then the lowest price.
local function buttonRank(btn, price, pos)
	local tier = 2
	if btn:GetAttribute("MoneyGiver") then
		tier = 0
	elseif btn:GetAttribute("ButtonType") == "Rebirth" then
		tier = 1
	end
	if pos then
		local grad = btn:FindFirstChild("Gradient", true)
		local dist = ((grad and grad.Position or btn:GetPivot().Position) - pos).Magnitude
		return tier * 1e15 + dist * 1e6 + price
	end
	local ctc = btn:GetAttribute("CountsTowardCompletion") and 0 or 1
	return tier * 1e15 + ctc * 1e9 + price
end

local function isGateOpen(btn)
	local gate = btn:GetAttribute("TimeGateExpiresAt")
	if gate == nil then
		return true
	end
	if type(gate) == "number" then
		return gate <= os.time()
	end
	return true
end

local function getRebirths()
	local ls = lp:FindFirstChild("leaderstats")
	local r = ls and ls:FindFirstChild("Rebirths")
	return r and r.Value or 0
end

-- Rebirth buttons ("1 Rebirth", "3 Rebirths", ...) are free unlocks: touch them once you
-- have enough Rebirths. The needed count is the text on their Price label.
local function getRebirthNeed(btn)
	for _, d in ipairs(btn:GetDescendants()) do
		if d:IsA("TextLabel") and d.Name == "Price" then
			local n = string.match(tostring(d.Text or ""), "(%d+)%s*[Rr]ebirth")
			if n then
				return tonumber(n)
			end
		end
	end
	return nil
end

-- Types the script buys/unlocks itself: Cash buttons (paid with cash) and Rebirth buttons
-- (free unlock once the Rebirths count is high enough, so new things after each Rebirth
-- get unlocked). Gamepass / Group / Reward / Operation buttons are skipped.
local function isOwnedType(btn)
	local kind = btn:GetAttribute("ButtonType")
	return kind == "Cash" or kind == "Rebirth"
end

-- Boat dock buttons: Dock Path and the dock buildings around it (ship, hovercraft and submarine
-- docks). Weapon givers and the Gunship are not part of the docks.
local DOCK_WORDS = { "dock", "ship", "boat", "naval", "hovercraft", "submarine", "harbor" }
local function isDockButton(btn)
	local name = string.lower(btn.Name)
	if string.find(name, "giver", 1, true) or string.find(name, "gunship", 1, true) then
		return false
	end
	for _, word in ipairs(DOCK_WORDS) do
		if string.find(name, word, 1, true) then
			return true
		end
	end
	return false
end

-- Vehicle garage buttons: the vehicle garage buildings and land vehicle upgrades (Vehicle Garage,
-- VehicleGarageUpgrade1/2, Tank Garage, Factory Land Vehicles, Vehicle Operations). Weapon
-- givers and the Gunship are not part of the garage.
local function isVehicleButton(btn)
	local name = string.lower(btn.Name)
	if string.find(name, "giver", 1, true) or string.find(name, "gunship", 1, true) then
		return false
	end
	for _, word in ipairs({ "vehicle", "garage" }) do
		if string.find(name, word, 1, true) then
			return true
		end
	end
	return false
end

-- Can this button be bought/unlocked right now?
local function isBuyable(btn, cash)
	local kind = btn:GetAttribute("ButtonType")
	if kind == "Cash" then
		return (tonumber(btn:GetAttribute("Price")) or 0) <= cash
	elseif kind == "Rebirth" then
		local need = getRebirthNeed(btn)
		return need ~= nil and getRebirths() >= need
	end
	return false
end

-- Best button we can buy or unlock now, or nil. Money givers come first, then Rebirth
-- unlocks, then the rest; inside a group the nearest one to the character wins.
local function pickButton(ty, cash)
	local ub = ty:FindFirstChild("UnpurchasedButtons")
	if not ub then
		return nil
	end
	local char, hrp = getChar()
	local pos = hrp and hrp.Position or nil
	local best, bestRank = nil, math.huge
	local now = os.clock()
	for _, btn in ipairs(ub:GetChildren()) do
		local skipped = (unreachable[btn] ~= nil and now < unreachable[btn]) or (skipUntil[btn] ~= nil and now < skipUntil[btn])
		if not skipped and isOwnedType(btn) and (not State.autoDock or isDockButton(btn)) and (not State.autoGarage or isVehicleButton(btn)) and btn:FindFirstChild("Gradient", true) and isGateOpen(btn) and isBuyable(btn, cash) then
			local price = tonumber(btn:GetAttribute("Price")) or 0
			local r = buttonRank(btn, price, pos)
			if r < bestRank then
				best = btn
				bestRank = r
			end
		end
	end
	return best
end

-- The affordable button that will come off skip soonest, and when. Used to wait for a retry
-- instead of going to the collector while Cash can already buy something.
local function nextRetry(ty, cash)
	local ub = ty:FindFirstChild("UnpurchasedButtons")
	if not ub then
		return nil, nil
	end
	local now = os.clock()
	local bestBtn, bestAt = nil, math.huge
	for _, btn in ipairs(ub:GetChildren()) do
		if isOwnedType(btn) and (not State.autoDock or isDockButton(btn)) and (not State.autoGarage or isVehicleButton(btn)) and btn:FindFirstChild("Gradient", true) and isGateOpen(btn) and isBuyable(btn, cash) then
			for _, at in ipairs({ skipUntil[btn], unreachable[btn] }) do
				if at and at > now and at < bestAt then
					bestBtn, bestAt = btn, at
				end
			end
		end
	end
	return bestBtn, bestAt
end

-- Count buttons that remain, how many of them are Cash or Rebirth buttons, and how many of
-- those the script can buy or unlock right now (affordable with the current Cash, or a Rebirth
-- requirement already met; not on skip; pad present; time gate open).
local function countButtons(ty)
	local remaining, cashButtons, ready = 0, 0, 0
	local ub = ty:FindFirstChild("UnpurchasedButtons")
	if ub then
		local now = os.clock()
		local cash = getCash()
		for _, b in ipairs(ub:GetChildren()) do
			remaining = remaining + 1
			if isOwnedType(b) then
				cashButtons = cashButtons + 1
				local skipped = (unreachable[b] ~= nil and now < unreachable[b]) or (skipUntil[b] ~= nil and now < skipUntil[b])
				if not skipped and b:FindFirstChild("Gradient", true) and isGateOpen(b) and isBuyable(b, cash) then
					ready = ready + 1
				end
			end
		end
	end
	return remaining, cashButtons, ready
end

-- True if a button is left that the script can still buy or unlock at the current Rebirths
-- count: any reachable Cash button, or a Rebirth button whose requirement is already met.
-- Rebirth buttons that need more Rebirths and Gamepass / Reward buttons do not count.
local function hasActionable(ty)
	local ub = ty:FindFirstChild("UnpurchasedButtons")
	if not ub then
		return false
	end
	for _, b in ipairs(ub:GetChildren()) do
		if (unreachable[b] == nil or os.clock() >= unreachable[b]) and b:FindFirstChild("Gradient", true) and isGateOpen(b) then
			local kind = b:GetAttribute("ButtonType")
			if kind == "Cash" then
				return true
			elseif kind == "Rebirth" then
				local need = getRebirthNeed(b)
				if need ~= nil and getRebirths() >= need then
					return true
				end
			end
		end
	end
	return false
end

-- If an affordable button is only on skip, wait for its retry. Returns true when the button is
-- ready again, so the caller should pick it. This keeps the script buying while Cash can
-- already buy something, instead of collecting or buying upgrades.
local function waitForRetry(ty)
	local retryBtn, retryAt = nextRetry(ty, getCash())
	if not retryBtn or not hasActionable(ty) then
		return false
	end
	State.action = "Waiting to retry " .. retryBtn.Name
	while State.running and os.clock() < retryAt do
		task.wait(math.min(0.25, retryAt - os.clock()))
	end
	return State.running
end

---------------------------------------------------------------------------
-- Buy: teleport mode
---------------------------------------------------------------------------

-- Teleport next to the pad, then slide onto it so the server's Touched purchase fires.
local function buyButtonTeleport(btn)
	local g = btn:FindFirstChild("Gradient", true)
	if not g then
		return false
	end
	for _ = 1, 2 do
		for _, off in ipairs(TELEPORT_SIDES) do
			if btn.Parent == nil then
				return true
			end
			if not State.running then
				return false
			end
			local char, hrp = getChar()
			if not hrp then
				return false
			end
			local target = g.Position
			hrp.AssemblyLinearVelocity = Vector3.zero
			hrp.CFrame = CFrame.new(target + off + Vector3.new(0, 2.6, 0))
			task.wait(0.25)
			if btn.Parent == nil then
				return true
			end
			-- push toward the pad to scrape the legs across the Gradient part
			hrp.AssemblyLinearVelocity = Vector3.new(-off.X * 3, 0, -off.Z * 3)
			task.wait(0.45)
			if btn.Parent == nil then
				return true
			end
			-- drop straight onto the pad centre
			hrp.AssemblyLinearVelocity = Vector3.zero
			hrp.CFrame = CFrame.new(target + Vector3.new(0, 2.3, 0))
			task.wait(0.45)
		end
	end
	return btn.Parent == nil
end

---------------------------------------------------------------------------
-- Buy: walk mode (PathfindingService)
---------------------------------------------------------------------------

-- Make the humanoid jump (used for jump waypoints and to get over small obstacles).
local function tryJump(hum)
	pcall(function()
		hum.Jump = true
		local st = hum:GetState()
		if st ~= Enum.HumanoidStateType.Jumping and st ~= Enum.HumanoidStateType.Freefall then
			hum:ChangeState(Enum.HumanoidStateType.Jumping)
		end
	end)
end

-- Follow a pathfinding path to dest. Optionally stops early when check() is true.
-- When stuck it jumps, then sidesteps, then asks for a fresh path.
local function walkPath(dest, check)
	local started = os.clock()
	local sawNoPath = false
	local stuckCount = 0

	local function finished(ok, reason)
		if check and check() then
			return true, "ok"
		end
		return ok, reason
	end

	for _ = 1, CONFIG.walkRetries do
		if not State.running then
			return finished(false, "failed")
		end
		if check and check() then
			return true, "ok"
		end
		local char, hrp, hum = getChar()
		if not hrp or not hum then
			return false, "failed"
		end
		local path = PathfindingService:CreatePath(AGENT_PARAMS)
		local blocked = false
		local conn = path.Blocked:Connect(function()
			blocked = true
		end)
		local computed = pcall(function()
			path:ComputeAsync(hrp.Position, dest)
		end)
		if computed and path.Status == Enum.PathStatus.Success then
			local waypoints = path:GetWaypoints()
			local failed = false
			for i = 2, #waypoints do
				if not State.running or blocked then
					failed = true
					break
				end
				if check and check() then
					conn:Disconnect()
					return true, "ok"
				end
				local _, h, humanoid = getChar()
				if not h or not humanoid or humanoid.Health <= 0 then
					conn:Disconnect()
					return false, "failed"
				end
				local wp = waypoints[i]
				local isJumpWp = wp.Action == Enum.PathWaypointAction.Jump
				local jumpedForWp = false
				humanoid:MoveTo(wp.Position)
				local closest = math.huge
				local lastProgress = os.clock()
				local wpStart = os.clock()
				local stage = 0 -- 0 = walking, 1 = jumped, 2 = sidestepped, 3 = give up this path
				while true do
					if not State.running or blocked then
						failed = true
						break
					end
					if check and check() then
						conn:Disconnect()
						return true, "ok"
					end
					local now = os.clock()
					if now - wpStart > 12 then
						failed = true
						break
					end
					task.wait(0.1)
					local _, root, hum2 = getChar()
					if not root or not hum2 or hum2.Health <= 0 then
						conn:Disconnect()
						return false, "failed"
					end
					local flat = Vector3.new(root.Position.X - wp.Position.X, 0, root.Position.Z - wp.Position.Z).Magnitude
					if flat < closest - 0.15 then
						closest = flat
						lastProgress = os.clock()
						stage = 0
					end
					if flat <= 2.0 then
						break
					end
					-- jump waypoints: jump when close to the gap
					if isJumpWp and not jumpedForWp and flat <= 4 then
						tryJump(hum2)
						jumpedForWp = true
						hum2:MoveTo(wp.Position)
					end
					if os.clock() - lastProgress > 0.9 then
						-- no progress: jump, then sidestep, then recompute the path
						stage = stage + 1
						stuckCount = stuckCount + 1
						lastProgress = os.clock()
						if stage == 1 then
							tryJump(hum2)
							hum2:MoveTo(wp.Position)
						elseif stage == 2 then
							local dir = Vector3.new(wp.Position.X - root.Position.X, 0, wp.Position.Z - root.Position.Z)
							if dir.Magnitude > 0.1 then
								dir = dir.Unit
								local side = Vector3.new(-dir.Z, 0, dir.X) * ((stuckCount % 2 == 0) and 1 or -1)
								hum2:MoveTo(root.Position + side * 3 + dir * 1)
								task.wait(0.35)
								tryJump(hum2)
								hum2:MoveTo(wp.Position)
							end
						else
							failed = true
							break
						end
					end
				end
				if failed then
					break
				end
			end
			conn:Disconnect()
			if check and check() then
				return true, "ok"
			end
			if not failed then
				return true, "ok"
			end
		else
			conn:Disconnect()
			sawNoPath = true
		end
		if os.clock() - started > CONFIG.walkTimeout then
			break
		end
		task.wait(0.25)
	end
	return false, sawNoPath and "nopath" or "failed"
end

-- Walk up (or down) one physical staircase in the player's base.
-- Roblox pathfinding has no route on some upper floors, so this walks to the landing on our
-- floor, then steers straight up (down = true: down) each flight to the next landing.
local function climbStairsOnce(check, down)
	local ty = getTycoon()
	local po = ty and ty:FindFirstChild("PurchasedObjects")
	local _, hrp0 = getChar()
	if not po or not hrp0 then
		return false
	end
	local startY = hrp0.Position.Y
	local feetY = startY - 3
	for _, d in ipairs(po:GetDescendants()) do
		if not State.running then
			return false
		end
		if d:IsA("Model") and string.find(string.lower(d.Name), "stairs") then
			local levels = {}
			for _, c in ipairs(d:GetDescendants()) do
				if c:IsA("BasePart") and c.CanCollide and math.abs(c.CFrame.UpVector.Y) > 0.9 then
					local s = c.Size
					if s.X <= 12 and s.Z <= 12 and s.Y <= 4 then
						local top = c.Position.Y + s.Y / 2
						local lv = nil
						for _, e in ipairs(levels) do
							if math.abs(e.y - top) < 2.5 then
								lv = e
								break
							end
						end
						if not lv then
							lv = { y = top, spots = {} }
							levels[#levels + 1] = lv
						end
						lv.spots[#lv.spots + 1] = c.Position
					end
				end
			end
			table.sort(levels, function(a, b)
				return a.y < b.y
			end)
			local startIndex = nil
			if down then
				for i = 2, #levels do
					if math.abs(levels[i].y - feetY) <= 2.5 then
						startIndex = i
					end
				end
			else
				for i = 1, #levels - 1 do
					if math.abs(levels[i].y - feetY) <= 2.5 then
						startIndex = i
						break
					end
				end
			end
			if startIndex then
				local function nearestSpot(lv, from)
					local bestSpot, bestD = lv.spots[1], math.huge
					for _, s in ipairs(lv.spots) do
						local dd = (s - from).Magnitude
						if dd < bestD then
							bestSpot = s
							bestD = dd
						end
					end
					return bestSpot
				end
				-- Try each spot of the start landing (nearest first) until a path is found.
				local ordered = {}
				for _, s in ipairs(levels[startIndex].spots) do
					ordered[#ordered + 1] = { s = s, d = (s - hrp0.Position).Magnitude }
				end
				table.sort(ordered, function(a, b)
					return a.d < b.d
				end)
				for _, cand in ipairs(ordered) do
					if not State.running or (check and check()) then
						break
					end
					local _, h0 = getChar()
					if not h0 then
						break
					end
					local s0 = cand.s
					local path = PathfindingService:CreatePath(AGENT_PARAMS)
					local computed = pcall(function()
						path:ComputeAsync(h0.Position, Vector3.new(s0.X, levels[startIndex].y + 2.7, s0.Z))
					end)
					if computed and path.Status == Enum.PathStatus.Success then
						local wps = path:GetWaypoints()
						for i = 2, #wps do
							if not State.running or (check and check()) then
								break
							end
							local _, hrp, hum = getChar()
							if not hrp or not hum then
								break
							end
							hum:MoveTo(wps[i].Position)
							if wps[i].Action == Enum.PathWaypointAction.Jump then
								tryJump(hum)
							end
							local t0 = os.clock()
							while os.clock() - t0 < 8 and State.running do
								task.wait(0.1)
								local _, h2 = getChar()
								if not h2 then
									break
								end
								local flat = Vector3.new(h2.Position.X - wps[i].Position.X, 0, h2.Position.Z - wps[i].Position.Z).Magnitude
								if flat <= 2.0 then
									break
								end
							end
						end
						-- Steer straight along each flight to the next landing. A level can have
						-- two landings (two flights); try the reachable/farthest ones first.
						local step = down and -1 or 1
						local i = startIndex + step
						while i >= 1 and i <= #levels and State.running do
							local _, hcur = getChar()
							if not hcur then
								break
							end
							local cands = {}
							for _, s in ipairs(levels[i].spots) do
								local dd = Vector3.new(s.X - hcur.Position.X, 0, s.Z - hcur.Position.Z).Magnitude
								local p2 = PathfindingService:CreatePath(AGENT_PARAMS)
								local okp = pcall(function()
									p2:ComputeAsync(hcur.Position, Vector3.new(s.X, levels[i].y + 2.7, s.Z))
								end)
								local reach = (okp and p2.Status == Enum.PathStatus.Success) and 1 or 0
								cands[#cands + 1] = { s = s, key = reach * 1000 + dd }
							end
							table.sort(cands, function(a, b)
								return a.key > b.key
							end)
							local reached = false
							for _, cand in ipairs(cands) do
								local target = cand.s
								local t0 = os.clock()
								while os.clock() - t0 < 6 and State.running do
									local _, hrp, hum = getChar()
									if not hrp or not hum then
										break
									end
									if down and hrp.Position.Y <= levels[i].y + 3.5 then
										reached = true
										break
									end
									if not down and hrp.Position.Y >= levels[i].y + 2.3 then
										reached = true
										break
									end
									hum:MoveTo(Vector3.new(target.X, target.Y + 3, target.Z))
									task.wait(0.2)
								end
								if reached then
									break
								end
							end
							if not reached then
								break
							end
							i = i + step
						end
						local _, hrp2 = getChar()
						if hrp2 and ((down and hrp2.Position.Y < startY - 4) or (not down and hrp2.Position.Y > startY + 4)) then
							return true
						end
						break
					end
				end
			end
		end
	end
	return false
end

-- Ladders (Climbing state) stop MoveTo from working, so disable climbing while walking.
function walkTo(dest, check)
	local char, hrp, hum = getChar()
	if not hum then
		return false, "failed"
	end
	pcall(function()
		hum:SetStateEnabled(Enum.HumanoidStateType.Climbing, false)
	end)
	-- Destination is on a lower floor: take the stairs down first.
	if hrp and dest.Y < hrp.Position.Y - 8 and not (check and check()) then
		for _ = 1, 5 do
			if not State.running or (check and check()) then
				break
			end
			local _, hc = getChar()
			if not hc or dest.Y >= hc.Position.Y - 8 then
				break
			end
			State.action = "Walking down stairs"
			if not climbStairsOnce(check, true) then
				break
			end
		end
	end
	local ok, res, reason = pcall(walkPath, dest, check)
	-- No route (pads on upper floors, or the collector below us): use the base stairs,
	-- then try the path again.
	if ok and not res and reason == "nopath" then
		for _ = 1, 5 do
			if not State.running or (check and check()) then
				break
			end
			local _, hnow = getChar()
			if not hnow then
				break
			end
			local down = dest.Y < hnow.Position.Y - 5
			State.action = down and "Walking down stairs" or "Climbing stairs"
			local moved = climbStairsOnce(check, down)
			if not moved then
				break
			end
			local ok2, res2, reason2 = pcall(walkPath, dest, check)
			if ok2 then
				res, reason = res2, reason2
				if res or reason ~= "nopath" then
					break
				end
			else
				break
			end
		end
	end
	local _, _, humAfter = getChar()
	if humAfter then
		pcall(function()
			humAfter:SetStateEnabled(Enum.HumanoidStateType.Climbing, true)
		end)
	end
	if ok then
		return res, reason
	end
	getgenv().TycoonAutoLastWalkErr = tostring(res)
	return false, "failed"
end

-- Pathfind to the pad, then step onto it so the server's Touched purchase fires.
local function buyButtonWalk(btn)
	local g = btn:FindFirstChild("Gradient", true)
	if not g then
		return false
	end
	local function done()
		return btn.Parent == nil
	end
	if done() then
		return true
	end
	local target = g.Position
	local padFloor = Vector3.new(target.X, target.Y - 0.7, target.Z)
	local _, reason = walkTo(padFloor, done)
	if done() then
		return true, "ok"
	end
	if reason == "nopath" then
		return false, "nopath"
	end
	-- Final nudge: step straight over the pad centre from wherever we stopped.
	for _ = 1, 2 do
		if not State.running or done() then
			break
		end
		local char, hrp, hum = getChar()
		if not hrp or not hum then
			return false, "failed"
		end
		hum:MoveTo(Vector3.new(target.X, target.Y + 3, target.Z))
		local t0 = os.clock()
		while os.clock() - t0 < 2.5 and State.running and not done() do
			task.wait(0.15)
		end
		if done() then
			return true, "ok"
		end
		char, hrp, hum = getChar()
		if not hrp or not hum then
			return false, "failed"
		end
		local dir = Vector3.new(target.X - hrp.Position.X, 0, target.Z - hrp.Position.Z)
		if dir.Magnitude > 0.1 then
			hum:MoveTo(hrp.Position + dir.Unit * math.min(4, dir.Magnitude))
		end
		task.wait(0.8)
	end
	if done() then
		return true, "ok"
	end
	return false, "stuck"
end

---------------------------------------------------------------------------
-- Stand mode helpers
---------------------------------------------------------------------------

-- Snap back to the saved standing spot after a touch-run.
local function returnToAnchor()
	if State.buyMode ~= "stand" then
		return
	end
	local char, hrp = getChar()
	if not hrp then
		return
	end
	if not State.anchor then
		State.anchor = hrp.CFrame
		return
	end
	if (hrp.Position - State.anchor.Position).Magnitude > 0.6 then
		hrp.AssemblyLinearVelocity = Vector3.zero
		hrp.CFrame = State.anchor
	end
end

-- Stand mode: operate the best owned pump for some strokes, then leave it.
local function standStrokes(ty, svc)
	local pump = pickPump(ty)
	if not pump then
		return 0
	end
	return pumpStrokes(ty, svc, pump, CONFIG.strokesPerCycle)
end

---------------------------------------------------------------------------
-- Upgrades
---------------------------------------------------------------------------

-- Buy a PumpMultiplier upgrade level if the server accepts it.
local function tryUpgrade(svc, cash)
	if cash < 100 then
		return false
	end
	local buy = getRemote(svc, "RF", "BuyButtonUpgrade")
	if not buy then
		return false
	end
	local before = getCash()
	local ok, res = pcall(function()
		return buy:InvokeServer("PumpMultiplier")
	end)
	task.wait(0.2)
	local after = getCash()
	if ok and res == true and after < before then
		return true
	end
	return false
end

---------------------------------------------------------------------------
-- GUI (WindUI: https://github.com/Footagesus/WindUI ; tabs: Auto Farm, Auto Help)
---------------------------------------------------------------------------

-- WindUI (MIT license). Try the latest release first, then the bundle on main.
local WINDUI_URLS = {
	"https://github.com/Footagesus/WindUI/releases/latest/download/main.lua",
	"https://raw.githubusercontent.com/Footagesus/WindUI/refs/heads/main/dist/main.lua",
}
local WINDUI_MIN_BYTES = 500000

local function loadWindUI()
	for _, url in ipairs(WINDUI_URLS) do
		local ok, res = pcall(function()
			local body = game:HttpGet(url)
			if type(body) ~= "string" or #body < WINDUI_MIN_BYTES then
				return nil
			end
			local fn = loadstring(body)
			if not fn then
				return nil
			end
			return fn()
		end)
		if ok and type(res) == "table" and res.CreateWindow then
			return res
		end
	end
	return nil
end

-- WindUI puts its ScreenGuis ("WindUI", "WindUI/Notifications", ...) in gethui() or CoreGui.
local WINDUI_GUI_NAMES = { "WindUI", "WindUI/Notifications", "WindUI/Dropdowns", "WindUI/Tooltips" }
local function uiScreenGuis()
	local out = {}
	local holders = { (gethui and gethui()) or nil, game:GetService("CoreGui"), lp:FindFirstChild("PlayerGui") }
	for _, holder in ipairs(holders) do
		if holder then
			for _, d in ipairs(holder:GetChildren()) do
				if d:IsA("ScreenGui") and table.find(WINDUI_GUI_NAMES, d.Name) then
					out[#out + 1] = d
				end
			end
		end
	end
	return out
end

-- Remove the WindUI screens left by an older run of this script.
for _, d in ipairs(uiScreenGuis()) do
	pcall(function()
		d:Destroy()
	end)
end

local WindUI = loadWindUI()
if not WindUI then
	warn("[WarTycoon] WindUI failed to load. Script stopped.")
	getgenv().TycoonAutoStop = true
	return
end

local Window = WindUI:CreateWindow({
	Title = "War Tycoon Auto",
	Author = "base auto-complete v2",
	Icon = "anchor",
	Folder = "WarTycoonAuto",
	Size = UDim2.fromOffset(560, 460),
	ToggleKey = Enum.KeyCode.LeftControl,
	Theme = "Dark",
	Resizable = true,
	HideSearchBar = true,
	OpenButton = {
		Enabled = true,
		Title = "War Tycoon Auto",
	},
})

local conns = {}
local syncing = false -- true while a setter updates a widget (stops callback loops)

local function comma(n)
	local s = tostring(math.floor(tonumber(n) or 0))
	local k
	repeat
		s, k = string.gsub(s, "^(-?%d+)(%d%d%d)", "%1,%2")
	until k == 0
	return s
end

local MODE_LABEL = { stand = "Stand", teleport = "Teleport", walk = "Walk" }
local LABEL_MODE = { Stand = "stand", Teleport = "teleport", Walk = "walk" }
local MODE_LIST = { "Stand", "Teleport", "Walk" }

local function modeIndex(mode)
	for i, n in ipairs(MODE_LIST) do
		if LABEL_MODE[n] == mode then
			return i
		end
	end
	return 3
end

-- The Dock's ShipSpawner spawns the boats of MountSpawnerContent.Ship (Barracuda, Jetski, ...).
local BOAT_FALLBACK = {
	"Barracuda", "Ekranoplan", "Fairmile", "Independence X", "Jetski", "PG-02", "Pr. 206",
	"Project 1124", "Sigma-Class Corvette", "USS Douglas", "USS Independence", "USS Zumwalt",
	"Visby-Class Corvette",
}

local function boatNames()
	local out = {}
	local cfg = ReplicatedStorage:FindFirstChild("Configurations")
	local content = cfg and cfg:FindFirstChild("Content")
	local msc = content and content:FindFirstChild("MountSpawnerContent")
	local ship = msc and msc:FindFirstChild("Ship")
	local items = {}
	if ship then
		for _, m in ipairs(ship:GetChildren()) do
			if m:IsA("Configuration") then
				items[#items + 1] = { name = m.Name, order = tonumber(m:GetAttribute("LayoutOrder")) or 999 }
			end
		end
	end
	if #items == 0 then
		for _, n in ipairs(BOAT_FALLBACK) do
			items[#items + 1] = { name = n, order = 999 }
		end
	end
	table.sort(items, function(a, b)
		if a.order ~= b.order then
			return a.order < b.order
		end
		return a.name < b.name
	end)
	for _, it in ipairs(items) do
		out[#out + 1] = it.name
	end
	return out
end

local BOAT_LIST = boatNames()
local BOAT_SET = {}
for _, n in ipairs(BOAT_LIST) do
	BOAT_SET[n] = true
end
local function pickBoat()
	if BOAT_SET[State.boat] then
		return State.boat
	end
	if BOAT_SET["Jetski"] then
		return "Jetski"
	end
	return BOAT_LIST[1] or "Jetski"
end
local function boatIndex(name)
	for i, n in ipairs(BOAT_LIST) do
		if n == name then
			return i
		end
	end
	return 1
end
State.boat = pickBoat()

-- Ground vehicles for the Auto Vehicle Help tab (VEH): the land vehicles of MountSpawnerContent
-- (StarterVehicle = the starter buggies, Vehicle = light vehicles, Tank = tanks, StorageConfigs
-- = the KamAZ trucks; the hovercraft category is left out). Boats are the Ship category.
-- VEH.need: Auto Spawn Vehicles must spawn the vehicle now; VEH.list: the dropdown names.
local VEH = {
	need = saved.autoVehicle == true,
	retryAt = 0,
	lastChar = nil,
	lastError = nil,
	refused = nil, -- the last vehicle name that could not spawn, and why
	refusedWhy = nil,
	sitPrinted = false,
	drivePrinted = false,
	throttle = false, -- the script holds the gas of the game's vehicle controller right now
	parked = false, -- the vehicle left the base shield dome: the gas is released and stays off
	parkedPrinted = false,
	SHIELD_MARGIN = 15, -- studs past the dome edge where the vehicle stops
	dome = nil, -- last seen own base shield dome: { ty = tycoon name, pos = centre, radius = studs }
	brakePart = nil, -- vehicle part that carries the hold (BodyVelocity / BodyAngularVelocity)
	brakeBV = nil,
	brakeBA = nil,
	spawnedName = nil, -- the name of the vehicle this tab spawned last
	watched = nil,
	watchConns = {},
	GARAGE_OFFSET = Vector3.new(0, 4, 8), -- where the character waits: next to the SpawnPos
	RETRY_SECONDS = 5,
	RESPAWN_MIN = 1, -- shortest gap between two spawns
	SEAT_WAIT = 3, -- seconds to wait for the game to put the character in the seat
	list = {},
	set = {},
	-- Auto Spawn Vehicles and Auto Spawn Tanks are the same code (VEH.tick). kind: the active
	-- one; kinds: the State field names and the words of each kind.
	kind = "vehicle",
	kinds = {
		vehicle = { auto = "autoVehicle", sit = "vehicleSit", name = "vehicle", status = "vehicleStatus", word = "Vehicle", one = "vehicle", garage = "Vehicle Garage", at = "the Garage", garagePart = "VehicleGarageUpgrade1", partName = "SpawnPos" },
		tank = { auto = "autoTank", sit = "tankSit", name = "tank", status = "tankStatus", word = "Tank", one = "tank", garage = "Tank Garage", at = "the Tank Garage", garagePart = "TankGarageUpgrade1", partName = "CarSpawner" },
	},
}

function VEH.names()
	local out = {}
	local cfg = ReplicatedStorage:FindFirstChild("Configurations")
	local content = cfg and cfg:FindFirstChild("Content")
	local msc = content and content:FindFirstChild("MountSpawnerContent")
	if msc then
		for _, catName in ipairs({ "StarterVehicle", "Vehicle", "Tank", "StorageConfigs" }) do
			local cat = msc:FindFirstChild(catName)
			local items = {}
			if cat then
				for _, m in ipairs(cat:GetChildren()) do
					if m:IsA("Configuration") and m:GetAttribute("PartResourceType") == "Land" then
						items[#items + 1] = { name = m.Name, order = tonumber(m:GetAttribute("LayoutOrder")) or 999 }
					end
				end
			end
			table.sort(items, function(a, b)
				if a.order ~= b.order then
					return a.order < b.order
				end
				return a.name < b.name
			end)
			for _, it in ipairs(items) do
				out[#out + 1] = it.name
			end
		end
	end
	if #out == 0 then
		out[1] = "MRZR Buggy"
	end
	return out
end

VEH.list = VEH.names()
for _, n in ipairs(VEH.list) do
	VEH.set[n] = true
end

function VEH.pick()
	if VEH.set[State.vehicle] then
		return State.vehicle
	end
	if VEH.set["MRZR Buggy"] then
		return "MRZR Buggy"
	end
	return VEH.list[1] or "MRZR Buggy"
end

function VEH.index(name)
	for i, n in ipairs(VEH.list) do
		if n == name then
			return i
		end
	end
	return 1
end
State.vehicle = VEH.pick()

-- Tanks for the Auto Tank Help tab (TANK): every configuration of MountSpawnerContent.Tank (the
-- tanks of the Tank Garage). TANK.list: the dropdown names; TANK.toggle / sit / shield /
-- dropdown / status: the tab widgets. The tank uses the ground mount helper (VEH, kind "tank").
local TANK = {
	tab = nil,
	toggle = nil,
	sit = nil,
	shield = nil,
	dropdown = nil,
	speedSlider = nil,
	status = nil,
	lastStatus = "Off",
	list = {},
	set = {},
}

function TANK.names()
	local out = {}
	local cfg = ReplicatedStorage:FindFirstChild("Configurations")
	local content = cfg and cfg:FindFirstChild("Content")
	local msc = content and content:FindFirstChild("MountSpawnerContent")
	local cat = msc and msc:FindFirstChild("Tank")
	if cat then
		local items = {}
		for _, m in ipairs(cat:GetChildren()) do
			if m:IsA("Configuration") then
				items[#items + 1] = { name = m.Name, order = tonumber(m:GetAttribute("LayoutOrder")) or 999 }
			end
		end
		table.sort(items, function(a, b)
			if a.order ~= b.order then
				return a.order < b.order
			end
			return a.name < b.name
		end)
		for _, it in ipairs(items) do
			out[#out + 1] = it.name
		end
	end
	if #out == 0 then
		out[1] = "M4 Sherman"
	end
	return out
end

TANK.list = TANK.names()
for _, n in ipairs(TANK.list) do
	TANK.set[n] = true
end

function TANK.pick()
	if TANK.set[State.tank] then
		return State.tank
	end
	if TANK.set["M4 Sherman"] then
		return "M4 Sherman"
	end
	return TANK.list[1] or "M4 Sherman"
end

function TANK.index(name)
	for i, n in ipairs(TANK.list) do
		if n == name then
			return i
		end
	end
	return 1
end
State.tank = TANK.pick()

-- Planes for the Auto Plane Help tab (PLANE): every configuration of MountSpawnerContent.Plane
-- (the aircraft of the Plane Hangar). PLANE.need: Auto Spawn Planes must spawn the plane now;
-- PLANE.list: the dropdown names; PLANE.toggle / dropdown / status: the tab widgets.
local PLANE = {
	need = saved.autoPlane == true,
	retryAt = 0,
	lastChar = nil,
	lastError = nil,
	refused = nil,
	refusedWhy = nil,
	spawnedName = nil,
	watched = nil,
	watchConns = {},
	lastStatus = "Off",
	RETRY_SECONDS = 5,
	RESPAWN_MIN = 1, -- shortest gap between two spawns
	list = {},
	set = {},
}

function PLANE.names()
	local out = {}
	local cfg = ReplicatedStorage:FindFirstChild("Configurations")
	local content = cfg and cfg:FindFirstChild("Content")
	local msc = content and content:FindFirstChild("MountSpawnerContent")
	local cat = msc and msc:FindFirstChild("Plane")
	if cat then
		local items = {}
		for _, m in ipairs(cat:GetChildren()) do
			if m:IsA("Configuration") then
				items[#items + 1] = { name = m.Name, order = tonumber(m:GetAttribute("LayoutOrder")) or 999 }
			end
		end
		table.sort(items, function(a, b)
			if a.order ~= b.order then
				return a.order < b.order
			end
			return a.name < b.name
		end)
		for _, it in ipairs(items) do
			out[#out + 1] = it.name
		end
	end
	if #out == 0 then
		out[1] = "P-51 Mustang"
	end
	return out
end

PLANE.list = PLANE.names()
for _, n in ipairs(PLANE.list) do
	PLANE.set[n] = true
end

function PLANE.pick()
	if PLANE.set[State.plane] then
		return State.plane
	end
	if PLANE.set["P-51 Mustang"] then
		return "P-51 Mustang"
	end
	return PLANE.list[1] or "P-51 Mustang"
end

function PLANE.index(name)
	for i, n in ipairs(PLANE.list) do
		if n == name then
			return i
		end
	end
	return 1
end
State.plane = PLANE.pick()

-- Part Crates for the Auto Steal Part Crates tab (PC): the crate models of the bases in
-- Workspace["Game Systems"]["Collectibles Workspace"].PartCrate (names Land_<userId>,
-- Naval_<userId>, Air_<userId>; attribute Owner = player name or roblox_user_<id>).
-- PC.toggle / status: the tab widgets. PC.carried: the crate in the character's hands;
-- PC.retryAt: crate -> time of the next try after a failed pickup; PC.done: crates collected
-- since the toggle went on. The logic is below (PC.tick).
-- PC.toggle / ownerDropdown / kindDropdown / status: the tab widgets. PC.KINDS: the choices
-- of the Crate Type dropdown. PC.ownerNames / PC.ownerLabels: the Player Base dropdown list
-- and label -> Owner attribute; PC.lastOwners: the list text to spot changes.
local PC = {
	toggle = nil,
	ownerDropdown = nil,
	kindDropdown = nil,
	status = nil,
	lastStatus = "Off",
	lastOwners = "",
	ownerNames = {},
	ownerLabels = {},
	carried = nil,
	retryAt = {},
	done = 0,
	KINDS = { "Any", "Air", "Land", "Naval" },
}

function PC.folder()
	local gs = workspace:FindFirstChild("Game Systems")
	local cw = gs and gs:FindFirstChild("Collectibles Workspace")
	return cw and cw:FindFirstChild("PartCrate")
end

-- Crate kind from the model name: Land_<userId> = Land, Naval_<userId> = Naval, Air_<userId> = Air.
function PC.kindOf(model)
	local name = model.Name
	if string.sub(name, 1, 4) == "Air_" then
		return "Air"
	elseif string.sub(name, 1, 5) == "Land_" then
		return "Land"
	elseif string.sub(name, 1, 6) == "Naval_" then
		return "Naval"
	end
	return nil
end

-- Owners (bases with crates) and the labels for the Player Base dropdown: "Any" first, then
-- every other owner (player name, or roblox_user_<id> when that player is not in the server).
-- The chosen owner stays in the list while it has no crate, so the choice is not lost.
function PC.ownersOf()
	local folder = PC.folder()
	local seen, out = {}, {}
	if folder then
		for _, m in ipairs(folder:GetChildren()) do
			local o = m:GetAttribute("Owner")
			if type(o) == "string" and o ~= "" and o ~= lp.Name and not seen[o] then
				seen[o] = true
				out[#out + 1] = o
			end
		end
	end
	if State.stealOwner ~= "" and not seen[State.stealOwner] then
		out[#out + 1] = State.stealOwner
	end
	table.sort(out)
	local list = { "Any" }
	local labels = { Any = "" }
	for _, o in ipairs(out) do
		list[#list + 1] = o
		labels[o] = o
	end
	return list, labels
end

function PC.ownerIndex(list)
	local want = State.stealOwner == "" and "Any" or State.stealOwner
	for i, n in ipairs(list) do
		if n == want then
			return i
		end
	end
	return 1
end

function PC.kindIndex(kind)
	for i, n in ipairs(PC.KINDS) do
		if n == kind then
			return i
		end
	end
	return 1
end

local toggleComplete, toggleRebirth, toggleRespawn, toggleRepair
local buyDropdown, speedSlider
local cashPara, pendingPara, buttonsPara, doingPara
local toggleBoat, toggleSit, toggleDock, boatDropdown, boatStatusPara
local toggleShield, shieldStatusPara, toggleResetDowned
local toggleCollect, collectStatusPara, toggleEsp, espStatusPara
local currentBoat = State.boat
local vui = { lastStatus = "Off" } -- Auto Vehicle Help tab widgets
-- Auto Kill Help tab widgets and state. redo: teleport again now; followAt: next follow-TP
-- time; lastList: the player names the Player dropdown shows now.
local kui = { redo = false, followAt = 0, lastList = "", lastStatus = "Off", FOLLOW_DIST = 12, FOLLOW_GAP = 0.25 }
-- Player ESP (Misc tab): drawing objects per player model, the RenderStepped connection and
-- its widgets. Functions are filled in the Player ESP section below.
local PE = { sets = {}, conn = nil, shown = 0, lastStatus = "Off" }

-- Setters: change State, save the choice, and move the matching widget.

local function setRunning(on)
	on = on and true or false
	State.running = on
	getgenv().TycoonAutoStop = not on
	if on then
		if State.buyMode == "stand" then
			local _, hrp = getChar()
			if hrp then
				State.anchor = hrp.CFrame
			end
		end
		State.action = "Starting..."
	else
		State.action = "Idle"
		-- Auto Buy Dock and Auto Buy Garage run inside Auto Complete. Turning Auto Complete off
		-- ends dock and garage mode too.
		if State.autoDock then
			State.autoDock = false
			saved.autoDock = false
			if toggleDock and not syncing then
				syncing = true
				pcall(toggleDock.Set, toggleDock, false)
				syncing = false
			end
		end
		if State.autoGarage then
			State.autoGarage = false
			saved.autoGarage = false
			if vui.garage and not syncing then
				syncing = true
				pcall(vui.garage.Set, vui.garage, false)
				syncing = false
			end
		end
	end
	if toggleComplete and not syncing then
		syncing = true
		pcall(toggleComplete.Set, toggleComplete, on)
		syncing = false
	end
end

local function setAutoRebirth(on)
	on = on and true or false
	State.autoRebirth = on
	saved.autoRebirth = on
	if toggleRebirth and not syncing then
		syncing = true
		pcall(toggleRebirth.Set, toggleRebirth, on)
		syncing = false
	end
end

local function setAutoRespawn(on)
	on = on and true or false
	State.autoRespawn = on
	saved.autoRespawn = on
	if toggleRespawn and not syncing then
		syncing = true
		pcall(toggleRespawn.Set, toggleRespawn, on)
		syncing = false
	end
end

local function setAutoRepair(on)
	on = on and true or false
	State.autoRepair = on
	saved.autoRepair = on
	if toggleRepair and not syncing then
		syncing = true
		pcall(toggleRepair.Set, toggleRepair, on)
		syncing = false
	end
end

local function setAutoBoat(on)
	on = on and true or false
	State.autoBoat = on
	saved.autoBoat = on
	if on then
		boatNeed = true
		boatRetryAt = 0
	end
	if toggleBoat and not syncing then
		syncing = true
		pcall(toggleBoat.Set, toggleBoat, on)
		syncing = false
	end
end

-- Keep Sitting in the Boat: after Auto Spawn Boats spawns the boat, wait for the game to seat
-- the character in the new boat (about 1.5 s after SpawnMount) and stay in the seat. Turned
-- on while Auto Spawn Boats is on, the boat is spawned again so the character gets seated.
local function setSitInBoat(on)
	on = on and true or false
	State.sitInBoat = on
	saved.sitInBoat = on
	if on and State.autoBoat then
		boatNeed = true
		boatRetryAt = 0
	end
	if toggleSit and not syncing then
		syncing = true
		pcall(toggleSit.Set, toggleSit, on)
		syncing = false
	end
end

-- Auto Spawn Vehicles (Auto Vehicle Help tab): the same for the chosen ground vehicle. The
-- vehicle logic is below (VEH.tick).
function vui.setAutoVehicle(on)
	on = on and true or false
	State.autoVehicle = on
	saved.autoVehicle = on
	if on then
		VEH.need = true
		VEH.retryAt = 0
	end
	if vui.auto and not syncing then
		syncing = true
		pcall(vui.auto.Set, vui.auto, on)
		syncing = false
	end
end

-- Keep Sitting in the Vehicle: after Auto Spawn Vehicles spawns the vehicle, go to the driver
-- seat and fire its Drive prompt, then stay in the seat. Turned off, the character gets out and
-- stands next to the vehicle.
function vui.setVehicleSit(on)
	on = on and true or false
	State.vehicleSit = on
	saved.vehicleSit = on
	if vui.sit and not syncing then
		syncing = true
		pcall(vui.sit.Set, vui.sit, on)
		syncing = false
	end
end

-- Auto Spawn Tanks (Auto Tank Help tab): the tank uses the same ground mount helper (VEH) as
-- the vehicles (kind "tank"): it spawns at the Tank Garage (VEH.tick).
function vui.setAutoTank(on)
	on = on and true or false
	State.autoTank = on
	saved.autoTank = on
	if on then
		VEH.need = true
		VEH.retryAt = 0
	end
	if TANK.toggle and not syncing then
		syncing = true
		pcall(TANK.toggle.Set, TANK.toggle, on)
		syncing = false
	end
end

-- Keep Sitting in the Tank: after Auto Spawn Tanks spawns the tank, go to the driver seat and
-- fire its Drive prompt, then stay in the seat.
function vui.setTankSit(on)
	on = on and true or false
	State.tankSit = on
	saved.tankSit = on
	if TANK.sit and not syncing then
		syncing = true
		pcall(TANK.sit.Set, TANK.sit, on)
		syncing = false
	end
end

function vui.setTank(name)
	if type(name) ~= "string" or not TANK.set[name] then
		return
	end
	State.tank = name
	saved.tank = name
	VEH.need = true
	VEH.retryAt = 0
	if TANK.dropdown and not syncing then
		syncing = true
		pcall(TANK.dropdown.Select, TANK.dropdown, name)
		syncing = false
	end
end

-- Tank Speed (Auto Tank Help tab): the speed cap while the tank drives out of the base
-- shield. Above it the gas is released for a moment, so lower is slower and gentler.
function vui.setTankSpeed(v)
	v = tonumber(v) or State.tankSpeed
	v = math.clamp(math.floor(v + 0.5), 5, 100)
	State.tankSpeed = v
	saved.tankSpeed = v
	if TANK.speedSlider and not syncing then
		syncing = true
		pcall(TANK.speedSlider.Set, TANK.speedSlider, v)
		syncing = false
	end
end

-- Auto Buy Dock is an Auto Farm that buys only the boat dock buttons. It turns Auto Complete
-- on, so the script earns Cash and collects it, but the button picker skips every non-dock button.
local function setAutoDock(on)
	on = on and true or false
	State.autoDock = on
	saved.autoDock = on
	if toggleDock and not syncing then
		syncing = true
		pcall(toggleDock.Set, toggleDock, on)
		syncing = false
	end
	if on then
		if not State.running then
			setRunning(true)
		end
		State.action = "Auto Buy Dock: looking for boat dock buttons"
	elseif State.running then
		State.action = "Starting..."
	end
end

-- Auto Buy Garage is the same Auto Farm for the ground vehicle buttons: it turns Auto Complete
-- on and the button picker skips every button that is not a vehicle garage button.
function vui.setAutoGarage(on)
	on = on and true or false
	State.autoGarage = on
	saved.autoGarage = on
	if vui.garage and not syncing then
		syncing = true
		pcall(vui.garage.Set, vui.garage, on)
		syncing = false
	end
	if on then
		if not State.running then
			setRunning(true)
		end
		State.action = "Auto Buy Garage: looking for vehicle garage buttons"
	elseif State.running then
		State.action = "Starting..."
	end
end

-- Reset Character When Downed: the character is downed while its attribute "Downed" is true
-- (the game checks that attribute in every client script). The game's own "Hold X - Give Up"
-- sets Humanoid.Health = 0 (DownClient), and the script does the same at once.
local function setAutoResetDowned(on)
	on = on and true or false
	State.autoResetDowned = on
	saved.autoResetDowned = on
	if not syncing then
		for _, w in ipairs({ toggleResetDowned, vui.reset }) do
			if w then
				syncing = true
				pcall(w.Set, w, on)
				syncing = false
			end
		end
	end
end

-- Auto Kill Help (Auto Kill Help tab): after death, teleport the character away. With TP to
-- Player off, it goes to the default place: the place typed in the panel ("x, y, z"), or the
-- automatic far-from-base spot (outside every base shield) when the field is empty. With TP to
-- Player on, it goes to the chosen player and stays with them. The game removes the spawn
-- protection (ForceField and ForceFieldCustom) when the character is far from the base. While
-- Auto Kill Help or TP to Player is on, the Auto Farm cycle pauses. The logic is below
-- (killHelpTick).
local function setKillHelp(on)
	on = on and true or false
	State.autoKillHelp = on
	saved.autoKillHelp = on
	kui.redo = true
	if not on and not State.tpPlayer then
		State.killHelpStatus = "Off"
	end
	if kui.toggle and not syncing then
		syncing = true
		pcall(kui.toggle.Set, kui.toggle, on)
		syncing = false
	end
end

-- Other players in the server, sorted by name.
kui.names = function()
	local out = {}
	for _, pl in ipairs(Players:GetPlayers()) do
		if pl ~= lp then
			out[#out + 1] = pl.Name
		end
	end
	table.sort(out)
	return out
end

-- The chosen player when still in the server, else the first other player ("" if alone).
kui.pickTarget = function(list)
	if table.find(list, State.tpPlayerName) then
		return State.tpPlayerName
	end
	if #list > 0 then
		return list[1]
	end
	return ""
end

-- TP to Player: on = teleport to the chosen player after death and stay with them; off = the
-- default place. The teleport runs at once when the toggle changes.
kui.setTpPlayer = function(on)
	on = on and true or false
	State.tpPlayer = on
	saved.tpPlayer = on
	kui.redo = true
	if not on and not State.autoKillHelp then
		State.killHelpStatus = "Off"
	end
	if kui.tp and not syncing then
		syncing = true
		pcall(kui.tp.Set, kui.tp, on)
		syncing = false
	end
end

-- Player to TP to (dropdown choice).
kui.setTpTarget = function(name)
	if type(name) ~= "string" or name == "" then
		return
	end
	State.tpPlayerName = name
	saved.tpPlayerName = name
	kui.redo = true
end

-- Default place: "x, y, z". Empty text = the automatic far-from-base spot.
kui.setTpDefault = function(text)
	text = string.gsub(tostring(text or ""), "^%s+", "")
	text = string.gsub(text, "%s+$", "")
	if text == "" then
		State.tpDefaultPlace = ""
		saved.tpDefaultPlace = ""
		kui.redo = true
		return
	end
	local x, y, z = string.match(text, "^([%-%d%.]+)[%s,]+([%-%d%.]+)[%s,]+([%-%d%.]+)$")
	x, y, z = tonumber(x), tonumber(y), tonumber(z)
	if not x or not y or not z then
		-- Not three numbers: keep the text in the field (the status tells what is wrong) and
		-- use the far-from-base spot.
		State.tpDefaultPlace = text
		saved.tpDefaultPlace = text
		kui.redo = true
		return
	end
	State.tpDefaultPlace = string.format("%d, %d, %d", math.floor(x), math.floor(y), math.floor(z))
	saved.tpDefaultPlace = State.tpDefaultPlace
	kui.redo = true
end

-- Button in the Auto Kill Help tab: put the character's current position into Default Place.
kui.useMyPos = function()
	local _, hrp = getChar()
	if not hrp then
		State.killHelpStatus = "No character position."
		return
	end
	local p = hrp.Position
	local text = string.format("%d, %d, %d", math.floor(p.X), math.floor(p.Y), math.floor(p.Z))
	kui.setTpDefault(text)
	if kui.place and not syncing then
		syncing = true
		pcall(kui.place.Set, kui.place, text)
		syncing = false
	end
end

-- Auto Collect (Misc tab): teleport to each Cosmic Fragment and pick it up. The collect
-- logic is below (collectTick).
local function setAutoCollect(on)
	on = on and true or false
	State.autoCollect = on
	saved.autoCollect = on
	if not on then
		State.collectStatus = "Off"
	end
	if toggleCollect and not syncing then
		syncing = true
		pcall(toggleCollect.Set, toggleCollect, on)
		syncing = false
	end
end

-- Auto Steal Part Crates (Auto Steal Part Crates tab): teleport to Part Crates of other
-- bases, pick them up and drop them in the own factory for parts. The logic is below (PC.tick).
PC.set = function(on)
	on = on and true or false
	State.autoStealCrates = on
	saved.autoStealCrates = on
	if on then
		PC.done = 0
	else
		PC.carried = nil
		State.stealStatus = "Off"
		if State.running and string.sub(State.action, 1, 6) == "Steal:" then
			State.action = "Starting..."
		end
	end
	if PC.toggle and not syncing then
		syncing = true
		pcall(PC.toggle.Set, PC.toggle, on)
		syncing = false
	end
end

-- Player Base dropdown: steal only from this owner's base ("Any" = every other base).
PC.setOwner = function(choice)
	if type(choice) ~= "string" then
		return
	end
	local key = choice == "Any" and "" or choice
	State.stealOwner = key
	saved.stealOwner = key
	if PC.ownerDropdown and not syncing then
		syncing = true
		pcall(PC.ownerDropdown.Select, PC.ownerDropdown, choice)
		syncing = false
	end
end

-- Crate Type dropdown: "Any", "Air", "Land" or "Naval".
PC.setKind = function(choice)
	if type(choice) ~= "string" then
		return
	end
	local known = false
	for _, n in ipairs(PC.KINDS) do
		if n == choice then
			known = true
		end
	end
	if not known then
		return
	end
	State.stealKind = choice
	saved.stealKind = choice
	if PC.kindDropdown and not syncing then
		syncing = true
		pcall(PC.kindDropdown.Select, PC.kindDropdown, choice)
		syncing = false
	end
end

-- ESP (Misc tab): highlight the Cosmic Fragments (espTick, beside collectTick).
local function setEspFragments(on)
	on = on and true or false
	State.espFragments = on
	saved.espFragments = on
	if not on then
		State.espStatus = "Off"
	end
	if toggleEsp and not syncing then
		syncing = true
		pcall(toggleEsp.Set, toggleEsp, on)
		syncing = false
	end
end

-- Player ESP (Misc tab): boxes, health bars, display names and distances over the other
-- players, with the executor's Drawing library (PE.start / PE.stop / PE.frame, below).
PE.set = function(on)
	on = on and true or false
	State.espPlayers = on
	saved.espPlayers = on
	if on then
		PE.start()
	else
		PE.stop()
	end
	if PE.toggle and not syncing then
		syncing = true
		pcall(PE.toggle.Set, PE.toggle, on)
		syncing = false
	end
end

-- Turn Off Shield with Auto Help: when on, the base shield is turned off while an Auto Help
-- function (Auto Spawn Boats or Auto Buy Dock) is on. It does not turn the shield back on.
local function setShieldOff(on)
	on = on and true or false
	State.shieldOff = on
	saved.shieldOff = on
	shieldRetryAt = 0
	if not syncing then
		for _, w in ipairs({ toggleShield, vui.shield, TANK.shield, PLANE.shield }) do
			if w then
				syncing = true
				pcall(w.Set, w, on)
				syncing = false
			end
		end
	end
end

-- Turn Off C-RAM with Auto Help (Auto Plane Help tab): when on, the base C-RAM is turned off
-- (its Disable prompt) while Auto Spawn Planes is on. It does not turn the C-RAM back on.
-- PLANE.cramRetryAt / PLANE.cramBusy: retry time after a failed try and the busy flag.
PLANE.cramRetryAt = 0
PLANE.cramBusy = false
PLANE.setCramOff = function(on)
	on = on and true or false
	State.cramOff = on
	saved.cramOff = on
	PLANE.cramRetryAt = 0
	if PLANE.cram and not syncing then
		syncing = true
		pcall(PLANE.cram.Set, PLANE.cram, on)
		syncing = false
	end
end

local function setBoat(name)
	if type(name) ~= "string" or not BOAT_SET[name] then
		return
	end
	State.boat = name
	saved.boat = name
	boatNeed = true
	boatRetryAt = 0
	if boatDropdown and not syncing then
		syncing = true
		pcall(boatDropdown.Select, boatDropdown, name)
		syncing = false
	end
end

function vui.setVehicle(name)
	if type(name) ~= "string" or not VEH.set[name] then
		return
	end
	State.vehicle = name
	saved.vehicle = name
	VEH.need = true
	VEH.retryAt = 0
	if vui.dropdown and not syncing then
		syncing = true
		pcall(vui.dropdown.Select, vui.dropdown, name)
		syncing = false
	end
end

-- Auto Spawn Planes (Auto Plane Help tab): the same for the chosen plane. The plane logic is
-- below (planeTick); the plane is never driven or sat in.
function vui.setAutoPlane(on)
	on = on and true or false
	State.autoPlane = on
	saved.autoPlane = on
	if on then
		PLANE.need = true
		PLANE.retryAt = 0
	end
	if PLANE.toggle and not syncing then
		syncing = true
		pcall(PLANE.toggle.Set, PLANE.toggle, on)
		syncing = false
	end
end

function vui.setPlane(name)
	if type(name) ~= "string" or not PLANE.set[name] then
		return
	end
	State.plane = name
	saved.plane = name
	PLANE.need = true
	PLANE.retryAt = 0
	if PLANE.dropdown and not syncing then
		syncing = true
		pcall(PLANE.dropdown.Select, PLANE.dropdown, name)
		syncing = false
	end
end

-- Vehicle Speed (Auto Vehicle Help tab): the speed cap while the vehicle drives out of the
-- base shield. Above it the gas is released for a moment, so lower is slower and gentler.
function vui.setVehicleSpeed(v)
	v = tonumber(v) or State.vehicleSpeed
	v = math.clamp(math.floor(v + 0.5), 5, 100)
	State.vehicleSpeed = v
	saved.vehicleSpeed = v
	if vui.speedSlider and not syncing then
		syncing = true
		pcall(vui.speedSlider.Set, vui.speedSlider, v)
		syncing = false
	end
end

local function setBuyMode(mode)
	State.buyMode = mode
	saved.buyMode = mode
	if mode == "stand" then
		local _, hrp = getChar()
		if hrp then
			State.anchor = hrp.CFrame
		end
	end
	if buyDropdown and not syncing and MODE_LABEL[mode] then
		syncing = true
		pcall(buyDropdown.Select, buyDropdown, MODE_LABEL[mode])
		syncing = false
	end
end

local function setWalkSpeed(v)
	v = tonumber(v) or State.walkSpeed
	v = math.clamp(math.floor(v + 0.5), 1, 1000)
	State.walkSpeed = v
	saved.walkSpeed = v
	local _, _, hum = getChar()
	if hum then
		pcall(function()
			hum.WalkSpeed = v
		end)
	end
	if speedSlider and not syncing then
		syncing = true
		pcall(speedSlider.Set, speedSlider, v)
		syncing = false
	end
end

---------------------------------------------------------------------------
-- Tab: Auto Farm
---------------------------------------------------------------------------

local farm = Window:Tab({ Title = "Auto Farm", Icon = "star" })

farm:Section({ Title = "Auto Farm" })

toggleComplete = farm:Toggle({
	Title = "Auto Complete",
	Desc = "Buy buttons, collect cash, pump and upgrade",
	Value = State.running,
	Callback = function(v)
		if not syncing then
			setRunning(v)
		end
	end,
})

toggleRebirth = farm:Toggle({
	Title = "Auto Rebirth",
	Desc = "Rebirth when the base is complete",
	Value = State.autoRebirth,
	Callback = function(v)
		if not syncing then
			setAutoRebirth(v)
		end
	end,
})

toggleRespawn = farm:Toggle({
	Title = "Auto Respawn",
	Desc = "Press SKIP right after death",
	Value = State.autoRespawn,
	Callback = function(v)
		if not syncing then
			setAutoRespawn(v)
		end
	end,
})

toggleRepair = farm:Toggle({
	Title = "Auto Repair",
	Desc = "Fix broken generators",
	Value = State.autoRepair,
	Callback = function(v)
		if not syncing then
			setAutoRepair(v)
		end
	end,
})

farm:Section({ Title = "Buy Method" })

buyDropdown = farm:Dropdown({
	Title = "Buy Method",
	Desc = "Stand: fast, one spot. Teleport: jump to button. Walk: pathfinding",
	Values = MODE_LIST,
	Value = modeIndex(State.buyMode),
	Callback = function(choice)
		if not syncing then
			local mode = LABEL_MODE[choice]
			if mode then
				setBuyMode(mode)
			end
		end
	end,
})

farm:Section({ Title = "Movement" })

speedSlider = farm:Slider({
	Title = "Walk Speed",
	Desc = "1 to 1000. Keeps the speed after respawn",
	Step = 1,
	Value = {
		Min = 1,
		Max = 1000,
		Default = State.walkSpeed,
	},
	Callback = function(v)
		if not syncing then
			setWalkSpeed(v)
		end
	end,
})

farm:Section({ Title = "Status" })

cashPara = farm:Paragraph({ Title = "Cash", Desc = "$0" })
pendingPara = farm:Paragraph({ Title = "Pending", Desc = "$0" })
buttonsPara = farm:Paragraph({ Title = "Buttons", Desc = "0 buyable now / 0 left" })
doingPara = farm:Paragraph({ Title = "Doing", Desc = "Idle" })

---------------------------------------------------------------------------
-- Tab: Auto Help
---------------------------------------------------------------------------

local help = Window:Tab({ Title = "Auto Boat Help", Icon = "circle-help" })

help:Section({ Title = "Auto Boat Help" })

toggleBoat = help:Toggle({
	Title = "Auto Spawn Boats",
	Desc = "Go to the boat spawner and spawn the chosen boat. Spawns it again after respawn or when it is destroyed",
	Value = State.autoBoat,
	Callback = function(v)
		if not syncing then
				setAutoBoat(v)
			end
		end,
})

toggleSit = help:Toggle({
	Title = "Keep Sitting in the Boat",
	Desc = "After Auto Spawn Boats spawns the boat, stay in the seat and drive the boat out of the base shield, then stop (real driving with the boat controls of the game, no teleporting). Turn it off to jump out and stand on the dock",
	Value = State.sitInBoat,
	Callback = function(v)
		if not syncing then
			setSitInBoat(v)
		end
	end,
})

toggleDock = help:Toggle({
	Title = "Auto Buy Dock",
	Desc = "Auto Farm for the boat docks only: earns Cash and buys Dock Path, ship, hovercraft and submarine dock buttons",
	Value = State.autoDock,
	Callback = function(v)
		if not syncing then
			setAutoDock(v)
		end
	end,
})

toggleShield = help:Toggle({
	Title = "Turn Off Shield with Auto Help",
	Desc = "While Auto Spawn Boats or Auto Buy Dock is on, turn the base shield off. It does not turn the shield back on",
	Value = State.shieldOff,
	Callback = function(v)
		if not syncing then
			setShieldOff(v)
		end
	end,
})

toggleResetDowned = help:Toggle({
	Title = "Reset Character When Downed",
	Desc = "When you are downed, reset the character at once (same as Hold X - Give Up). It does not use Revive",
	Value = State.autoResetDowned,
	Callback = function(v)
		if not syncing then
			setAutoResetDowned(v)
		end
	end,
})

boatDropdown = help:Dropdown({
	Title = "Boat",
	Desc = "Boat to spawn at the Dock's ShipSpawner",
	Values = BOAT_LIST,
	Value = boatIndex(currentBoat),
	Callback = function(choice)
		if not syncing and BOAT_SET[choice] then
			setBoat(choice)
		end
	end,
})

boatStatusPara = help:Paragraph({ Title = "Boat status", Desc = "Off" })

shieldStatusPara = help:Paragraph({ Title = "Shield status", Desc = "Off" })

---------------------------------------------------------------------------
-- Tab: Misc
---------------------------------------------------------------------------

local misc = Window:Tab({ Title = "Misc", Icon = "wrench" })

misc:Section({ Title = "Misc" })

toggleCollect = misc:Toggle({
	Title = "Auto Collect",
	Desc = "Teleport to every Cosmic Fragment around the map and pick it up, for the Collect 15 Cosmic Fragments task and Research Points. Auto Farm pauses while it is on",
	Value = State.autoCollect,
	Callback = function(v)
		if not syncing then
			setAutoCollect(v)
		end
	end,
})

collectStatusPara = misc:Paragraph({ Title = "Collect status", Desc = "Off" })

toggleEsp = misc:Toggle({
	Title = "ESP",
	Desc = "Highlight the Cosmic Fragments around the map, also through walls",
	Value = State.espFragments,
	Callback = function(v)
		if not syncing then
			setEspFragments(v)
		end
	end,
})

espStatusPara = misc:Paragraph({ Title = "ESP status", Desc = "Off" })

misc:Section({ Title = "Player ESP" })

PE.toggle = misc:Toggle({
	Title = "Player ESP",
	Desc = "Draw a box, health bar, name and distance over every other player on screen. The name is the player's display name, not the username",
	Value = State.espPlayers,
	Callback = function(v)
		if not syncing then
			PE.set(v)
		end
	end,
})

PE.status = misc:Paragraph({ Title = "Player ESP status", Desc = "Off" })

---------------------------------------------------------------------------
-- Tab: Auto Vehicle Help
---------------------------------------------------------------------------

vui.tab = Window:Tab({ Title = "Auto Vehicle Help", Icon = "car" })

vui.tab:Section({ Title = "Auto Vehicle Help" })

vui.auto = vui.tab:Toggle({
	Title = "Auto Spawn Vehicles",
	Desc = "Go to the Vehicle Garage and spawn the chosen ground vehicle. Spawns it again after respawn or when it is destroyed. With Keep Sitting on, the character sits in it and drives it out of the base shield, then stops there",
	Value = State.autoVehicle,
	Callback = function(v)
		if not syncing then
			vui.setAutoVehicle(v)
		end
	end,
})

vui.sit = vui.tab:Toggle({
	Title = "Keep Sitting in the Vehicle",
	Desc = "After Auto Spawn Vehicles spawns the vehicle, sit in the driver seat and drive it forward out of the base shield, then stop (real driving with the gas of the game's vehicle, no teleporting). Turn it off to get out and stand next to the vehicle",
	Value = State.vehicleSit,
	Callback = function(v)
		if not syncing then
			vui.setVehicleSit(v)
		end
	end,
})

vui.garage = vui.tab:Toggle({
	Title = "Auto Buy Garage",
	Desc = "Auto Farm for the vehicle garage only: earns Cash and buys the vehicle and garage buttons (Vehicle Garage, Tank Garage, Factory Land Vehicles)",
	Value = State.autoGarage,
	Callback = function(v)
		if not syncing then
			vui.setAutoGarage(v)
		end
	end,
})

vui.shield = vui.tab:Toggle({
	Title = "Turn Off Shield with Auto Help",
	Desc = "While Auto Spawn Vehicles or Auto Buy Garage is on, turn the base shield off. It does not turn the shield back on",
	Value = State.shieldOff,
	Callback = function(v)
		if not syncing then
			setShieldOff(v)
		end
	end,
})

vui.reset = vui.tab:Toggle({
	Title = "Reset Character When Downed",
	Desc = "When you are downed, reset the character at once (same as Hold X - Give Up). It does not use Revive",
	Value = State.autoResetDowned,
	Callback = function(v)
		if not syncing then
			setAutoResetDowned(v)
		end
	end,
})

vui.dropdown = vui.tab:Dropdown({
	Title = "Vehicle",
	Desc = "Ground vehicle to spawn at the Vehicle Garage",
	Values = VEH.list,
	Value = VEH.index(State.vehicle),
	Callback = function(choice)
		if not syncing and VEH.set[choice] then
			vui.setVehicle(choice)
		end
	end,
})

vui.speedSlider = vui.tab:Slider({
	Title = "Vehicle Speed",
	Desc = "5 to 100 studs/s. How fast the vehicle drives out of the base shield. Lower is slower and gentler",
	Step = 1,
	Value = {
		Min = 5,
		Max = 100,
		Default = State.vehicleSpeed,
	},
	Callback = function(v)
		if not syncing then
			vui.setVehicleSpeed(v)
		end
	end,
})

vui.status = vui.tab:Paragraph({ Title = "Vehicle status", Desc = "Off" })

vui.shieldStatus = vui.tab:Paragraph({ Title = "Shield status", Desc = "Off" })

---------------------------------------------------------------------------
-- Tab: Auto Tank Help
---------------------------------------------------------------------------

TANK.tab = Window:Tab({ Title = "Auto Tank Help", Icon = "shield" })

TANK.tab:Section({ Title = "Auto Tank Help" })

TANK.toggle = TANK.tab:Toggle({
	Title = "Auto Spawn Tanks",
	Desc = "Go to the Tank Garage and spawn the chosen tank. Spawns it again after respawn or when it is destroyed. With Keep Sitting on, the character sits in it and drives it out of the base shield, then stops there",
	Value = State.autoTank,
	Callback = function(v)
		if not syncing then
			vui.setAutoTank(v)
		end
	end,
})

TANK.sit = TANK.tab:Toggle({
	Title = "Keep Sitting in the Tank",
	Desc = "After Auto Spawn Tanks spawns the tank, sit in the driver seat and drive it forward out of the base shield, then stop (real driving with the gas of the game's tank, no teleporting). Turn it off to get out and stand next to the tank",
	Value = State.tankSit,
	Callback = function(v)
		if not syncing then
			vui.setTankSit(v)
		end
	end,
})

TANK.shield = TANK.tab:Toggle({
	Title = "Turn Off Shield with Auto Help",
	Desc = "While Auto Spawn Tanks is on, turn the base shield off. It does not turn the shield back on",
	Value = State.shieldOff,
	Callback = function(v)
		if not syncing then
			setShieldOff(v)
		end
	end,
})

TANK.dropdown = TANK.tab:Dropdown({
	Title = "Tank",
	Desc = "Tank to spawn at the Tank Garage",
	Values = TANK.list,
	Value = TANK.index(State.tank),
	Callback = function(choice)
		if not syncing and TANK.set[choice] then
			vui.setTank(choice)
		end
	end,
})

TANK.speedSlider = TANK.tab:Slider({
	Title = "Tank Speed",
	Desc = "5 to 100 studs/s. How fast the tank drives out of the base shield. Lower is slower and gentler",
	Step = 1,
	Value = {
		Min = 5,
		Max = 100,
		Default = State.tankSpeed,
	},
	Callback = function(v)
		if not syncing then
			vui.setTankSpeed(v)
		end
	end,
})

TANK.status = TANK.tab:Paragraph({ Title = "Tank status", Desc = "Off" })

---------------------------------------------------------------------------
-- Tab: Auto Plane Help
---------------------------------------------------------------------------

PLANE.tab = Window:Tab({ Title = "Auto Plane Help", Icon = "plane" })

PLANE.tab:Section({ Title = "Auto Plane Help" })

PLANE.toggle = PLANE.tab:Toggle({
	Title = "Auto Spawn Planes",
	Desc = "Go to the Plane Hangar and spawn the chosen plane. Spawns it again after respawn or when it is destroyed. The plane is not driven",
	Value = State.autoPlane,
	Callback = function(v)
		if not syncing then
			vui.setAutoPlane(v)
		end
	end,
})

PLANE.shield = PLANE.tab:Toggle({
	Title = "Turn Off Shield with Auto Help",
	Desc = "While Auto Spawn Planes is on, turn the base shield off. It does not turn the shield back on",
	Value = State.shieldOff,
	Callback = function(v)
		if not syncing then
			setShieldOff(v)
		end
	end,
})

PLANE.cram = PLANE.tab:Toggle({
	Title = "Turn Off C-RAM with Auto Help",
	Desc = "While Auto Spawn Planes is on, turn the base C-RAM off (hold its Disable prompt). It does not turn the C-RAM back on",
	Value = State.cramOff,
	Callback = function(v)
		if not syncing then
			PLANE.setCramOff(v)
		end
	end,
})

PLANE.dropdown = PLANE.tab:Dropdown({
	Title = "Plane",
	Desc = "Plane to spawn at the Plane Hangar",
	Values = PLANE.list,
	Value = PLANE.index(State.plane),
	Callback = function(choice)
		if not syncing and PLANE.set[choice] then
			vui.setPlane(choice)
		end
	end,
})

PLANE.status = PLANE.tab:Paragraph({ Title = "Plane status", Desc = "Off" })

PLANE.cramPara = PLANE.tab:Paragraph({ Title = "C-RAM status", Desc = "Off" })

---------------------------------------------------------------------------
-- Tab: Auto Steal Part Crates
---------------------------------------------------------------------------

PC.tab = Window:Tab({ Title = "Auto Steal Part Crates", Icon = "package" })

PC.tab:Section({ Title = "Auto Steal Part Crates" })

PC.toggle = PC.tab:Toggle({
	Title = "Auto Steal Part Crates",
	Desc = "Teleport to the Part Crates of other bases, pick them up and drop them in your own factory to turn them into parts. One crate at a time. It waits when your factory has no room for a full crate. Auto Farm pauses while it is on",
	Value = State.autoStealCrates,
	Callback = function(v)
		if not syncing then
			PC.set(v)
		end
	end,
})

PC.ownerNames, PC.ownerLabels = PC.ownersOf()
PC.lastOwners = table.concat(PC.ownerNames, ",")

PC.ownerDropdown = PC.tab:Dropdown({
	Title = "Player Base",
	Desc = "Steal Part Crates only from this player's base. Any = every other base with Part Crates",
	Values = PC.ownerNames,
	Value = PC.ownerIndex(PC.ownerNames),
	Callback = function(choice)
		if not syncing then
			PC.setOwner(choice)
		end
	end,
})

PC.kindDropdown = PC.tab:Dropdown({
	Title = "Crate Type",
	Desc = "Steal only this type of Part Crate. Any = Air, Land and Naval",
	Values = PC.KINDS,
	Value = PC.kindIndex(State.stealKind),
	Callback = function(choice)
		if not syncing then
			PC.setKind(choice)
		end
	end,
})

PC.status = PC.tab:Paragraph({ Title = "Steal status", Desc = "Off" })

---------------------------------------------------------------------------
-- Tab: Auto Kill Help
---------------------------------------------------------------------------

kui.tab = Window:Tab({ Title = "Auto Kill Help", Icon = "skull" })

kui.tab:Section({ Title = "Auto Kill Help" })

kui.toggle = kui.tab:Toggle({
	Title = "Teleport Far From Base After Death",
	Desc = "After you respawn, teleport out of the shield, so the spawn protection goes away fast. With Turn Off Shield with Auto Help off (the shield stays on), the character goes just outside the shield; otherwise far from the base. When downed, resets the character, then teleports again after respawn. It teleports to the default place below, or to the chosen player when TP to Player is on. Auto Farm pauses while it is on",
	Value = State.autoKillHelp,
	Callback = function(v)
		if not syncing then
			setKillHelp(v)
		end
	end,
})

kui.tp = kui.tab:Toggle({
	Title = "TP to Player",
	Desc = "Keep teleporting to the chosen player after every death, and stay with them. When it is off, the character teleports to the default place",
	Value = State.tpPlayer,
	Callback = function(v)
		if not syncing then
			kui.setTpPlayer(v)
		end
	end,
})

kui.playerNames = kui.names()
kui.lastList = table.concat(kui.playerNames, ",")

kui.player = kui.tab:Dropdown({
	Title = "Player",
	Desc = "Player to teleport to when TP to Player is on",
	Values = kui.playerNames,
	Value = kui.pickTarget(kui.playerNames),
	Callback = function(choice)
		if not syncing and type(choice) == "string" then
			kui.setTpTarget(choice)
		end
	end,
})

kui.place = kui.tab:Input({
	Title = "Default Place",
	Desc = "Where to teleport after death when TP to Player is off: x, y, z. Leave it empty for the spot outside the base shield: just outside the shield when the shield stays on, else far from the base",
	Placeholder = "x, y, z (empty = outside the shield)",
	Value = State.tpDefaultPlace,
	Callback = function(text)
		if not syncing and text ~= State.tpDefaultPlace then
			kui.setTpDefault(text)
		end
	end,
})

kui.tab:Button({
	Title = "Use My Position",
	Desc = "Put your current position into Default Place",
	Callback = function()
		if not syncing then
			kui.useMyPos()
		end
	end,
})

kui.status = kui.tab:Paragraph({ Title = "Kill help status", Desc = "Off" })


---------------------------------------------------------------------------
-- Live status
---------------------------------------------------------------------------

local lastRefresh = 0
local lastCash, lastPending, lastButtons, lastDoing, lastBoatStatus, lastShieldStatus = "", "", "", "", "Off", "Off"
local lastCollectStatus, lastEspStatus = "Off", "Off"
conns[#conns + 1] = RunService.Heartbeat:Connect(function()
	local now = os.clock()
	if now - lastRefresh < 0.15 then
		return
	end
	lastRefresh = now
	local ty = getTycoon()
	local remaining, ready = 0, 0
	if ty then
		remaining, _, ready = countButtons(ty)
	end
	-- Keep the chosen speed applied, including after a respawn.
	local _, _, hum = getChar()
	if hum and math.abs(hum.WalkSpeed - State.walkSpeed) > 0.01 then
		pcall(function()
			hum.WalkSpeed = State.walkSpeed
		end)
	end
	local cashText = "$" .. comma(getCash())
	local pendingText = "$" .. comma(getCtc())
	local buttonsText = string.format("%d buyable now / %d left", ready, remaining)
	if cashText ~= lastCash then
		lastCash = cashText
		cashPara:SetDesc(cashText)
	end
	if pendingText ~= lastPending then
		lastPending = pendingText
		pendingPara:SetDesc(pendingText)
	end
	if buttonsText ~= lastButtons then
		lastButtons = buttonsText
		buttonsPara:SetDesc(buttonsText)
	end
	if State.action ~= lastDoing then
		lastDoing = State.action
		doingPara:SetDesc(State.action)
	end
	if State.boatStatus ~= lastBoatStatus then
		lastBoatStatus = State.boatStatus
		boatStatusPara:SetDesc(State.boatStatus)
	end
	if State.shieldStatus ~= lastShieldStatus then
		lastShieldStatus = State.shieldStatus
		shieldStatusPara:SetDesc(State.shieldStatus)
		vui.shieldStatus:SetDesc(State.shieldStatus)
	end
	if State.vehicleStatus ~= vui.lastStatus then
		vui.lastStatus = State.vehicleStatus
		vui.status:SetDesc(State.vehicleStatus)
	end
	if State.killHelpStatus ~= kui.lastStatus then
		kui.lastStatus = State.killHelpStatus
		kui.status:SetDesc(State.killHelpStatus)
	end
	if State.planeStatus ~= PLANE.lastStatus then
		PLANE.lastStatus = State.planeStatus
		PLANE.status:SetDesc(State.planeStatus)
	end
	if State.tankStatus ~= TANK.lastStatus then
		TANK.lastStatus = State.tankStatus
		TANK.status:SetDesc(State.tankStatus)
	end
	if State.stealStatus ~= PC.lastStatus then
		PC.lastStatus = State.stealStatus
		PC.status:SetDesc(State.stealStatus)
	end
	if State.cramStatus ~= PLANE.cramLast then
		PLANE.cramLast = State.cramStatus
		PLANE.cramPara:SetDesc(State.cramStatus)
	end
	-- Keep the Player dropdown in step with the players in the server.
	local nowNames = kui.names()
	local nowList = table.concat(nowNames, ",")
	if nowList ~= kui.lastList then
		kui.lastList = nowList
		pcall(kui.player.Refresh, kui.player, nowNames)
	end
	-- Keep the Player Base dropdown of the Auto Steal Part Crates tab in step with the crates.
	local ownerNames, ownerLabels = PC.ownersOf()
	local ownerList = table.concat(ownerNames, ",")
	if ownerList ~= PC.lastOwners then
		PC.lastOwners = ownerList
		PC.ownerNames, PC.ownerLabels = ownerNames, ownerLabels
		if PC.ownerDropdown then
			pcall(PC.ownerDropdown.Refresh, PC.ownerDropdown, ownerNames)
		end
	end
	if State.collectStatus ~= lastCollectStatus then
		lastCollectStatus = State.collectStatus
		collectStatusPara:SetDesc(State.collectStatus)
	end
	if State.espStatus ~= lastEspStatus then
		lastEspStatus = State.espStatus
		espStatusPara:SetDesc(State.espStatus)
	end
	if State.playerEspStatus ~= PE.lastStatus then
		PE.lastStatus = State.playerEspStatus
		PE.status:SetDesc(State.playerEspStatus)
	end
end)

local function destroy()
	State.destroyed = true
	State.running = false
	if PE.stop then
		pcall(PE.stop)
	end
	if VEH.releaseHold then
		pcall(VEH.releaseHold)
	end
	for _, c in ipairs(conns) do
		pcall(function()
			c:Disconnect()
		end)
	end
	pcall(function()
		if Window and Window.Destroy then
			Window:Destroy()
		end
	end)
	for _, d in ipairs(uiScreenGuis()) do
		pcall(function()
			d:Destroy()
		end)
	end
end

getgenv().TycoonAutoUI = {
	destroy = destroy,
	setRunning = setRunning,
	setWalkSpeed = setWalkSpeed,
	setBuyMode = setBuyMode,
	setAutoRebirth = setAutoRebirth,
	setAutoRespawn = setAutoRespawn,
	setAutoRepair = setAutoRepair,
	setAutoBoat = setAutoBoat,
	setSitInBoat = setSitInBoat,
	setAutoDock = setAutoDock,
	setShieldOff = setShieldOff,
	setCramOff = PLANE.setCramOff,
	setAutoResetDowned = setAutoResetDowned,
	setKillHelp = setKillHelp,
	setTpPlayer = kui.setTpPlayer,
	setTpTarget = kui.setTpTarget,
	setTpDefault = kui.setTpDefault,
	useMyPosition = kui.useMyPos,
	setAutoVehicle = vui.setAutoVehicle,
	setVehicleSit = vui.setVehicleSit,
	setAutoGarage = vui.setAutoGarage,
	setVehicle = vui.setVehicle,
	setVehicleSpeed = vui.setVehicleSpeed,
	setAutoTank = vui.setAutoTank,
	setTankSit = vui.setTankSit,
	setTank = vui.setTank,
	setTankSpeed = vui.setTankSpeed,
	setAutoPlane = vui.setAutoPlane,
	setPlane = vui.setPlane,
	setAutoStealCrates = PC.set,
	setStealOwner = PC.setOwner,
	setStealKind = PC.setKind,
	setAutoCollect = setAutoCollect,
	setEspFragments = setEspFragments,
	setPlayerEsp = PE.set,
	setFpBoost = function(key, on)
		if State.fb then
			return State.fb.set(key, on)
		end
	end,
	setBoat = setBoat,
	state = State,
}

---------------------------------------------------------------------------
-- Main loop
---------------------------------------------------------------------------

---------------------------------------------------------------------------
-- Auto Rebirth
---------------------------------------------------------------------------

-- Cash needed for the next Rebirth (Rebirths.GetCost(Rebirths + 1)); 0 for the first one.
local function getNextRebirthCost()
	local ok, mod = pcall(function()
		return require(ReplicatedStorage:WaitForChild("Shared"):WaitForChild("Data"):WaitForChild("Rebirths"))
	end)
	if ok and type(mod) == "table" and mod.GetCost then
		local ok2, cost = pcall(function()
			return mod.GetCost(getRebirths() + 1)
		end)
		if ok2 and type(cost) == "number" then
			return cost
		end
	end
	return nil
end

-- The base is finished for this Rebirths count (nothing left to buy or unlock).
-- With Auto Rebirth on: earn the Cash for the next Rebirth, call RequestRebirth and keep
-- running for the new base. Returns "off" when Auto Rebirth is off, else "active".
local function handleComplete(ty)
	if not State.autoRebirth then
		return "off"
	end
	if State.rebirthing then
		return "active"
	end
	local need = getNextRebirthCost()
	if not need then
		return "off"
	end
	local cash = getCash()
	if cash < need then
		State.action = "Earning for Rebirth: $" .. comma(cash) .. " / $" .. comma(need)
		return "active"
	end
	local svc = getBaseService()
	local rf = getRemote(svc, "RF", "RequestRebirth")
	if not rf then
		return "off"
	end
	State.rebirthing = true
	State.action = "Trying Rebirth..."
	local res = { pcall(function()
		return rf:InvokeServer()
	end) }
	local okCall = res[1]
	local err = nil
	for i = 2, #res do
		if type(res[i]) == "string" then
			err = res[i]
		end
	end
	-- The game client checks the first two returned values: if both are truthy, it worked.
	if okCall and res[2] and type(res[2]) ~= "string" then
		print("[TycoonAuto] Rebirth requested (Rebirths=" .. tostring(getRebirths()) .. ")")
		table.clear(skipUntil)
		table.clear(collectorSkip)
		table.clear(reachFails)
		table.clear(unreachable)
		State.anchor = nil
		State.action = "Rebirthed! Loading next base..."
		-- Wait for the loading screen and the new base to show its buttons.
		local before = getRebirths()
		local t0 = os.clock()
		repeat
			task.wait(0.5)
		until (os.clock() - t0 >= 2 and getRebirths() > before) or os.clock() - t0 > 30 or not State.running
		t0 = os.clock()
		while State.running and not State.destroyed and os.clock() - t0 < 40 do
			local nty = getTycoon()
			local nub = nty and nty:FindFirstChild("UnpurchasedButtons")
			if nub and #nub:GetChildren() > 0 and getChar() then
				break
			end
			task.wait(0.5)
		end
		State.rebirthing = false
		if State.running then
			State.lastBuyAt = os.clock()
			State.action = "Rebirth done! Buying for the next Rebirth"
			print("[TycoonAuto] Rebirth done (Rebirths=" .. tostring(getRebirths()) .. ")")
		end
		return "active"
	end
	State.rebirthing = false
	if err == "NotEnoughCash" then
		State.action = "Earning for Rebirth: $" .. comma(cash) .. " / $" .. comma(need)
	elseif err == "NotInBase" then
		-- Rebirth only works inside our own base: go back to a cash collector.
		local part = findCollectors(ty)[1]
		if part then
			State.action = "Going back to base for Rebirth"
			if State.buyMode == "walk" then
				walkTo(Vector3.new(part.Position.X, part.Position.Y - 0.7, part.Position.Z), nil)
			else
				local _, hrp = getChar()
				if hrp then
					hrp.AssemblyLinearVelocity = Vector3.zero
					hrp.CFrame = CFrame.new(part.Position + Vector3.new(0, 3, 0))
					task.wait(0.4)
				end
			end
		end
	else
		State.action = "Rebirth not ready yet, retrying"
		print("[TycoonAuto] Rebirth failed: " .. tostring(err or res[2] or res[3]))
		task.wait(2)
	end
	return "active"
end

-- Stand mode: stays on one spot, buys everything affordable in one batch, pumps all pumps.
local function standCycle()
	local ty = getTycoon()
	if not ty then
		State.action = "Waiting for base..."
		task.wait(1)
		return
	end
	local svc = getBaseService()
	if State.running and autoRepair(ty, svc) then
		return
	end
	local cash = getCash()
	local btn = pickButton(ty, cash)

	if not btn and getCtc() > 0 then
		State.action = "Collecting cash"
		collectCash(ty)
		returnToAnchor()
		cash = getCash()
		btn = pickButton(ty, cash)
	end

	local guard = 0
	while btn and State.running and guard < 60 do
		guard = guard + 1
		local name = btn.Name
		State.action = "Buying " .. name
		local ok = buyButtonTeleport(btn)
		if ok or btn.Parent == nil then
			State.lastBuyAt = os.clock()
			print("[TycoonAuto] bought " .. name)
		else
			skipUntil[btn] = os.clock() + CONFIG.stuckSkip
		end
		returnToAnchor()
		cash = getCash()
		btn = pickButton(ty, cash)
	end

	if CONFIG.upgrades then
		while State.running and cash >= 100 do
			if not tryUpgrade(svc, cash) then
				break
			end
			cash = getCash()
		end
	end

	if not State.running then
		return
	end

	State.action = "Pumping oil"
	standStrokes(ty, svc)
	if getCtc() > 0 and not pickButton(ty, getCash()) then
		State.action = "Collecting cash"
		collectCash(ty)
		returnToAnchor()
	end

	-- Complete: no Cash button, no unlockable Rebirth button and no broken generator left
	-- for a while.
	if State.running and not State.autoDock and not State.autoGarage and not hasActionable(ty) and not (State.autoRepair and hasBrokenBox(ty)) and os.clock() - (State.lastBuyAt or os.clock()) >= CONFIG.doneAfterIdle then
		if handleComplete(ty) == "off" then
			State.action = "Done: base complete"
			setRunning(false)
		end
	end
end

local function cycle()
	if State.buyMode == "stand" then
		standCycle()
		return
	end
	local ty = getTycoon()
	if not ty then
		State.action = "Waiting for base..."
		task.wait(1)
		return
	end
	local svc = getBaseService()
	if State.running and autoRepair(ty, svc) then
		return
	end

	local cash = getCash()
	local btn = pickButton(ty, cash)

	-- Every affordable button is on a short skip (a walk failed): wait for the next retry.
	if not btn then
		waitForRetry(ty)
		if not State.running then
			return
		end
		cash = getCash()
		btn = pickButton(ty, cash)
	end

	-- Only go to the collector when the cash on hand cannot buy the next button.
	if not btn and getCtc() > 0 then
		State.action = "Collecting cash"
		collectCash(ty)
		cash = getCash()
		btn = pickButton(ty, cash)
		if not btn then
			waitForRetry(ty)
			if not State.running then
				return
			end
			cash = getCash()
			btn = pickButton(ty, cash)
		end
	end

	-- Still not enough: pump for more pending income, then collect it.
	if not btn then
		State.action = "Pumping oil"
		doStrokes(ty, svc, CONFIG.strokesPerCycle)
		if not State.running then
			return
		end
		if getCtc() > 0 then
			State.action = "Collecting cash"
			collectCash(ty)
			cash = getCash()
			btn = pickButton(ty, cash)
			if not btn then
				waitForRetry(ty)
				if not State.running then
					return
				end
				cash = getCash()
				btn = pickButton(ty, cash)
			end
		end
	end
	if not State.running then
		return
	end
	if btn then
		local name = btn.Name
		local ok = false
		local why = "failed"
		if State.buyMode == "walk" then
			State.action = "Walking to " .. name
			ok, why = buyButtonWalk(btn)
			if not ok and btn.Parent == nil then
				ok = true
			end
		else
			State.action = "Teleporting to " .. name
			ok = buyButtonTeleport(btn)
		end
		if ok then
			State.lastBuyAt = os.clock()
			print("[TycoonAuto] bought " .. name)
		elseif State.running then
			if State.buyMode == "walk" then
				reachFails[btn] = (reachFails[btn] or 0) + 1
				if reachFails[btn] >= 3 then
					-- Give up on this button after 3 failed walks, but try it again later.
					unreachable[btn] = os.clock() + CONFIG.unreachableRetry
					skipUntil[btn] = nil
				else
					skipUntil[btn] = os.clock() + ((why == "nopath") and CONFIG.unreachableSkip or CONFIG.stuckSkip)
				end
				State.action = ((why == "nopath") and "No path to " or "Can't reach ") .. name .. ", skipping"
			else
				skipUntil[btn] = os.clock() + CONFIG.stuckSkip
				State.action = "Could not buy " .. name .. ", skipping"
			end
			task.wait(0.5)
		end
	elseif CONFIG.upgrades then
		State.action = State.autoDock and "Auto Buy Dock: earning cash for dock buttons" or (State.autoGarage and "Auto Buy Garage: earning cash for garage buttons" or "Earning cash")
		tryUpgrade(svc, cash)
		task.wait(0.3)
	else
		State.action = State.autoDock and "Auto Buy Dock: earning cash for dock buttons" or (State.autoGarage and "Auto Buy Garage: earning cash for garage buttons" or "Earning cash")
		task.wait(0.2)
	end

	-- Stop when only non-Cash buttons remain for a while.
	-- Complete: no Cash button, no unlockable Rebirth button and no broken generator left
	-- for a while.
	if State.running and not State.autoDock and not State.autoGarage and not hasActionable(ty) and not (State.autoRepair and hasBrokenBox(ty)) and os.clock() - (State.lastBuyAt or os.clock()) >= CONFIG.doneAfterIdle then
		if handleComplete(ty) == "off" then
			State.action = "Done: base complete"
			setRunning(false)
		end
	end
end

---------------------------------------------------------------------------
-- Auto Respawn
---------------------------------------------------------------------------

-- The death screen's SKIP button fires ReplicatedStorage.Remotes.KillCamSkipEvent and the
-- server respawns the character at once. A fire in the same instant as the death is ignored,
-- so wait a moment, then keep firing until the new character is alive.
-- A new character also clears the walk skip tables: they were filled while the character
-- was dead, and the chosen buy mode must keep buying right away after the respawn.
local RESPAWN_FIRE_DELAY = 0.3
local lastChar = lp.Character
local deadChar, nextRespawnFire = nil, 0

local function respawnCheck()
	if lp.Character ~= lastChar then
		lastChar = lp.Character
		if lastChar then
			table.clear(skipUntil)
			table.clear(collectorSkip)
			table.clear(reachFails)
			table.clear(unreachable)
		end
	end
	-- With Auto Spawn Boats on, the respawn skip also runs (the boat is spawned again after it).
	if not (State.autoRespawn or State.autoBoat) then
		deadChar, nextRespawnFire = nil, 0
		return
	end
	local char = lp.Character
	local hum = char and char:FindFirstChildOfClass("Humanoid")
	if not char or not hum or hum.Health > 0 then
		deadChar, nextRespawnFire = nil, 0
		return
	end
	local now = os.clock()
	if deadChar ~= char then
		deadChar = char
		nextRespawnFire = now + RESPAWN_FIRE_DELAY
		return
	end
	if now < nextRespawnFire then
		return
	end
	nextRespawnFire = now + 0.4
	local remotes = ReplicatedStorage:FindFirstChild("Remotes")
	local ev = remotes and remotes:FindFirstChild("KillCamSkipEvent")
	if ev and ev:IsA("RemoteEvent") then
		if State.running then
			State.action = "Respawning..."
		end
		pcall(function()
			ev:FireServer()
		end)
	end
end

---------------------------------------------------------------------------
---------------------------------------------------------------------------
-- Reset Character When Downed (Auto Help tab)
---------------------------------------------------------------------------

-- The game marks a downed character with the attribute "Downed" = true (its own client
-- scripts check that attribute). While downed, the character is still alive (Health > 0) and
-- the server puts a DownClient script in it: the DownedUI screen with "Hold X - Give Up",
-- "Self Revive - 25 R$" and "Revive - Invite Friend". Give Up sets Humanoid.Health = 0
-- (DownClient). With the toggle on, the script does the Give Up part at once: sets
-- Humanoid.Health = 0, so the character dies and respawns (Auto Respawn then skips the
-- death screen). It never buys a Revive. Own loop every 0.08 s, with Auto Respawn.
local downedResetChar = nil

local function downedCheck()
	if not State.autoResetDowned then
		return
	end
	local char = lp.Character
	local hum = char and char:FindFirstChildOfClass("Humanoid")
	if not char or not hum then
		return
	end
	if char:GetAttribute("Downed") ~= true or hum.Health <= 0 then
		return
	end
	if downedResetChar ~= char then
		downedResetChar = char
		print("[TycoonAuto] downed: reset character")
		if State.running then
			State.action = "Downed: resetting character..."
		end
	end
	hum.Health = 0
end

---------------------------------------------------------------------------
-- Auto Kill Help (Auto Boat Help tab)
---------------------------------------------------------------------------

-- A fresh character has the game's spawn protection: ForceField (invisible) and
-- ForceFieldCustom (the bubble). In the base they stay for about 20 s; far from the base the
-- server removes both in less than 1 s (checked in game). With Auto Kill Help on, the
-- character is teleported after every respawn:
--   * TP to Player on: to the chosen player's HumanoidRootPart (+3 studs up). It keeps
--     teleporting while the character is more than kui.FOLLOW_DIST studs from that player
--     (FOLLOW_GAP s between two follow teleports), so the character stays with the player.
--   * TP to Player off: to the default place. When Default Place is typed ("x, y, z") the
--     character goes to that point. When it is empty:
--       - Turn Off Shield with Auto Help off and the base shield is on: to a ground spot just
--         outside the own base shield (dome radius + 15 studs). With the shield on, the spawn
--         protection is gone as soon as the character leaves the shield (found in game
--         2026-12-31).
--       - Otherwise (shield off or the helper turns it off): to one far ground spot: outside
--         every base shield dome, about 1000 studs from the own base dome centre (the dome
--         radius is 580), not on water or ice.
--     Both spots are found once for the own base and are the same after every respawn.
-- When downed, the character is reset at once (same as Reset Character When Downed: Hold X -
-- Give Up); after the respawn the new character is teleported again. The Auto Farm cycle
-- pauses while Auto Kill Help or TP to Player is on. Runs in the Auto Respawn loop (every
-- 0.08 s).
local KILL_HELP_DISTS = { 1000, 1100, 1200, 900, 1300, 1400 } -- studs from the base dome centre, first good one wins
local KILL_HELP_STEP = 15 -- direction step in degrees for the spot search
local KILL_HELP_DOME_MARGIN = 120 -- studs between the spot and every base dome edge
local killHelpSpotCache, killHelpSpotKey = nil, nil
local killHelpChar, killHelpResetChar = nil, nil

-- The far spot for the own base (cached; nil when no good ground was found).
local function killHelpSpot(ty)
	local ess = ty:FindFirstChild("Essentials")
	local shield = ess and ess:FindFirstChild("Shield")
	local dome = shield and shield:FindFirstChild("Dome")
	local base = ty:FindFirstChild("MainPart")
	local center = dome and dome.Position or (base and base.Position)
	if not center then
		return nil
	end
	local key = string.format("%d,%d,%d", math.floor(center.X), math.floor(center.Y), math.floor(center.Z))
	if killHelpSpotCache and killHelpSpotKey == key then
		return killHelpSpotCache
	end
	local domes = {}
	local root = workspace:FindFirstChild("Tycoon")
	root = root and root:FindFirstChild("Tycoons")
	if root then
		for _, other in ipairs(root:GetChildren()) do
			local oess = other:FindFirstChild("Essentials")
			local oshield = oess and oess:FindFirstChild("Shield")
			local odome = oshield and oshield:FindFirstChild("Dome")
			local obase = other:FindFirstChild("MainPart")
			local oc = odome and odome.Position or (obase and obase.Position)
			if oc then
				local radius = odome and math.max(odome.Size.X, odome.Size.Z) / 2 or 300
				domes[#domes + 1] = { pos = oc, radius = radius }
			end
		end
	end
	local rp = RaycastParams.new()
	rp.FilterType = Enum.RaycastFilterType.Exclude
	if lp.Character then
		rp.FilterDescendantsInstances = { lp.Character }
	end
	local spot = nil
	for _, dist in ipairs(KILL_HELP_DISTS) do
		for i = 0, math.floor(360 / KILL_HELP_STEP) - 1 do
			local ang = math.rad(i * KILL_HELP_STEP)
			local x = center.X + math.cos(ang) * dist
			local z = center.Z + math.sin(ang) * dist
			local hit = workspace:Raycast(Vector3.new(x, 800, z), Vector3.new(0, -1600, 0), rp)
			if hit and hit.Material ~= Enum.Material.Water and hit.Material ~= Enum.Material.ForceField then
				local nm = hit.Instance.Name:lower()
				local ok = not (nm:find("water") or nm:find("ice"))
				if ok then
					for _, d in ipairs(domes) do
						if Vector3.new(x - d.pos.X, 0, z - d.pos.Z).Magnitude < d.radius + KILL_HELP_DOME_MARGIN then
							ok = false
							break
						end
					end
				end
				if ok then
					spot = Vector3.new(x, hit.Position.Y + 4, z)
					break
				end
			end
		end
		if spot then
			break
		end
	end
	if spot then
		killHelpSpotCache, killHelpSpotKey = spot, key
	end
	return spot
end

-- The spot just outside the own base shield: on the ground, dome radius + kui.EDGE_MARGIN
-- studs from the dome centre. The search starts on the side of the character and goes round.
-- Used when the base shield stays on (see above). nil when no ground spot was found.
kui.EDGE_MARGIN = 15
function kui.edgeSpot(ty)
	local ess = ty:FindFirstChild("Essentials")
	local shield = ess and ess:FindFirstChild("Shield")
	local dome = shield and shield:FindFirstChild("Dome")
	if not (dome and dome:IsA("BasePart")) then
		return nil
	end
	local center = dome.Position
	local radius = math.max(dome.Size.X, dome.Size.Z) / 2
	if radius <= 1 then
		return nil
	end
	local key = string.format("%d,%d,%.1f", math.floor(center.X), math.floor(center.Z), radius)
	if kui.edgeCache and kui.edgeKey == key then
		return kui.edgeCache
	end
	local others = {}
	local root = workspace:FindFirstChild("Tycoon")
	root = root and root:FindFirstChild("Tycoons")
	if root then
		for _, other in ipairs(root:GetChildren()) do
			if other ~= ty then
				local oess = other:FindFirstChild("Essentials")
				local oshield = oess and oess:FindFirstChild("Shield")
				local odome = oshield and oshield:FindFirstChild("Dome")
				if odome and odome:IsA("BasePart") then
					others[#others + 1] = { pos = odome.Position, radius = math.max(odome.Size.X, odome.Size.Z) / 2 }
				end
			end
		end
	end
	local rp = RaycastParams.new()
	rp.FilterType = Enum.RaycastFilterType.Exclude
	if lp.Character then
		rp.FilterDescendantsInstances = { lp.Character }
	end
	local startAng = 0
	do
		local _, hrp = getChar()
		if hrp then
			local hx, hz = hrp.Position.X - center.X, hrp.Position.Z - center.Z
			if hx * hx + hz * hz > 1 then
				startAng = math.atan2(hz, hx)
			end
		end
	end
	local dist = radius + kui.EDGE_MARGIN
	local topY = center.Y - 20 -- the ground is below the dome centre; taller things are not used
	local spot = nil
	for i = 0, 23 do
		local ang = startAng + math.rad(i * KILL_HELP_STEP)
		local x = center.X + math.cos(ang) * dist
		local z = center.Z + math.sin(ang) * dist
		local ok = true
		for _, d in ipairs(others) do
			if Vector3.new(x - d.pos.X, 0, z - d.pos.Z).Magnitude < d.radius + 10 then
				ok = false
				break
			end
		end
		if ok then
			local hit = workspace:Raycast(Vector3.new(x, topY, z), Vector3.new(0, -1600, 0), rp)
			if hit and hit.Material ~= Enum.Material.Water and hit.Material ~= Enum.Material.ForceField then
				local nm = hit.Instance.Name:lower()
				if not (nm:find("water") or nm:find("ice")) and hit.Position.Y < topY - 1 then
					spot = Vector3.new(x, hit.Position.Y + 4, z)
					break
				end
			end
		end
	end
	if spot then
		kui.edgeCache, kui.edgeKey = spot, key
	end
	return spot
end

local function killHelpTick()
	if kui.redo then
		kui.redo = false
		killHelpChar = nil
		kui.followAt = 0
	end
	if not State.autoKillHelp and not State.tpPlayer then
		State.killHelpStatus = "Off"
		killHelpChar, killHelpResetChar = nil, nil
		return
	end
	local char = lp.Character
	local hum = char and char:FindFirstChildOfClass("Humanoid")
	if not char or not hum or hum.Health <= 0 then
		State.killHelpStatus = "Waiting for respawn..."
		return
	end
	-- Downed: reset at once (Hold X - Give Up), then the respawn + teleport below runs.
	if char:GetAttribute("Downed") == true then
		if killHelpResetChar ~= char then
			killHelpResetChar = char
			print("[TycoonAuto] kill help: downed, reset character")
		end
		State.killHelpStatus = "Downed: resetting character..."
		hum.Health = 0
		return
	end
	local hrp = char:FindFirstChild("HumanoidRootPart")
	if not hrp then
		return
	end
	if State.tpPlayer then
		-- TP to Player: go to the chosen player and stay with them (again after every respawn).
		local name = State.tpPlayerName
		local target = (name ~= "") and Players:FindFirstChild(name) or nil
		if not target or target == lp then
			State.killHelpStatus = (name ~= "" and (name .. " is not in the server. Pick a player.")) or "Pick a player in the Player list."
			return
		end
		local tchar = target.Character
		local thum = tchar and tchar:FindFirstChildOfClass("Humanoid")
		local thrp = tchar and tchar:FindFirstChild("HumanoidRootPart")
		if not thrp or not thum or thum.Health <= 0 then
			State.killHelpStatus = "Waiting for " .. name .. "..."
			return
		end
		local first = killHelpChar ~= char
		if not first and (hrp.Position - thrp.Position).Magnitude <= kui.FOLLOW_DIST then
			State.killHelpStatus = "TP to " .. name .. " at " .. string.format("(%d, %d, %d)", math.floor(thrp.Position.X), math.floor(thrp.Position.Y), math.floor(thrp.Position.Z))
			if State.running then
				State.action = "Auto Kill Help: TP to " .. name
			end
			return
		end
		if not first and os.clock() < kui.followAt then
			return
		end
		if hum.SeatPart then
			hum.Sit = false
		end
		hrp.AssemblyLinearVelocity = Vector3.zero
		hrp.CFrame = CFrame.new(thrp.Position + Vector3.new(0, 3, 0))
		kui.followAt = os.clock() + kui.FOLLOW_GAP
		killHelpChar = char
		local text = string.format("(%d, %d, %d)", math.floor(thrp.Position.X), math.floor(thrp.Position.Y), math.floor(thrp.Position.Z))
		State.killHelpStatus = "TP to " .. name .. " at " .. text
		if State.running then
			State.action = "Auto Kill Help: TP to " .. name
		end
		if first then
			print("[TycoonAuto] tp to player: teleported to " .. name .. " at " .. text)
		end
		return
	end
	-- TP to Player off: the default place (typed place), otherwise outside the base shield:
	-- just outside the shield when it stays on (Turn Off Shield with Auto Help off and the shield
	-- is on), else the far-from-base spot.
	local spot = nil
	local custom = false
	local near = false
	if State.tpDefaultPlace ~= "" then
		local dx, dy, dz = string.match(State.tpDefaultPlace, "^([%-%d%.]+)[%s,]+([%-%d%.]+)[%s,]+([%-%d%.]+)$")
		if dx and dy and dz then
			spot = Vector3.new(tonumber(dx), tonumber(dy), tonumber(dz))
			custom = true
		end
	end
	local badPlace = State.tpDefaultPlace ~= "" and not custom
	if not spot then
		local ty = getTycoon()
		if ty then
			if not State.shieldOff and ty:GetAttribute("ShieldActive") == true then
				spot = kui.edgeSpot(ty)
				near = spot ~= nil
			end
			if not spot then
				spot = killHelpSpot(ty)
			end
		end
	end
	if not spot then
		State.killHelpStatus = "No spot outside the shield found."
		return
	end
	local spotText = string.format("(%d, %d, %d)", math.floor(spot.X), math.floor(spot.Y), math.floor(spot.Z))
	local placeName = near and "outside the shield" or "far from the base"
	local placeAt = (near and "Outside the shield at " or "Far from the base at ")
	local placeTo = near and "outside the shield " or "far from the base "
	if badPlace then
		State.killHelpStatus = "Default place is not x, y, z. " .. placeAt .. spotText
	elseif killHelpChar == char then
		State.killHelpStatus = (custom and "At the default place " or placeAt) .. spotText
		if State.running then
			State.action = "Auto Kill Help: " .. placeName
		end
		return
	end
	if badPlace and killHelpChar == char then
		if State.running then
			State.action = "Auto Kill Help: " .. placeName
		end
		return
	end
	if hum.SeatPart then
		hum.Sit = false
	end
	hrp.AssemblyLinearVelocity = Vector3.zero
	hrp.CFrame = CFrame.new(spot)
	killHelpChar = char
	if not badPlace then
		State.killHelpStatus = (custom and "Teleported to the default place " or ("Teleported " .. placeTo .. "at ")) .. spotText
	end
	if State.running then
		State.action = "Auto Kill Help: " .. placeName
	end
	if not badPlace then
		print("[TycoonAuto] kill help: teleported " .. (custom and "to the default place " or placeTo) .. spotText)
	end
end

---------------------------------------------------------------------------
-- Auto Collect and ESP for Cosmic Fragments (Misc tab)
---------------------------------------------------------------------------

-- Cosmic Fragments: models named CosmicFragment_* in Workspace["Game Systems"]
-- ["Collectibles Workspace"].CosmicFragment (30 of them on this map: models with attributes
-- Disabled and Claimed). Each model has a PromptPart with a ProximityPrompt ("Pick Up", hold
-- 5 s, max distance 10; config ReplicatedStorage.Shared.Data.Collectibles.CosmicFragment,
-- Consumable = true). The pickup is server side: the client CollectibleController connects
-- PromptButtonHoldBegan/Ended for the animation, its Triggered handler is empty.
-- fireproximityprompt(prompt) is enough: the server sets Claimed = true and Disabled = true
-- in about 0.3 s, then removes the model after the 2.4 s slam animation (checked live).
-- Each pickup gives 500-700 Research Points (Research.Rewards.ClaimCosmicFragment) and counts
-- for the "Collect 15 Cosmic Fragments around the map" task.
-- Auto Collect: own loop. While the toggle is on, the character is teleported next to each
-- fragment that is not Claimed/Disabled (nearest first) and the prompt is fired, then the
-- next one. The Auto Farm cycle pauses while it is on (main loop). When no fragment is left
-- the script waits for new ones (the game adds the models to the folder itself).
-- ESP: one Highlight (blue, AlwaysOnTop, so it shows through walls) on every fragment model;
-- the highlights follow the folder (new fragments get one, removed ones lose theirs) and all
-- are destroyed when the toggle is off or the script is destroyed.
local COSMIC_FOLDER = { "Game Systems", "Collectibles Workspace", "CosmicFragment" }
local COLLECT_AFTER_TP = 0.15 -- seconds to wait after the teleport before firing the prompt
local COLLECT_CONFIRM = 0.6 -- seconds to wait for Claimed/Disabled after firing the prompt
local COLLECT_RETRY = 2 -- seconds before a fragment that did not claim is tried again
local collectRetryAt = {} -- fragment model -> os.clock() of the next try
local espHighlights = {} -- fragment model -> Highlight

local function cosmicFolder()
	local node = workspace
	for _, name in ipairs(COSMIC_FOLDER) do
		node = node and node:FindFirstChild(name)
	end
	return node
end

-- Fragments that can still be picked up, nearest to the character first.
local function cosmicFragments(origin)
	local folder = cosmicFolder()
	local list = {}
	if not folder then
		return list
	end
	for _, model in ipairs(folder:GetChildren()) do
		if model:IsA("Model") and model:GetAttribute("Claimed") ~= true and model:GetAttribute("Disabled") ~= true then
			local promptPart = model:FindFirstChild("PromptPart")
			local prompt = promptPart and promptPart:FindFirstChildOfClass("ProximityPrompt")
			if prompt and promptPart then
				local pos = promptPart.Position
				list[#list + 1] = { model = model, pos = pos, dist = origin and (pos - origin).Magnitude or 0 }
			end
		end
	end
	if origin then
		table.sort(list, function(a, b)
			return a.dist < b.dist
		end)
	end
	return list
end

local function collectTick()
	if not State.autoCollect then
		State.collectStatus = "Off"
		return
	end
	local char, hrp, hum = getChar()
	if not char then
		State.collectStatus = "Waiting for respawn..."
		return
	end
	if type(fireproximityprompt) ~= "function" then
		State.collectStatus = "fireproximityprompt is not available in this executor."
		return
	end
	local list = cosmicFragments(hrp.Position)
	if #list == 0 then
		State.collectStatus = "No Cosmic Fragments left. Waiting for new ones..."
		if State.running then
			State.action = "Auto Collect: waiting for fragments"
		end
		return
	end
	local now = os.clock()
	local target = nil
	for _, f in ipairs(list) do
		if (collectRetryAt[f.model] or 0) <= now then
			target = f
			break
		end
	end
	if not target then
		State.collectStatus = string.format("%d Cosmic Fragments left. Retrying...", #list)
		return
	end
	-- Go next to the fragment and fire its Pick Up prompt.
	if hum.SeatPart then
		hum.Sit = false
	end
	hrp.AssemblyLinearVelocity = Vector3.zero
	hrp.CFrame = CFrame.new(target.pos + Vector3.new(0, 2.5, 2.5))
	State.collectStatus = string.format("Collecting %s (%d left)...", target.model.Name, #list)
	if State.running then
		State.action = "Auto Collect: " .. target.model.Name
	end
	task.wait(COLLECT_AFTER_TP)
	local promptPart = target.model:FindFirstChild("PromptPart")
	local prompt = promptPart and promptPart:FindFirstChildOfClass("ProximityPrompt")
	local fired = false
	if target.model.Parent and target.model:GetAttribute("Claimed") ~= true and target.model:GetAttribute("Disabled") ~= true and prompt then
		fired = pcall(fireproximityprompt, prompt)
	end
	local claimed = false
	local t0 = os.clock()
	while fired and os.clock() - t0 < COLLECT_CONFIRM do
		task.wait(0.05)
		if target.model.Parent == nil or target.model:GetAttribute("Claimed") == true or target.model:GetAttribute("Disabled") == true then
			claimed = true
			break
		end
	end
	if claimed then
		collectRetryAt[target.model] = nil
		State.collectStatus = string.format("Collected %s (%d left)", target.model.Name, math.max(#list - 1, 0))
		print("[TycoonAuto] collected " .. target.model.Name)
	else
		collectRetryAt[target.model] = os.clock() + COLLECT_RETRY
		State.collectStatus = string.format("%s: pickup failed. Retry in %d s.", target.model.Name, COLLECT_RETRY)
	end
end

local function espTick()
	if not State.espFragments then
		if next(espHighlights) ~= nil then
			for _, hl in pairs(espHighlights) do
				pcall(function()
					hl:Destroy()
				end)
			end
			table.clear(espHighlights)
		end
		State.espStatus = "Off"
		return
	end
	local folder = cosmicFolder()
	local alive, count = {}, 0
	if folder then
		for _, model in ipairs(folder:GetChildren()) do
			if model:IsA("Model") and model:GetAttribute("Disabled") ~= true then
				local hl = espHighlights[model]
				if hl and hl.Parent ~= model then
					hl = nil
					espHighlights[model] = nil
				end
				if not hl then
					hl = Instance.new("Highlight")
					hl.Name = "TycoonAutoESP"
					hl.FillColor = Color3.fromRGB(0, 110, 255)
					hl.OutlineColor = Color3.fromRGB(120, 200, 255)
					hl.FillTransparency = 0.45
					hl.OutlineTransparency = 0
					hl.DepthMode = Enum.HighlightDepthMode.AlwaysOnTop
					hl.Adornee = model
					hl.Parent = model
					espHighlights[model] = hl
				end
				alive[model] = true
				count = count + 1
			end
		end
	end
	for model, hl in pairs(espHighlights) do
		if not alive[model] then
			pcall(function()
				hl:Destroy()
			end)
			espHighlights[model] = nil
		end
	end
	State.espStatus = string.format("%d Cosmic Fragments highlighted", count)
end

---------------------------------------------------------------------------
-- Player ESP (Misc tab)
---------------------------------------------------------------------------

-- Box, health bar and text (display name, distance, health) over every other player on screen,
-- drawn with the executor's Drawing library (Drawing.new). Client-side visuals only: no
-- remotes, no movement. The text is the player's DisplayName (not the username). Team colours:
-- same team as you = blue, another team = red, no team = white. The drawing objects are
-- removed when the toggle is off or the script is destroyed. Taken from the reference
-- esp.lua (Voxel Wars ESP), adapted for War Tycoon players.
PE.RED = Color3.fromRGB(255, 80, 80)
PE.BLUE = Color3.fromRGB(90, 150, 255)
PE.WHITE = Color3.fromRGB(235, 235, 235)

-- One new Drawing object (nil when the executor has no Drawing library).
PE.new = function(class, props)
	if type(Drawing) ~= "table" or type(Drawing.new) ~= "function" then
		return nil
	end
	local ok, d = pcall(Drawing.new, class)
	if not ok or not d then
		return nil
	end
	if props then
		for k, v in pairs(props) do
			pcall(function()
				d[k] = v
			end)
		end
	end
	return d
end

PE.killSet = function(s)
	for _, d in pairs(s) do
		pcall(function()
			d:Remove()
		end)
	end
end

PE.hideSet = function(s)
	for _, d in pairs(s) do
		pcall(function()
			d.Visible = false
		end)
	end
end

-- Remove every drawing object and stop the render connection.
PE.stop = function()
	if PE.conn then
		pcall(function()
			PE.conn:Disconnect()
		end)
		PE.conn = nil
	end
	for _, s in pairs(PE.sets) do
		PE.killSet(s)
	end
	table.clear(PE.sets)
	PE.shown = 0
	State.playerEspStatus = "Off"
end

-- The four drawing objects of one player model: box, black backdrop of the health bar,
-- health bar and text.
PE.setFor = function(model)
	local s = PE.sets[model]
	if s then
		return s
	end
	local box = PE.new("Square", { Filled = false, Thickness = 1, Transparency = 0.9, Visible = false })
	local bg = PE.new("Square", { Filled = true, Transparency = 0.6, Color = Color3.new(0, 0, 0), Visible = false })
	local hp = PE.new("Square", { Filled = true, Transparency = 0.15, Color = Color3.fromRGB(80, 255, 120), Visible = false })
	local txt = PE.new("Text", { Size = 14, Center = true, Outline = true, OutlineColor = Color3.new(0, 0, 0), Visible = false })
	if not (box and bg and hp and txt) then
		for _, d in ipairs({ box, bg, hp, txt }) do
			if d then
				pcall(function()
					d:Remove()
				end)
			end
		end
		return nil
	end
	s = { box = box, bg = bg, hp = hp, txt = txt }
	PE.sets[model] = s
	return s
end

-- One frame: place a box, health bar and text on every other living player in view.
PE.frame = function()
	local cam = workspace.CurrentCamera
	if not cam then
		return
	end
	local live = {}
	local shown = 0
	local myTeam = lp.Team
	for _, pl in ipairs(Players:GetPlayers()) do
		if pl ~= lp then
			local char = pl.Character
			local hum = char and char:FindFirstChildOfClass("Humanoid")
			local root = char and char:FindFirstChild("HumanoidRootPart")
			if char and hum and root and hum.Health > 0 then
				local s = PE.sets[char]
				if not s then
					s = PE.setFor(char)
				end
				if s then
					live[char] = true
					local cf, size = char:GetBoundingBox()
					local visible = false
					if size.Y >= 0.1 then
						local top = (cf * CFrame.new(0, size.Y / 2 + 0.15, 0)).Position
						local bottom = (cf * CFrame.new(0, -size.Y / 2 - 0.15, 0)).Position
						local tp, ton = cam:WorldToViewportPoint(top)
						local bp, bon = cam:WorldToViewportPoint(bottom)
						if tp.Z > 0 and bp.Z > 0 and (ton or bon) then
							visible = true
							local h = math.abs(bp.Y - tp.Y)
							local w = h * 0.55
							local x, y = bp.X - w / 2, tp.Y
							local col = PE.WHITE
							if myTeam and pl.Team then
								col = (pl.Team == myTeam) and PE.BLUE or PE.RED
							end
							local frac = math.clamp(hum.Health / math.max(hum.MaxHealth, 1), 0, 1)
							local dist = math.floor((cam.CFrame.Position - bottom).Magnitude)
							pcall(function()
								s.box.Color = col
								s.box.Position = Vector2.new(x, y)
								s.box.Size = Vector2.new(w, h)
								s.box.Visible = true
								s.bg.Color = Color3.new(0, 0, 0)
								s.bg.Position = Vector2.new(x - 6, y)
								s.bg.Size = Vector2.new(3, h)
								s.bg.Visible = true
								s.hp.Color = frac > 0.6 and Color3.fromRGB(80, 255, 120) or (frac > 0.3 and Color3.fromRGB(255, 210, 80) or PE.RED)
								s.hp.Position = Vector2.new(x - 6, y + h * (1 - frac))
								s.hp.Size = Vector2.new(3, h * frac)
								s.hp.Visible = true
								-- DisplayName (not the username), distance in studs and health.
								s.txt.Text = string.format("%s [%dm] %d", pl.DisplayName, dist, math.ceil(hum.Health))
								s.txt.Color = col
								s.txt.Position = Vector2.new(x + w / 2, y - 18)
								s.txt.Visible = true
							end)
							shown = shown + 1
						end
					end
					if not visible then
						PE.hideSet(s)
					end
				end
			end
		end
	end
	for model, s in pairs(PE.sets) do
		if not live[model] then
			PE.killSet(s)
			PE.sets[model] = nil
		end
	end
	PE.shown = shown
	if shown > 0 then
		State.playerEspStatus = shown .. (shown == 1 and " player shown" or " players shown")
	else
		State.playerEspStatus = "No living players on screen"
	end
end

-- Connect the frame loop (called when the toggle is on or when the script loads with it on).
PE.start = function()
	if PE.conn then
		return
	end
	if type(Drawing) ~= "table" or type(Drawing.new) ~= "function" then
		State.playerEspStatus = "Drawing library not available in this executor."
		return
	end
	PE.conn = RunService.RenderStepped:Connect(function()
		pcall(PE.frame)
	end)
end

if State.espPlayers then
	PE.start()
end

---------------------------------------------------------------------------
-- Auto Spawn Boats (Auto Help tab)
---------------------------------------------------------------------------

-- The Dock's ShipSpawner prompt sits on the BoatSpawner part (Dock Path.Spawner.BoatSpawner).
-- The game's Spawn button fires ReplicatedStorage.Packages.Knit.Services.MountService.RE.SpawnMount
-- with the boat name. The server spawns a model named after the boat in
-- Workspace["Game Systems"]["Boat Workspace"] (attribute Owner = player name) and replaces an
-- older boat of that player. Checked in game: FireServer("Jetski") spawned a new Jetski in
-- about 0.5 s; a fire from 400 studs away also replaced it, so the server has no distance
-- check. The script still teleports to the spawner part first, as the game intends.
-- Owned boats: MountInfoService.RF.PlayerOwnsMount:InvokeServer(name) returns "Owned" for a
-- boat the player owns ("Purchase" for Barracuda, not owned).
local BOAT_TELEPORT_OFFSET = Vector3.new(0, 4, 0)
local BOAT_RETRY_SECONDS = 5
local BOAT_RESPAWN_MIN = 1 -- shortest gap between two spawns: no hot loop when the boat vanishes at once
local boatLastChar = lp.Character
local boatLastError = nil
local boatSitPrinted = false
-- Watches the spawned boat: when the game destroys it, boatNeed is set at once (signal, no wait).
local boatWatched, boatWatchConns = nil, {}

local function watchBoat(boat)
	for _, c in ipairs(boatWatchConns) do
		pcall(function()
			c:Disconnect()
		end)
	end
	table.clear(boatWatchConns)
	boatWatched = boat
	if not boat then
		return
	end
	local function gone()
		if boatWatched ~= boat then
			return
		end
		-- The boat was destroyed or taken out of the Boat Workspace: spawn it again at once.
		if State.autoBoat then
			boatNeed = true
		end
	end
	pcall(function()
		boatWatchConns[#boatWatchConns + 1] = boat.Destroying:Connect(gone)
	end)
	pcall(function()
		boatWatchConns[#boatWatchConns + 1] = boat.AncestryChanged:Connect(function(_, parent)
			if parent == nil then
				gone()
			end
		end)
	end)
end

-- The BoatSpawner part of our base (nil until Dock Path is bought; after a Rebirth it is gone
-- until Dock Path is bought again).
local function boatSpawnerOf(ty)
	if not ty then
		return nil
	end
	local po = ty:FindFirstChild("PurchasedObjects")
	if not po then
		return nil
	end
	local dock = po:FindFirstChild("Dock Path")
	if dock then
		local holder = dock:FindFirstChild("Spawner", true)
		local part = holder and holder:FindFirstChild("BoatSpawner")
		if part and part:IsA("BasePart") then
			return part
		end
	end
	for _, d in ipairs(po:GetDescendants()) do
		if d.Name == "BoatSpawner" and d:IsA("BasePart") then
			return d
		end
	end
	return nil
end

-- Our boat of this name in the shared Boat Workspace (boat models carry Owner = player name).
local function findOurBoat(name)
	local gs = workspace:FindFirstChild("Game Systems")
	local bw = gs and gs:FindFirstChild("Boat Workspace")
	if not bw then
		return nil
	end
	for _, m in ipairs(bw:GetChildren()) do
		if m.Name == name then
			local owner = m:GetAttribute("Owner")
			if owner == nil or owner == lp.Name then
				return m
			end
		end
	end
	return nil
end

-- The game's own checks before the Spawn button fires: the boat must be owned and the player
-- must have enough parts. Unknown (remote missing or error) counts as allowed.
local function mountInfoRf(name)
	local pk = ReplicatedStorage:FindFirstChild("Packages")
	local services = pk and pk:FindFirstChild("Knit")
	services = services and services:FindFirstChild("Services")
	local mi = services and services:FindFirstChild("MountInfoService")
	local rf = mi and mi:FindFirstChild("RF")
	return rf and rf:FindFirstChild(name)
end

-- The Spawn button's remote: MountService.RE.SpawnMount (older servers: MountInfoService).
local function spawnMountEvent()
	local pk = ReplicatedStorage:FindFirstChild("Packages")
	local services = pk and pk:FindFirstChild("Knit")
	services = services and services:FindFirstChild("Services")
	if not services then
		return nil
	end
	for _, svcName in ipairs({ "MountService", "MountInfoService" }) do
		local svc = services:FindFirstChild(svcName)
		if svc then
			for _, folderName in ipairs({ "RE", "RF" }) do
				local folder = svc:FindFirstChild(folderName)
				local ev = folder and folder:FindFirstChild("SpawnMount")
				if ev and ev:IsA("RemoteEvent") then
					return ev
				end
			end
		end
	end
	return nil
end

local function boatSpawnAllowed(name)
	local own = mountInfoRf("PlayerOwnsMount")
	if own and own:IsA("RemoteFunction") then
		local ok, res = pcall(function()
			return own:InvokeServer(name)
		end)
		if ok and res ~= "Owned" then
			return false, tostring(res) == "Purchase" and "not owned" or ("blocked: " .. tostring(res))
		end
	end
	local parts = mountInfoRf("HasEnoughParts")
	if parts and parts:IsA("RemoteFunction") then
		local ok, res = pcall(function()
			return parts:InvokeServer(name)
		end)
		if ok and res == false then
			return false, "not enough parts"
		end
	end
	return true
end

-- A spot far from the Dock to fire SpawnMount from: the base spawn point. The server puts
-- the boat next to the player when the player stands at the Dock, and that boat vanishes after
-- the player jumps out. Fired from the base, the boat spawns in the water at the dock's
-- SpawnPoint and stays there.
local function boatFireSpot(ty)
	local ess = ty:FindFirstChild("Essentials")
	for _, name in ipairs({ "BaseSpawn", "Part" }) do
		local spot = ess and ess:FindFirstChild(name)
		if spot and spot:IsA("BasePart") then
			return spot.Position + Vector3.new(0, 4, 0)
		end
	end
	local main = ty:FindFirstChild("MainPart")
	if main and main:IsA("BasePart") then
		return main.Position + Vector3.new(0, 4, 0)
	end
	return nil
end

-- Teleport to the fire spot, fire SpawnMount and wait for the new boat model. True when it appears.
local function spawnBoatNow(ty, name)
	local part = boatSpawnerOf(ty)
	if not part then
		return false, "no boat spawner"
	end
	local ev = spawnMountEvent()
	if not ev then
		return false, "no SpawnMount remote"
	end
	local char, hrp, hum = getChar()
	if char and hrp then
		-- Leave an old seat first: a seated character drags the old boat along when it teleports.
		if hum and hum.SeatPart then
			pcall(function()
				hum.Sit = false
			end)
			task.wait(0.2)
		end
		local spot = boatFireSpot(ty) or (part.Position + BOAT_TELEPORT_OFFSET)
		if (hrp.Position - spot).Magnitude > 6 then
			hrp.AssemblyLinearVelocity = Vector3.zero
			hrp.CFrame = CFrame.new(spot)
			task.wait(0.6)
		end
	end
	-- Dead or waiting for respawn (no living character): fire from here. The server has no
	-- distance check, so the boat still spawns while the player is dead.
	local old = findOurBoat(name)
	pcall(function()
		ev:FireServer(name)
	end)
	local t0 = os.clock()
	while os.clock() - t0 < 2.5 do
		task.wait(0.1)
		local cur = findOurBoat(name)
		if cur and cur ~= old then
			return true
		end
	end
	return false, "boat did not appear"
end

-- The game puts the owner into the new boat about 1.5 s after the spawn. Leave the seat
-- (Humanoid.Sit = false gets the character out; Jump is only a backup) and stand the
-- character on the dock land next to the spawner, so the player waits on land and the boat
-- stays in the water.
local function leaveSeat(hum)
	pcall(function()
		hum.Sit = false
	end)
	pcall(function()
		hum.Jump = true
	end)
end

-- Keep Sitting in the Boat is on: do not call exitBoatToDock. The resting branch of boatTick
-- shows "Sitting in X at the Dock" while the character sits in the boat.
local function exitBoatToDock(ty, name)
	local part = boatSpawnerOf(ty)
	if not part then
		return
	end
	local spot = part.Position + BOAT_TELEPORT_OFFSET
	-- Wait until the character sits in the new boat (or the wait runs out).
	local t0 = os.clock()
	while os.clock() - t0 < 6 do
		local char, _, hum = getChar()
		if not char then
			return
		end
		local boat = findOurBoat(name)
		if not boat then
			-- The boat was destroyed: leave it to boatTick, which spawns it again at once.
			return
		end
		local seat = hum.SeatPart
		if seat and seat:IsDescendantOf(boat) then
			break
		end
		task.wait(0.1)
	end
	-- Out of the seat, back on the dock land. Repeat if the character sits down again.
	for _ = 1, 3 do
		local char, hrp, hum = getChar()
		if not char then
			return
		end
		if hum.SeatPart then
			for _ = 1, 10 do
				leaveSeat(hum)
				task.wait(0.08)
				char, hrp, hum = getChar()
				if not hum or not hum.SeatPart then
					break
				end
			end
		end
		char, hrp, hum = getChar()
		if not char or not hrp or not hum then
			return
		end
		if hum.SeatPart then
			task.wait(0.2)
		else
			if (hrp.Position - spot).Magnitude > 3 then
				hrp.AssemblyLinearVelocity = Vector3.zero
				hrp.CFrame = CFrame.new(spot)
			end
			task.wait(0.4)
			_, _, hum = getChar()
			if hum and not hum.SeatPart then
				return
			end
		end
	end
end

-- One step of Auto Spawn Boats, called from its own loop.
local function boatTick()
	if not State.autoBoat then
		if VEH.boatDrivePrinted then
			VEH.boatDrive(0, 0)
		end
		VEH.boatParked = false
		VEH.boatParkedPrinted = false
		VEH.boatDrivePrinted = false
		boatNeed = false
		boatLastChar = lp.Character
		State.boatStatus = "Off"
		if not State.running and string.sub(State.action, 1, 5) == "Boat:" then
			State.action = "Idle"
		end
		return
	end
	local char = lp.Character
	if char ~= boatLastChar then
		boatLastChar = char
		local hum = char and char:FindFirstChildOfClass("Humanoid")
		if hum and hum.Health > 0 then
			-- A new character after a respawn: spawn the chosen boat again.
			boatNeed = true
			boatRetryAt = 0
		end
	end
	-- A dead character (or no character yet) does not stop the boat respawn: the boat only
	-- needs Dock Path and the SpawnMount remote.
	local hum = char and char:FindFirstChildOfClass("Humanoid")
	local alive = hum ~= nil and hum.Health > 0
	local name = State.boat
	if not boatNeed then
		local ourBoat = findOurBoat(name)
		if ourBoat then
			if alive and State.sitInBoat then
				local seat = hum.SeatPart
				if seat and seat:IsDescendantOf(ourBoat) then
					-- Seated: drive the boat forward out of the base shield with the game's own boat
					-- controller (the boat physics of the game; no teleporting). The bow is steered to
					-- the line from the dome centre through the boat (the outward radial), which is
					-- open water. Above State.vehicleSpeed the gas is released for a moment.
					local pos, speed = VEH.motion(ourBoat)
					local domeCenter, domeRadius = VEH.shieldDome(getTycoon())
					local dist, dx, dz = nil, nil, nil
					if domeCenter and pos then
						dx, dz = pos.X - domeCenter.X, pos.Z - domeCenter.Z
						dist = math.sqrt(dx * dx + dz * dz)
					end
					if not VEH.boatParked and dist and dist >= domeRadius + VEH.SHIELD_MARGIN then
						VEH.boatParked = true
					end
					if VEH.boatParked then
						VEH.boatDrive(0, 0)
						State.boatStatus = name .. " stopped outside the base shield"
						if not State.running then
							State.action = "Boat: stopped outside the base shield"
						end
						if not VEH.boatParkedPrinted then
							VEH.boatParkedPrinted = true
							print("[TycoonAuto] stopped " .. name .. " outside the base shield")
						end
						return
					end
					local gas, steer = 1, 0
					if dx then
						local ang = VEH.angleTo(ourBoat, dx, dz)
						steer = math.clamp(-ang * 1.5, -1, 1)
						if math.abs(ang) > 0.6 then
							gas = 0.4 -- turn first, then go
						elseif speed > State.vehicleSpeed then
							gas = 0
						end
					elseif speed > State.vehicleSpeed then
						gas = 0
					end
					local okBoat, whyBoat = VEH.boatDrive(gas, steer)
					if okBoat then
						State.boatStatus = "Driving " .. name
					else
						State.boatStatus = "Sitting in " .. name .. " (cannot drive: " .. tostring(whyBoat) .. ")"
					end
					if not State.running then
						State.action = "Boat: driving " .. name
					end
					if not boatSitPrinted then
						boatSitPrinted = true
						print("[TycoonAuto] sitting in " .. name)
					end
					if okBoat and not VEH.boatDrivePrinted then
						VEH.boatDrivePrinted = true
						print("[TycoonAuto] driving " .. name)
					end
					return
				end
			end
			State.boatStatus = name .. " spawned at the Dock"
			return
		end
		-- The boat was destroyed (or removed): spawn it again at once, dead or alive.
		boatNeed = true
		State.boatStatus = name .. " was destroyed. Spawning it again..."
	end
	if State.rebirthing then
		State.boatStatus = "Waiting for Rebirth..."
		return
	end
	if os.clock() < boatRetryAt then
		return
	end
	local ty = getTycoon()
	if not ty or not boatSpawnerOf(ty) then
		-- Dock Path is a base purchase. Without it the server ignores SpawnMount, and a new base
		-- after a Rebirth has no Dock Path until the button is bought.
		boatNeed = true
		boatRetryAt = os.clock() + 2
		State.boatStatus = "Dock Path is not in your base. Buy Dock Path in the base first."
		if not State.running then
			State.action = "Boat: buy Dock Path first"
		end
		return
	end
	local allowed, why = boatSpawnAllowed(name)
	if not allowed then
		boatNeed = false
		boatRetryAt = os.clock() + BOAT_RETRY_SECONDS
		State.boatStatus = name .. ": " .. tostring(why) .. ". Pick a boat you own."
		if not State.running then
			State.action = "Boat: " .. name .. " (" .. tostring(why) .. ")"
		end
		if boatLastError ~= name .. "|" .. tostring(why) then
			boatLastError = name .. "|" .. tostring(why)
			print("[TycoonAuto] boat " .. name .. " not spawned: " .. tostring(why))
		end
		return
	end
	State.boatStatus = "Spawning " .. name .. "..."
	if not State.running then
		State.action = "Spawning boat: " .. name
	end
	local ok, err = spawnBoatNow(ty, name)
	if ok then
		boatNeed = false
		boatRetryAt = os.clock() + BOAT_RESPAWN_MIN
		boatLastError = nil
		boatSitPrinted = false
		VEH.boatParked = false
		VEH.boatParkedPrinted = false
		VEH.boatDrivePrinted = false
		State.boatStatus = name .. " spawned at the Dock"
		if not State.running then
			State.action = "Boat: " .. name .. " spawned"
		end
		print("[TycoonAuto] spawned boat " .. name)
		-- A destroyed boat sets boatNeed at once through this signal.
		watchBoat(findOurBoat(name))
		-- Keep Sitting in the Boat: the resting branch of boatTick waits for the game to seat the
		-- character and shows "Sitting in X at the Dock"; it does not jump out. With the toggle
		-- off, leave the seat and stand on the dock.
		if not State.sitInBoat then
			exitBoatToDock(ty, name)
		end
	else
		boatNeed = true
		boatRetryAt = os.clock() + BOAT_RETRY_SECONDS
		State.boatStatus = name .. " did not appear (" .. tostring(err) .. "). Retry in " .. BOAT_RETRY_SECONDS .. " s."
		if not State.running then
			State.action = "Boat: " .. name .. " not spawned (" .. tostring(err) .. ")"
		end
		if boatLastError ~= name .. "|" .. tostring(err) then
			boatLastError = name .. "|" .. tostring(err)
			warn("[TycoonAuto] boat " .. name .. " not spawned: " .. tostring(err))
		end
	end
end

-- Auto Spawn Vehicles (Auto Vehicle Help tab)
---------------------------------------------------------------------------

-- Ground vehicles spawn from the Vehicle Garage: the SpawnPos part inside
-- PurchasedObjects.VehicleGarageUpgrade1.Spawner (the "Vehicle Garage" button, already bought in
-- a fresh base). The game's Spawn button fires MountService.RE.SpawnMount(name) (the same remote
-- as for the boats). The server spawns a model named after the vehicle in
-- Workspace["Game Systems"]["Vehicle Workspace"] (light vehicles: MRZR Buggy, ...) or
-- "Tank Workspace" (tanks), attribute Owner = player name, MountType = Vehicle or Tank,
-- DespawnAt = spawn + 300 s (the game removes it after 5 minutes), and it replaces an older
-- vehicle of the player. Checked live: SpawnMount("MRZR Buggy") fired from far away spawned the
-- buggy at the garage SpawnPos (-2319, 145, -2927) in 0.4 s.
-- Seating: unlike the boats (the game seats the owner itself), a ground vehicle has a
-- ProximityPrompt "Drive" on the driver seat (DriveSeat, a VehicleSeat): the character must be
-- next to it and fire it. Checked live: teleport to DriveSeat.Position + (0, 3, 0), wait 0.25 s,
-- fireproximityprompt -> seated in 0.25 s. The server checks the distance, so the script always
-- teleports to the seat before firing. The player's own vehicles: PlayerOwnsMount returns
-- "Owned" for MRZR Buggy (the starter buggy); every other ground vehicle was "Purchase" or
-- locked in the test account.
-- Watches the spawned vehicle: when the game destroys or despawns it (5 minute timer),
-- VEH.need is set at once (signal, no wait).
function VEH.watch(vehicle)
	for _, c in ipairs(VEH.watchConns) do
		pcall(function()
			c:Disconnect()
		end)
	end
	table.clear(VEH.watchConns)
	VEH.watched = vehicle
	if not vehicle then
		return
	end
	local function gone()
		if VEH.watched ~= vehicle then
			return
		end
		if State[VEH.kinds[VEH.kind].auto] then
			VEH.need = true
		end
	end
	pcall(function()
		VEH.watchConns[#VEH.watchConns + 1] = vehicle.Destroying:Connect(gone)
	end)
	pcall(function()
		VEH.watchConns[#VEH.watchConns + 1] = vehicle.AncestryChanged:Connect(function(_, parent)
			if parent == nil then
				gone()
			end
		end)
	end)
end

-- The garage spawner part of our base for the active kind (nil when the garage is not in the
-- base). Vehicle: PurchasedObjects.VehicleGarageUpgrade1.Spawner.SpawnPos. Tank:
-- PurchasedObjects.TankGarageUpgrade1.Spawner.CarSpawner (the part with the Spawn Tanks prompt;
-- live: at 2445.2, 149.3, -2326.8 in base Delta).
function VEH.spawnerOf(ty)
	if not ty then
		return nil
	end
	local po = ty:FindFirstChild("PurchasedObjects")
	if not po then
		return nil
	end
	local K = VEH.kinds[VEH.kind]
	local garage = po:FindFirstChild(K.garagePart)
	if garage then
		local holder = garage:FindFirstChild("Spawner", true)
		local part = holder and holder:FindFirstChild(K.partName)
		if part and part:IsA("BasePart") then
			return part
		end
		for _, d in ipairs(garage:GetDescendants()) do
			if d:IsA("BasePart") and d.Name == K.partName then
				return d
			end
		end
	end
	for _, d in ipairs(po:GetDescendants()) do
		if d.Name == K.partName and d:IsA("BasePart") then
			local owner = d.Parent and d.Parent.Parent
			local oname = owner and string.lower(owner.Name) or ""
			if string.find(oname, "garage", 1, true) then
				if VEH.kind == "vehicle" or string.find(oname, "tank", 1, true) then
					return d
				end
			end
		end
	end
	return nil
end

-- The own base shield dome: its centre and its horizontal radius in studs (nil when there
-- is no dome). The last dome seen is kept, so the drive limit also works while the shield
-- is off or the dome part is hidden.
function VEH.shieldDome(ty)
	local ess = ty and ty:FindFirstChild("Essentials")
	local shield = ess and ess:FindFirstChild("Shield")
	local dome = shield and shield:FindFirstChild("Dome")
	if dome and dome:IsA("BasePart") then
		local radius = math.max(dome.Size.X, dome.Size.Z) / 2
		if radius > 1 then
			VEH.dome = { ty = ty.Name, pos = dome.Position, radius = radius }
			return dome.Position, radius
		end
	end
	if VEH.dome and ty and VEH.dome.ty == ty.Name then
		return VEH.dome.pos, VEH.dome.radius
	end
	return nil, 0
end

-- Our models of this vehicle name (a set: model = its workspace). Light vehicles live in
-- Vehicle Workspace, tanks in Tank Workspace; both carry Owner = player name.
function VEH.our(name)
	local out = {}
	local gs = workspace:FindFirstChild("Game Systems")
	if not gs then
		return out
	end
	for _, wsName in ipairs({ "Vehicle Workspace", "Tank Workspace" }) do
		local ws = gs:FindFirstChild(wsName)
		if ws then
			for _, m in ipairs(ws:GetChildren()) do
				if m.Name == name then
					local owner = m:GetAttribute("Owner")
					if owner == nil or owner == lp.Name then
						out[m] = ws
					end
				end
			end
		end
	end
	return out
end

-- The driver seat of a vehicle and its prompt: the ProximityPrompt with ActionText "Drive" on
-- a VehicleSeat; fall back to a seat named DriveSeat.
function VEH.driveSeatOf(vehicle)
	local byName = nil
	for _, d in ipairs(vehicle:GetDescendants()) do
		if d:IsA("ProximityPrompt") then
			local part = d.Parent
			if part and part:IsA("VehicleSeat") then
				local act = string.lower(tostring(d.ActionText))
				if string.find(act, "drive", 1, true) then
					return part, d
				end
			end
		end
		if d:IsA("VehicleSeat") and string.lower(d.Name) == "driveseat" then
			byName = d
		end
	end
	if byName then
		return byName, byName:FindFirstChildOfClass("ProximityPrompt")
	end
	return nil
end

-- Sit in the driver seat: teleport next to the DriveSeat, fire its Drive prompt and wait for the
-- seat. True when the character sits in the vehicle. The wait runs out if the character dies.
function VEH.seatInVehicle(vehicle)
	local char, hrp, hum = getChar()
	if not char or not hrp or not hum then
		return false, "waiting for character"
	end
	local seat, prompt = VEH.driveSeatOf(vehicle)
	if not seat then
		return false, "no driver seat"
	end
	if hum.SeatPart and hum.SeatPart:IsDescendantOf(vehicle) then
		return true
	end
	hrp.AssemblyLinearVelocity = Vector3.zero
	if prompt then
		hrp.CFrame = CFrame.new(seat.Position + Vector3.new(0, 3, 0))
		task.wait(0.25)
		local c2, _, h2 = getChar()
		if c2 ~= char or not h2 then
			return false, "waiting for character"
		end
		if not h2.SeatPart then
			pcall(fireproximityprompt, prompt)
		end
	else
		-- No prompt: stand on the seat so the seat catches the character.
		hrp.CFrame = CFrame.new(seat.Position + Vector3.new(0, 2, 0))
	end
	local t0 = os.clock()
	while os.clock() - t0 < VEH.SEAT_WAIT do
		local c3, _, h3 = getChar()
		if c3 ~= char or not h3 then
			return false, "waiting for character"
		end
		if h3.SeatPart and h3.SeatPart:IsDescendantOf(vehicle) then
			return true
		end
		task.wait(0.1)
	end
	return false, "seat did not take"
end

-- Teleport next to the garage SpawnPos, fire SpawnMount and wait for the new vehicle model.
-- True when it appears. Dead or waiting for respawn: fire from here (the server has no distance
-- check, so the vehicle still spawns while the player is dead).
function VEH.spawnNow(ty, name)
	local part = VEH.spawnerOf(ty)
	if not part then
		return false, "no " .. VEH.kinds[VEH.kind].one .. " garage"
	end
	local ev = spawnMountEvent()
	if not ev then
		return false, "no SpawnMount remote"
	end
	local char, hrp, hum = getChar()
	if char and hrp then
		if hum and hum.SeatPart then
			VEH.drive(false)
			pcall(function()
				hum.Sit = false
			end)
			task.wait(0.2)
		end
		local spot = part.Position + VEH.GARAGE_OFFSET
		if (hrp.Position - spot).Magnitude > 6 then
			hrp.AssemblyLinearVelocity = Vector3.zero
			hrp.CFrame = CFrame.new(spot)
			task.wait(0.5)
		end
	end
	local old = VEH.our(name)
	pcall(function()
		ev:FireServer(name)
	end)
	local t0 = os.clock()
	while os.clock() - t0 < 2.5 do
		task.wait(0.1)
		for m in pairs(VEH.our(name)) do
			if not old[m] then
				return true
			end
		end
	end
	return false, VEH.kinds[VEH.kind].one .. " did not appear"
end

-- The game's mount sub-controller that drives our vehicle: "TankController" for tanks and
-- "VehicleController" for the other ground vehicles (both live in MountController). nil when
-- the game's Knit controllers cannot be reached.
function VEH.driveController()
	local vehicle = next(VEH.our(State[VEH.kinds[VEH.kind].name]))
	local subName = "VehicleController"
	local mt = vehicle and vehicle:GetAttribute("MountType")
	if mt == "Tank" or mt == "UGV" then
		subName = "TankController"
	end
	local pk = ReplicatedStorage:FindFirstChild("Packages")
	local knitModule = pk and pk:FindFirstChild("Knit")
	if not knitModule then
		return nil
	end
	local ok, Knit = pcall(require, knitModule)
	if not ok or type(Knit) ~= "table" or type(Knit.GetController) ~= "function" then
		return nil
	end
	local okM, mc = pcall(function()
		return Knit.GetController("MountController")
	end)
	if not okM or type(mc) ~= "table" or type(mc.GetSubController) ~= "function" then
		return nil
	end
	local okS, vc = pcall(function()
		return mc:GetSubController(subName)
	end)
	if okS and type(vc) == "table" and type(vc.Throttle) == "function" then
		return vc
	end
	return nil
end

-- Hold the gas of the game's vehicle controller (on = true) or let go (on = false). This is
-- the same call the game's Gas pedal / W key makes; the game moves the vehicle with its own
-- wheels and physics. The script never teleports the vehicle.
function VEH.drive(on, keepPrinted)
	on = on and true or false
	if not on and not VEH.throttle then
		return true
	end
	local vc = VEH.driveController()
	if not vc then
		return false, VEH.kinds[VEH.kind].one .. " controller not found"
	end
	local ok, err = pcall(function()
		vc:Throttle(on)
	end)
	if not ok then
		return false, tostring(err)
	end
	VEH.throttle = on
	if not on and not keepPrinted then
		VEH.drivePrinted = false
	end
	return true
end

-- Where the vehicle is and how fast it moves on the ground (studs/s). Uses the vehicle's
-- PrimaryPart, or the first BasePart when there is no PrimaryPart.
function VEH.motion(vehicle)
	local part = vehicle.PrimaryPart
	if not (part and part:IsA("BasePart")) then
		part = nil
		for _, d in ipairs(vehicle:GetDescendants()) do
			if d:IsA("BasePart") then
				part = d
				break
			end
		end
	end
	if not part then
		return nil, 0
	end
	local v = part.AssemblyLinearVelocity
	return part.Position, Vector3.new(v.X, 0, v.Z).Magnitude
end

-- Signed angle (radians) from the model's horizontal facing to the horizontal direction
-- (dx, dz): positive when that direction is to the left, negative when it is to the right.
function VEH.angleTo(model, dx, dz)
	local lk = model:GetPivot().LookVector
	local lx, lz = lk.X, lk.Z
	local m = math.sqrt(lx * lx + lz * lz)
	local wm = math.sqrt(dx * dx + dz * dz)
	if m < 1e-3 or wm < 1e-3 then
		return 0
	end
	lx, lz = lx / m, lz / m
	dx, dz = dx / wm, dz / wm
	return math.atan2(lz * dx - lx * dz, lx * dx + lz * dz)
end

-- The game's boat sub-controller (ThrottleForward, SetTouchDrive). nil when not reachable.
function VEH.boatController()
	local pk = ReplicatedStorage:FindFirstChild("Packages")
	local knitModule = pk and pk:FindFirstChild("Knit")
	if not knitModule then
		return nil
	end
	local ok, Knit = pcall(require, knitModule)
	if not ok or type(Knit) ~= "table" or type(Knit.GetController) ~= "function" then
		return nil
	end
	local okM, mc = pcall(function()
		return Knit.GetController("MountController")
	end)
	if not okM or type(mc) ~= "table" or type(mc.GetSubController) ~= "function" then
		return nil
	end
	local okS, vc = pcall(function()
		return mc:GetSubController("BoatController")
	end)
	if okS and type(vc) == "table" and type(vc.SetTouchDrive) == "function" then
		return vc
	end
	return nil
end

-- Boat drive input with the game's boat controller: gas 0 (coast / brake) to 1 (full forward),
-- steer -1 (left) to 1 (right). This is the touch-drive input the controller reads every step
-- (SetTouchDrive); the boat physics of the game moves the boat - the script never sets its
-- CFrame or velocity.
function VEH.boatDrive(gas, steer)
	local vc = VEH.boatController()
	if not vc then
		return false, "boat controller not found"
	end
	local ok, err = pcall(function()
		vc:SetTouchDrive(gas, steer)
	end)
	if not ok then
		return false, tostring(err)
	end
	return true
end

-- Hold the vehicle at rest at the stop point outside the base shield. The ground there can
-- slope down (live: a released MRZR Buggy rolled on at 52 studs/s), so a BodyVelocity and a
-- BodyAngularVelocity keep the vehicle still, and its part velocities are zeroed too.
-- VEH.releaseHold takes the hold off again.
function VEH.hold(vehicle)
	local part = vehicle.PrimaryPart
	if not (part and part:IsA("BasePart")) then
		part = nil
		for _, d in ipairs(vehicle:GetDescendants()) do
			if d:IsA("BasePart") and not d.Anchored then
				part = d
				break
			end
		end
	end
	if not part then
		return
	end
	if VEH.brakePart ~= part or not (VEH.brakeBV and VEH.brakeBV.Parent) then
		VEH.releaseHold()
		local bv = Instance.new("BodyVelocity")
		bv.Name = "TycoonAutoHold"
		bv.Velocity = Vector3.zero
		bv.MaxForce = Vector3.new(1e6, 1e6, 1e6)
		bv.P = 1e5
		bv.Parent = part
		local ba = Instance.new("BodyAngularVelocity")
		ba.Name = "TycoonAutoHoldAngular"
		ba.AngularVelocity = Vector3.zero
		ba.MaxTorque = Vector3.new(1e6, 1e6, 1e6)
		ba.P = 1e5
		ba.Parent = part
		VEH.brakePart = part
		VEH.brakeBV = bv
		VEH.brakeBA = ba
	end
	for _, d in ipairs(vehicle:GetDescendants()) do
		if d:IsA("BasePart") and not d.Anchored then
			d.AssemblyLinearVelocity = Vector3.zero
			d.AssemblyAngularVelocity = Vector3.zero
		end
	end
end

-- Take the parking hold off the vehicle (Auto Spawn Vehicles off, new vehicle, script off).
function VEH.releaseHold()
	for _, k in ipairs({ "brakeBV", "brakeBA" }) do
		local b = VEH[k]
		if b then
			pcall(function()
				b:Destroy()
			end)
		end
		VEH[k] = nil
	end
	VEH.brakePart = nil
end

-- One step of the ground mount helper (Auto Spawn Vehicles or Auto Spawn Tanks), called from
-- its own loop. The active kind is "vehicle" when Auto Spawn Vehicles is on, else "tank" when
-- Auto Spawn Tanks is on; K holds the State field names and the words of that kind. Both kinds
-- use the same code: the vehicle spawns at the Vehicle Garage, the tank at the Tank Garage.
function VEH.tick()
	local kind = VEH.kind
	if State.autoVehicle then
		kind = "vehicle"
	elseif State.autoTank then
		kind = "tank"
	end
	if kind ~= VEH.kind then
		-- The help switched between vehicles and tanks: stop the old kind and spawn the new one.
		local oldK = VEH.kinds[VEH.kind]
		VEH.drive(false)
		VEH.releaseHold()
		VEH.watch(nil)
		VEH.need = true
		VEH.retryAt = 0
		VEH.lastError = nil
		VEH.refused = nil
		VEH.refusedWhy = nil
		VEH.sitPrinted = false
		VEH.drivePrinted = false
		VEH.parked = false
		VEH.parkedPrinted = false
		VEH.spawnedName = nil
		VEH.lastChar = lp.Character
		State[oldK.status] = "Off"
		if not State.running and string.sub(State.action, 1, #oldK.word + 1) == oldK.word .. ":" then
			State.action = "Idle"
		end
		VEH.kind = kind
	end
	local K = VEH.kinds[kind]
	if not State[K.auto] then
		VEH.drive(false)
		VEH.releaseHold()
		VEH.need = false
		VEH.lastChar = lp.Character
		VEH.sitPrinted = false
		VEH.drivePrinted = false
		VEH.parked = false
		VEH.parkedPrinted = false
		VEH.spawnedName = nil
		State[K.status] = "Off"
		if not State.running and string.sub(State.action, 1, #K.word + 1) == K.word .. ":" then
			State.action = "Idle"
		end
		return
	end
	local char = lp.Character
	if char ~= VEH.lastChar then
		VEH.lastChar = char
		local humNew = char and char:FindFirstChildOfClass("Humanoid")
		if humNew and humNew.Health > 0 then
			-- A new character after a respawn: spawn the chosen vehicle again.
			VEH.need = true
			VEH.retryAt = 0
		end
	end
	local hum = char and char:FindFirstChildOfClass("Humanoid")
	local alive = hum ~= nil and hum.Health > 0
	local name = State[K.name]
	local vehicle = next(VEH.our(name))
	-- Let go of the gas when the character is dead, not seated in our thing, or Keep Sitting
	-- is off.
	if VEH.throttle and (not alive or not vehicle or not State[K.sit] or not (hum.SeatPart and hum.SeatPart:IsDescendantOf(vehicle))) then
		VEH.drive(false)
	end
	if not VEH.need then
		if vehicle then
			if alive and State[K.sit] then
				if hum.SeatPart and hum.SeatPart:IsDescendantOf(vehicle) then
					-- Out of the base shield dome: let go of the gas, hold the vehicle there.
					local pos, speed = VEH.motion(vehicle)
					if not VEH.parked then
						local domeCenter, domeRadius = VEH.shieldDome(getTycoon())
						if domeCenter and pos then
							if Vector3.new(pos.X - domeCenter.X, 0, pos.Z - domeCenter.Z).Magnitude >= domeRadius + VEH.SHIELD_MARGIN then
								VEH.parked = true
							end
						end
					end
					if VEH.parked then
						if VEH.throttle then
							VEH.drive(false)
						end
						VEH.hold(vehicle)
						State[K.status] = name .. " stopped outside the base shield"
						if not State.running then
							State.action = K.word .. ": stopped outside the base shield"
						end
						if not VEH.parkedPrinted then
							VEH.parkedPrinted = true
							print("[TycoonAuto] stopped " .. name .. " outside the base shield")
						end
						return
					end
					-- Seated: drive forward with the game's own vehicle controller (gas pedal). No
					-- teleporting; the game moves the vehicle with its wheels and physics. Above the
					-- speed cap (State.tankSpeed for tanks, State.vehicleSpeed for vehicles) the gas
					-- is released for a moment, so it only gains a little speed.
					local cap = (kind == "tank" and State.tankSpeed) or State.vehicleSpeed
					local okDrive, whyDrive
					if speed > cap then
						if VEH.throttle then
							VEH.drive(false, true)
						end
						okDrive = true
					else
						okDrive, whyDrive = VEH.drive(true)
					end
					if okDrive then
						State[K.status] = "Driving " .. name
					else
						State[K.status] = "Sitting in " .. name .. " (cannot drive: " .. tostring(whyDrive) .. ")"
					end
					if not State.running then
						State.action = K.word .. ": driving " .. name
					end
					if not VEH.sitPrinted then
						VEH.sitPrinted = true
						print("[TycoonAuto] sitting in " .. name)
					end
					if okDrive and not VEH.drivePrinted then
						VEH.drivePrinted = true
						print("[TycoonAuto] driving " .. name)
					end
					return
				end
				-- Keep Sitting in the Vehicle: go to the driver seat and fire its Drive prompt.
				VEH.drive(false)
				State[K.status] = "Sitting in " .. name .. "..."
				if not State.running then
					State.action = K.word .. ": sitting in " .. name
				end
				local ok, why = VEH.seatInVehicle(vehicle)
				if not ok then
					State[K.status] = "Could not sit in " .. name .. " (" .. tostring(why) .. "). Retry..."
				end
				return
			end
			if alive and hum.SeatPart and hum.SeatPart:IsDescendantOf(vehicle) then
				-- Keep Sitting is off and the character still sits in the vehicle: get out and stand
				-- next to the garage.
				pcall(function()
					hum.Sit = false
				end)
				pcall(function()
					hum.Jump = true
				end)
				task.wait(0.1)
				local c2, hrp2, h2 = getChar()
				if c2 and hrp2 and h2 and not h2.SeatPart then
					local part = VEH.spawnerOf(getTycoon())
					if part then
						hrp2.AssemblyLinearVelocity = Vector3.zero
						hrp2.CFrame = CFrame.new(part.Position + VEH.GARAGE_OFFSET)
					end
				end
			end
			State[K.status] = name .. " spawned at " .. K.at
			return
		end
		-- The thing was destroyed or despawned: spawn it again at once, dead or alive.
		VEH.need = true
		if VEH.spawnedName == name then
			State[K.status] = name .. " was destroyed. Spawning it again..."
		elseif VEH.refused == name then
			-- The last check refused this name: keep the reason in the status.
			State[K.status] = name .. ": " .. tostring(VEH.refusedWhy) .. ". Pick a " .. K.one .. " you own."
		else
			-- A new name was picked: nothing was spawned for it yet.
			State[K.status] = "Spawning " .. name .. "..."
		end
	end
	if State.rebirthing then
		State[K.status] = "Waiting for Rebirth..."
		return
	end
	if os.clock() < VEH.retryAt then
		return
	end
	local ty = getTycoon()
	if not ty or not VEH.spawnerOf(ty) then
		-- The garage is a base building. Without it the server ignores SpawnMount.
		VEH.need = true
		VEH.retryAt = os.clock() + 2
		State[K.status] = K.garage .. " is not in your base. Buy " .. K.garage .. " in the base first."
		if not State.running then
			State.action = K.word .. ": buy " .. K.garage .. " first"
		end
		return
	end
	-- The ownership check is a remote call and can take some seconds: show it in the status.
	State[K.status] = "Checking " .. name .. "..."
	if not State.running then
		State.action = "Checking " .. K.one .. ": " .. name
	end
	local allowed, why = boatSpawnAllowed(name)
	if not allowed then
		VEH.need = false
		VEH.retryAt = os.clock() + VEH.RETRY_SECONDS
		VEH.refused = name
		VEH.refusedWhy = why
		State[K.status] = name .. ": " .. tostring(why) .. ". Pick a " .. K.one .. " you own."
		if not State.running then
			State.action = K.word .. ": " .. name .. " (" .. tostring(why) .. ")"
		end
		if VEH.lastError ~= name .. "|" .. tostring(why) then
			VEH.lastError = name .. "|" .. tostring(why)
			print("[TycoonAuto] " .. K.one .. " " .. name .. " not spawned: " .. tostring(why))
		end
		return
	end
	State[K.status] = "Spawning " .. name .. "..."
	if not State.running then
		State.action = "Spawning " .. K.one .. ": " .. name
	end
	local ok, err = VEH.spawnNow(ty, name)
	if ok then
		VEH.need = false
		VEH.retryAt = os.clock() + VEH.RESPAWN_MIN
		VEH.lastError = nil
		VEH.refused = nil
		VEH.refusedWhy = nil
		VEH.sitPrinted = false
		VEH.drivePrinted = false
		VEH.releaseHold()
		VEH.parked = false
		VEH.parkedPrinted = false
		VEH.spawnedName = name
		State[K.status] = name .. " spawned at " .. K.at
		if not State.running then
			State.action = K.word .. ": " .. name .. " spawned"
		end
		print("[TycoonAuto] spawned " .. K.one .. " " .. name)
		VEH.watch(next(VEH.our(name)))
	else
		VEH.need = true
		VEH.retryAt = os.clock() + VEH.RETRY_SECONDS
		State[K.status] = name .. " did not appear (" .. tostring(err) .. "). Retry in " .. VEH.RETRY_SECONDS .. " s."
		if not State.running then
			State.action = K.word .. ": " .. name .. " not spawned (" .. tostring(err) .. ")"
		end
		if VEH.lastError ~= name .. "|" .. tostring(err) then
			VEH.lastError = name .. "|" .. tostring(err)
			warn("[TycoonAuto] " .. K.one .. " " .. name .. " not spawned: " .. tostring(err))
		end
	end
end

-- Auto Spawn Planes (Auto Plane Help tab)
---------------------------------------------------------------------------

-- Planes spawn from the Plane Hangar: the PlaneSpawner part inside
-- PurchasedObjects["Plane Hangar Frame"].PlaneSpawner (ProximityPrompt "Spawn", ObjectText
-- "Planes"; its SpawnPoint is next to it). The Spawn button fires
-- MountService.RE.SpawnMount(name) (the same remote as for boats and vehicles). The server
-- spawns a model named after the plane in Workspace["Game Systems"]["Plane Workspace"]
-- (attribute Owner = player name, MountType = Plane, ConfigName = PlaneConfig, OriginalCFrame =
-- the spawn CFrame, DespawnTimerDefault = 300 s) and replaces an older plane of the player.
-- Checked live 2026-12-31 (client 12976, base Delta): SpawnMount("P-51 Mustang") fired from
-- about 590 studs away spawned the P-51 at the base Plane Hangar SpawnPoint
-- (2082.1, 153.8, -2566.1) in under 1 s; a second fire replaced it (Mount282 -> Mount284).
-- MountInfoService.RF.PlayerOwnsMount/HasEnoughParts: P-51 Mustang = "Owned" (starter plane),
-- every other plane = the unlock it needs (Operation, Gamepass, Trading, ...).
-- The plane is not driven and the character is not seated in it: the script only spawns it.

-- The PlaneSpawner part of our base (nil until Plane Hangar Frame is bought; after a Rebirth it
-- is gone until it is bought again).
local function planeSpawnerOf(ty)
	if not ty then
		return nil
	end
	local po = ty:FindFirstChild("PurchasedObjects")
	if not po then
		return nil
	end
	local hangar = po:FindFirstChild("Plane Hangar Frame")
	if hangar then
		local holder = hangar:FindFirstChild("PlaneSpawner")
		local part = holder and holder:FindFirstChild("PlaneSpawner")
		if part and part:IsA("BasePart") then
			return part
		end
	end
	for _, d in ipairs(po:GetDescendants()) do
		if d.Name == "PlaneSpawner" and d:IsA("BasePart") then
			return d
		end
	end
	return nil
end

-- Our plane of this name in the shared Plane Workspace (plane models carry Owner = player
-- name).
local function findOurPlane(name)
	local gs = workspace:FindFirstChild("Game Systems")
	local pw = gs and gs:FindFirstChild("Plane Workspace")
	if not pw then
		return nil
	end
	for _, m in ipairs(pw:GetChildren()) do
		if m.Name == name then
			local owner = m:GetAttribute("Owner")
			if owner == nil or owner == lp.Name then
				return m
			end
		end
	end
	return nil
end

-- Watches the spawned plane: when the game destroys it (5 minute timer) or takes it out of the
-- Plane Workspace, PLANE.need is set at once (signal, no wait).
local function watchPlane(plane)
	for _, c in ipairs(PLANE.watchConns) do
		pcall(function()
			c:Disconnect()
		end)
	end
	table.clear(PLANE.watchConns)
	PLANE.watched = plane
	if not plane then
		return
	end
	local function gone()
		if PLANE.watched ~= plane then
			return
		end
		if State.autoPlane then
			PLANE.need = true
		end
	end
	pcall(function()
		PLANE.watchConns[#PLANE.watchConns + 1] = plane.Destroying:Connect(gone)
	end)
	pcall(function()
		PLANE.watchConns[#PLANE.watchConns + 1] = plane.AncestryChanged:Connect(function(_, parent)
			if parent == nil then
				gone()
			end
		end)
	end)
end

-- Teleport next to the Plane Hangar spawner, fire SpawnMount and wait for the new plane model.
-- True when it appears. Dead or waiting for respawn: fire from here (the server has no
-- distance check).
local function spawnPlaneNow(ty, name)
	local part = planeSpawnerOf(ty)
	if not part then
		return false, "no plane spawner"
	end
	local ev = spawnMountEvent()
	if not ev then
		return false, "no SpawnMount remote"
	end
	local char, hrp, hum = getChar()
	if char and hrp then
		if hum and hum.SeatPart then
			pcall(function()
				hum.Sit = false
			end)
			task.wait(0.2)
		end
		local spot = part.Position + Vector3.new(0, 4, 0)
		if (hrp.Position - spot).Magnitude > 6 then
			hrp.AssemblyLinearVelocity = Vector3.zero
			hrp.CFrame = CFrame.new(spot)
			task.wait(0.5)
		end
	end
	local old = findOurPlane(name)
	pcall(function()
		ev:FireServer(name)
	end)
	local t0 = os.clock()
	while os.clock() - t0 < 2.5 do
		task.wait(0.1)
		local cur = findOurPlane(name)
		if cur and cur ~= old then
			return true
		end
	end
	return false, "plane did not appear"
end

-- One step of Auto Spawn Planes, called from its own loop.
local function planeTick()
	if not State.autoPlane then
		PLANE.need = false
		PLANE.lastChar = lp.Character
		PLANE.spawnedName = nil
		State.planeStatus = "Off"
		if not State.running and string.sub(State.action, 1, 6) == "Plane:" then
			State.action = "Idle"
		end
		return
	end
	local char = lp.Character
	if char ~= PLANE.lastChar then
		PLANE.lastChar = char
		local humNew = char and char:FindFirstChildOfClass("Humanoid")
		if humNew and humNew.Health > 0 then
			-- A new character after a respawn: spawn the chosen plane again.
			PLANE.need = true
			PLANE.retryAt = 0
		end
	end
	local name = State.plane
	if not PLANE.need then
		if findOurPlane(name) then
			State.planeStatus = name .. " spawned at the Plane Hangar"
			return
		end
		-- The plane was destroyed or taken away: spawn it again at once.
		PLANE.need = true
		if PLANE.spawnedName == name then
			State.planeStatus = name .. " was destroyed. Spawning it again..."
		elseif PLANE.refused == name then
			-- The last check refused this plane: keep the reason in the status.
			State.planeStatus = name .. ": " .. tostring(PLANE.refusedWhy) .. ". Pick a plane you own."
		else
			-- A new plane name was picked: nothing was spawned for it yet.
			State.planeStatus = "Spawning " .. name .. "..."
		end
	end
	if State.rebirthing then
		State.planeStatus = "Waiting for Rebirth..."
		return
	end
	if os.clock() < PLANE.retryAt then
		return
	end
	local ty = getTycoon()
	if not ty or not planeSpawnerOf(ty) then
		-- Plane Hangar Frame is a base purchase. Without it the server ignores SpawnMount.
		PLANE.need = true
		PLANE.retryAt = os.clock() + 2
		State.planeStatus = "Plane Hangar is not in your base. Buy Plane Hangar Frame in the base first."
		if not State.running then
			State.action = "Plane: buy Plane Hangar first"
		end
		return
	end
	State.planeStatus = "Checking " .. name .. "..."
	if not State.running then
		State.action = "Checking plane: " .. name
	end
	local allowed, why = boatSpawnAllowed(name)
	if not allowed then
		PLANE.need = false
		PLANE.retryAt = os.clock() + PLANE.RETRY_SECONDS
		PLANE.refused = name
		PLANE.refusedWhy = why
		State.planeStatus = name .. ": " .. tostring(why) .. ". Pick a plane you own."
		if not State.running then
			State.action = "Plane: " .. name .. " (" .. tostring(why) .. ")"
		end
		if PLANE.lastError ~= name .. "|" .. tostring(why) then
			PLANE.lastError = name .. "|" .. tostring(why)
			print("[TycoonAuto] plane " .. name .. " not spawned: " .. tostring(why))
		end
		return
	end
	State.planeStatus = "Spawning " .. name .. "..."
	if not State.running then
		State.action = "Spawning plane: " .. name
	end
	local ok, err = spawnPlaneNow(ty, name)
	if ok then
		PLANE.need = false
		PLANE.retryAt = os.clock() + PLANE.RESPAWN_MIN
		PLANE.lastError = nil
		PLANE.refused = nil
		PLANE.refusedWhy = nil
		PLANE.spawnedName = name
		State.planeStatus = name .. " spawned at the Plane Hangar"
		if not State.running then
			State.action = "Plane: " .. name .. " spawned"
		end
		print("[TycoonAuto] spawned plane " .. name)
		watchPlane(findOurPlane(name))
	else
		PLANE.need = true
		PLANE.retryAt = os.clock() + PLANE.RETRY_SECONDS
		State.planeStatus = name .. " did not appear (" .. tostring(err) .. "). Retry in " .. PLANE.RETRY_SECONDS .. " s."
		if not State.running then
			State.action = "Plane: " .. name .. " not spawned (" .. tostring(err) .. ")"
		end
		if PLANE.lastError ~= name .. "|" .. tostring(err) then
			PLANE.lastError = name .. "|" .. tostring(err)
			warn("[TycoonAuto] plane " .. name .. " not spawned: " .. tostring(err))
		end
	end
end

-- Auto Steal Part Crates (PC.tick). The game gives the prompt to hold a key: the hold is
-- started with ProximityPrompt:InputHoldBegin() and finished with InputHoldEnd() after the
-- prompt's HoldDuration (1 s for Part Crates and for the depot prompt). Checked live: a hold
-- of 1.15 s did not pick up the crate, 1.7 s did.
function PC.hold(prompt)
	local dur = math.max(tonumber(prompt.HoldDuration) or 1, 0.2)
	local ok = pcall(function()
		if prompt.InputHoldBegin and prompt.InputHoldEnd then
			prompt:InputHoldBegin()
			task.wait(dur + 0.9)
			prompt:InputHoldEnd()
		elseif type(fireproximityprompt) == "function" then
			fireproximityprompt(prompt)
		end
	end)
	return ok
end

-- The crate in the character's hands: the game joins it to the Torso with the joint named
-- "CrateWeld" (Config Pickup.Weld.Name).
function PC.handCrate()
	local ch = lp.Character
	local folder = PC.folder()
	if not ch or not folder then
		return nil
	end
	for _, m in ipairs(folder:GetChildren()) do
		local main = m:FindFirstChild("MainPart")
		if main and main:IsA("BasePart") then
			for _, j in ipairs(main:GetJoints()) do
				if j.Name == "CrateWeld" then
					for _, part in ipairs({ j.Part0, j.Part1 }) do
						if part and part:IsDescendantOf(ch) then
							return m
						end
					end
				end
			end
		end
	end
	return nil
end

-- Part Crates of other bases that can be picked up now (not carried, dropped or disabled),
-- nearest to the character first.
function PC.targets(origin)
	local folder = PC.folder()
	local list = {}
	if not folder then
		return list
	end
	for _, m in ipairs(folder:GetChildren()) do
		local owner = m:GetAttribute("Owner")
		local main = m:FindFirstChild("MainPart")
		local mark = m:GetAttribute("Disabled") == true or m:GetAttribute("WasStolen") == true or m:GetAttribute("Claimed") == true
		local okOwner = State.stealOwner == "" or owner == State.stealOwner
		local okKind = State.stealKind == "Any" or PC.kindOf(m) == State.stealKind
		if owner and owner ~= lp.Name and okOwner and okKind and not mark and main and main:IsA("BasePart") and main.Anchored then
			local promptPart = m:FindFirstChild("PromptPart")
			local prompt = promptPart and promptPart:FindFirstChildOfClass("ProximityPrompt")
			if promptPart and prompt then
				local pos = promptPart.Position
				list[#list + 1] = { model = m, part = promptPart, prompt = prompt, pos = pos, dist = origin and (pos - origin).Magnitude or 0 }
			end
		end
	end
	if origin then
		table.sort(list, function(a, b)
			return a.dist < b.dist
		end)
	end
	return list
end

-- The own factory for a crate kind ("Air", "Land", "Naval"): the PurchasedObjects model with
-- the attribute PartCrateSpawner = kind, e.g. "Factory Air Vehicles" (attributes PartResource
-- and PartCrateSpawner). A stolen crate dropped at its SpawnPoint is collected as parts
-- (checked live: +5 parts = the Config value MaxPartsPerCrate). A crate dropped when the
-- factory has no room is eaten for no parts (checked live at 15/15), so PC.tick waits first.
function PC.factory(kind)
	local ty = getTycoon()
	if not ty then
		return nil, "Waiting for your base..."
	end
	local objs = ty:FindFirstChild("PurchasedObjects")
	local f = nil
	if objs and kind then
		for _, o in ipairs(objs:GetChildren()) do
			if o:GetAttribute("PartCrateSpawner") == kind then
				f = o
				break
			end
		end
	end
	local spot = f and f:FindFirstChild("SpawnPoint")
	if not spot or not spot:IsA("BasePart") then
		return nil, "Your base has no " .. tostring(kind) .. " vehicle factory. Buy it in the base first."
	end
	return spot, f
end

-- Parts of the own factory of a kind, from its display label ("7 / 15" = parts / max).
-- Returns nil when the label is missing or not a number pair.
function PC.parts(kind)
	local spot, f = PC.factory(kind)
	if not spot or not f then
		return nil
	end
	local disp = f:FindFirstChild("Display1", true)
	local bar = disp and disp:FindFirstChild("ProgressBar", true)
	local label = bar and bar:FindFirstChild("Label")
	local cur, max = label and string.match(tostring(label.Text), "^(%d+)%s*/%s*(%d+)")
	return tonumber(cur), tonumber(max)
end

-- Room for a full crate (5 parts) in the own factory of a kind; info is " (7/15)".
function PC.room(kind)
	local cur, max = PC.parts(kind)
	if not cur or not max then
		return 5, ""
	end
	return max - cur, " (" .. cur .. "/" .. max .. ")"
end

-- Drop the crate in the hands with the game's own Drop remote (CollectibleService RF
-- RequestCollectibleDrop; checked live: returns true). The server keeps it only when the
-- character stands in the own matching factory; the crate model is removed and parts added.
function PC.drop()
	local rs = game:GetService("ReplicatedStorage")
	local svc = rs.Packages.Knit.Services:FindFirstChild("CollectibleService")
	local rf = svc and svc:FindFirstChild("RF")
	local drop = rf and rf:FindFirstChild("RequestCollectibleDrop")
	if not drop then
		return false, "no RequestCollectibleDrop"
	end
	local ok, res = pcall(function()
		return drop:InvokeServer()
	end)
	return ok and res == true, res
end

-- One step of Auto Steal Part Crates, called from its own loop.
function PC.tick()
	if not State.autoStealCrates then
		PC.carried = nil
		State.stealStatus = "Off"
		if not State.running and string.sub(State.action, 1, 6) == "Steal:" then
			State.action = "Idle"
		end
		return
	end
	local char, hrp, hum = getChar()
	if not char or not hrp then
		State.stealStatus = "Waiting for respawn..."
		return
	end
	if State.rebirthing then
		State.stealStatus = "Waiting for Rebirth..."
		return
	end
	if hum and hum.SeatPart then
		pcall(function()
			hum.Sit = false
		end)
		task.wait(0.3)
	end
	local carried = PC.handCrate()
	if carried then
		PC.carried = carried
		-- Take the crate to the own factory of its kind and drop it there for parts.
		local kind = PC.kindOf(carried)
		local spot, f = PC.factory(kind)
		if not spot then
			State.stealStatus = tostring(f)
			return
		end
		local room, info = PC.room(kind)
		if room < 5 then
			State.stealStatus = tostring(kind) .. " parts are full" .. info .. ". Spawn vehicles to make room. Waiting..."
			if not State.running then
				State.action = "Steal: waiting for factory room"
			end
			return
		end
		local _, hrp2, hum2 = getChar()
		if not hrp2 then
			State.stealStatus = "Waiting for respawn..."
			return
		end
		State.stealStatus = "Collecting " .. carried.Name .. " at the " .. kind .. " factory..."
		if not State.running then
			State.action = "Steal: collecting at the factory"
		end
		if hum2 and hum2.SeatPart then
			pcall(function()
				hum2.Sit = false
			end)
			task.wait(0.2)
		end
		hrp2.AssemblyLinearVelocity = Vector3.zero
		hrp2.CFrame = CFrame.new(spot.Position + Vector3.new(0, 5, 0))
		task.wait(0.5)
		local _, hrp3 = getChar()
		if hrp3 then
			hrp3.AssemblyLinearVelocity = Vector3.zero
		end
		local ok, res = PC.drop()
		-- Collected: the factory takes the crate and the crate model is removed (checked live:
		-- within 1 s). Wait up to 2.5 s for that.
		local done = false
		if ok then
			local t0 = os.clock()
			while os.clock() - t0 < 2.5 do
				if carried.Parent == nil or carried:FindFirstChild("MainPart") == nil then
					done = true
					break
				end
				task.wait(0.1)
			end
		end
		if done then
			PC.done = PC.done + 1
			PC.carried = nil
			State.stealStatus = "Stole " .. carried.Name .. ": +5 " .. kind .. " parts" .. info .. " (" .. PC.done .. " total)."
			if not State.running then
				State.action = "Steal: collected " .. carried.Name
			end
			print("[TycoonAuto] collected stolen crate " .. carried.Name .. " at the " .. kind .. " factory (+5 parts)")
		else
			State.stealStatus = carried.Name .. ": the factory did not collect it (" .. tostring(res) .. "). Retrying..."
		end
		return
	end
	PC.carried = nil
	-- Nothing in hand: go to the nearest Part Crate of another base and hold its Pick Up prompt.
	local list = PC.targets(hrp.Position)
	if #list == 0 then
		State.stealStatus = "No Part Crates to steal" .. ((State.stealOwner ~= "" or State.stealKind ~= "Any") and " for the chosen base or type" or "") .. ". Waiting for new ones..."
		if not State.running then
			State.action = "Steal: waiting for crates"
		end
		return
	end
	local now = os.clock()
	local target = nil
	local blocked = nil
	local rooms = {}
	for _, c in ipairs(list) do
		if (PC.retryAt[c.model] or 0) <= now then
			local kind = PC.kindOf(c.model)
			if rooms[kind] == nil then
				local r, inf = PC.room(kind)
				rooms[kind] = { r, inf }
			end
			if rooms[kind][1] >= 5 then
				target = c
				break
			elseif not blocked then
				blocked = tostring(kind) .. " parts are full" .. rooms[kind][2]
			end
		end
	end
	if not target then
		if blocked then
			State.stealStatus = blocked .. ". Spawn vehicles to make room. Waiting..."
			if not State.running then
				State.action = "Steal: waiting for factory room"
			end
		else
			State.stealStatus = string.format("%d Part Crates left. Retrying...", #list)
		end
		return
	end
	State.stealStatus = "Stealing " .. target.model.Name .. "..."
	if not State.running then
		State.action = "Steal: " .. target.model.Name
	end
	hrp.AssemblyLinearVelocity = Vector3.zero
	hrp.CFrame = CFrame.new(target.pos + Vector3.new(0, 3, 0))
	task.wait(0.6)
	local _, hrp2 = getChar()
	if hrp2 then
		hrp2.AssemblyLinearVelocity = Vector3.zero
	end
	if target.model.Parent and target.prompt.Parent then
		PC.hold(target.prompt)
	end
	task.wait(0.4)
	local main = target.model.Parent and target.model:FindFirstChild("MainPart")
	local _, hrp3 = getChar()
	local near = main and hrp3 and (main.Position - hrp3.Position).Magnitude < 8
	if PC.handCrate() == target.model or (main and main.Anchored == false and near) then
		PC.carried = target.model
		PC.retryAt[target.model] = nil
		State.stealStatus = "Stole " .. target.model.Name .. ". Going to the " .. tostring(PC.kindOf(target.model)) .. " factory..."
		if not State.running then
			State.action = "Steal: going to the factory"
		end
		print("[TycoonAuto] stole part crate " .. target.model.Name)
	else
		PC.retryAt[target.model] = os.clock() + 6
		State.stealStatus = target.model.Name .. ": pickup failed. Retry in 6 s."
	end
end

-- The base shield is the purchased "Base Shield" generator. Its one ProximityPrompt shows what
-- it does now: "Repair $25,000" (broken, shield off), "Enable Shield" (off) or "Disable Shield"
-- (on). The server checks the distance, so the character must stand at the prompt when it fires.
local function shieldPromptOf(ty)
	local objs = ty and ty:FindFirstChild("PurchasedObjects")
	local bs = objs and objs:FindFirstChild("Base Shield")
	local gen = bs and bs:FindFirstChild("Generator")
	local part = gen and gen:FindFirstChild("Prompt")
	local prompt = part and part:FindFirstChild("Generator")
	if part and prompt and prompt:IsA("ProximityPrompt") then
		return part, prompt
	end
	return nil
end

-- One step of Turn Off Shield with Auto Help, called from its own loop.
local function shieldTick()
	local ty = getTycoon()
	local active = ty ~= nil and ty:GetAttribute("ShieldActive") == true
	if not State.shieldOff then
		State.shieldStatus = "Off (the shield is not changed)"
		return
	end
	if not (State.autoBoat or State.autoDock or State.autoVehicle or State.autoGarage or State.autoTank or State.autoPlane) then
		State.shieldStatus = (active and "Base shield is on." or "Base shield is off.") .. " Waiting for Auto Help."
		return
	end
	if State.rebirthing then
		State.shieldStatus = "Waiting for Rebirth..."
		return
	end
	local part, prompt = shieldPromptOf(ty)
	if not prompt then
		State.shieldStatus = "Base Shield is not in your base."
		return
	end
	if not active then
		-- The shield is already off: broken (needs repair) or ready (Enable Shield). Do not repair.
		State.shieldStatus = "Base shield is off."
		return
	end
	if os.clock() < shieldRetryAt or shieldBusy then
		return
	end
	if type(fireproximityprompt) ~= "function" then
		State.shieldStatus = "This executor has no fireproximityprompt. Cannot press the shield prompt."
		return
	end
	if not prompt.Enabled or string.find(string.lower(tostring(prompt.ActionText)), "disable") == nil then
		-- The prompt is on cooldown after the last change: wait until it is ready.
		State.shieldStatus = "Waiting for the shield prompt..."
		return
	end
	local char, hrp, hum = getChar()
	if not char or not hrp or not hum or hum.SeatPart then
		State.shieldStatus = "Waiting for the character..."
		return
	end
	shieldBusy = true
	State.shieldStatus = "Turning the base shield off..."
	local back = hrp.CFrame
	local ok = pcall(function()
		hrp.AssemblyLinearVelocity = Vector3.zero
		hrp.CFrame = CFrame.new(part.Position + Vector3.new(0, 3, 0))
		task.wait(0.25)
		fireproximityprompt(prompt)
	end)
	task.wait(0.15)
	local char2, hrp2, hum2 = getChar()
	if char2 == char and hrp2 and not (hum2 and hum2.SeatPart) then
		hrp2.AssemblyLinearVelocity = Vector3.zero
		hrp2.CFrame = back
	end
	local off = false
	for _ = 1, 15 do
		if ty:GetAttribute("ShieldActive") ~= true then
			off = true
			break
		end
		task.wait(0.1)
	end
	if not ok then
		State.shieldStatus = "Shield prompt failed. Retry in 1 s."
		shieldRetryAt = os.clock() + 1
	elseif off then
		State.shieldStatus = "Base shield turned off."
		print("[TycoonAuto] base shield turned off")
	else
		State.shieldStatus = "Shield did not turn off. Retry in 1 s."
		shieldRetryAt = os.clock() + 1
	end
	shieldBusy = false
end

-- The base C-RAM (Counter-Rocket, Artillery, Mortar): PurchasedObjects.CRAM.CRAM. Its
-- DisablePart.Disable ProximityPrompt turns it off (HoldDuration 0.5): the ActionText is
-- "Disable" while the C-RAM is on and "Enable" after it is off. The prompt is disabled while
-- the C-RAM is broken (Broken.Value = true, Repair $ 50,000) or on cooldown. Checked live.
function PLANE.cramOf(ty)
	local objs = ty and ty:FindFirstChild("PurchasedObjects")
	local root = objs and objs:FindFirstChild("CRAM")
	local c = root and root:FindFirstChild("CRAM")
	local part = c and c:FindFirstChild("DisablePart")
	local prompt = part and part:FindFirstChild("Disable")
	if part and prompt and prompt:IsA("ProximityPrompt") then
		return c, prompt
	end
	return nil
end

-- One step of Turn Off C-RAM with Auto Help, called from its own loop.
function PLANE.cramTick()
	local ty = getTycoon()
	if not State.cramOff then
		State.cramStatus = "Off (the C-RAM is not changed)"
		return
	end
	if not State.autoPlane then
		local _, pr = PLANE.cramOf(ty)
		local on = pr and pr.Enabled and string.find(string.lower(tostring(pr.ActionText)), "disable") ~= nil
		State.cramStatus = (on and "C-RAM is on." or "C-RAM is off.") .. " Waiting for Auto Spawn Planes."
		return
	end
	if State.rebirthing then
		State.cramStatus = "Waiting for Rebirth..."
		return
	end
	local c, prompt = PLANE.cramOf(ty)
	if not c then
		State.cramStatus = "C-RAM is not in your base."
		return
	end
	local action = string.lower(tostring(prompt.ActionText))
	if string.find(action, "enable") ~= nil then
		State.cramStatus = "C-RAM is off."
		return
	end
	if not prompt.Enabled then
		local broken = c:FindFirstChild("Broken")
		if broken and broken:IsA("BoolValue") and broken.Value then
			State.cramStatus = "C-RAM is broken. Repair it first."
		else
			State.cramStatus = "Waiting for the C-RAM prompt..."
		end
		return
	end
	if os.clock() < PLANE.cramRetryAt or PLANE.cramBusy then
		return
	end
	local char, hrp, hum = getChar()
	if not char or not hrp or not hum or hum.SeatPart then
		State.cramStatus = "Waiting for the character..."
		return
	end
	PLANE.cramBusy = true
	State.cramStatus = "Turning the C-RAM off..."
	local back = hrp.CFrame
	local part = prompt.Parent
	local ok = pcall(function()
		hrp.AssemblyLinearVelocity = Vector3.zero
		hrp.CFrame = CFrame.new(part.Position + Vector3.new(0, 3, 0))
		task.wait(0.6)
		prompt:InputHoldBegin()
		task.wait(math.max(tonumber(prompt.HoldDuration) or 0.5, 0.2) + 0.7)
		prompt:InputHoldEnd()
	end)
	task.wait(0.15)
	local char2, hrp2, hum2 = getChar()
	if char2 == char and hrp2 and not (hum2 and hum2.SeatPart) then
		hrp2.AssemblyLinearVelocity = Vector3.zero
		hrp2.CFrame = back
	end
	local off = false
	for _ = 1, 15 do
		if string.find(string.lower(tostring(prompt.ActionText)), "enable") ~= nil then
			off = true
			break
		end
		task.wait(0.1)
	end
	if not ok then
		State.cramStatus = "C-RAM prompt failed. Retry in 1 s."
		PLANE.cramRetryAt = os.clock() + 1
	elseif off then
		State.cramStatus = "C-RAM turned off."
		print("[TycoonAuto] C-RAM turned off")
	else
		State.cramStatus = "C-RAM did not turn off. Retry in 1 s."
		PLANE.cramRetryAt = os.clock() + 1
	end
	PLANE.cramBusy = false
end

local function main()
	State.lastBuyAt = os.clock()
	while not State.destroyed do
		-- Auto Spawn Boats, Auto Spawn Vehicles, Auto Spawn Tanks and Auto Spawn Planes hold the
		-- character at the Dock, the Vehicle Garage, the Tank Garage or the Plane Hangar, Auto Kill
		-- Help (and TP to Player) holds it at the far spot, the default place or the chosen player
		-- and Auto Collect moves it from fragment to fragment, so the Auto Farm cycle waits.
		if not State.running or State.autoBoat or State.autoVehicle or State.autoTank or State.autoPlane or State.autoKillHelp or State.tpPlayer or State.autoCollect or State.autoStealCrates then
			task.wait(0.15)
		else
			local ok, err = pcall(cycle)
			if not ok then
				State.action = "Error: " .. tostring(err):sub(1, 60)
				task.wait(0.5)
			elseif State.running then
				task.wait(State.buyMode == "stand" and 0.05 or 0.1)
			end
		end
	end
end

task.spawn(main)

-- Auto Respawn, Reset Character When Downed and Auto Kill Help have their own loop, so a
-- long walk or pump does not delay them.
task.spawn(function()
	while not State.destroyed do
		pcall(respawnCheck)
		pcall(downedCheck)
		pcall(killHelpTick)
		task.wait(0.08)
	end
end)

-- Auto Spawn Boats has its own loop too.
task.spawn(function()
	while not State.destroyed do
		pcall(boatTick)
		task.wait(0.15)
	end
end)

-- Auto Spawn Vehicles (Auto Vehicle Help tab) has its own loop too.
task.spawn(function()
	while not State.destroyed do
		pcall(VEH.tick)
		task.wait(0.15)
	end
end)

-- Auto Spawn Planes (Auto Plane Help tab) has its own loop too.
task.spawn(function()
	while not State.destroyed do
		pcall(planeTick)
		task.wait(0.15)
	end
end)

-- Turn Off Shield and Turn Off C-RAM with Auto Help have their own loop too.
task.spawn(function()
	while not State.destroyed do
		pcall(shieldTick)
		pcall(PLANE.cramTick)
		task.wait(0.3)
	end
end)

-- Auto Steal Part Crates (Auto Steal Part Crates tab) has its own loop too.
task.spawn(function()
	while not State.destroyed do
		pcall(PC.tick)
		task.wait(0.2)
	end
end)

-- Auto Collect and ESP (Misc tab) have their own loop too. The ESP highlights are removed
-- when the loop ends (script destroyed).
task.spawn(function()
	while not State.destroyed do
		pcall(collectTick)
		pcall(espTick)
		task.wait(0.2)
	end
	for _, hl in pairs(espHighlights) do
		pcall(function()
			hl:Destroy()
		end)
	end
	table.clear(espHighlights)
end)

---------------------------------------------------------------------------
-- FPS Boost (Misc tab, "FPS Boost" section)
---------------------------------------------------------------------------

-- Client-side visual reductions for more FPS, made from common Roblox FPS booster scripts:
--   * scriptblox.com/raw/Universal-Script-FPS-boost-30292: RunService:Set3dRenderingEnabled(false)
--     stops the 3D drawing (the reference script also hides the GUIs; this one does not, so the
--     panel stays usable).
--   * GRIPPERTV / milkteaaa FPS-Booster: GlobalShadows off, terrain water waves to 0.
--   * notextures-roblox, TheMK01/Roblox-FPS-Optimizer: Decal + Texture transparency 1,
--     ParticleEmitter / Trail / Beam / Fire / Smoke / Sparkles / Highlight off, post-processing
--     effects off, lights without shadows.
-- Every change is local (this client only) and reversible: the old value of each property is
-- kept per instance in FB.save[key] and written back when its toggle goes off, or when the
-- script is destroyed. No instance is destroyed. The code sits in a do block so it needs no
-- new top-level local (the chunk is near the 200 local register limit).
-- Settings this executor does not expose are skipped: no settings() / RenderSettings /
-- UserGameSettings here, so there is no graphics quality level switch.
do
	local FB = {
		save = {}, -- key -> { instance -> { property name, old value } }
		conn = nil, -- workspace.DescendantAdded (new objects get the changes too)
		lightConn = nil, -- Lighting.DescendantAdded (post-processing effects)
		terrain = nil, -- old terrain water values
		render = false, -- 3D rendering is stopped (Freeze Game View)
		fps = 0, -- frames per second now (Heartbeat count)
		note = nil, -- last problem (terrain missing, Set3dRenderingEnabled missing ...)
		toggle = {}, -- the WindUI toggles
		status = nil, -- the status row
	}

	-- For each toggle: which class gets which property value. obj:IsA(class) is used, so "Light"
	-- covers PointLight, SpotLight and SurfaceLight and "BasePart" covers Part, MeshPart ...
	FB.RULES = {
		fpShadows = { { "BasePart", "CastShadow", false }, { "Light", "Shadows", false } },
		fpLights = { { "Light", "Enabled", false } },
		fpTextures = { { "Decal", "Transparency", 1 }, { "Texture", "Transparency", 1 } },
		fpParticles = { { "ParticleEmitter", "Enabled", false }, { "Trail", "Enabled", false }, { "Beam", "Enabled", false }, { "Fire", "Enabled", false }, { "Smoke", "Enabled", false }, { "Sparkles", "Enabled", false }, { "Highlight", "Enabled", false } },
		fpPost = { { "BloomEffect", "Enabled", false }, { "BlurEffect", "Enabled", false }, { "DepthOfFieldEffect", "Enabled", false }, { "SunRaysEffect", "Enabled", false }, { "ColorCorrectionEffect", "Enabled", false }, { "Atmosphere", "Density", 0 } },
	}

	-- key, toggle title, toggle description (also the status list order).
	FB.NAMES = {
		{ "fpShadows", "No Shadows", "Turn off CastShadow on every part and Shadows on every light. Less shadow work for the GPU in bases with many parts and lights" },
		{ "fpLights", "No Lights", "Turn off every PointLight, SpotLight and SurfaceLight in the map. The place looks darker, but lights cost a lot to draw" },
		{ "fpTextures", "No Textures and Decals", "Hide every Decal and Texture (transparency 1). Less image drawing on walls, floors, props and vehicles" },
		{ "fpParticles", "No Particles and Effects", "Turn off ParticleEmitter, Trail, Beam, Fire, Smoke, Sparkles and Highlight. Removes explosions, smoke, fire and the game's highlights" },
		{ "fpPost", "No Post-Processing", "Turn off Bloom, Blur, Depth of Field, Sun Rays and Color Correction, and set the Atmosphere density to 0" },
		{ "fpTerrain", "Low Water", "Stop the terrain water waves, speed and reflection (WaterWaveSize, WaterWaveSpeed, WaterReflectance = 0)" },
		{ "fpRender", "Freeze Game View (no 3D rendering)", "Stop the 3D drawing of the game, like the reference FPS boost script: the screen keeps the last frame and the game keeps running. The panel and the 2D UI still draw. Big FPS gain. Turn it off to see the game again" },
	}

	-- Change one object for the toggle key. The old value is saved once per object.
	function FB.applyRule(key, obj)
		local save = FB.save[key]
		if not save then
			return
		end
		for _, r in ipairs(FB.RULES[key]) do
			if obj:IsA(r[1]) then
				if save[obj] == nil then
					local ok, old = pcall(function()
						return obj[r[2]]
					end)
					if ok and old ~= nil and old ~= r[3] then
						save[obj] = { r[2], old }
						pcall(function()
							obj[r[2]] = r[3]
						end)
					end
				end
				return
			end
		end
	end

	-- Put the old values back (toggle off) and forget the save table.
	function FB.restore(key)
		local save = FB.save[key]
		FB.save[key] = nil
		if not save then
			return
		end
		for obj, rec in pairs(save) do
			pcall(function()
				if obj.Parent ~= nil then
					obj[rec[1]] = rec[2]
				end
			end)
		end
	end

	-- Apply one rule to every object in the map (post-processing effects live in Lighting).
	function FB.scan(key)
		for _, obj in ipairs(workspace:GetDescendants()) do
			FB.applyRule(key, obj)
		end
		if key == "fpPost" then
			for _, obj in ipairs(game:GetService("Lighting"):GetDescendants()) do
				FB.applyRule(key, obj)
			end
		end
	end

	-- Keep one DescendantAdded connection open while any object rule is on, so objects that
	-- the game adds later (explosions, new parts, other bases) get the same change.
	function FB.ensureConns()
		local any = false
		for key in pairs(FB.RULES) do
			if FB.save[key] then
				any = true
			end
		end
		if any and not FB.conn then
			FB.conn = workspace.DescendantAdded:Connect(function(obj)
				for key in pairs(FB.RULES) do
					if FB.save[key] then
						FB.applyRule(key, obj)
					end
				end
			end)
		elseif not any and FB.conn then
			FB.conn:Disconnect()
			FB.conn = nil
		end
		if FB.save.fpPost and not FB.lightConn then
			FB.lightConn = game:GetService("Lighting").DescendantAdded:Connect(function(obj)
				FB.applyRule("fpPost", obj)
			end)
		elseif not FB.save.fpPost and FB.lightConn then
			FB.lightConn:Disconnect()
			FB.lightConn = nil
		end
	end

	-- Low Water: terrain water waves, speed and reflection to 0 (saved and put back on off).
	function FB.setTerrain(on)
		local terr = workspace:FindFirstChildOfClass("Terrain")
		if not terr then
			return false, "no Terrain in the game"
		end
		if on then
			if not FB.terrain then
				FB.terrain = { obj = terr, wave = terr.WaterWaveSize, speed = terr.WaterWaveSpeed, refl = terr.WaterReflectance }
			end
			terr.WaterWaveSize = 0
			terr.WaterWaveSpeed = 0
			terr.WaterReflectance = 0
		else
			local t = FB.terrain
			FB.terrain = nil
			if t then
				pcall(function()
					t.obj.WaterWaveSize = t.wave
					t.obj.WaterWaveSpeed = t.speed
					t.obj.WaterReflectance = t.refl
				end)
			end
		end
		return true
	end

	-- Freeze Game View: stop or start the 3D rendering (RunService:Set3dRenderingEnabled).
	function FB.setRender(on)
		if type(RunService.Set3dRenderingEnabled) ~= "function" then
			return false, "Set3dRenderingEnabled is not in this executor"
		end
		local ok, err = pcall(function()
			RunService:Set3dRenderingEnabled(not on)
		end)
		if not ok then
			return false, tostring(err)
		end
		FB.render = on
		return true
	end

	function FB.statusText()
		local names = {}
		for _, r in ipairs(FB.NAMES) do
			if State[r[1]] then
				names[#names + 1] = r[2]
			end
		end
		local head = string.format("FPS %d | ", FB.fps)
		if #names == 0 then
			head = head .. "All off"
		else
			head = head .. "On: " .. table.concat(names, ", ")
		end
		if FB.note then
			head = head .. " (" .. FB.note .. ")"
		end
		return head
	end

	function FB.refresh()
		State.fpStatus = FB.statusText()
		if FB.status then
			pcall(FB.status.SetDesc, FB.status, State.fpStatus)
		end
	end

	-- Turn one FPS Boost on or off: save + apply, or restore. saved[key] keeps it for the next
	-- reload (the saved toggles are applied again after the GUI loads).
	function FB.set(key, on)
		on = on and true or false
		State[key] = on
		saved[key] = on
		local t = FB.toggle[key]
		if t and not syncing then
			syncing = true
			pcall(t.Set, t, on)
			syncing = false
		end
		FB.note = nil
		if key == "fpTerrain" then
			local ok, why = FB.setTerrain(on)
			if not ok then
				FB.note = tostring(why)
			end
		elseif key == "fpRender" then
			local ok, why = FB.setRender(on)
			if not ok then
				FB.note = tostring(why)
			end
		elseif on then
			FB.save[key] = FB.save[key] or {}
			FB.ensureConns()
			FB.scan(key)
		else
			FB.restore(key)
			FB.ensureConns()
		end
		FB.refresh()
	end

	-- Undo every change (script destroyed).
	function FB.stopAll()
		for key in pairs(FB.RULES) do
			FB.restore(key)
		end
		if FB.terrain then
			FB.setTerrain(false)
		end
		if FB.render then
			FB.setRender(false)
		end
		FB.ensureConns()
	end

	State.fb = FB

	misc:Section({ Title = "FPS Boost" })

	function FB.makeToggle(key, title, desc)
		return misc:Toggle({
			Title = title,
			Desc = desc,
			Value = State[key] == true,
			Callback = function(v)
				if not syncing then
					FB.set(key, v)
				end
			end,
		})
	end

	for _, r in ipairs(FB.NAMES) do
		FB.toggle[r[1]] = FB.makeToggle(r[1], r[2], r[3])
	end

	FB.status = misc:Paragraph({ Title = "FPS Boost status", Desc = State.fpStatus })

	-- FPS counter (Heartbeat frames per second) + apply the saved toggles again after a
	-- reload. When the script is destroyed, undo every change.
	task.spawn(function()
		local frames = 0
		local hb = RunService.Heartbeat:Connect(function()
			frames = frames + 1
		end)
		for _, r in ipairs(FB.NAMES) do
			if State[r[1]] then
				FB.set(r[1], true)
			end
		end
		FB.refresh()
		while not State.destroyed do
			local t0 = os.clock()
			task.wait(1)
			local dt = os.clock() - t0
			if dt > 0.2 then
				FB.fps = math.floor(frames / dt + 0.5)
			end
			frames = 0
			FB.refresh()
		end
		hb:Disconnect()
		FB.stopAll()
	end)
end

print("[TycoonAuto] GUI loaded")
