-- Player 2's single-player Blueprint functions that must not run: PDCoopCore skips them before their body runs.
-- Each entry: the UFunction path and the mode ("local": only on objects player 2's game made itself, i.e.
-- ROLE_Authority there; replicated copies from the host still run it; "proxy": only on the host's replicated
-- actors (role SimulatedProxy on player 2); "all": never).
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
}

local M = {}
local applied = {}   -- path -> true once PDC.block accepted it (classes load with their map)

function M.apply(worldName)
    for _, e in ipairs(LIST) do
        if not applied[e.path] then
            local ok, err = PDC.block(e.path, e.mode)
            if ok then
                applied[e.path] = true
                log("BLOCK %s (%s): %s", e.path, e.mode, e.why)
            end
        end
    end
end

return M
