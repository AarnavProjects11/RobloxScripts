--[[
	War Tycoon - base auto-complete script with GUI (placeId 4639625707)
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
	rebirthing = false, -- a RequestRebirth call is in progress
	action = "Idle",
	destroyed = false,
}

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
		if not skipped and isOwnedType(btn) and btn:FindFirstChild("Gradient", true) and isGateOpen(btn) and isBuyable(btn, cash) then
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
		if isOwnedType(btn) and btn:FindFirstChild("Gradient", true) and isGateOpen(btn) and isBuyable(btn, cash) then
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
-- GUI
---------------------------------------------------------------------------

local THEME = {
	bg = Color3.fromRGB(17, 19, 26),
	panel = Color3.fromRGB(27, 31, 43),
	panel2 = Color3.fromRGB(38, 44, 60),
	accent = Color3.fromRGB(79, 140, 255),
	green = Color3.fromRGB(34, 197, 94),
	text = Color3.fromRGB(232, 235, 243),
	muted = Color3.fromRGB(139, 147, 167),
}

local conns = {}

local function addCorner(parent, radius)
	local c = Instance.new("UICorner")
	c.CornerRadius = UDim.new(0, radius or 8)
	c.Parent = parent
	return c
end

local function addStroke(parent, color, transparency)
	local s = Instance.new("UIStroke")
	s.Color = color or THEME.panel2
	s.Thickness = 1
	s.Transparency = transparency or 0.35
	s.ApplyStrokeMode = Enum.ApplyStrokeMode.Border
	s.Parent = parent
	return s
end

local function makeLabel(parent, text, size, color, bold)
	local l = Instance.new("TextLabel")
	l.BackgroundTransparency = 1
	l.Text = text
	l.TextSize = size or 14
	l.TextColor3 = color or THEME.text
	l.Font = bold and Enum.Font.GothamBold or Enum.Font.Gotham
	l.TextXAlignment = Enum.TextXAlignment.Left
	l.Size = UDim2.new(1, 0, 1, 0)
	l.Parent = parent
	return l
end

local gui = Instance.new("ScreenGui")
gui.Name = "TycoonAutoGUI"
gui.ResetOnSpawn = false
gui.DisplayOrder = 9999
gui.ZIndexBehavior = Enum.ZIndexBehavior.Sibling
local placed = pcall(function()
	local holder = (gethui and gethui()) or game:GetService("CoreGui")
	gui.Parent = holder
end)
if not placed or not gui.Parent then
	gui.Parent = lp:WaitForChild("PlayerGui")
end

-- Main window
local main = Instance.new("Frame")
main.Name = "Main"
main.Size = UDim2.fromOffset(320, 540)
main.Position = UDim2.new(1, -344, 0, 72)
main.BackgroundColor3 = THEME.bg
main.BorderSizePixel = 0
main.Parent = gui
addCorner(main, 14)
addStroke(main, THEME.panel2, 0.2)

-- Header (drag handle)
local header = Instance.new("Frame")
header.Name = "Header"
header.Size = UDim2.new(1, 0, 0, 46)
header.BackgroundTransparency = 1
header.Parent = main

local dot = Instance.new("Frame")
dot.Size = UDim2.fromOffset(10, 10)
dot.Position = UDim2.new(0, 16, 0.5, -5)
dot.BackgroundColor3 = THEME.muted
dot.BorderSizePixel = 0
dot.Parent = header
addCorner(dot, 5)

local title = makeLabel(header, "War Tycoon Auto", 16, THEME.text, true)
title.Position = UDim2.new(0, 36, 0, 0)
title.Size = UDim2.new(1, -80, 1, 0)

local minBtn = Instance.new("TextButton")
minBtn.Size = UDim2.fromOffset(28, 28)
minBtn.Position = UDim2.new(1, -38, 0.5, -14)
minBtn.BackgroundColor3 = THEME.panel
minBtn.Text = "-"
minBtn.TextSize = 18
minBtn.Font = Enum.Font.GothamBold
minBtn.TextColor3 = THEME.muted
minBtn.AutoButtonColor = false
minBtn.BorderSizePixel = 0
minBtn.Parent = header
addCorner(minBtn, 8)

local body = Instance.new("Frame")
body.Name = "Body"
body.Size = UDim2.new(1, -28, 1, -60)
body.Position = UDim2.fromOffset(14, 50)
body.BackgroundTransparency = 1
body.Parent = main

-- Row 1: on/off switch
local toggleRow = Instance.new("Frame")
toggleRow.Size = UDim2.new(1, 0, 0, 44)
toggleRow.BackgroundColor3 = THEME.panel
toggleRow.BorderSizePixel = 0
toggleRow.Parent = body
addCorner(toggleRow, 10)

local toggleLabel = makeLabel(toggleRow, "Auto Complete", 15, THEME.text, true)
toggleLabel.Position = UDim2.fromOffset(14, 0)
toggleLabel.Size = UDim2.new(1, -90, 1, 0)

local switch = Instance.new("TextButton")
switch.Size = UDim2.fromOffset(52, 28)
switch.Position = UDim2.new(1, -66, 0.5, -14)
switch.BackgroundColor3 = THEME.panel2
switch.Text = ""
switch.AutoButtonColor = false
switch.BorderSizePixel = 0
switch.Parent = toggleRow
addCorner(switch, 14)

local knob = Instance.new("Frame")
knob.Size = UDim2.fromOffset(22, 22)
knob.Position = UDim2.new(0, 3, 0.5, -11)
knob.BackgroundColor3 = THEME.text
knob.BorderSizePixel = 0
knob.Parent = switch
addCorner(knob, 11)

-- Row 1b: auto rebirth switch
local rebirthRow = Instance.new("Frame")
rebirthRow.Size = UDim2.new(1, 0, 0, 44)
rebirthRow.Position = UDim2.fromOffset(0, 50)
rebirthRow.BackgroundColor3 = THEME.panel
rebirthRow.BorderSizePixel = 0
rebirthRow.Parent = body
addCorner(rebirthRow, 10)

local rebirthLabel = makeLabel(rebirthRow, "Auto Rebirth", 15, THEME.text, true)
rebirthLabel.Position = UDim2.fromOffset(14, -8)
rebirthLabel.Size = UDim2.new(1, -90, 1, 0)

local rebirthSub = makeLabel(rebirthRow, "Rebirth when the base is complete", 10, THEME.muted, false)
rebirthSub.Position = UDim2.fromOffset(14, 25)
rebirthSub.Size = UDim2.new(1, -90, 0, 12)

local switch2 = Instance.new("TextButton")
switch2.Size = UDim2.fromOffset(52, 28)
switch2.Position = UDim2.new(1, -66, 0.5, -14)
switch2.BackgroundColor3 = THEME.panel2
switch2.Text = ""
switch2.AutoButtonColor = false
switch2.BorderSizePixel = 0
switch2.Parent = rebirthRow
addCorner(switch2, 14)

local knob2 = Instance.new("Frame")
knob2.Size = UDim2.fromOffset(22, 22)
knob2.Position = UDim2.new(0, 3, 0.5, -11)
knob2.BackgroundColor3 = THEME.text
knob2.BorderSizePixel = 0
knob2.Parent = switch2
addCorner(knob2, 11)

-- Row 1c: auto respawn switch
local respawnRow = Instance.new("Frame")
respawnRow.Size = UDim2.new(1, 0, 0, 44)
respawnRow.Position = UDim2.fromOffset(0, 100)
respawnRow.BackgroundColor3 = THEME.panel
respawnRow.BorderSizePixel = 0
respawnRow.Parent = body
addCorner(respawnRow, 10)

local respawnLabel = makeLabel(respawnRow, "Auto Respawn", 15, THEME.text, true)
respawnLabel.Position = UDim2.fromOffset(14, -8)
respawnLabel.Size = UDim2.new(1, -90, 1, 0)

local respawnSub = makeLabel(respawnRow, "Press SKIP right after death", 10, THEME.muted, false)
respawnSub.Position = UDim2.fromOffset(14, 25)
respawnSub.Size = UDim2.new(1, -90, 0, 12)

local switch3 = Instance.new("TextButton")
switch3.Size = UDim2.fromOffset(52, 28)
switch3.Position = UDim2.new(1, -66, 0.5, -14)
switch3.BackgroundColor3 = THEME.panel2
switch3.Text = ""
switch3.AutoButtonColor = false
switch3.BorderSizePixel = 0
switch3.Parent = respawnRow
addCorner(switch3, 14)

local knob3 = Instance.new("Frame")
knob3.Size = UDim2.fromOffset(22, 22)
knob3.Position = UDim2.new(0, 3, 0.5, -11)
knob3.BackgroundColor3 = THEME.text
knob3.BorderSizePixel = 0
knob3.Parent = switch3
addCorner(knob3, 11)

-- Row 1d: auto repair switch
local repairRow = Instance.new("Frame")
repairRow.Size = UDim2.new(1, 0, 0, 44)
repairRow.Position = UDim2.fromOffset(0, 150)
repairRow.BackgroundColor3 = THEME.panel
repairRow.BorderSizePixel = 0
repairRow.Parent = body
addCorner(repairRow, 10)

local repairLabel = makeLabel(repairRow, "Auto Repair", 15, THEME.text, true)
repairLabel.Position = UDim2.fromOffset(14, -8)
repairLabel.Size = UDim2.new(1, -90, 1, 0)

local repairSub = makeLabel(repairRow, "Fix broken generators", 10, THEME.muted, false)
repairSub.Position = UDim2.fromOffset(14, 25)
repairSub.Size = UDim2.new(1, -90, 0, 12)

local switch4 = Instance.new("TextButton")
switch4.Size = UDim2.fromOffset(52, 28)
switch4.Position = UDim2.new(1, -66, 0.5, -14)
switch4.BackgroundColor3 = THEME.panel2
switch4.Text = ""
switch4.AutoButtonColor = false
switch4.BorderSizePixel = 0
switch4.Parent = repairRow
addCorner(switch4, 14)

local knob4 = Instance.new("Frame")
knob4.Size = UDim2.fromOffset(22, 22)
knob4.Position = UDim2.new(0, 3, 0.5, -11)
knob4.BackgroundColor3 = THEME.text
knob4.BorderSizePixel = 0
knob4.Parent = switch4
addCorner(knob4, 11)

-- Row 2: buy method
local modeCaption = makeLabel(body, "Buy Method", 12, THEME.muted, true)
modeCaption.Position = UDim2.fromOffset(4, 204)
modeCaption.Size = UDim2.new(1, -8, 0, 16)

local segment = Instance.new("Frame")
segment.Size = UDim2.new(1, 0, 0, 38)
segment.Position = UDim2.fromOffset(0, 224)
segment.BackgroundColor3 = THEME.panel
segment.BorderSizePixel = 0
segment.Parent = body
addCorner(segment, 10)

local function makeModeButton(text, index)
	local b = Instance.new("TextButton")
	b.Size = UDim2.new(1 / 3, -6, 1, -8)
	b.Position = UDim2.new((index - 1) / 3, 3, 0.5, -15)
	b.BackgroundColor3 = THEME.panel2
	b.Text = text
	b.TextSize = 12
	b.Font = Enum.Font.GothamBold
	b.TextColor3 = THEME.muted
	b.AutoButtonColor = false
	b.BorderSizePixel = 0
	b.Parent = segment
	addCorner(b, 8)
	return b
end

local standBtn = makeModeButton("Stand", 1)
local teleportBtn = makeModeButton("Teleport", 2)
local walkBtn = makeModeButton("Walk", 3)

-- Row 3: walk speed
local speedCaption = makeLabel(body, "Walk Speed", 12, THEME.muted, true)
speedCaption.Position = UDim2.fromOffset(4, 270)
speedCaption.Size = UDim2.new(1, -8, 0, 16)

local speedRow = Instance.new("Frame")
speedRow.Size = UDim2.new(1, 0, 0, 38)
speedRow.Position = UDim2.fromOffset(0, 292)
speedRow.BackgroundColor3 = THEME.panel
speedRow.BorderSizePixel = 0
speedRow.Parent = body
addCorner(speedRow, 10)

local function makeStepButton(text, useRight)
	local b = Instance.new("TextButton")
	b.Size = UDim2.fromOffset(34, 28)
	b.Position = useRight and UDim2.new(1, -39, 0.5, -14) or UDim2.new(0, 5, 0.5, -14)
	b.BackgroundColor3 = THEME.panel2
	b.Text = text
	b.TextSize = 18
	b.Font = Enum.Font.GothamBold
	b.TextColor3 = THEME.text
	b.AutoButtonColor = false
	b.BorderSizePixel = 0
	b.Parent = speedRow
	addCorner(b, 8)
	return b
end

local speedMinus = makeStepButton("-", false)
local speedPlus = makeStepButton("+", true)

local speedBox = Instance.new("TextBox")
speedBox.Size = UDim2.fromOffset(100, 28)
speedBox.Position = UDim2.new(0.5, -66, 0.5, -14)
speedBox.BackgroundColor3 = THEME.bg
speedBox.Text = tostring(State.walkSpeed)
speedBox.PlaceholderText = "16"
speedBox.TextSize = 14
speedBox.Font = Enum.Font.GothamBold
speedBox.TextColor3 = THEME.text
speedBox.ClearTextOnFocus = false
speedBox.BorderSizePixel = 0
speedBox.Parent = speedRow
addCorner(speedBox, 8)
addStroke(speedBox, THEME.panel2, 0.4)

local speedUnit = makeLabel(speedRow, "studs/s", 11, THEME.muted, false)
speedUnit.Position = UDim2.new(0.5, 38, 0.5, -8)
speedUnit.Size = UDim2.fromOffset(52, 16)

-- Hint line
local hint = makeLabel(body, "Stand: fast, stays on one spot. Walk: pathfinding with jumps.", 11, THEME.muted, false)
hint.Position = UDim2.fromOffset(4, 338)
hint.Size = UDim2.new(1, -8, 0, 14)

-- Status card
local card = Instance.new("Frame")
card.Size = UDim2.new(1, 0, 0, 108)
card.Position = UDim2.fromOffset(0, 356)
card.BackgroundColor3 = THEME.panel
card.BorderSizePixel = 0
card.Parent = body
addCorner(card, 10)

local function makeStatRow(y, labelText)
	local key = makeLabel(card, labelText, 13, THEME.muted, false)
	key.Position = UDim2.fromOffset(14, y)
	key.Size = UDim2.new(0, 92, 0, 22)
	local val = makeLabel(card, "-", 13, THEME.text, true)
	val.Position = UDim2.fromOffset(106, y)
	val.Size = UDim2.new(1, -120, 0, 22)
	return val
end

local cashVal = makeStatRow(6, "Cash")
local pendingVal = makeStatRow(29, "Pending")
local buttonsVal = makeStatRow(52, "Buttons")
local actionVal = makeStatRow(75, "Doing")

-- Minimized pill
local pill = Instance.new("TextButton")
pill.Size = UDim2.fromOffset(62, 62)
pill.Position = UDim2.new(1, -90, 0, 72)
pill.BackgroundColor3 = THEME.accent
pill.Text = "WT"
pill.TextSize = 20
pill.Font = Enum.Font.GothamBold
pill.TextColor3 = THEME.text
pill.AutoButtonColor = false
pill.BorderSizePixel = 0
pill.Visible = false
pill.Parent = gui
addCorner(pill, 18)

local function refreshModeButtons()
	for _, pair in ipairs({ { standBtn, "stand" }, { teleportBtn, "teleport" }, { walkBtn, "walk" } }) do
		local on = State.buyMode == pair[2]
		pair[1].BackgroundColor3 = on and THEME.accent or THEME.panel2
		pair[1].TextColor3 = on and THEME.text or THEME.muted
	end
end

local function setRunning(on)
	State.running = on
	getgenv().TycoonAutoStop = not on
	local goal = UDim2.new(0, on and 27 or 3, 0.5, -11)
	TweenService:Create(knob, TweenInfo.new(0.15), { Position = goal }):Play()
	TweenService:Create(switch, TweenInfo.new(0.15), {
		BackgroundColor3 = on and THEME.green or THEME.panel2,
	}):Play()
	dot.BackgroundColor3 = on and THEME.green or THEME.muted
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
	end
end

local function setAutoRebirth(on)
	on = on and true or false
	State.autoRebirth = on
	saved.autoRebirth = on
	TweenService:Create(knob2, TweenInfo.new(0.15), { Position = UDim2.new(0, on and 27 or 3, 0.5, -11) }):Play()
	TweenService:Create(switch2, TweenInfo.new(0.15), {
		BackgroundColor3 = on and THEME.green or THEME.panel2,
	}):Play()
end

local function setAutoRespawn(on)
	on = on and true or false
	State.autoRespawn = on
	saved.autoRespawn = on
	TweenService:Create(knob3, TweenInfo.new(0.15), { Position = UDim2.new(0, on and 27 or 3, 0.5, -11) }):Play()
	TweenService:Create(switch3, TweenInfo.new(0.15), {
		BackgroundColor3 = on and THEME.green or THEME.panel2,
	}):Play()
end

local function setAutoRepair(on)
	on = on and true or false
	State.autoRepair = on
	saved.autoRepair = on
	TweenService:Create(knob4, TweenInfo.new(0.15), { Position = UDim2.new(0, on and 27 or 3, 0.5, -11) }):Play()
	TweenService:Create(switch4, TweenInfo.new(0.15), {
		BackgroundColor3 = on and THEME.green or THEME.panel2,
	}):Play()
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
	refreshModeButtons()
end

local function setWalkSpeed(v)
	v = tonumber(v) or State.walkSpeed
	v = math.clamp(math.floor(v + 0.5), 1, 1000)
	State.walkSpeed = v
	saved.walkSpeed = v
	if speedBox.Text ~= tostring(v) then
		speedBox.Text = tostring(v)
	end
	local char, hrp, hum = getChar()
	if hum then
		pcall(function()
			hum.WalkSpeed = v
		end)
	end
end

speedMinus.MouseButton1Click:Connect(function()
	setWalkSpeed(State.walkSpeed - 4)
end)

speedPlus.MouseButton1Click:Connect(function()
	setWalkSpeed(State.walkSpeed + 4)
end)

speedBox.FocusLost:Connect(function()
	setWalkSpeed(speedBox.Text)
end)

switch.MouseButton1Click:Connect(function()
	setRunning(not State.running)
end)

switch2.MouseButton1Click:Connect(function()
	setAutoRebirth(not State.autoRebirth)
end)

switch3.MouseButton1Click:Connect(function()
	setAutoRespawn(not State.autoRespawn)
end)

switch4.MouseButton1Click:Connect(function()
	setAutoRepair(not State.autoRepair)
end)

standBtn.MouseButton1Click:Connect(function()
	setBuyMode("stand")
end)

teleportBtn.MouseButton1Click:Connect(function()
	setBuyMode("teleport")
end)

walkBtn.MouseButton1Click:Connect(function()
	setBuyMode("walk")
end)

standBtn.Activated:Connect(function()
	setBuyMode("stand")
end)

teleportBtn.Activated:Connect(function()
	setBuyMode("teleport")
end)

walkBtn.Activated:Connect(function()
	setBuyMode("walk")
end)

-- Drag the window by its header
local dragging = false
local dragStart, startPos
conns[#conns + 1] = header.InputBegan:Connect(function(input)
	if input.UserInputType == Enum.UserInputType.MouseButton1 or input.UserInputType == Enum.UserInputType.Touch then
		dragging = true
		dragStart = input.Position
		startPos = main.Position
		input.Changed:Connect(function()
			if input.UserInputState == Enum.UserInputState.End then
				dragging = false
			end
		end)
	end
end)
conns[#conns + 1] = UserInputService.InputChanged:Connect(function(input)
	if dragging and (input.UserInputType == Enum.UserInputType.MouseMovement or input.UserInputType == Enum.UserInputType.Touch) then
		local delta = input.Position - dragStart
		main.Position = UDim2.new(startPos.X.Scale, startPos.X.Offset + delta.X, startPos.Y.Scale, startPos.Y.Offset + delta.Y)
	end
end)

minBtn.MouseButton1Click:Connect(function()
	main.Visible = false
	pill.Visible = true
	pill.Position = main.Position
end)

pill.MouseButton1Click:Connect(function()
	pill.Visible = false
	main.Visible = true
end)

local function comma(n)
	local s = tostring(math.floor(tonumber(n) or 0))
	local k
	repeat
		s, k = string.gsub(s, "^(-?%d+)(%d%d%d)", "%1,%2")
	until k == 0
	return s
end

refreshModeButtons()
if State.autoRebirth then
	setAutoRebirth(true)
end
if State.autoRespawn then
	setAutoRespawn(true)
end
if State.autoRepair then
	setAutoRepair(true)
end

-- Live status refresh
local lastRefresh = 0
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
	cashVal.Text = "$" .. comma(getCash())
	pendingVal.Text = "$" .. comma(getCtc())
	buttonsVal.Text = string.format("%d buyable now / %d left", ready, remaining)
	actionVal.Text = State.action
end)

