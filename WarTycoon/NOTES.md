# War Tycoon (placeId 4639625707) - reversed notes

Saved so a later session can continue without re-reversing.

## Base layout
- `Workspace.Tycoon.Tycoons.<team>` is the player's base (team "Golf" for 000PYouTuber_ALT2 / Bacon_YT2737).
  It has attributes `Owner=<username>` and `Loaded=true`.
- `ty.PurchasedObjects` holds bought models (StartTycoon, planks, Pump1, Pump2, ...).
- `ty.UnpurchasedButtons` holds the buttons that can be bought now (dependencies are already met).
  When a button is bought the server destroys its model (removes it from `UnpurchasedButtons`).
- ButtonType values seen: Cash (cash price), Rebirth (yellow pad; `Price` attr is 0 and the
  Price label text is the Rebirths needed, e.g. "1 Rebirth", "3 Rebirths"; touch = free unlock),
  Operation (Price 150000, label [OPERATION]; needs an operation, skipped), Gamepass, Group,
  Reward. The script buys Cash buttons AND unlocks Rebirth buttons when Rebirths >= need
  (parsed from the Price TextLabel). Each unlock adds new dependent buttons to
  UnpurchasedButtons (e.g. Medbay Start -> Medbay Beds/Stretchers/Decor/Medkit Giver;
  PartsFactoryFloor1 -> Factory Garage Doors/Land Start/Walls; those pads are far across the map
  but pathfinding reaches them on foot).
- Button attributes: `Price`, `ButtonType` (Cash / Gamepass / Medal / ...), `MoneyGiver`,
  `CountsTowardCompletion`, `Dependencies`, `Gamepass`, sometimes `TimeGateExpiresAt`.
  Each button model has a `Part` pad and an invisible `Gradient` part (CanTouch, TouchTransmitter).

## Income
- `CashToCollect` (player attribute) is the pending income pool.
- Touching `ty.Essentials.CashGiverMain1.CashCollector.Collector` moves CashToCollect into
  `leaderstats.Cash` and resets the attribute to 0. Teleporting the HRP onto the Collector part works.
- Manual pump: a pump pays only when the player is its Operator. Stand next to the pump and
  fire its `ManualPump` ProximityPrompt (found under `PumpN.Manual1/Cube/PumpGrip`, the prompt
  sits on an Attachment, so use `Attachment.WorldPosition` for the spot; MaxActivationDistance 10,
  no line of sight needed). The server then sets `PumpN` attributes `Operator = userId` and
  `Pumping = true`. Then
  `ReplicatedStorage.Packages.Knit.Services.BaseService.RF.ManualPumpStroke:InvokeServer(pumpModel, true)`
  returns a table `{Heat, Dry, Paid, Perfect, Gusher}` and adds `Paid` to CashToCollect
  (3 per stroke with the default pump config). Without the prompt/Operator step the remote
  returns nil and pays nothing. Leave with `BaseService.RE.ManualPumpLeave:FireServer(pumpModel)`
  (clears Operator and removes the AlignPosition/AlignOrientation that pin the character).
  About 0.5 s between strokes works. `Dry = true` means the pressure tank is empty.
- `BaseIncome` (player attribute) is the passive income rate from bought MoneyGiver objects.

## Buying
- There is no buy remote. Walking the character onto the button's `Gradient` part triggers the
  server's Touched handler and the purchase completes in about 1-3 s.
- Teleporting directly onto the pad does not fire Touched reliably. Teleport 3.2 studs to the side
  and `Humanoid:MoveTo` onto the pad. Legs touching the Gradient part is what fires it.
- `RF.BuyButtonUpgrade("PumpMultiplier")` returns true and deducts Cash (100, 500, 2000, ... up to 10 levels).
- Other remotes: `RF.RequestBaseButtonList`, `RF.RequestClaimBase`, `RF.RequestAutoClaimBase`,
  `RF.RequestPinResource`, `RF.RequestRebirth`, `RF.RP.CompletionPercentage`.
- Gamepass buttons (e.g. "Speedy Oil Extractor", gamepass 16699457) cannot be bought with Cash.
  Rebirth is automated by the panel's Auto Rebirth switch (see below).

## Rebirth
- `BaseService.RF.RequestRebirth:InvokeServer()` takes no arguments. It needs the player inside
  their base and `leaderstats.Cash >= Rebirths.GetCost(Rebirths + 1)`
  (`require(ReplicatedStorage.Shared.Data.Rebirths).GetCost(n)`: 1 -> 0, 2 -> 500000,
  3 -> 600000, then +100000 per step). Returns two truthy values on success
  (client: `local ok, data, err = BaseService:RequestRebirth():await()`), or an error string:
  `"NotInBase"` ("You can only rebirth at your base!") or `"NotEnoughCash"`.
- Server does not require 100% base completion; the Auto Rebirth switch waits for that itself
  (no reachable Cash button and no Rebirth button with its need met).
- `BaseService.RP.CompletionPercentage` is a comm RemoteProperty (RemoteEvent), not readable on
  demand. `BaseController.OwnedPurchases` is the purchased-buttons map;
  `RF.RequestBaseButtonList` returns all 336 button names of the base.
- Rebirth buttons needing more Rebirths (e.g. "3 Rebirths") only become touchable when
  `leaderstats.Rebirths` reaches that count.

## Script
- `tycoon_autocomplete.lua`: on-screen panel with an Auto Complete on/off switch, a
  Teleport / Walk buy-mode selector and live status (Cash, Pending, Buttons, Doing).
  The Buttons row counts what the script can buy or unlock RIGHT NOW (Cash price <= Cash, or
  Rebirth requirement met; not on skip; pad present; time gate open) and all remaining buttons:
  "0 buyable now / 40 left" while it is still collecting Cash for the next button.
  - Pump mode: strokes via `ManualPumpStroke`, collects at the base `Collector`.
  - Picks the best affordable Cash button (MoneyGiver first, then CountsTowardCompletion,
    then lowest price) and buys `PumpMultiplier` upgrades when no button is buyable.
  - Teleport mode: teleports beside the pad and slides onto the `Gradient` part.
  - Walk mode: `PathfindingService` (AgentRadius 2, AgentHeight 5, AgentCanJump, WaypointSpacing 3)
    with `MoveTo` waypoints and Path.Blocked detection. It jumps on jump waypoints, and when stuck
    for 0.9 s it jumps, then sidesteps, then asks for a fresh path. It walks to the money collector
    too, and never teleports in Walk mode.
    Climbing is disabled while walking (ladders trap `MoveTo`). Buttons with no path are skipped
    for 60 s and stuck ones for 30 s, so it moves on to the next affordable button.
  - The collector is only visited when the cash on hand cannot buy the next button. If a button
    is affordable, it walks or teleports straight to it. Pumping happens only when no button is
    affordable yet.
  - Finds the base by the `Owner` attribute each loop, so it follows team changes.
  - Walk Speed row: `-` and `+` buttons (steps of 4) and a number box set `Humanoid.WalkSpeed`
    (1 to 1000). The speed is re-applied every tick, so it survives respawns.
  - Buy mode and walk speed are saved in `getgenv().TycoonAutoSaved`, so a script reload or
    auto re-run keeps the chosen mode and speed.
  - The button chooser (`pickButton`) uses tiers: 0 = Cash buttons with attribute MoneyGiver
    (income first), 1 = free Rebirth unlocks, 2 = other Cash buttons (guns, decor, ...).
    Inside a tier the NEAREST button to the character wins (distance to its Gradient part),
    then lowest price. Without a character position: tier -> CountsTowardCompletion -> price.
  - Walk mode stairs: Roblox pathfinding has no route on upper floors of this base (ComputeAsync
    returns NoPath to pads above ground). The physical stairs do exist. climbStairsOnce() finds
    models named *Stairs* in PurchasedObjects, groups their small flat landing parts by height,
    walks (pathfinding) to the landing on the current floor, then steers the humanoid up each
    flight (MoveTo on the next landing spot). A level can have two landings (two flights); try
    the reachable / farthest spot first. Verified: ground -> y164 -> y183 -> y207 (roof), and the
    collector descent reuses the same routine with down=true. Note: grab the HRP Y at the start
    (number), not hrp0.Position.Y later (same instance = current position = always equal).
    Walking path from an upper floor can also be a bogus jump-down route, so walkTo takes the
    stairs down first whenever dest is 8+ studs below the character.
  - Walk mode collector: the Collector is a ~6.4 stud block and the character can stand inside
    it; walking inside it fires no Touch. So walk mode steps OUT past the edge (~5.5 studs from
    center), then walks back into it. Tested: cash jumped +217k and ctc reset.
  - Teleport mode collects by lifting 6 studs above the Collector and landing on it again:
    standing still on the Collector does not fire a new Touched event after a Rebirth.
  - Stand mode (third Buy Method button): saves the current CFrame as anchor and never walks.
    Buying and collecting still need a real touch (Madium's `firetouchinterest` is client-only and
    the server ignores it), so it drops onto the pad, then snaps back to the anchor at once.
    It buys every affordable button in one batch, buys all affordable PumpMultiplier levels,
    and strokes every owned pump (Pump1..N) in a quick loop. PO went 85 -> 105 in about 24 s.
  - Minimize button collapses the panel to a small pill; drag the header to move it.
  - Auto Rebirth switch (saved as `TycoonAutoSaved.autoRebirth`, `TycoonAutoUI.setAutoRebirth`):
    the base counts as complete when no reachable Cash button and no Rebirth button with its
    requirement met is left. A walk button that fails 3 times is skipped for 30 s (reachFails /
    unreachable as a retry time) so it does not block completion, then it is tried again. While
    affordable buttons are only on a skip, the script waits for the retry ("Waiting to retry X")
    instead of going to the collector. After 15 s idle on a complete
    base: if Cash < next Rebirth cost it keeps pumping/collecting and shows
    "Earning for Rebirth: $x / $y"; otherwise it calls RequestRebirth. On "NotInBase" it goes back
    to a base Collector first. On success it waits for the Rebirth to apply and the new base
    buttons to appear, clears skips and keeps running for the next Rebirth. With the switch off,
    a complete base stops the script ("Done: base complete").
  - Auto Respawn switch (saved as `TycoonAutoSaved.autoRespawn`, default ON,
    `TycoonAutoUI.setAutoRespawn`): the death screen's SKIP button
    (`PlayerGui.UI.Container.Screen.DeathScreen.Bottombar.Respawn.Button`) fires
    `ReplicatedStorage.Remotes.KillCamSkipEvent:FireServer()`, and the server respawns the
    character at once. Measured in game: respawn 2.18 s after a kill without it, 0.12 s after
    firing it 0.3 s after the kill. A fire in the same moment as the death is ignored, so the
    script fires it 0.3 s after the Humanoid dies and repeats every 0.4 s until the new
    character is alive (own loop, every 0.08 s, works with Auto Complete off too).
    A new character clears the walk skip tables (skipUntil, collectorSkip, reachFails,
    unreachable) that filled up while the character was dead.
- Checked in game with Real MCP (client 24156, 2026-12-28): Auto Respawn respawned the
  character ~0.4 s after death in walk, teleport and stand mode; the mode kept running.
