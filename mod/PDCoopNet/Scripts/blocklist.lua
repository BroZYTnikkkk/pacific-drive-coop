-- Single-player Blueprint functions that must not run: PDCoopCore skips them before their body runs.
-- Each entry: the UFunction path, the side it is blocked on ("client" = player 2, the default; "host") and the mode
-- ("local": only on objects that machine made itself, i.e. ROLE_Authority there; replicated copies from the host
-- still run it; "proxy": only on the host's replicated actors (role SimulatedProxy on player 2); "remote": only on
-- actors another player controls (player 2's character on the host); "all": never).
-- Filled from traces (PDC.traceSpawns / traceCalls), each entry with the experiment that found it.
local Util = require("util")
local log = Util.log

local LIST = {
    -- exp300: the level-placed car spawn point spawns player 2's own car (a second car under the host's replicated one)
    { path = "/Game/Characters/PlayerCar/BP_CarSpawnpoint.BP_CarSpawnpoint_C:ReceiveBeginPlay", mode = "all",
      why = "player 2's own car" },
    -- exp303: the host's character arriving on player 2 runs the single-player setup of "the player" in its BeginPlay
    -- and takes over player 2's BP_MainCharacterManager.CharacterActor (last one wins); player 2's controller then
    -- sent its input (Command Move / Look) to the host's character. A replicated character needs none of it.
    { path = "/Game/Characters/Player/PDP_MainCharacter.PDP_MainCharacter_C:ReceiveBeginPlay", mode = "proxy",
      why = "other players' characters do not set themselves up as the player" },
    -- exp343/345: level-placed site spawners build their prefab (fences, street lights, benches, spawn points, trees)
    -- on player 2 too, on top of the host's copy that worldrep replicates (every such class doubled). These level
    -- actors have role 0 on player 2, so "all".
    { path = "/Game/Gameplay/Sites/BP_Spawner_Site_Base.BP_Spawner_Site_Base_C:Spawn Prefab", mode = "all",
      why = "sites come from the host (worldrep)" },
    -- exp349/350: road intersection spawners do the same (frames, road splines, street lights doubled)
    { path = "BP_Intersection_Base_Spawner_C:Spawn Prefab", mode = "all",
      why = "intersections come from the host (worldrep)" },
    -- exp412-414: every character's landing runs the manager's ApplyFallDamage on each machine, and it hurts "the
    -- player" of that machine: player 2's fall on the host took the host's health (100 -> 7.7), the host's fall
    -- player 2's. Blocked when the calling character is not this machine's (the manager is no actor: the character
    -- up the call stack decides). Blocking OnLanded was not enough (exp414: the event graph still called it).
    { path = "/Game/Systems/Managers/BP_MainCharacterManager.BP_MainCharacterManager_C:ApplyFallDamage", mode = "proxy",
      why = "the host's fall is the host's damage" },
    { path = "/Game/Systems/Managers/BP_MainCharacterManager.BP_MainCharacterManager_C:ApplyFallDamage", side = "host",
      mode = "remote", why = "player 2's fall is player 2's damage" },
    -- exp449/450: after a travel the host arrives at the wheel; the character the host spawns for player 2 then
    -- seats itself at the wheel too on possession (CommandEnterCar from its own event graph, 70 ms after Possess),
    -- the attachment replicates and player 2 sat inside the host. Player 2 rides as passenger through seats.lua.
    { path = "/Game/Characters/Player/PDP_MainCharacter.PDP_MainCharacter_C:CommandEnterCar", side = "host",
      mode = "remote", why = "player 2's character never takes the driver's seat on the host" },
    -- exp460: in the new-game intro player 2's own level script seats player 2's character at the wheel (on arrival
    -- and again when the opening ends: the character then sat inside the host's on player 2's screen). Player 2
    -- gets in and out only through seats.lua (the host seats it as passenger).
    { path = "/Game/Characters/Player/PDP_MainCharacter.PDP_MainCharacter_C:CommandEnterCar", mode = "all",
      why = "player 2's game never seats a character itself" },
}

local M = {}
local applied = {}   -- path -> true once PDC.block accepted it (classes load with their map)

function M.apply(role)
    for _, e in ipairs(LIST) do
        if (e.side or "client") == role and not applied[e.path] then
            local ok, err = PDC.block(e.path, e.mode)
            if ok then
                applied[e.path] = true
                log("BLOCK %s (%s): %s", e.path, e.mode, e.why)
            end
        end
    end
end

return M