local function destroy()
	State.destroyed = true
	State.running = false
	for _, c in ipairs(conns) do
		pcall(function()
			c:Disconnect()
		end)
	end
	pcall(function()
		gui:Destroy()
	end)
end

getgenv().TycoonAutoUI = {
	destroy = destroy,
	setRunning = setRunning,
	setWalkSpeed = setWalkSpeed,
	setBuyMode = setBuyMode,
	setAutoRebirth = setAutoRebirth,
	setAutoRespawn = setAutoRespawn,
	setAutoRepair = setAutoRepair,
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
	if State.running and not hasActionable(ty) and not (State.autoRepair and hasBrokenBox(ty)) and os.clock() - (State.lastBuyAt or os.clock()) >= CONFIG.doneAfterIdle then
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
		State.action = "Earning cash"
		tryUpgrade(svc, cash)
		task.wait(0.3)
	else
		State.action = "Earning cash"
		task.wait(0.2)
	end

	-- Stop when only non-Cash buttons remain for a while.
	-- Complete: no Cash button, no unlockable Rebirth button and no broken generator left
	-- for a while.
	if State.running and not hasActionable(ty) and not (State.autoRepair and hasBrokenBox(ty)) and os.clock() - (State.lastBuyAt or os.clock()) >= CONFIG.doneAfterIdle then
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
	if not State.autoRespawn then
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

local function main()
	State.lastBuyAt = os.clock()
	while not State.destroyed do
		if not State.running then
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

-- Auto Respawn has its own loop, so a long walk or pump does not delay it.
task.spawn(function()
	while not State.destroyed do
		pcall(respawnCheck)
		task.wait(0.08)
	end
end)

print("[TycoonAuto] GUI loaded")