- Auto repair: ElectricalBoxes of the base (Power Generator, pumps, doors) break in attacks.
  The tagged ElectricalBox model (`CollectionService` tag "ElectricalBox") gets attribute
  `Broken = true`; it has `RepairCost` (Power Generator 2500, Pump 5000), `MaxHealth`,
  `CooldownTime`. When the Power Generator's box is broken the base loses power (model attr
  `BrokenMessage` = "Your base has lost power until the Power Generator's Electrical Box is
  repaired!"; ty attr `Powered=false`).
  Repair paths in the game code: the repair ProximityPrompt of the box (a "RepairPrompt"
  child: ObjectValue to a prompt or the prompt itself, else the first ProximityPrompt inside
  the box) and `ReplicatedStorage.Remotes.RepairObject:FireServer(prompt)` (the Repair
  screen's Confirm button sends one prompt; Repair All sends a table of prompts). The
  prompt's `Enabled` is the game's CanRepair flag; Cash must be >= RepairCost.
  The script checks broken boxes at the top of every cycle (walk, teleport and stand): it
  moves next to the box (walk or teleport), fires the prompt, then `RepairObject` if the box
  is still broken; a failed try cools down 10 s. Priority: Power Generator, then
  Pumps / CashGivers / MoneyGivers, then the other boxes; nearest first in a group. A broken
  box left in the base also blocks the "Done: base complete" stop.
  Tested only with a locally faked `Broken=true` + a real prompt (no real broken box was
  available in game): the script teleported to the box, showed "Repairing Power Generator",
  fired the prompt and the remote, then cooled down without errors.
  It has an Auto Repair switch (saved as `TycoonAutoSaved.autoRepair`, default ON,
  `TycoonAutoUI.setAutoRepair`). With the switch off no repair is tried and a broken box does
  not block the "Done: base complete" stop.

## v2 - panel with tabs: WindUI (2026-12-29)

`tycoon_autocomplete_v2.lua` is the copy of `tycoon_autocomplete.lua` that has the tab panel.
The old script stays as it is. Both use the same `TycoonAutoSaved` / `TycoonAutoStop` /
`TycoonAutoUI` hooks, so loading one stops the other.

- Panel library: WindUI (https://github.com/Footagesus/WindUI). Load URLs in the script:
  `https://github.com/Footagesus/WindUI/releases/latest/download/main.lua`, then
  `https://raw.githubusercontent.com/Footagesus/WindUI/refs/heads/main/dist/main.lua`
  (about 1.35 MB; a body under 500000 bytes counts as a failed download).
  The x2zu Stellar copies (`WarTycoon/ui/Framework.luau`, `Icon.lua`) are removed.
- WindUI ScreenGuis live in `gethui() or CoreGui`: "WindUI", "WindUI/Notifications",
  "WindUI/Dropdowns", "WindUI/Tooltips". The script destroys old ones at start and in
  `destroy()`; `Window:Destroy()` is called too.
- Window "War Tycoon Auto" (560x460, Dark theme, resizable, HideSearchBar, ToggleKey
  LeftControl, OpenButton on). Tabs: "Auto Farm", "Auto Boat Help" (was "Auto Help"; renamed
  2026-12-30).
- Tab "Auto Farm": Toggles Auto Complete / Auto Rebirth / Auto Respawn / Auto Repair; Dropdown
  Buy Method (Stand / Teleport / Walk; Value = index 1..3); Slider Walk Speed (1..1000, Step 1,
  Value = {Min, Max, Default}); Paragraph rows Status: Cash, Pending, Buttons, Doing.
- Tab "Auto Boat Help": Section "Auto Boat Help" with Toggles: Auto Spawn Boats, Keep Sitting
  in the Boat, Auto Buy Dock, Turn Off Shield with Auto Help, Reset Character When Downed;
  Dropdown "Boat" (Values = 13 boats of MountSpawnerContent.Ship, ordered by LayoutOrder;
  Value = index); Paragraphs "Boat status", "Shield status". The old help text sections
  (How to use, Status rows, Panel) are removed (2026-12-30).
- WindUI API used: `CreateWindow{...}`, `Window:Tab{Title, Icon}`, `Tab:Section{Title}`,
  `:Toggle{Title, Desc, Value, Callback}` + `:Set(bool)`, `:Slider{...}` + `:Set(v)`,
  `:Dropdown{Title, Desc, Values, Value, Callback}` + `:Select(str)`,
  `:Paragraph{Title, Desc}` + `:SetDesc(str)`, `WindUI:Notify{...}`.
- Checked live (client 24156, 2026-12-28): v2 WindUI loaded with no errors; WindUI ScreenGui
  + 1082 descendants; the texts show both tabs, all controls and live status (Cash $216,054,
  Pending $77,790, "0 buyable now / 36 left", Doing Idle); dropdown "Teleport", slider "36",
  boat "Jetski". Toggle, dropdown and slider callbacks work (saved table changed in client
  10484 after clicks).

## Auto Spawn Boats (Auto Help tab)

- The base Dock object is `ty.PurchasedObjects["Dock Path"]`; its `Spawner` folder holds
  `BoatSpawner` (Part) with a ProximityPrompt `ShipSpawner` ("Ships" / "Spawn") that opens the
  game's MountSpawner UI (do not fire it: it blocks controls).
- The Spawn button fires `ReplicatedStorage.Packages.Knit.Services.MountService.RE.SpawnMount`
  with the boat name. Result: a model named after the boat in
  `Workspace["Game Systems"]["Boat Workspace"]`, attribute `Owner` = player name (it replaces
  the player's older boat). About 0.5 s; works from 400 studs away (no distance check).
- In the server of client 24156 MountService.RF had `PlayerOwnsMount` ("Owned" / "Purchase")
  and `HasEnoughParts` (bool). In the server of client 10484 (2026-12-29) the RF folder had
  other names and neither of these, so the script treats a missing remote as allowed.
- Boats: `ReplicatedStorage.Configurations.Content.MountSpawnerContent.Ship` (13 Configurations
  with LayoutOrder attr). Jetski owned; Barracuda "Purchase" ($100,000).
- The base MUST have Dock Path. Checked live in client 10484 (base Bravo, a new base after a
  Rebirth: PurchasedObjects 46 items, no Dock Path): `SpawnMount:FireServer("Jetski")` did
  nothing (Boat Workspace stayed empty, no error). Dock Path was not in UnpurchasedButtons
  yet, so the script can only wait and show the reason.
- Script flow (own loop, every 0.15 s): switch on / boat changed / new living character after
  a respawn -> teleport HRP to BoatSpawner + (0,4,0), fire SpawnMount, wait up to 2.5 s for a
  new model; success -> "Boat: X spawned", failure -> retry in 30 s. Missing Dock Path ->
  Boat status "Dock Path is not in your base. Buy Dock Path in the base first." (checked every
  2 s). The respawn skip also runs while Auto Spawn Boats is on. Boat + switch are saved in
  `TycoonAutoSaved` (boat, autoBoat). Resting Boat status while the boat exists:
  "X spawned at the Dock".
- Checked live 2026-12-29: Boat status row shows "Off" with the switch off, and
  "Dock Path is not in your base. Buy Dock Path in the base first." with the switch on in a
  base without Dock Path.

- 2026-12-29 (later fix, client 17612, base Lima): the server spawns the boat next to the
  player when the player stands at the Dock. That boat vanishes when the player leaves it, so
  the script spawned it again and again ("keeps teleporting the boat on the dock"). The game
  also seats the owner in the new boat about 1.5-2 s after SpawnMount, wherever the player is.
  `Humanoid.Jump = true` did not leave the seat in tests; `Humanoid.Sit = false` did, at once.
  Teleporting a seated character drags the boat along (seat weld), so unseat first.
  New flow: `spawnBoatNow` unseats (`Sit = false`), teleports the character to
  `ty.Essentials.BaseSpawn + (0,4,0)` (fallback `Essentials.Part`, `MainPart`; about 215 studs
  from the Dock), waits 0.6 s and fires SpawnMount -> boat appears in the water at
  `Dock Path.Spawner.SpawnPoint` (-1097, 133, 4409) and stays there. `exitBoatToDock` waits for
  the seat in the new boat, sets `Sit = false` (Jump as backup), then teleports the HRP to
  `BoatSpawner + (0,4,0)` -> the character stands at (-1101, 149, 4384), 1.4 studs from   the BoatSpawner, not seated. A boat is spawned again on: switch on, boat change, respawn,
  or when the boat is destroyed (see "Boat respawn on destroy" below; the old 10 s wait and
  the "X is gone" block are removed).
  Checked live: switch on -> one "[TycoonAuto] spawned boat Jetski" line, character on the dock,
  boat in the water, Boat status "Jetski spawned at the Dock", no new spawn for 8 s. Health = 0
  -> "Waiting for respawn..." -> respawn 0.8 s -> "Spawning Jetski..." -> new Jetski at 1.9 s ->
  game seats the character at 3.5 s -> script puts it on the dock at 3.7 s -> stable 11 s+, one
  spawn only.

## Auto Buy Dock (Auto Help tab, below Auto Spawn Boats)

- Toggle "Auto Buy Dock" (saved `TycoonAutoSaved.autoDock`, `TycoonAutoUI.setAutoDock`). It is an
  Auto Farm that buys only the boat dock buttons: it turns Auto Complete on, and
  `pickButton` / `nextRetry` skip every button that is not a dock button.
- Dock button test (`isDockButton`): name contains dock / ship / boat / naval / hovercraft /
  submarine / harbor, and does not contain "giver" or "gunship".
- In dock mode the "Done: base complete" block (and Auto Rebirth) is skipped, so the script
  keeps earning Cash while no dock button is buyable. The Doing row shows
  "Auto Buy Dock: earning cash for dock buttons". Turning Auto Complete off clears Auto Buy Dock.
- Dock buttons only show up in UnpurchasedButtons when their dependencies are bought (Dock Path
  needed about 130 other purchases in base Lima). So in a new base the switch earns Cash and
  waits until a dock button appears; it does not buy the non-dock buttons that unlock them.
- Checked live 2026-12-29 (client 17612, base Lima, Dock Path + ship loading bay + Naval Ships
  + Ships Shipping Containers already bought): switch on with $1,060,063 Cash and 20 non-dock
  Cash buttons from $100,000 (Airdrop Support, Bunker Camera System, ...) -> no button bought
  for about 3 minutes, Doing row "Auto Buy Dock: earning cash for dock buttons". Switch off ->
  normal buying at once (Medkit Giver, MP5 Giver, G3 Rifle Giver, VSS Vintorez Giver, ...).
- Verified earlier in base Delta (client 24156): FireServer spawns/replaces the boat; respawn
  via Auto Respawn took ~0.5 s.

## Turn Off Shield with Auto Help (Auto Help tab)

- Toggle "Turn Off Shield with Auto Help" (saved `TycoonAutoSaved.shieldOff`, default ON,
  `TycoonAutoUI.setShieldOff`). It sits below "Auto Buy Dock" and above the "Boat" dropdown.
  Paragraph "Shield status" shows what it does now.
- While the toggle is ON and Auto Spawn Boats or Auto Buy Dock is ON, the script turns the base
  shield off. It never turns the shield back on and never repairs it.
- The base shield is the bought object `ty.PurchasedObjects["Base Shield"]`; its `Generator`
  holds the ProximityPrompt `Prompt.Generator` (MaxActivationDistance 7). `ActionText` shows
  the current action: "Repair $25,000" (broken, shield off), "Enable Shield" (off) or
  "Disable Shield" (on). The `ty` attribute `ShieldActive` tells if the shield is on.
  `fireproximityprompt(prompt)` works; the server checks the distance, so the character must
  stand at the prompt. Repair costs $25,000 Cash; the script does not repair.
- `shieldTick` (own loop, every 0.3 s): toggle off -> status "Off (the shield is not changed)";
  no Auto Help on -> "Base shield is on/off. Waiting for Auto Help."; no Base Shield ->
  "Base Shield is not in your base."; shield already off -> "Base shield is off."; else
  teleport the HRP to `prompt.Parent.Position + (0,3,0)`, wait 0.25 s, fire the prompt, wait
  for `ShieldActive` to be false (up to 1.5 s), teleport the character back -> "Base shield
  turned off." Prompt not ready / on cooldown -> retry in 1 s.
- Checked live 2026-12-30 (client 7032, base Charlie): toggle off + Auto Spawn Boats on +
  shield on -> shield stayed on for 5 s, status "Off (the shield is not changed)". Toggle on
  -> character went to the generator, prompt "Disable Shield" fired, ShieldActive=false,
  status "Base shield turned off." then "Base shield is off.", character back at its old
  spot (0.0 studs away), shield stayed off 3 s later.

## Reset Character When Downed (Auto Help tab)

- Toggle "Reset Character When Downed" (saved `TycoonAutoSaved.autoResetDowned`, default ON,
  `TycoonAutoUI.setAutoResetDowned`). It sits below "Turn Off Shield with Auto Help" and above
  the "Boat" dropdown. It runs on its own loop (every 0.08 s, with Auto Respawn) and works
  with Auto Complete off too.
- Downed state: the game sets the character attribute `Downed = true` (every client script
  checks `Character:GetAttribute("Downed")`, e.g. Stances, Freefall, airdrop, drone) and the
  server puts a `DownClient` LocalScript in the character. That script shows the DownedUI
  overlay (`PlayerGui.UI.Container.Overlay.DownedUI`): "Hold X - Give Up" (fills GiveUpMeter
  for 1.8 s), "Self Revive - 25 R$" (MarketService product 1282365315) and "Revive - Invite
  Friend". While downed the Humanoid is still alive (Health > 0; the Revive button needs
  Health > 15).
- Give Up (`DownClient`): after the 1.8 s hold it hides the UI and loops `Humanoid.Health = 0`
  until Health is 0. The server then treats the character as dead -> KillCam -> respawn.
  When the server ends the downed state it sets `Destroy = true` on DownClient; that script
  then fires `ReplicatedStorage.Network.DownClient.GetUp` and hides the UI. The script does
  NOT need GetUp: it does the Give Up part itself.
- Script logic (`downedCheck`): toggle off -> nothing. Character with `Downed == true` and
  `Humanoid.Health > 0` -> sets `Humanoid.Health = 0` (repeats every loop until it is 0, as
  the game does), prints `[TycoonAuto] downed: reset character` once per character and sets
  Doing = "Downed: resetting character..." when Auto Complete is on. Then Auto Respawn fires
  KillCamSkipEvent 0.3 s later and the character respawns. The script never buys a Revive.
- Checked live 2026-12-30 (client 7032): the server downed state could not be forced on
  demand (client `Health = 0` alone gives a normal death, and Cmdr is not authorized), so
  the test set `Character:SetAttribute("Downed", true)` on the living character (the same
  attribute the game reads). Toggle off -> health stayed 100 for 1 s, no reset. Toggle on ->
  character reset at 0.1 s, new character alive at 0.6 s. Toggle restored to ON (default).

## Keep Sitting in the Boat (Auto Help tab, below Auto Spawn Boats)

- Toggle "Keep Sitting in the Boat" (saved `TycoonAutoSaved.sitInBoat`, default ON,
  `TycoonAutoUI.setSitInBoat`).
- ON: after Auto Spawn Boats spawns the boat, the script does NOT call `exitBoatToDock`. The
  resting branch of `boatTick` checks every 0.15 s whether `Humanoid.SeatPart` is inside our
  boat: then Boat status is "Sitting in X at the Dock" and `[TycoonAuto] sitting in X` is
  printed once per spawn (`boatSitPrinted`). The character stays in the seat. Turning the
  toggle on while Auto Spawn Boats is on sets `boatNeed = true`, so the boat is spawned again
  and the character gets seated.
- OFF: old flow, `exitBoatToDock` jumps out (Humanoid.Sit = false) and stands the character on
  the dock land; Boat status "X spawned at the Dock".
- `spawnBoatNow` still leaves an old seat before it teleports to the base spawn point
  (`boatFireSpot`), so a seated character does not drag the old boat when it respawns.
- Checked live 2026-12-30 (client 7032, generation 2, base Alpha, Dock Path bought): toggle ON
  (default, saved nil) -> switch on: "Spawning Jetski..." -> "Jetski spawned at the Dock" ->
  at t=3 s the game seated the character in the new Jetski, status "Sitting in Jetski at the
  Dock", still seated 13 s later, boat stayed at (-2070, 137, -3367). Toggle OFF -> switch off
  and on: the character left the seat at once and stood at (-2068, 149, -3343) on the dock,
  status "Jetski spawned at the Dock", boat stayed in the water 11 s+. Auto Complete was on
  during the test (the farm paused while Auto Spawn Boats was on, as before). Saved state
  restored: autoBoat off, sitInBoat default ON.

## Boat respawn on destroy (Auto Spawn Boats)

- 2026-12-30: the boat is now respawned as soon as it is destroyed, dead or alive.
  - `watchBoat(boat)`: after a successful spawn the script connects `boat.Destroying` and
    `boat.AncestryChanged` (parent nil) on the new boat model. Either signal sets
    `boatNeed = true` at once. The own loop (every 0.15 s) also sees a missing boat
    (`findOurBoat(name) == nil`) in its resting branch and sets `boatNeed = true` -> status
    "X was destroyed. Spawning it again...".
  - The old 10 s wait (`boatSpawnedAt`) and the "X is gone. Turn Auto Spawn Boats off and on"
    block are removed. The old dead gate ("Waiting for respawn...") is removed too: `boatTick`
    and `spawnBoatNow` run while the character is dead or missing. Without a living character
    `spawnBoatNow` skips the unseat/teleport and fires SpawnMount from where it is (the remote
    has no distance check).
  - `BOAT_RESPAWN_MIN = 1` s is the shortest gap between two spawns (no hot loop if the boat
    vanishes at once). Failed spawn retry `BOAT_RETRY_SECONDS` 30 -> 5 s.
  - Keep Sitting in the Boat: the seat wait moved out of the spawn branch into the resting
    branch of `boatTick`, so the spawn branch no longer blocks and a destroyed boat is seen at
    once. `exitBoatToDock` (toggle off) returns at once if the boat disappears during its
    seat wait.
- Checked live 2026-12-30 (client 7032, base Alpha, Keep Sitting on):
  - Boat destroyed while seated and alive: `boat:Destroy()` -> new Jetski 0.95 s later, seated
    by the game at 2.74 s, status "Sitting in Jetski at the Dock".
  - Boat destroyed while the player is dead (Auto Respawn off, Health = 0 at the same time):
    new boat at 0.45 s while the character was still dead, game respawn at 0.57 s, seated
    again at 2.79 s, status "Sitting in Jetski at the Dock".
  - Note: with Auto Spawn Boats on, the kill-cam skip still runs (`State.autoBoat`), so the
    dead window is short; the boat still spawned inside it.

## Auto Kill Help (Auto Boat Help tab)

- New section "Auto Kill Help" at the bottom of the Auto Boat Help tab (below the Shield status
  row). One toggle "Teleport Far From Base After Death" (saved `TycoonAutoSaved.autoKillHelp`,
  default OFF, `TycoonAutoUI.setKillHelp`) and one status row "Kill help status".
- ON: the character is teleported to one far ground spot: on the ground, about 1000 studs
  from the own base shield dome centre (dome radius 580), outside every base dome by 120
  studs, not on water or ice, not on a ForceField part. `killHelpSpot(ty)` searches
  distances {1000, 1100, 1200, 900, 1300, 1400} and 24 directions (15 deg steps) with a
  raycast from y=800, and caches the first good spot for the own base dome position. The
  spot is the same after every respawn. For base Alpha (dome at -2248, 216, -3167) it is
  (-1383, 163, -2668), on open grass.
- The teleport runs in `killHelpTick` (in the Auto Respawn loop, every 0.08 s): when the
  toggle is on and the character is alive and not yet teleported, the script sets
  HumanoidRootPart.CFrame to the spot (AssemblyLinearVelocity zero). It runs again for the
  next character after every death/respawn, and when the toggle is switched on while alive.
- Downed: `killHelpTick` sets Humanoid.Health = 0 at once (same as Reset Character When
  Downed; works with that toggle off too), prints `[TycoonAuto] kill help: downed, reset
  character`, then the new character after the respawn is teleported to the same spot.
- While the toggle is on, the Auto Farm main loop pauses (`main`: `State.autoBoat or
  State.autoKillHelp`), so the character stays at the far spot. Doing shows "Auto Kill Help:
  far from the base" when Auto Complete is on.
- Spawn protection (checked live 2026-12-30, client 7032, placeId 4639625707): a fresh
  character has `ForceField` (ForceField, visible=false) and `ForceFieldCustom` (Model with
  MainPart, WeldConstraint and a ForceField MeshPart - the visible bubble). No client script
  removes them (only KillCam destroys ForceFieldCustom on the death cam); the server does.
  - In the base and at the far spot they last 20 s after the respawn (measured 19.93-20.02
    s in 5 respawns, teleport 0.05 s after the spawn). Teleporting far does NOT itself remove
    them, and setting Health lower does not either. One respawn on the road (-2248, 143,
    -2167) lost both 0.6 s after the teleport (not reproducible in 2 repeats at that spot).
  - So the toggle does the teleport the user asked for; the protection still lasts until the
    game removes it (about 20 s, or sooner by an in-game event).
- Checked live 2026-12-30 (client 7032, base Alpha, Auto Respawn off): toggle on while alive
  at the base -> character at (-1382, 163, -2667) 0.4 s later, status "Far from the base at
  (-1383, 163, -2668)". Death -> natural respawn 2.19 s -> character back at the same spot
  (0 studs away). Downed with Reset Character When Downed off -> reset + respawn in 2.28 s ->
  same spot. Toggle off -> status "Off", next death respawned at the base spawn (-2238, 149,
  -3210) and stayed there. User toggles restored: Auto Complete on, Auto Respawn off,
  Reset Character When Downed on, Auto Kill Help off.

## Auto Collect and ESP for Cosmic Fragments (Misc tab)

- New tab "Misc" (icon "wrench") with section "Misc": toggle "Auto Collect" (saved
  `TycoonAutoSaved.autoCollect`, default OFF, `TycoonAutoUI.setAutoCollect`), row "Collect
  status", toggle "ESP" (saved `TycoonAutoSaved.espFragments`, default OFF,
  `TycoonAutoUI.setEspFragments`), row "ESP status".
- Cosmic Fragments: models `CosmicFragment_N` in
  `Workspace["Game Systems"]["Collectibles Workspace"].CosmicFragment` (30 on the map when
  checked; the game adds new ones: 59, 60, 61 appeared later). Attributes `Disabled`,
  `Claimed`. Parts: MainPart, PromptPart with a ProximityPrompt ("Pick Up", HoldDuration 5,
  MaxActivationDistance 10, RequiresLineOfSight false, Custom style). Client:
  `ReplicatedFirst.Client.Controllers.CollectibleController` (Knit controller) connects
  PromptButtonHoldBegan/Ended for the animation; its Triggered handler is empty. Config:
  `ReplicatedStorage.Shared.Data.Collectibles.CosmicFragment` (Pickup.Consumable = true,
  Dropable = false; ResearchPointsReward "ClaimCosmicFragment" -> 500-700 RP, daily cap
  15000; the task "Collect 15 Cosmic Fragments around the map" is in
  ReplicatedStorage.Modules.Tables.LimitedBundles). Knit CollectibleService has no pickup
  remote (only RF.RequestCollectibleDrop, RP.CollectiblesInventory, RE.OnCollectibleCreated).
- Pickup works with `fireproximityprompt(prompt)`: the server sets Claimed = true and
  Disabled = true in about 0.3 s and removes the model after the 2.4 s slam animation.
  Checked live: CosmicFragment_9 at (-2900, 143, 3200), character next to it, fire ->
  Claimed = true at 0.3 s, folder 30 -> 29.
- Auto Collect (`collectTick`, own loop every 0.2 s together with `espTick`): toggle on ->
  list of fragments that are not Claimed/Disabled, nearest first; the character is
  teleported to `promptPart.Position + (0, 2.5, 2.5)` (velocity zero), after 0.15 s
  `fireproximityprompt` is fired, the script waits up to 0.6 s for Claimed/Disabled, prints
  `[TycoonAuto] collected CosmicFragment_N`, then goes to the next one. A fragment that
  does not claim is tried again after 2 s. Status: "Collecting X (N left)...", "Collected X
  (N left)", "X: pickup failed. Retry in 2 s.", "No Cosmic Fragments left. Waiting for new
  ones...", "Waiting for respawn...". The Auto Farm main loop pauses while Auto Collect is
  on (same as Auto Spawn Boats).
- ESP (`espTick`): one Highlight named "TycoonAutoESP" on every fragment model (fill
  Color3(0, 110, 255), outline Color3(120, 200, 255), FillTransparency 0.45, DepthMode
  AlwaysOnTop so it shows through walls, Adornee = model, Parent = model). Highlights follow
  the folder: new fragments get one, removed ones lose theirs; all are destroyed when the
  toggle is off or the script is destroyed. Status "N Cosmic Fragments highlighted".
- Checked live 2026-12-30 (client 7032, placeId 4639625707): ESP on -> 24-26 highlights on
  the fragment models, off -> 0. Auto Collect on with Auto Complete on -> fragments 22 -> 10
  in 6 s, character at the fragment positions, Doing "Auto Collect: CosmicFragment_x", Auto
  Complete paused, status correct; off -> status "Off", Auto Farm walked to the collector
  again. Note: the test collected about 16 fragments (task progress + Research Points).
  CosmicFragment_43 (y = 379) did not claim on the first try (retry after 2 s); a manual
  try at CosmicFragment_59 claimed in 0.8 s. Saved state restored: Auto Complete on, Auto
  Collect off, ESP off (buyMode was set to walk by the user during the session).

## Auto Vehicle Help (Auto Vehicle Help tab)

- New tab "Auto Vehicle Help" (icon "car"), section "Auto Vehicle Help", after the Misc
  tab. It has the same options as the Auto Boat Help tab, for ground vehicles:
  - toggle "Auto Spawn Vehicles" (saved `TycoonAutoSaved.autoVehicle`, default OFF,
    `TycoonAutoUI.setAutoVehicle`)
  - toggle "Keep Sitting in the Vehicle" (saved `vehicleSit`, default ON, `setVehicleSit`)
  - toggle "Auto Buy Garage" (saved `autoGarage`, default OFF, `setAutoGarage`): Auto Farm
    that turns Auto Complete on and buys only vehicle/garage buttons (`isVehicleButton`: name
    contains "vehicle" or "garage", not "giver" or "gunship"; e.g. VehicleGarageUpgrade1,
    TankGarageUpgrade1, Factory Land Vehicles; Dock Path / Naval Ships are not matched)
  - toggle "Turn Off Shield with Auto Help" (same saved flag `shieldOff` as the boat tab;
    both toggles stay in sync)
  - toggle "Reset Character When Downed" (same saved flag `autoResetDowned` as the boat tab;
    both toggles stay in sync)
  - dropdown "Vehicle" (saved `vehicle`, default "MRZR Buggy")
  - paragraphs "Vehicle status" and "Shield status"
- Ground vehicle facts (live research, client 7032): `ReplicatedStorage.Configurations.
  Content.MountSpawnerContent` categories StarterVehicle (7), Vehicle (21), Tank (38),
  StorageConfigs (3 KamAZ) with attribute `PartResourceType == "Land"` give 69 vehicle
  names; Hovercraft is a separate category and is not in the list. `MountService.RE.
  SpawnMount:FireServer(name)` spawns the vehicle in `Workspace["Game Systems"]["Vehicle
  Workspace"]` (tanks in "Tank Workspace"), attributes Owner = player name, MountType =
  Vehicle/Tank, DespawnAt = spawn + 300 s. It replaces an older vehicle of the player; the
  game does NOT auto-respawn it after Destroy. No distance check (works from far away).
  The garage part: `ty.PurchasedObjects.VehicleGarageUpgrade1.Spawner.SpawnPos` (-2319,
  145, -2927 for base Alpha). Without the garage the server ignores SpawnMount.
- Seating: the game does not auto-seat for vehicles. The vehicle has a VehicleSeat
  `DriveSeat` with a ProximityPrompt "Drive" (hold 0.5, distance 6). Teleport to
  `DriveSeat.Position + (0, 3, 0)`, wait 0.25 s, `fireproximityprompt(prompt)` -> seated in
  about 0.25-0.5 s.
- Ownership: the `PlayerOwnsMount` RemoteFunction returns "Owned" / "Purchase" / "Gamepass"
  / "Operation" / "Personal Level" / "Trading". The test account owns only `MRZR Buggy`
  (ATV = Purchase -> refused).
- Code: all vehicle help code is in the `VEH` table and the tab widgets in `vui`. This is
  needed to stay under the 200 local register limit of the chunk: the first version failed
  to load with "Out of local registers ... exceeded limit 200". `VEH.tick` runs in its own
  loop every 0.15 s; the Auto Farm main loop pauses while Auto Spawn Vehicles is on and
  shieldTick waits while Auto Spawn Vehicles or Auto Buy Garage is on (same as boats).
  Fields/functions: VEH.need, VEH.spawnedName, VEH.refused/refusedWhy, VEH.watch
  (Destroying + AncestryChanged on the spawned vehicle), VEH.spawnerOf, VEH.our,
  VEH.driveSeatOf, VEH.seatInVehicle, VEH.spawnNow, VEH.tick.
- Checked live 2026-12-30 (client 7032, base Alpha, Auto Farm off during the test):
  Auto Spawn Vehicles on with MRZR Buggy -> vehicle in Vehicle Workspace at the garage
  SpawnPos in 0.94 s -> seated in MRZR Buggy.DriveSeat at 2.73 s, status "Sitting in MRZR
  Buggy at the Garage", prints "[TycoonAuto] spawned vehicle MRZR Buggy" and "[TycoonAuto]
  sitting in MRZR Buggy". Destroy the vehicle while sitting -> new vehicle 2.71 s later and
  seated at 4.47 s. Keep Sitting off -> character gets out (not seated), status "MRZR Buggy
  spawned at the Garage"; on again -> seated again. Killed the character -> the new
  character spawned the vehicle again (0.53 s) and sat in it, status "Sitting in MRZR Buggy
  at the Garage". Vehicle picked = ATV -> no spawn, print "[TycoonAuto] vehicle ATV not
  spawned: not owned", status "ATV: not owned. Pick a vehicle you own.". Off -> status
  "Off". Auto Buy Garage on -> Auto Complete on, action "Auto Buy Garage: earning cash for
  garage buttons"; off -> Auto Complete stays as it was. Shield and Reset toggles change
  the same saved flags as the boat tab. User toggles restored after the test: Auto Complete
  on, Auto Spawn Vehicles off, Keep Sitting on, Auto Buy Garage off, vehicle MRZR Buggy,
  Shield off on, Reset Character When Downed on.
- NOT checked: the tab was not viewed on screen. Two status-message tweaks came after the
  live tests ("Checking <name>..." while the ownership remote call runs, and the "not
  owned" reason stays in the status during the 5 s retry wait instead of showing "Spawning
  ..."). The final file loaded on client 7032 with no errors ("GUI loaded"), then the
  client moved to another place (placeId 17267897726, not War Tycoon), so those two
  messages were not seen live.

## Auto Kill Help tab (TP to Player and Default Place)

- The Auto Kill Help section moved out of the Auto Boat Help tab into its own tab "Auto Kill
  Help" (icon "skull"), the last tab (after Auto Vehicle Help). The Auto Boat Help tab now
  ends with the Shield status row. Saved flag `autoKillHelp`, the toggle "Teleport Far From
  Base After Death" and the "Kill help status" row are the same as before.
- New widgets on the tab (all in the `kui` table, to stay under the 200 local limit):
  toggle "TP to Player" (saved `tpPlayer`, default OFF, `TycoonAutoUI.setTpPlayer`); dropdown
  "Player" (other players in the server, sorted by name; `setTpTarget`; the list is refreshed
  in the live-status loop when the players change: `kui.player:Refresh(names)`); input
  "Default Place" (text "x, y, z", saved `tpDefaultPlace` = "" means automatic;
  `setTpDefault`); button "Use My Position" (puts the character position into Default Place,
  `useMyPosition`); status row "Kill help status" (`kui.status`). New State fields: tpPlayer,
  tpPlayerName, tpDefaultPlace. `kui.redo` forces a new teleport when a toggle, the player or
  the place changes.
- Behaviour (killHelpTick runs every 0.08 s in the Auto Respawn loop): active when
  `autoKillHelp` or `tpPlayer` is on (main Auto Farm loop pauses for both). Downed -> reset
  character at once, as before.
  - TP to Player ON: teleport to the chosen player's HumanoidRootPart + (0, 3, 0); after
    every respawn again; and while the character is more than `kui.FOLLOW_DIST` (12) studs
    from the player, at most every `kui.FOLLOW_GAP` (0.25 s), so the character stays with the
    player. Status "TP to <name> at (x, y, z)", "Waiting for <name>...", "<name> is not in
    the server. Pick a player." or "Pick a player in the Player list.". Print
    `[TycoonAuto] tp to player: teleported to <name> at (x, y, z)`.
  - TP to Player OFF: teleport to the default place. When Default Place has three numbers
    (`x, y, z`, commas or spaces) the character goes to that point (status "At the default
    place (x, y, z)" / "Teleported to the default place (x, y, z)"); when the field is empty,
    to the automatic far-from-base spot as before (status "Far from the base at (x, y, z)").
    Text that is not three numbers stays in the field, the far spot is used and the status
    says "Default place is not x, y, z. Far from the base at (x, y, z)".
- Checked live 2026-12-30 (client 7032, placeId 4639625707): TP off, Default Place empty ->
  char at the far spot (1937, 147, -2542), status "Far from the base at (1937, 147, -2542)";
  place "abc" -> status "Default place is not x, y, z. Far from the base at (1837, 146,
  -2301)"; place "0, 60, 0" -> status "At the default place (0, 60, 0)" (the point was in the
  air, the character then fell - the script teleports once per character, as designed); "Use
  My Position" -> place "-38, -60, -12" (character position at that moment); TP to Player on
  with target Minicangaij at (-4056, 171, 478) -> char 3.7 studs from the target in 0.10 s,
  status "TP to Minicangaij at (-4058, 171, 481)"; killed the character -> back at the player
  in 1.13 s (the target had moved to (-4070, 171, 531)); TP to Player off (Auto Kill Help
  still on) -> far spot (1837, 146, -2301) in 1.5 s. Saved state restored: tpPlayer off,
  tpPlayerName the user's pick, tpDefaultPlace empty. The tab was not viewed on screen.

## Auto Vehicle Help: drive the vehicle forward

- When Auto Spawn Vehicles is on and the character sits in the spawned vehicle (Keep Sitting
  in the Vehicle on), the script holds the gas: the game's own vehicle controller is used,
  `MountController:GetSubController("VehicleController")` ("TankController" for MountType
  Tank/UGV): `vc:Throttle(true)` every VEH.tick (0.15 s) and `vc:Throttle(false)` when the
  character is dead, not seated, the vehicle is gone, Keep Sitting is off or Auto Spawn
  Vehicles is off. This is the same call the game's Gas pedal / W key makes. The vehicle
  moves by the game's own physics (wheels, engine) - the script never sets the vehicle CFrame
  or velocity. Status while seated: "Driving <name>" (was "Sitting in <name> at the Garage"),
  action "Vehicle: driving <name>", print `[TycoonAuto] driving <name>`.
- Access: `Knit = require(ReplicatedStorage.Packages.Knit)`;
  `Knit.GetController("MountController"):GetSubController("VehicleController")` works from
  the script (checked live). The MRZR Buggy DriveSeat has MaxSpeed 0 / Torque 0 - setting
  VehicleSeat.Throttle does nothing; the game drives via its VehiceController
  (ReplicatedFirst.Client.Controllers.MountController.MountClasses.VehicleController,
  Heartbeat loop; Throttle(bool) sets throttle state 1/0; StartControl(vehicle) is called
  by the server when the local player is the driver and resets the driving state).
  The VehicleInterface Gas pedal uses `u38:Throttle(...)` on the same sub-controller.
- Checked live 2026-12-30 (client 7032, MRZR Buggy at the garage (836, 144, -2590)): Auto
  Spawn Vehicles on -> vehicle at 0.97 s, seated at 2.68 s, status "Driving MRZR Buggy" at
  2.90 s, vehicle drove forward on its own: 48.9 studs from the garage, samples (836,144,
  -2590) -> (834,144,-2581) -> (828,144,-2551). Killed the character -> new character + new
  vehicle driving again 3.45 s after the death. Auto Spawn Vehicles off -> gas released, the
  vehicle coasted and stopped at (817, 143, -2496) (no teleport by the script), status
  "Off". Re-check after the last reload: spawn 1.04 s, driving status 3.00 s, moved 50.2
  studs. Tank path (TankController) not tested live (test account owns only MRZR Buggy).

## Player ESP (Misc tab, "Player ESP" section)

- New section "Player ESP" in the Misc tab (below the Cosmic Fragment ESP row): toggle "Player
  ESP" (saved `TycoonAutoSaved.espPlayers`, default OFF, `TycoonAutoUI.setPlayerEsp`) and row
  "Player ESP status". Made from the user's reference `esp.lua` (Voxel Wars ESP: Drawing
  library boxes, health bar, text with name, distance and health, RenderStepped loop).
- Drawing: `Drawing.new("Square")` box (outline, Thickness 1), black backdrop square and
  health bar square (green > 60 %, yellow > 30 %, red below), `Drawing.new("Text")` size 14,
  centered, outlined. 4 drawing objects per player model, kept in `PE.sets[model]`; the
  RenderStepped connection is `PE.conn` (only while the toggle is on).
- Targets: every player except the local player whose Character has a Humanoid with
  Health > 0 and a HumanoidRootPart. Box from `character:GetBoundingBox()`, top/bottom +
  0.15 studs, width = height * 0.55, `WorldToViewportPoint` (hidden when behind the camera or
  off screen). Colours: same team = blue (90,150,255), other team = red (255,80,80), no team
  = white (235,235,235). Text: `"<DisplayName> [<dist>m] <health>"` - the player's
  DisplayName, NOT the username (e.g. username GreenmagicSharky -> "GreenmagicFoxy").
- Off / script destroyed (`PE.stop`, also called from `destroy()`): the connection is
  disconnected and every drawing object is removed (`:Remove()`). Status: "N players shown",
  "No living players on screen", "Drawing library not available in this executor." (no
  Drawing global), "Off".
- Checked live 2026-12-30 (client 7032, placeId 4639625707, Drawing available): toggle on ->
  status "2 players shown", 8 drawing objects (2 players x 4), text objects visible and
  reading "GreenmagicFoxy [6108m] 225" and "eJoxhn [8195m] 200" (DisplayNames). Camera
  pointed at the sky -> "No living players on screen"; back -> "2 players shown". Toggle off
  -> status "Off", the drawing object is removed (properties nil). Panel texts include
  "Player ESP" and "Player ESP status". Saved state restored: espPlayers off, running off
  (the user's own state). The section was not viewed on screen.

## Auto Vehicle Help: stop the vehicle outside the base shield

- Auto Spawn Vehicles now holds the gas only until the vehicle is outside the own base shield
  dome. Dome: own tycoon `Essentials.Shield.Dome` (MeshPart); centre = Dome.Position, radius =
  max(Size.X, Size.Z) / 2 (Alpha live: centre (-2248.4, 216.3, -3167.3), radius 579.5, Size
  (1159, 186.9, 1157.8)). The dome part stays in the tycoon while the shield is off
  (Transparency 1, same position/size).
- `VEH.shieldDome(ty)` -> centre, radius; it keeps the last dome seen in `VEH.dome` (with
  the tycoon name) so the limit also works while the dome is hidden. No dome -> no limit
  (the old behaviour: drives while seated).
- `VEH.tick` (every 0.15 s, only while seated in our vehicle): horizontal distance of
  `vehicle:GetPivot().Position` from the dome centre >= radius + VEH.SHIELD_MARGIN (20 studs)
  -> `VEH.parked = true`, the gas is released once (`vc:Throttle(false)` when VEH.throttle is
  on) and stays off for this vehicle. Status "<name> stopped outside the base shield", action
  "Vehicle: stopped outside the base shield", print `[TycoonAuto] stopped <name> outside the
  base shield`. VEH.parked / VEH.parkedPrinted are reset when a vehicle is spawned (toggle
  on, respawn, old vehicle destroyed) and when Auto Spawn Vehicles is off.
- `vc:Brake(true)` is the reverse pedal, not a brake: live test, it moved the MRZR Buggy from
  2 to 35 studs/s in 2 s. Not used. After Throttle(false) the vehicle coasts: live, gas off at
  dist 628.7 (limit 599.5), then it came to rest at dist 975.6 (speed 0.0, 0.0 studs moved in
  the next 2 s).
- Checked live 2026-12-31 (client 19076, base Alpha, Auto Farm off, Turn Off Shield with Auto
  Help on, so the shield went off while Auto Spawn Vehicles was on): Auto Spawn Vehicles on ->
  new vehicle at the garage SpawnPos (dist ~286 from the dome centre) -> status "Driving
  MRZR Buggy" -> gas off at t = 10.2 s, dist 628.7 -> status "MRZR Buggy stopped outside the
  base shield", action "Vehicle: stopped outside the base shield" -> vehicle at rest (speed
  0.0, dist 975.6) -> Auto Spawn Vehicles off -> status "Off". After the test the base shield
  was turned back on (Enable Shield prompt, 0.25 s) and the character put back; saved state
  restored: autoVehicle off, running off.
- 2026-12-31 change - gentle drive and a real stop (the user: the vehicle accelerated too
  much and stopped way after the shield). New values: VEH.SHIELD_MARGIN = 15, VEH.CRUISE_SPEED
  = 20 studs/s. While seated the gas is released for a moment when the horizontal speed is
  above VEH.CRUISE_SPEED and pressed again below it (`VEH.drive(false, true)` keeps the
  "driving" print, so the pulses do not spam the console). `VEH.motion(vehicle)` -> position
  and horizontal speed (PrimaryPart, or the first BasePart).
- At the stop point (`VEH.parked`, dist >= radius + 15) the vehicle is held at rest:
  `VEH.hold(vehicle)` puts a BodyVelocity "TycoonAutoHold" and a BodyAngularVelocity
  "TycoonAutoHoldAngular" on the PrimaryPart and zeroes AssemblyLinearVelocity /
  AssemblyAngularVelocity of the parts every tick. Reason: the ground outside can slope down;
  with gas off the MRZR Buggy rolled on at 52 studs/s (live, 2026-12-31, pos (717, 182,
  -2061), status already "stopped outside the base shield"). `VEH.releaseHold()` destroys the
  two BodyMovers; it runs when Auto Spawn Vehicles is off, when a new vehicle is spawned and
  in `destroy()`.
- Checked live 2026-12-31 (client 2620, dome centre (971.2, 216.3, -2800.4), radius 579.5,
  user's autoVehicle on): speed held at 18-23 studs/s from the garage (d 250) to the edge
  (full throttle before); stop at d 595.0 (radius + 15.5) 20.9 s after Auto Spawn Vehicles
  on, speed 0.0 and position unchanged for the next 5 s; PrimaryPart had TycoonAutoHold +
  TycoonAutoHoldAngular. Off -> status "Off", both BodyMovers gone. On again -> new vehicle,
  stopped at d 597.0 (radius + 17.5) with the hold. saved.autoVehicle = true again (the
  user's own state). Console problems: none.
- Vehicle Speed slider (Auto Vehicle Help tab, right under the Vehicle dropdown):
  `vui.tab:Slider` "Vehicle Speed", 5 to 100 studs/s, Step 1, saved in
  `TycoonAutoSaved.vehicleSpeed` (default 20), `State.vehicleSpeed`,
  `TycoonAutoUI.setVehicleSpeed(v)`. `VEH.tick` compares the horizontal speed with
  `State.vehicleSpeed` instead of the old fixed `VEH.CRUISE_SPEED` (removed). The slider only
  caps the speed (gas off for a moment above it): the game still accelerates the vehicle
  with its own engine.
- Checked live 2026-12-31 (client 2620): setVehicleSpeed(10) -> State and saved 10, speed held
  at 9 to 13 studs/s for the whole drive; setVehicleSpeed(20) -> 18 to 23 studs/s; while the
  script drove, the user moved the slider to 39 in the panel -> saved.vehicleSpeed 39 and the
  vehicle parked at d 599.3 (radius + 19.8). At 8 studs/s: 8 to 10 studs/s (the drive from
  the garage to the shield edge takes about 34 s at 10 studs/s). My own label search did not
  find the slider text (WindUI is not in PlayerGui), but the user's change to 39 came through
  the slider callback. Low speed test: one record at 10 studs/s had extra spawns because the
  new vehicle hit the old parked vehicle of the test setup (two MRZR Buggies at the stop
  spot) - not a slider fault; after that only one vehicle existed.

## Spawn protection and the base shield (user finding, 2026-12-31)

- User finding: when the own base shield is on (tycoon attribute ShieldActive = true) and the
  character goes outside the shield dome, the game removes the spawn protection there - no
  shield/protection outside. So a short teleport just outside the shield is enough when the
  shield stays on.
- Auto Kill Help (`killHelpTick`), TP to Player off and Default Place empty:
  - Turn Off Shield with Auto Help OFF (State.shieldOff false) and ShieldActive == true:
    `kui.edgeSpot(ty)` -> ground spot at dome radius + kui.EDGE_MARGIN (15) studs from the
    dome centre, on the side of the character (start angle = character, 15 deg steps, 24
    tries), raycast from dome centre Y - 20 down; skips water, ice, ForceField and other
    base domes (radius + 10). Cached in kui.edgeCache / kui.edgeKey.
  - Otherwise (shieldOff on or the shield is not active): the old far spot `killHelpSpot`
    (about 1000 studs from the dome centre).
  - Texts: status "Outside the shield at (x, y, z)", first teleport "Teleported outside the
    shield at (x, y, z)", print `[TycoonAuto] kill help: teleported outside the shield
    (x, y, z)`, action "Auto Kill Help: outside the shield". Toggle and Default Place texts
    now say so.
  - Checked live 2026-12-31 (client 12976 TigerBlaze1285, base Delta, ShieldActive=true,
    R 579.5, Teleport toggle on, Turn Off Shield off, Default Place empty): character from
    dist 173.5 teleported in under 0.5 s to (2975.7, 198.4, -2183.3), dist 594.5 = R + 15.0,
    status "Outside the shield at (2975, 198, -2184)", stayed there 3 s. Toggles restored
    (autoKillHelp off, shieldOff true = its default) and the character put back at
    (2670.6, 146.0, -2517.7). The spawn protection removal itself was not seen in the test
    (the test character had no ForceField at that moment). The far path was not re-tested
    (one eval timed out before it ran).

## Auto Spawn Boats: drive the boat out of the base shield

- Keep Sitting in the Boat on and the character seated in the spawned boat: the script
  drives the boat with the game's own boat controller (no teleporting):
  `MountController:GetSubController("BoatController"):SetTouchDrive(gas, steer)` - gas 0 to 1
  forward, steer -1 left to 1 right. The controller reads these values every PreSimulation
  step (Throttle = max(u81, 0) - max(-u81, 0), Steer = u82; from the decompiled
  BoatController). Helpers: `VEH.boatController()`, `VEH.boatDrive(gas, steer)`,
  `VEH.angleTo(model, dx, dz)` (signed angle from the model's horizontal LookVector to
  (dx, dz), positive = target to the left; boat steer left = -1). The boat PrimaryPart
  LookVector is the bow (USS Independence: DriversSeat at -Z, lookRel (0, 0, -1)).
- Drive: gas 1, or 0 while the horizontal speed is above State.vehicleSpeed (the Vehicle
  Speed slider) - pulsing like the vehicles. Steering keeps the bow on the radial from the
  dome centre through the boat: steer = clamp(-angle * 1.5, -1, 1), gas 0.4 while the angle
  is over 0.6 rad. Live water map (Charlie, Echo docks): the outward radial from the dock is
  water from the dock to the dome edge and beyond.
- Stop: horizontal distance from the dome centre >= dome radius + VEH.SHIELD_MARGIN (15) ->
  VEH.boatParked = true, SetTouchDrive(0, 0) every tick; status "<name> stopped outside
  the base shield", action "Boat: stopped outside the base shield", print `[TycoonAuto]
  stopped <name> outside the base shield`. Flags VEH.boatParked / boatParkedPrinted /
  boatDrivePrinted reset when Auto Spawn Boats is off and on every spawn; Auto Spawn Boats
  off also calls SetTouchDrive(0, 0) when the script was driving. While seated: status
  "Driving <name>", action "Boat: driving <name>", prints "sitting in <name>" and "driving
  <name>" (once).
- NOT tested live 2026-12-31: the only connected client (12976) has no Dock Path, so no boat
  could be spawned. Checked only: the script loads without errors, the BoatController of
  this server has SetTouchDrive, the water map above.

## Auto Plane Help (new tab, 2026-12-31)

- New tab "Auto Plane Help" (WindUI Icon "plane") between Auto Vehicle Help and Auto Kill
  Help: toggle "Auto Spawn Planes" (saved `TycoonAutoSaved.autoPlane`, default OFF,
  `TycoonAutoUI.setAutoPlane`), dropdown "Plane" (saved `TycoonAutoSaved.plane`, default
  "P-51 Mustang", `TycoonAutoUI.setPlane`) and row "Plane status". No Keep Sitting / driving
  toggle (the plane is not driven or sat in). LATER (same day, user request): toggle "Turn Off
  Shield with Auto Help" (PLANE.shield, same State.shieldOff; `setShieldOff` now moves
  toggleShield, vui.shield, TANK.shield and PLANE.shield; `shieldTick` also works while
  State.autoPlane is on). The script loaded with this toggle without errors. The live test of
  shield-off under Auto Spawn Planes was NOT done: the client left War Tycoon before the test
  (only `setShieldOff(false/true)` was seen live: State/saved change, status "Off (the shield is
  not changed)").
- PLANE table (top-level local): `PLANE.list` = configurations of
  MountSpawnerContent.Plane (47 planes; LayoutOrder then name). State fields: autoPlane, plane,
  planeStatus. Auto Farm pauses while State.autoPlane is on (main loop).
- Spawner: `PurchasedObjects["Plane Hangar Frame"].PlaneSpawner.PlaneSpawner` (part with the
  ProximityPrompt ActionText "Spawn", ObjectText "Planes"; its SpawnPoint is next to it).
  `MountService.RE.SpawnMount(name)` spawns the model in Workspace["Game Systems"]
  ["Plane Workspace"]: Owner = player name, MountType = Plane, ConfigName = PlaneConfig,
  OriginalCFrame = the spawn CFrame, DespawnTimerDefault = 300 s; it replaces an older plane
  of the player (live: Mount282 -> Mount284). Checked live: a fire from about 590 studs away
  still spawned the plane at the base Plane Hangar SpawnPoint (Delta: 2082.1, 153.8, -2566.1).
  MountInfoService.RF.PlayerOwnsMount/HasEnoughParts: P-51 Mustang = "Owned" (starter plane);
  the others return the unlock they need (Operation, Gamepass, Trading, ...).
- `planeTick` (own loop every 0.15 s): spawn now when Auto Spawn Planes is turned on or a new
  plane is picked; after a respawn (new character) spawn again; when the model is destroyed
  (`watchPlane`: Destroying / AncestryChanged) spawn again at once; "Waiting for Rebirth..."
  while State.rebirthing; "Plane Hangar is not in your base. Buy Plane Hangar Frame in the
  base first." when the base has no plane spawner; ownership check `boatSpawnAllowed(name)`
  (the same check as boats/vehicles) -> "<name>: <why>. Pick a plane you own." and the reason is
  kept (PLANE.refused / refusedWhy) instead of "was destroyed". `spawnPlaneNow`: teleport to the
  PlaneSpawner part + 4 studs, fire SpawnMount, wait up to 2.5 s for a new model. Status
  "Spawning <name>..." / "<name> spawned at the Plane Hangar", action "Spawning plane: ..." /
  "Plane: <name> spawned", prints `[TycoonAuto] spawned plane <name>`,
  `[TycoonAuto] plane <name> not spawned: <why>`.
- Checked live 2026-12-31 (client 12976 TigerBlaze1285, base Delta with Plane Hangar Frame and
  Runway, P-51 Mustang owned): Auto Spawn Planes on -> character at (2084, 153, -2568), new
  P-51 Mustang at (2082, 144, -2566) (Mount292), status "P-51 Mustang spawned at the Plane
  Hangar". Dropdown to F-22 Raptor (not owned) -> status "F-22 Raptor: blocked: Operation. Pick
  a plane you own." (stayed, old plane kept); back to P-51 Mustang -> new plane (Mount293); off
  -> "Off". Second run after the refused-status fix: Mount295 -> F-22 refused message held 3 s
  -> P-51 Mustang Mount297 -> off, saved.autoPlane false, saved.plane "P-51 Mustang", character
  put back. Console prints as above, no errors or warnings. The tab was not viewed on screen.
  NOT tested live: the destroyed-plane respawn (watchPlane) and the "no Plane Hangar"
  message (the plane cannot be destroyed from the client).

## FPS Boost (Misc tab, "FPS Boost" section)

- New section "FPS Boost" at the end of the Misc tab: 7 saved toggles + row "FPS Boost
  status" (FPS now + the active changes, e.g. "FPS 49 | On: No Textures and Decals"). Saved in
  `TycoonAutoSaved.fpShadows, fpLights, fpTextures, fpParticles, fpPost, fpTerrain, fpRender`
  (all default OFF). `TycoonAutoUI.setFpBoost(key, on)` changes one; `TycoonAutoUI.state.fb`
  is the FB table (State.fb). Saved toggles are applied again after a reload.
- Made from the user's reference script scriptblox.com/raw/Universal-Script-FPS-boost-30292
  (RunService:Set3dRenderingEnabled(false) + hide GUIs) and other FPS boost scripts:
  GRIPPERTV / milkteaaa FPS-Booster (GlobalShadows off, terrain water 0), notextures-roblox,
  TheMK01/Roblox-FPS-Optimizer (Decal/Texture transparency 1, ParticleEmitter/Trail/Beam/
  Smoke/Fire/Sparkles off, post-processing off, light shadows off).
- Toggles (FB.RULES: class -> property -> low value; obj:IsA(class)):
  * No Shadows: BasePart.CastShadow = false, Light.Shadows = false.
  * No Lights: Light.Enabled = false (PointLight, SpotLight, SurfaceLight).
  * No Textures and Decals: Decal / Texture .Transparency = 1.
  * No Particles and Effects: ParticleEmitter / Trail / Beam / Fire / Smoke / Sparkles /
    Highlight .Enabled = false.
  * No Post-Processing: BloomEffect, BlurEffect, DepthOfFieldEffect, SunRaysEffect,
    ColorCorrectionEffect .Enabled = false and Atmosphere.Density = 0 (Lighting descendants).
  * Low Water: Terrain.WaterWaveSize / WaterWaveSpeed / WaterReflectance = 0.
  * Freeze Game View (no 3D rendering): RunService:Set3dRenderingEnabled(false). The GUIs are
    NOT hidden (unlike the reference script) so the panel stays usable.
- Every change is local and reversible: the old value of each property is saved per instance
  in FB.save[key] and written back when its toggle goes off, or when the script is destroyed
  (FB.stopAll). No instance is destroyed. workspace.DescendantAdded (+ Lighting.
  DescendantAdded for fpPost) applies the active rules to new objects.
- Not available in this executor (checked live): no settings(), no RenderSettings, no
  UserGameSettings (game:GetService("UserSettings") is nil), no sethiddenproperty, no
  setfpscap - so no graphics quality level switch, no Terrain Decoration switch and no FPS
  cap. RunService.Set3dRenderingEnabled is a function. workspace.InterpolationThrottling is
  readable and writable but not used.
- Code: all in a do block at the end of the file (FB table) so it needs no new top-level local
  (the chunk has 194 top-level locals, limit 200; the do block adds FB + the loop vars).
- Live check 2026-12-31 (client 2620, Bacon_YT2737, placeId 4639625707, 52900 workspace
  descendants, GetDescendants() scan 0.13 s): Textures on -> 1351/1351 decals + textures
  hidden, off -> 318 (same as before); Particles on -> 1144/1145 effects off, off -> 476;
  Lights on -> 752/752 lights off, off -> 297; Shadows on -> 0/28624 parts cast, off ->
  3368; Post on -> 8 post effects off + Atmosphere density 0, off -> 2 on / 6 off + density
  0.2; Water on -> 0 / 0 / 0, off -> 0.15 / 10 / 0.9; Freeze Game View on -> FB.render true,
  off -> false. Panel texts found: FPS Boost, FPS Boost status and all 7 toggle titles. Saved
  fpTerrain on -> reload -> applied again (wave 0, "On: Low Water") -> off -> restored. All
  toggles ended off; the user's own saved autoVehicle was not changed. FPS before/after each
  toggle was not compared (the client ran at about 35-63 FPS); the object counts are the
  check. The section was not viewed on screen.

## Auto Tank Help (new tab, 2026-12-31)

- New tab "Auto Tank Help" (WindUI Icon "shield") between Auto Vehicle Help and Auto Plane Help:
  toggle "Auto Spawn Tanks" (saved `TycoonAutoSaved.autoTank`, default OFF,
  `TycoonAutoUI.setAutoTank`), toggle "Keep Sitting in the Tank" (saved `TycoonAutoSaved.tankSit`,
  default ON, `TycoonAutoUI.setTankSit`), toggle "Turn Off Shield with Auto Help" (the same
  `State.shieldOff` as the boat and vehicle tabs: `setShieldOff` moves toggleShield, vui.shield
  and TANK.shield), dropdown "Tank" (saved `TycoonAutoSaved.tank`, default "M4 Sherman",
  `TycoonAutoUI.setTank`) and row "Tank status". No Vehicle Speed slider in this tab (the
  driving uses State.vehicleSpeed from the Auto Vehicle Help tab).
- The tank is the same code as Auto Spawn Vehicles: `VEH.tick` runs for the active kind
  (`VEH.kind` "vehicle" or "tank"; `VEH.kinds` holds the State field names and the words of
  each kind). Auto Spawn Vehicles wins when both toggles are on; the other status is "Off".
  Auto Farm pauses and `shieldTick` works while State.autoTank is on.
- TANK table (top-level local): `TANK.list` = configurations of MountSpawnerContent.Tank (38
  tanks; LayoutOrder then name), TANK.toggle / sit / shield / dropdown / status = the widgets.
  State fields: autoTank, tankSit, tank, tankStatus.
- Spawner: `PurchasedObjects.TankGarageUpgrade1.Spawner.CarSpawner` (part with the
  ProximityPrompt ActionText "Spawn", ObjectText "Tanks"; live: 2445.2, 149.3, -2326.8 in base
  Delta). Without TankGarageUpgrade1: "Tank Garage is not in your base. Buy Tank Garage in the
  base first." (Auto Buy Garage buys Tank Garage too).
- Tank facts (live): `MountService.RE.SpawnMount("M4 Sherman")` spawns M4 Sherman in
  Workspace["Game Systems"]["Tank Workspace"] at (2433.1, 144.7, -2306.6) (attrs MountType =
  Tank, ConfigName = TankConfig, Owner, DespawnTimerDefault = 300 s); it replaces an older tank
  of the player. It has a DriveSeat (VehicleSeat) with a "Drive" prompt. PlayerOwnsMount: M4
  Sherman = "Owned" (HasEnoughParts true); the other 37 tanks are locked (AbramsX = Gamepass,
  M1 Abrams = Operation, T-72 = Purchase, ...). The game's TankController (MountController:
  GetSubController("TankController"), same Throttle(bool) call as VehicleController) drives it.
- Checked live 2026-12-31 (client 12976 TigerBlaze1285, base Delta with Tank Garage bought, M4
  Sherman owned, dome centre (2498.2, 216.3, -2537.5), R 579.5, shield already off,
  vehicleSpeed 39): Auto Spawn Tanks on -> t=1 "Spawning M4 Sherman...", t=2 "Sitting in M4
  Sherman...", t=4 "Driving M4 Sherman" (seated in DriveSeat), t=23 "M4 Sherman stopped outside
  the base shield" at (2252.3, 143.2, -1987.6), 602.4 from the dome centre (R+15 = 594.5). After
  4 s the tank was still held (speed 0.00, 616.7 from centre). Pick AbramsX -> "AbramsX:
  blocked: Gamepass. Pick a tank you own." (kept, other tank untouched); pick M4 Sherman -> new
  tank spawned at the tank garage, sat, drove out and stopped again (t=23, 606.6 from centre);
  off -> "Off", action "Idle", saved.autoTank false, saved.tank "M4 Sherman", character put
  back at (2428.7, 148.1, -2299.4). Prints: `[TycoonAuto] spawned tank M4 Sherman`, `sitting in
  M4 Sherman`, `driving M4 Sherman`, `stopped M4 Sherman outside the base shield`, `tank AbramsX
  not spawned: blocked: Gamepass`; no console errors or warnings.
- Auto Spawn Vehicles was checked again after the change (same client): MRZR Buggy spawned at
  the Vehicle Garage, sat, drove out, stopped at 594.7 from the centre (R+15 = 594.5), held at
  speed 0.00 after 3 s; off -> "Off" (tank status also "Off"), saved values unchanged,
  character put back. The tab was not viewed on screen. NOT tested live: the "Tank Garage is
  not in your base" message and the destroyed-tank respawn (the tank cannot be destroyed from
  the client).

## Auto Steal Part Crates (new tab, 2027-01-01)

- New tab "Auto Steal Part Crates" (WindUI Icon "package") after Auto Plane Help: toggle
  "Auto Steal Part Crates" (saved `TycoonAutoSaved.autoStealCrates`, default OFF,
  `TycoonAutoUI.setAutoStealCrates`), dropdown "Player Base" (`TycoonAutoUI.setStealOwner`,
  saved `stealOwner`: "" = Any, else the crate Owner attribute), dropdown "Crate Type"
  (`TycoonAutoUI.setStealKind`, saved `stealKind`: "Any", "Air", "Land", "Naval"; from the
  crate model name prefix Air_ / Land_ / Naval_) and row "Steal status". Auto Farm pauses
  while State.autoStealCrates is on. The Player Base list is "Any" + the owners of the Part
  Crates in the server (player name, or roblox_user_<id> when that player is not in the
  server); the sync loop calls `PC.ownerDropdown:Refresh` when the list changes. A chosen
  owner stays in the list while it has no crate, so the choice is not lost.
- PC table (top-level local): `PC.folder` = Workspace["Game Systems"]["Collectibles
  Workspace"].PartCrate; `PC.kindOf`; `PC.ownersOf`; `PC.ownerIndex`; `PC.kindIndex`;
  `PC.hold`; `PC.handCrate`; `PC.targets`; `PC.depot`; `PC.tick`; `PC.set`; `PC.setOwner`;
  `PC.setKind`; widgets toggle / ownerDropdown / kindDropdown / status. State fields:
  autoStealCrates, stealOwner, stealKind, stealStatus.
- Live facts (2027-01-01, client 20444 TigerBlaze1285, base Charlie with DepotStation1):
  - Crate models Land_<userId>, Naval_<userId>, Air_<userId>; attrs Owner (player name or
    roblox_user_<id>), Disabled. Other bases' crates: anchored MainPart, PromptPart with
    ProximityPrompt "Pick Up" (HoldDuration 1, MaxActivationDistance 10,
    RequiresLineOfSight false).
  - Pickup with `ProximityPrompt:InputHoldBegin()` then `InputHoldEnd()` (use the colon
    call): a 1.15 s hold failed, 1.6-1.8 s worked. Then the crate stays in the folder,
    MainPart.Anchored = false, and a Motor6D named "CrateWeld" joins Torso (Part0) to
    MainPart (Part1); attrs change to WasStolen=true, Claimed=true, Disabled=true. The crate
    follows the character when teleporting (offset (0,0,-2.5) behind the Torso). Own crates
    (Owner = lp.Name) cannot be picked up. CanPickupInSeat=false; DisablePickups={"All"}:
    one crate at a time.
  - Depot: tycoon.PurchasedObjects.DepotStation1.CashCollectibleDepot.Persistent.
    CratePromptPart has ProximityPrompt "DepositPrompt" (ActionText "Exchange Item For
    Cash", ObjectText "Sell Item", HoldDuration 1, MaxActivationDistance 8; attrs
    DepositHandlerId=Collector, CollectibleTypes "OilBarrel, PartCrate, MunitionBackpack").
    Holding it with a crate in hand collects the crate: the weld disappears, the crate is
    re-anchored at the depot (BarrelSlot) and later goes back to the owner's base (Owner
    attr, Disabled=false, anchored, WasStolen cleared). GetParts stayed 0 (not used: the
    RemoteFunction can be slow while carrying). The crate arrow "Resource Collection"
    points to the base's CashCollectibleDepot; Steal PartCrate counts for operation quests
    (e.g. Requirement = 5, Type = "Steal", ItemType = "PartCrate").
- PC.tick (own loop every 0.2 s): no crate in hand -> PC.targets(hrp.Position): crates of
  other owners (Owner ~= lp.Name), anchored, not Disabled/WasStolen/Claimed, filter
  State.stealOwner ("" = any) and State.stealKind ("Any" = all), nearest first; teleport to
  PromptPart.Position + (0,3,0), wait 0.6 s, PC.hold(prompt) (InputHoldBegin, wait
  HoldDuration + 0.9 s, InputHoldEnd; fallback `fireproximityprompt`), wait 0.4 s; success
  when PC.handCrate() == crate or (MainPart.Anchored == false and crate within 8 studs).
  Failed crate: retry after 6 s. With a crate in hand -> depot CratePromptPart: teleport to
  its Position + (0,3,0), wait 0.6 s, hold the depot prompt, then poll up to 2.5 s until
  PC.handCrate() == nil and the crate is gone, anchored or WasStolen cleared; status "Stole
  and collected <Name> (N total)." Prints: "[TycoonAuto] stole part crate <Name>",
  "[TycoonAuto] collected stolen crate <Name>".
- Checked live 2027-01-01 (client 20444): with Player Base = oskar123170 and Crate Type = Air:
  "Stealing Air_5039735262..." -> "Stole Air_5039735262. Going to the depot..." ->
  "Collecting Air_5039735262 at the depot..." -> collected (print "[TycoonAuto] collected
  stolen crate Air_5039735262"), then "No Part Crates to steal for the chosen base or type.
  Waiting for new ones..." (that owner's Land/Naval crates were skipped; unanchored crates
  after = 0). With the default Any/Any the loop stole and collected Naval_9921813124,
  Naval_2376690485 and Land_2376690485 in a row (3 total). Off: status "Off", action
  "Idle", saved.autoStealCrates false; dropdowns set back to Any / Any (saved stealOwner "",
  stealKind "Any"). No console errors from the script. The tab and its dropdowns were not
  viewed on screen. NOT tested live: the "Depot Station is not in your base" message (the
  base has DepotStation1).

## Auto Tank Help: Tank Speed (2027-01-01)

- New slider "Tank Speed" in the Auto Tank Help tab (after the Tank dropdown, before Tank
  status): 5 to 100 studs/s, saved `TycoonAutoSaved.tankSpeed` (default 20),
  `TycoonAutoUI.setTankSpeed`, State.tankSpeed. `VEH.tick` uses it as the speed cap for
  kind "tank" (`cap = (kind == "tank" and State.tankSpeed) or State.vehicleSpeed`); ground
  vehicles still use Vehicle Speed and boats still use State.vehicleSpeed.
- Checked live 2027-01-01 (client 20444, base Charlie, M4 Sherman): setTankSpeed(35 / 1000 /
  1) -> 35 / 100 / 5 (state and saved); Tank Speed 25: "Spawning M4 Sherman..." -> "Sitting
  in M4 Sherman..." -> "Driving M4 Sherman" at t=4.1 -> "M4 Sherman stopped outside the base
  shield" at t=20.1; max horizontal speed while driving 26.4 studs/s (cap 25). Off -> status
  "Off", action "Idle", saved.autoTank false; Tank Speed set back to 20. No console errors.
  The slider was not viewed on screen.

## Auto Plane Help: Turn Off C-RAM with Auto Help (new toggle, 2027-01-01)

- New toggle "Turn Off C-RAM with Auto Help" in the Auto Plane Help tab (after the shield
  toggle, before the Plane dropdown), plus row "C-RAM status": saved
  `TycoonAutoSaved.cramOff` (default OFF), `TycoonAutoUI.setCramOff`, State.cramOff /
  State.cramStatus. While Auto Spawn Planes is on (and this toggle is on) the base C-RAM is
  turned off; it is not turned back on.
- C-RAM facts (live 2027-01-01, client 20444, base Charlie):
  - Model: tycoon.PurchasedObjects.CRAM.CRAM (attrs DefenseType=CRAM, ArtilleryID,
    ShootStraight, Cooling, Overheat, BulletCount, DepressionLimit). Children: Broken
    (BoolValue), Health (NumberValue, 800 when healthy, -1 when broken), RepairCost
    (NumberValue 50000), and prompts: PromptPart.CRAM and PromptPartBottom.CRAM
    ("Repair $ 50,000", object "C-RAM", hold 1.5), DisablePart.Disable (object "C-RAM",
    hold 0.5, maxdist 8), Gunner Seat.CRAMSeat ("Use", hold 0.5).
  - Broken C-RAM: Broken=true, Health=-1, Repair prompts enabled, Disable prompt enabled=false.
    Holding the Repair prompt (1.5 s) fixed it: cash -50,000, Broken=false, Health=800, Repair
    prompts disabled, Disable prompt enabled=true, ActionText "Disable".
  - Holding DisablePart.Disable (0.5 s) turns the C-RAM off: ActionText changes from
    "Disable" to "Enable" and the prompt stays enabled; Gunner Seat prompt enabled. So the
    toggle state is read from the prompt ActionText ("Disable" = on, "Enable" = off).
- PLANE.cramOf(ty) returns the CRAM model + Disable prompt; PLANE.cramTick runs in the loop
  with shieldTick every 0.3 s: cramOff off -> "Off (the C-RAM is not changed)"; autoPlane off
  -> "C-RAM is on."/"C-RAM is off." + " Waiting for Auto Spawn Planes."; broken -> "C-RAM is
  broken. Repair it first."; already off (ActionText "Enable") -> "C-RAM is off."; else
  teleport to DisablePart.Position + (0,3,0), wait 0.6 s, InputHoldBegin, wait HoldDuration
  + 0.7 s, InputHoldEnd, put the character back, then "C-RAM turned off." and print
  "[TycoonAuto] C-RAM turned off". PLANE.cramRetryAt / PLANE.cramBusy hold the retry time
  and busy flag (top-level local limit: the chunk was at the 200 register limit, so the new
  helpers are PLANE fields).
- Checked live 2027-01-01 (client 20444): the new script loaded via execute-file with no
  errors: State.cramOff false, State.cramStatus "Off (the C-RAM is not changed)",
  TycoonAutoUI.setCramOff is a function. The CRAM was repaired for $50,000 and left OFF with
  the manual prompt test (Disable -> Enable). The toggle itself (cramOff on + Auto Spawn
  Planes on) was NOT seen turning the C-RAM off live: the client VM got wedged (responsive
  false, "Luau VM is probably wedged") after a teleport to the C-RAM prompt, and the
  character was moved back to the base spawn between tries. Trying to press the "Enable"
  prompt again did not turn the C-RAM back on (ActionText stayed "Enable" with InputHoldBegin/
  InputHoldEnd for 1.5 s, also with fireproximityprompt), so the on direction of the prompt is
  unconfirmed; the off direction (ActionText "Disable" -> press -> "Enable") is confirmed.
  The toggle and its status row were not viewed on screen.

## Auto Steal Part Crates: collect at the own factory for parts (2027-01-01, replaces the Depot Station sale)

- Change: a stolen Part Crate is no longer sold at the Depot Station. It is now taken to the
  own factory of its kind and dropped there, which converts it into parts of that kind.
- Live facts (2027-01-01, client 20444, base Charlie):
  - Own factory models: ty.PurchasedObjects children with attribute PartCrateSpawner = Air /
    Land / Naval (Factory Air Vehicles, Factory Land Vehicles, Factory Naval Vehicles; also
    attribute PartResource). Each has SpawnPoint (e.g. Air at 1224.2,153.8,-2608.4, Land at
    1217.8,153.8,-2576.1), Display1 (SurfaceGui "AIR PARTS", ProgressBar.Label "7 / 15" =
    parts / max), CratePath attachments 1-4, conveyors.
  - Parts: ReplicatedStorage.Packages.Knit.Services.PartsService.RF.GetParts /
    GetMaxParts :InvokeServer("Air"|"Land"|"Naval") = parts / max (both 0.3 s when not
    carrying). PartsService.GetParts() with no key = 0. The factory display label matches
    GetParts (read without a remote: Label.Text "14 / 15").
  - Dropping a stolen crate in the own factory: hold the crate and call
    ReplicatedStorage.Packages.Knit.Services.CollectibleService.RF.RequestCollectibleDrop
    :InvokeServer() at SpawnPoint.Position + (0,5,0) (returns true). The crate model is
    removed (Parent = nil) within 1 s and the parts count of that kind goes up by +5
    (Config Properties.MaxPartsPerCrate = 5; checked Air 1 -> 6 and Land at full).
  - A crate dropped when the factory is full (15/15) is eaten for no parts (Land stayed
    15/15, crate removed). So the script waits for room for a full 5-part crate before it
    drops.
  - The crate in hand is dropped by the game on death (Pickup.DropOnDeath = true) and goes
    back to the owner's base (Owner attr unchanged, WasStolen cleared).
- Script (PC table, no new top-level locals): PC.depot is gone. New PC.factory(kind) = own
  factory SpawnPoint (nil + message when the factory is missing); PC.parts(kind) = parts,
  max from the Display1 ProgressBar Label; PC.room(kind) = max - parts and " (cur/max)";
  PC.drop() = RequestCollectibleDrop InvokeServer, true when accepted.
  PC.tick with a crate in hand: kind = PC.kindOf(crate); no own factory -> message;
  room < 5 -> status "<Kind> parts are full (cur/max). Spawn vehicles to make room.
  Waiting..." (the crate stays in hand); else teleport to the factory SpawnPoint +
  (0,5,0), wait 0.5 s, PC.drop(), wait up to 2.5 s for the crate model to go away ->
  status "Stole <Name>: +5 <Kind> parts (cur/max) (N total)." and print
  "[TycoonAuto] collected stolen crate <Name> at the <Kind> factory (+5 parts)".
  PC.tick without a crate: targets whose kind has room >= 5 are picked first; when no
  target has room -> status "<Kind> parts are full (cur/max). Spawn vehicles to make room.
  Waiting..." and action "Steal: waiting for factory room". After a pickup the status is
  "Stole <Name>. Going to the <Kind> factory..." and action "Steal: going to the factory".
  Toggle description and header comment now say the crates go to the own factory.
- Checked live 2027-01-01 (client 20444, base Charlie; Air parts 0/15 at the start, the
  user's Auto Spawn Planes on): with the toggle on, Player Base Any and Crate Type Air the
  script stole and collected Air_3303090935, Air_9921813124, Air_2386247011,
  Air_9946013452, Air_10967699065, Air_6199385459, Air_5641310915 and others at the Air
  factory (console prints "[TycoonAuto] collected stolen crate <Name> at the Air factory
  (+5 parts)"). The Air count went up and down because Auto Spawn Planes spawned P-51
  Mustangs (each costs Air parts; one print "plane P-51 Mustang not spawned: not enough
  parts"). One "Air_3303090935: pickup failed. Retry in 6 s." appeared and the next try
  collected it. After the test the script values were put back: autoStealCrates false,
  stealOwner "Lixi1712", stealKind "Air", autoPlane stayed true; status "Off".
  NOT tested live: the room < 5 wait message and the "no <Kind> vehicle factory" message.
  The tab and its texts were not viewed on screen.
