# PDCoop v2: plan (2026-12-14)

Why a rewrite: the friend playtest of v0.9.0-test (2026-11-13) was unplayable although the automated suite was
green. Root cause: a hybrid. Player 2 was an Unreal network client whose single-player Blueprint logic still ran
(own car, own seating, own pause, own damage), and the mod undid the effects afterwards (dedupe, undo seats,
remove twins, placement fixes): every fix made the next bug. The tests ran two copies on one PC with bots, no
latency, and checked log lines, not what a player sees.

exp297 (see `WORLD_SYNC.md`) ruled out "two standalone games on a shared seed": the same save gives a different
zone on every load. The world has to come from the host.

## Principles
1. **One game, the host's.** Player 2 is a thin Unreal client. Single-player logic that would fight the host is
   switched off at the source on player 2 (C++ pre-hook, `PreventOriginalFunctionCall`), never undone after.
2. **Engine replication first** for what the engine can replicate (pawns, the car, generated world actors). Our own
   messages only for what it cannot (game events, item data, UI state).
3. **Events, not polling** (owner's rule): when the host opens a door, player 2's door starts opening the same way
   at the same moment; state is only the check afterwards. Messages are small events; only the join snapshot is big.
4. **Local prediction** for player 2's own actions where waiting for the host feels slow (owner's rule); the host
   stays the truth for shared state.
5. **Every step ends with a test under bad network** (chaos relay: 100-150 ms, jitter, 2-3 % loss) and a visual
   check (screenshots both sides), plus one short human check per milestone. A green log is not a pass.
6. **One source of truth:** code lives in this repository (branch `v2`), nothing edited outside git.

## Who does what
| Part | Language | What |
|---|---|---|
| `cpp/PDCoopCore` | C++ (UE4SS v4.0.0 C++ mod) | session (host, join, re-host after map change); transport: the game's UE connection over Steam P2P (relay, invite) or direct UDP, plus our own message lanes (reliable / unreliable / latest-only, priorities); message API for Lua; player 2 blocklist (pre-hooks that cancel single-player functions); crash guards in native code (item `Instance` on replicated proxies); object index by class (NotifyOnNewObject) instead of full scans; diagnostics (state digest, flight recorder) |
| `mod/PDCoopNet/Scripts` (new) | Lua | game features on top of the C++ API: car seats and doors, zone doors and props, items, trunk, health / down / revive, pause, cutscenes; hot reload while the game runs |
| `pak/` | UE 4.27 assets | only assets we need (body material, step sounds); the message channel moves to C++ |

UE4SS: we build and ship our own UE4SS v4.0.0 (`C:\PDCoop\ue4ss-src`, needs the Epic-linked GitHub account); C++
mods must match its ABI.

## Steps (each one: mod works, tests green under chaos, screenshots looked at)
0. **Foundation.** Done (2026-12-14). Build environment, UE4SS v4 built, `PDCoopCore` loads in the game and gives
   Lua mods named `PDCoop*` the global table `PDC` (see `cpp/PDCoopCore/LuaApi.cpp`): `host`, `connect`, `close`,
   `send(peer, lane, data [, key])`, `poll`, `stats`, `now`, `log`. Transport: ENet 1.3.18 (vendored in
   `cpp/third_party/enet`, one local patch: capped retransmit backoff) on its own thread, lanes `r` reliable ordered,
   `u` unreliable, `l` latest-only per key (older values dropped). Tests:
   - `cpp/tools/netbench.cpp` + `netbench_chaos.py`: the transport without the game through the coop-anything chaos
     relay. 10 000 reliable + 1 000 latest + 1 000 unreliable each way: PASS on lan, good_wifi, bad_wifi,
     transatlantic, mobile_tether and hell (hell 9 of 9 after the backoff patch; before it ENet dropped the link
     under long loss bursts).
   - `tests/step0/run_ingame.ps1`: the same protocol from Lua inside the game (`PDCoopTransportTest`) against
     netbench. PASS with the game as client and as host on bad_wifi, and as client on hell.
   Not done here: screenshots in the runner (nothing visual yet; comes with step 1), Steam transport (step 6).
1. **Session and bodies.** Done (2026-12-14). Host opens the map, player 2 joins (direct IP), player 2's own car / world generation /
   seating / game-mode-only calls are blocked at the source; both walk and see each other's animated body.
   Exit: scripted walk, positions within tolerance both ways, screenshots, under chaos.
   - Session (`mod/PDCoopNet/Scripts/session.lua`): host `open <map>?listen` from the main menu, player 2
     `open <ip:port>`; the host spawns and possesses a `PDP_MainCharacter_C` for each remote controller; our channel
     (`PDC`) connects next to the game's own connection.
   - Blocking at the source (`cpp/PDCoopCore/Guard.cpp`, list in `blocklist.lua`): a pre-hook on every Blueprint
     function call (ProcessLocalScriptFunction), matched by function name and owning class, so a block can be set
     before the class loads. Modes `all`, `local` (own actor, role Authority), `proxy` (someone else's replicated
     actor; for objects outside an actor, such as the game's managers, the first actor up the call stack decides).
     Two blocks so far: the level's `BP_CarSpawnpoint` BeginPlay (it spawned player 2 its own car) and
     `PDP_MainCharacter` BeginPlay on proxies (the host's character set itself up as "the player" on player 2 and
     took over `BP_MainCharacterManager.CharacterActor`, so player 2's input went to the host's character).
     Diagnostics: `PDC.traceCalls("Class:Func")` and `PDC.traceSpawns(class)` log who calls / spawns with the
     Blueprint call stack. World generation and seating come with steps 3 and 2.
   - Bodies (`bodies.lua`): the mannequin's invisible material is replaced (host orange, player 2 blue). Walking
     animation needs no code: the game's ALS animation blueprint animates the other player's character itself
     (screenshots show the stride).
   - Test `tests/step1/run_pair.ps1 -Test walk [-Profile <chaos>]` (`walktest.lua`): player 2 walks, then the
     host; each side checks the other's body moved and ends within 50 uu of where that player says it is (positions
     sent over `PDC`), screenshots of the other's body. PASS without chaos, on bad_wifi 3 of 3 and transatlantic.
2. **The car.** Done (2026-12-14): PASS on bad_wifi (exp336) and transatlantic (exp337), 3 min drive + 10 cycles
   each; step 1's walk test still PASS on bad_wifi (exp334), netbench PASS on every profile (hell 10 of 10, exp341). Host drives, player 2 rides, gets in and out through the passenger door, smooth car on player 2's
   side under lag. Exit: 3 min drive loop, 10 in/out cycles, no sinking, flying or stuck players.
   - Car on player 2 (`carfollow.lua`): left to its own physics the replicated copy flew around (exp314: 10 000 uu/s
     while the host's car stood). Now it is kinematic, its vehicle simulation off and the engine's replicated
     movement ignored (`SetReplicateMovement(false)` on player 2's side); the host sends the car's state every frame
     on the latest-only lane and player 2 draws it ~100-200 ms in the past between two states (Hermite with the
     velocities), the delay following the arrival jitter; a jump of the target (wrong extrapolation during a loss
     burst) fades over 150 ms instead of showing.
   - Seats (`seats.lua`): the host decides. Player 2 asks ("seat" / "unseat"); the host attaches player 2's character
     at the passenger point (the driver's `TempSocket_Seat` + 91.6 uu right), movement and collision off, the
     server's move checks for it off; getting out puts it on its feet at a free spot outside the passenger door;
     player 2 does the same to its own character. E on player 2: a press that used nothing gets out while riding
     and sits down while looking at the passenger seat; E on the passenger door while looking at the seat sits down.
     Open: the owner's "the door must be open" rule waits for door sync (step 3).
   - Fixes found on the way: the main loop must stay on the game thread (LoopAsync + ExecuteInGameThread corrupted
     the Lua state: exp313 host crash in FindAllOf); the channel is polled every frame (the latest-only lane keeps
     one value per key between polls); ENet's unreliable throttle is off.
   - Player 2's `BP_MainCharacterManager.CharacterActor` could still end up on the host's copy: native code hands
     the manager every character that comes in (then calls `OnCharacterAvailable`), so blocking the copy's
     `ReceiveBeginPlay` (step 1) only covers one path; under transatlantic the copy came last (exp330: getting out
     moved the host's copy, a simulated proxy, which then hung in "falling"). `session.lua` now gives the manager
     player 2's own pawn back when that happens and calls `OnCharacterAvailable` again; `seats.lua` takes "my
     character" from the local controller's pawn.
   - Player 2's car copy is searched every 100 ms until found (it flies on its own physics until made kinematic:
     exp335, 0.7 s of flight when the 1 s lookup found it late).
   - Test `tests/step1/run_pair.ps1 -Test car -CarDrive 180 -Profile <chaos> -Map /Game/Maps/Wilderness/Forest/Wilderness_Forest_01`
     (`cartest.lua`): the host drives 4 s forward / 4 s back (the car controller's `ThrottleInput` directly, its
     keyboard axis blocked meanwhile), player 2 rides; then 10 get out / sit down cycles through E. PASS: no jump
     of player 2's car (velocity change over 1000 uu/s in a frame), end position within 50 uu, passenger on the seat,
     10/10 cycles on both sides. The host checks each seat / unseat 1 s after it carried it out (the two sides'
     test clocks run apart by up to a second under bad_wifi: exp333).
   - netbench (step 0) kept only the connect event of the first poll and dropped the messages that came with it:
     under hell the host saw the connect together with the client's first 32 reliable messages, a false
     "out of order" in about 1 run of 5 (exp338-340). Fixed in `netbench.cpp`; the transport was right.
   - Not yet: the car's look and parts on player 2 (colour, equipment) differ from the host's: items, step 3 / 5.
3. **The zone.** Host's generated content replicated (proven by worldrep), doors and props as events, items picked
   up and dropped once. Exit: world coverage, door and pickup tests under chaos.
   Done (2026-12-14): world, doors and items, each with its own test, green under chaos. Doors re-checked after items (bad_wifi exp411).
   - World (`worldrep.lua`, C++ `World`): the core notes every runtime actor as it begins play (no scans); the host
     replicates them after 1.5 s with v1's rules (not items, pawns, child actors, anything on the car), net update 2/s,
     cull 1.5 km. Player 2's own site and intersection spawners are blocked ("Spawn Prefab", mode all: level actors
     have role 0 there), so their content comes only from the host. Content attached under a prefab's runtime
     "folder" component (CreationMethod 3, the engine cannot name it to the client) is re-attached on the host to
     the nearest ancestor the client knows, keeping its world place (abandoned cars, barrels, decals were 150-300 uu
     off before). Radiation cascades (`BP_VolCascade_*`) stay local: their Construct spawns volumes; hazards are
     step 4.
   - World test `tests/step3/world_diff.ps1`: snapshots of both worlds compared cell by cell (50 uu), plus a
     screenshot from each side of the same abandoned car. Rural_Forest_Bridge_Elf_01 (exp354): host 3367 actors,
     player 2 3199; left over on player 2: empty folder actors, radiation volumes, a few lockboxes / gas pump handles
     its resource spawners made (items, below), random graffiti decals. Missing on player 2: beyond 1.5 km by design.
   - Doors (`doors.lua`): every E on a door runs on the host; the host repeats it on player 2 ("door i"), player 2's
     own E runs locally at once and goes to the host ("door use"). The door opens away from whoever pressed E: the
     machine running another player's E sets the character manager's character to that player's for the call.
     After every E, once the door stands still, the host sends its state (open state, door mesh transform, lock,
     widest opening each way: rolled per door per game, 75 vs 90 in exp365); player 2 keeps each door in the host's
     last state while it stands still and no E of its own waits for the host's answer; an unlock on the host runs
     the game's own unlock on player 2 (hides the lock). Sliding doors (observation towers) open once.
   - Door test `run_pair.ps1 -Test door` (`doortest.lua`): both players go to a hinged door, each on one side; the
     host compares all door states with player 2's, then 10 E's alternating host / player 2; each must change the
     host's door and leave player 2's in the host's state. Each player moves its own character there (the host
     moving player 2's fought its moves under lag); `-God` keeps health full (a zone hazard near the test spot killed
     the host in exp369/372). PASS: lan exp368, transatlantic exp370, bad_wifi exp376-378 (3/3). Player 2 asks
     for all door states whenever a door it has not seen comes in (exp373: one door's state never came).
   - Items (`items.lua`, `itemstate.lua` from v1): the engine replicates item actors by itself, but player 2's copy
     is hollow (no item instance; touching it from Lua crashed player 2, exp379). The host takes every item actor off
     engine replication (fixtures too: a resource spawner's lockbox, player 2's own spawner makes its copy) and sends
     its world items itself, 4x/s, as a diff (add with archetype, transform and fuel / battery / durability / health;
     move over 20 uu; delete). Player 2 spawns local mirrors. A mirror leaving player 2's world right after its own
     "Pickup Actor" call (hooked; the item parameter does not come through, the call's time does) or next to it is a
     pickup: "take" to the host, which removes its item or, if it is gone already (the host picked it first), denies,
     and player 2 removes its copy from its inventory again: each item is picked up once. Player 2's mirrors are
     checked before each host update too, so a host delete cannot hide a pickup made just before it (exp394). A new
     item of player 2's own next to it is a drop: spawned on the host, comes back as a mirror; its other own world
     items are removed (single-player loot). The game's own event items (`BP_GameplayEventItem_World_C`) stay
     engine-replicated.
   - Item test `run_pair.ps1 -Test item` (`itemtest.lua`): the host drops 6 resources 6 m ahead; player 2 must
     mirror each (by the host's id) with no hollow copies; player 2 picks one, the host picks one, both race for one
     (host denies), player 2 drops one; both worlds checked after each. PASS: lan exp407, bad_wifi exp395/408/409,
     transatlantic exp399/410.
   - Tests run at low graphics (`run_pair.ps1` sets it before each start): two games at Epic ran the owner's PC out
     of memory (exp397-403 hung).
   - Found: a character's death ends the run for both (host back to the garage, player 2 to the menu): exp363/369,
     the host moving player 2's character under lag. Step 4 must own deaths.
4. **Health.** Damage per player (never "one HP for two"), down / revive / team death, mines and hazards.
   Done (2026-12-14): falls, down / revive / team death and mines, each with a test, green under chaos. Other
   hazards (electrical, acid, leeches) go through the same forwarding but have no test of their own yet.
   - Where health lives: `BP_ResourceManager.PlayerHealth`, one per game process, so each machine has its own
     player's. Every hit goes through `AC_PlayerHealthReceiverHelper` -> `CheckForLifesaver`, whose out parameter
     `UpdatedDMG` a Lua hook can change (the hook runs after the function body).
   - Falls (`blocklist.lua`): each machine's game runs `BP_MainCharacterManager.ApplyFallDamage` for every
     character and sends the damage to its own player, so player 2's fall took the host's health (exp412: 100 -> 7.7).
     Blocked at the source for the other player's character: on player 2 mode `proxy`, on the host the new mode
     `remote` (the character's controller belongs to a net connection; on a listen server both characters have
     role 3 / remote role 2, so roles cannot tell them apart, exp414). Entries now have a `side`.
   - Health (`health.lua`, v1's downed rules): a hit that would kill leaves 1 HP and the player goes down (no
     moving, no damage, 60 s); the partner holds E within 2 m for 5 s to revive (60 % with a first aid item, which is
     used up, else 20 %); both down, 60 s down, or the host down alone -> team death: the game's own death on the
     host; player 2 never dies in its own game (it would leave the session), it gets 20 %, loses items by the rule
     the game used for the host's pockets (`RemoveRandomItems` arguments sent over), and its lost items go into the
     host's tombstone. Damage reaching the other player's character on a machine is dropped there.
   - Hazards are the host's: landmines are engine-replicated (taken out of `items.lua`'s unreplication: a level
     mine vanished from player 2's world, exp424), but a client copy does not detonate (its `StartExplode` stops
     before `OnExplode`, exp425). The host's mine hits player 2's character on the host
     (`MSG_Damage_Physical_Explosive`, -20 next to it); the host drops that hit and sends it ("hp hit"), player 2's
     game applies it with the same down rule; "hp boom" plays `DetonationFX` on player 2's copy. A hit both machines
     computed for player 2 counts once (same size within 1.5 s). The type of each hit is the message's class
     (`MSG_Damage_*`, read in the receiver's `MessageBind_*` hook, which runs after `CheckForLifesaver`).
   - Kinds player 2's own game computes for its character are not forwarded: `Physical_Impact` (local physics and
     the car copy: player 2 spawning next to the car took -60 on the host and -19.8 on its own machine,
     exp437/440), `FallDamage` (blocked on the host anyway), `Radiation` (the volumes are local), `Water`.
   - Test `run_pair.ps1 -Test health` (`healthtest.lua`): real falls (the host lifts a character): separate health
     both ways, player 2 down, no damage while down, the host revives player 2, the host down and revived by player 2,
     both down -> team death (the host's game dies, player 2 does not, 20 %). PASS: lan exp417/421,
     bad_wifi exp422/423, transatlantic exp420. Health regenerates by itself: checks say "not lower".
   - Test `run_pair.ps1 -Test mine` (`minetest.lua`): the game's debug landmine (`BP_HazardManager`
     `DbgActEvt_SPAWN_LANDMINE`) brought next to one character and set off by the host; only that player loses
     health, player 2 sees both explosions. PASS: lan exp436/441, bad_wifi exp437/438/442/445, transatlantic
     exp443/444; the health test again after it (bad_wifi exp446).
   - Not checked by a person: holding E to revive (read with `IsInputKeyDown`), the explosion on player 2's screen.
5. **The rest of a run.** Trunk and inventory, pause, intro and cutscenes, garage <-> zone travel and re-host,
   player 2's progress saved on the host.
   Status 2026-12-15: every test below PASS on lan and bad_wifi. Open: the checks by a person at the end of this
   list, and the story's special scenes that need a real story save (see "Story dialogue").
   - Travel (C++ `Travel.cpp`, `session.lua`): the game changes maps natively (`UEngine::LoadMap` without "listen":
     route, team death, v1 notes), so the host's world came up standalone and player 2 was left in the menu. Now a
     LoadMap pre-hook on the host adds "listen" to every local map load except the main menu and loads it with
     that URL itself (UE4SS callbacks get the URL by value, so the hook calls `UEngine::LoadMapInternal` again with
     the changed URL, skips its own nested call and the original): one load, no v1 "servertravel ?listen" second
     load. Player 2's UE connection drops with the old map (its game goes to the menu); our channel stays up. The
     host says "sess travel" in a Lua LoadMap pre-hook (which also removes remote characters first: v1 exp14 crash)
     and "sess at <world> <listening>" every 2 s; player 2 connects as soon as the host listens again.
   - Spawn grace (`health.lua`): no damage for 5 s after a character appears. Player 2 spawning next to the car copy
     took a physics impact of -17..-20 on its own machine (step 4 saw it); after a team death (20 %) that put it
     down on arrival (exp448).
   - Test `run_pair.ps1 -Test travel -CarDrive 300` (`traveltest.lua`): leg 1 the game's own travel (team death in
     the zone -> RB_Garage), leg 2 `open <zone>` without listen (engine travel like the route's); after each the
     host listens, player 2 is in the same map with its own character where the host sees it, screenshots.
     exp448 (lan): leg 1 player 2 in the garage 30 s after the death started (1 uu off), leg 2 back in the zone.
     exp449 PASS by the log, but the screenshots showed player 2's camera inside the host's body: after a travel
     the host arrives at the wheel, and the character the host spawns for player 2 seats itself at the wheel too
     (`PDP_MainCharacter.CommandEnterCar` from its own event graph 70 ms after Possess, traced in exp450); the
     attachment replicated. Blocked on the host for characters another player controls (mode `remote`); a player 2
     who arrives while the host is at the wheel is seated as passenger by the host 3 s later (v1's join rule). At the
     wheel the host's pawn stays its character, attached to the car (not the car). The test now also checks the two
     characters are apart and player 2 rides along when the host is at the wheel. exp451 (lan) PASS, both apart.
     bad_wifi exp452 PASS (legs 29 s and 31 s, player 2 seated as passenger both times, screenshots looked at).
   - Spawn spot (`session.lua`): the host spawned player 2's character 250 uu to its right; at the zone start that
     was the car, and the spawn pushed player 2 onto the roof (exp455 screenshots). Now the side of the host
     farthest from the car (right, left, behind, ahead).
   - Pause (`pause.lua`, port of v1): either player's pause menu pauses the world on both machines; the world runs
     again only when both menus are closed. The host owns the pause (the game's `BP_UIManager.PauseGame` with its
     own reason for player 2's menu); player 2's game shows its menu, gets the paused state through
     `WorldSettings.PauserPlayerState`, and a note "Co-op: your partner paused the game." (also on the host while
     only player 2's menu holds the world). Remote controllers get a `PlayerInput` (v1's crash 0x178 on resume).
     Test `-Test pause` (`pausetest.lua`, v1's 13 steps + 5 fast rounds, the controller's own Esc event and the
     menu's own Resume button; player 2's world time stands still while paused; screenshots with the UI:
     `shot showui`, HighResShot leaves menus out): lan exp453 PASS (23/23), bad_wifi exp455/457/462 PASS. The note is
     on screen on both (player 2 exp462; the host has two warning lists and showed it only once both got it, exp468).
   - Trunk (`trunk.lua`): one shared trunk, the host's is the truth. The host sends its slots (`trunk s`) when its
     container changes (the containers' own item added / removed functions hooked: events); player 2's own changes
     go to the host as count differences (`trunk d`), the host applies them, and if an item player 2 took was gone
     already (the host took it first) answers `trunk deny` and player 2 drops its copy: each item exists once.
     Slots keep their place (v1 synced counts only, plus a one-player lock as a stopgap). Test `-Test trunk`
     (`trunktest.lua`: host puts, player 2 takes, player 2 puts, both take the last item at once): lan exp454 PASS,
     bad_wifi exp467 PASS (exp463 failed in the test itself: invsave.lua had given player 2 its saved pockets back;
     the test now clears them and counts from the start).
   - Player 2's inventory saved on the host (`invsave.lua`, port of v1): player 2 has a random id
     (`player_id.txt`), says hello when our channel comes up, the host answers with `save_<id>.txt` (or nothing),
     player 2's pockets and hand are replaced by it once per launch of its game, then every change (same hooks,
     at most every 2 s) is saved on the host. Test `-Test invsave` (fill, check the host's file, wipe, rejoin as a
     fresh game, check slot for slot): lan exp456 PASS, bad_wifi exp464 PASS.
   - Intro and cutscenes (`cutscene.lua`, port of v1): the intro map's level script skips the opening on Interact
     while its `CanSkip` is set, but the controller consumes E first; the controller's own Interact event is hooked
     and hands the press to the level, and the skip goes to the other player ("cut skip"). `CanSkip` is read from
     the current world's level script (the host had a second instance of that class that never changed, exp459).
     Test `-Test intro -CarDrive 300` (`introtest.lua`): the host quits to the menu (the game's `QuitToMenu`),
     starts a new story game in slot 5 of the test copy (`UserNewGame`), the travel hook re-hosts the intro map,
     player 2 follows (about 78 s from the quit), one car on player 2 (`BP_PlayerCar_Intro_C`), player 2 seated as
     passenger (seats.lua now takes any `BaseNewCar`), player 2's E skips the opening on both. Findings: the end of
     the opening (skip or not) runs the game's own exit car / `CommandEnterCar` on every machine: player 2's game
     put its character at the wheel inside the host's (exp459 screenshots), and the host's took player 2's
     character out of the car (exp460 trace). Now player 2's game never seats a character itself (block, client,
     mode `all`; seats.lua seats by attaching), and when the game seats the host's character the host seats a
     player 2 who rode along again 1 s later (hooked `CommandEnterCar`). exp461 (lan) PASS, screenshots: player 2
     in the passenger seat with its own view, the title card on both. bad_wifi exp465 PASS; the travel test again
     after these changes: exp466 PASS.
   - Car parts (`carparts.lua`): every machine has its own `Inventory_CarEquipped` (a `UNamedItemContainer`, 81
     slots by name, 44 filled on the basic car) and its car manager puts that container's parts on the car as local
     actors (manifestations, role Authority on player 2 too: not replicated; probe exp469). Both test copies start
     with the same basic car, a real run would not. The host sends its slots with state (`parts s`, latest-only lane,
     again every 5 s) when its container changes (hooked) or a state changed (checked once a second: fuel and damage
     change without a container event); player 2 makes its container the same slot by slot (another part: replaced;
     the same part: only the state written, no new part actor). Player 2's own changes go to the host (`parts p`): a
     part put in or taken out, a state that went up (repair, refuel, charge); damage is the host's. Test
     `-Test carparts` (host damages a door, takes the rear bumper off and puts a damaged one on; player 2 repairs the
     door, takes a headlight out and puts one in; all 81 slots compared after each): lan exp470 PASS, bad_wifi
     exp471 PASS, screenshots: the rear bumper gone and back on both machines. The car test again: bad_wifi exp472
     PASS (seat error 144 uu, earlier runs 115).
   - Story dialogue (`dialogue.lua`): after the opening there are no camera cutscenes (the only level sequence in
     the game is `SEQ_OpeningCredits`); the story is told by voice lines with subtitles. The story maps' level
     scripts (`Narrative_*`, `*_Mission_Sub`) queue dialogue sequences on overlap triggers and mission tasks
     (`QueueDialogueSequenceToPlay`, `DispatchEvent`), and the garage and the runs have their own (Oppy's return
     and on-run lines). Every machine has its own `BP_DialogueManager_C`; player 2 has none of the host's missions.
     The host's manager asks its Blueprint for the speaking actor of every segment (`GetActorForSpeaker`, hooked):
     the first segment sends `dlg play <sequence>`, player 2 plays it with its own manager (`PlaySequence`: voice
     and subtitles there). A sequence player 2's own game starts is stopped on the next tick, before its subtitle.
     Test `-Test dialogue` (the host plays two Oppy lines, player 2's game starts one of its own): lan exp476/477
     PASS, bad_wifi exp478 PASS; screenshots: the same subtitle on both screens. Intro again: bad_wifi exp479
     PASS. Not looked at: the story maps' scenes that move the player (the vault's `Call Teleport 1..5` in
     `Narrative_Rocky_InsideVault_Dragon_08_Mission_Sub`), the ending, and story triggers player 2 enters alone
     (the host's level script sees player 2's character in its trigger volumes too): they need a story save.
   - Not checked by a person: the trunk in the game's own menu (the tests move items with the containers'
     functions), the pause note text on screen, pressing E for real in the opening, parts changed in the garage's
     own menu and with the repair tools (the test uses the containers' functions), story lines heard by ear
     (voice on player 2's car or character, volume).
6. **Steam.** Join by Steam invite through the Steam relay (no port, no VPN). Needs a second Steam account or the
   friend for the real test; loopback mode for automated tests.
   Status 2026-12-16: two PCs play over real Steam (join by Steam id and by "Join game" from the friends list,
   walk test PASS); auto-find of a hosting friend does not work on the laptop yet.
   - The game has no Steam net driver (only IpNetDriver), so `Steam.cpp` in PDCoopCore is a UDP bridge inside the
     game (owner's choice 2026-12-15: in the game, not a separate program): it carries the UE connection (Steam
     channel 0) and our ENet channel (1) over Steam Networking Messages (Valve's relay), keep-alive on 2. The host
     opens a friends-only lobby and sets rich presence `connect`; per remote player it has two local UDP sockets
     toward its own game ports (the game sees 127.0.0.1 clients). Player 2 finds the first friend whose game is in a
     lobby of the same app (`join = auto`; or a lobby / Steam id) and its game connects to the bridge's local
     ports. It uses the game's own Steam session and `steam_api64.dll` (flat API, no SDK headers, no callbacks:
     call results and session accepts are polled; the host accepts lobby members and friends every second).
     Players show as playing Pacific Drive. The game runs without its Steam license too (SteamAPI_Init fails, the
     menu comes up: checked on a test copy), so test copies on a second account run as app 480 (Spacewar).
   - Settings: `role = auto`, `transport = steam | mock`, `join = auto`, `uePort`, `mock = slot=.. port=.. host=.. dir=..`.
   - Mock (one Steam account cannot talk to itself): ids 900000000 + slot, datagrams over localhost UDP, lobbies as
     files, strangers' messages held until accepted. `run_pair.ps1 -Transport mock` puts the chaos relay between
     the two bridges. Walk lan exp480 PASS, car bad_wifi exp481 PASS (10/10 seat cycles), travel bad_wifi exp482
     PASS (re-host and reconnect through the bridge), walk bad_wifi exp484 PASS; nothing dropped by the bridge.
   - Real Steam on this PC (exp483, host side only): the game's Steam session found, lobby created; it showed that
     lobby ids have account type 8 (chat), fixed.
   - Two PCs: `tests/step6/laptop_client.ps1` in the game copy's root on the second PC (second Steam account, a
     friend of the host's), the host PC runs `run_pair.ps1 -Transport steam -RemoteClient -SteamApp 480 -Test walk`.
     Rehearsed on one PC with the mock (exp485 PASS).
   - Invites: the game pumps `SteamAPI_RunCallbacks`, so the bridge registers Steam callback objects (333 invite
     accepted, 337 "Join game" from the friends list). Player 2 joins that lobby; a game Steam starts for an invite
     (`+connect_lobby <id>` on the command line) becomes player 2 of it whatever session.txt says. Host: F7 opens
     Steam's invite dialog (or a note when the overlay is off), a note on screen when the lobby is open; an invite
     reaching a host or a player already in a game only shows a note (restart to join). Mock invites are files.
     Tests: invite while running exp486 lan / exp488 bad_wifi PASS, launch by invite exp487 PASS, dialogue through
     the bridge with an invite exp489 PASS. The note screenshot (exp489) caught the loading screen: the note is
     shown too early (5 s after the map name changes, the map was still loading); to fix.
   - Two PCs over real Steam, 2026-12-16 (owner's laptop as player 2, account unqu2i, both as app 480; logs in
     results\exp490..497 and C:\PDCoop\laptop):
     - exp490: `join = auto` found nothing. exp494/497 show why: on the laptop `GetFriendCount(immediate)` is 0
       the whole time, while its Steam UI lists the host "in game" with a Join button (on the host PC the same
       call lists all 17 friends, unqu2i included). Unknown cause (new limited account?). The scan now logs the
       count and every friend, takes a rich presence `+connect_lobby` alone, and joins a friend in this app
       directly when it shows no lobby; none of that helps while the count is 0.
     - exp491: the laptop closed its window during loading (a click queued while it was not responding).
     - exp492: joined by the host's Steam id, connected (dropped 0, laptop posError 0.1) but failed the walk test:
       the slow laptop got the start 10 s late. The walk test start is now a handshake ("walk 0" until "walk ack").
     - exp495: join by id, walk PASS (other moved 1013 uu, position error 1.7 uu). `laptop_client.ps1 -Join <id>`.
     - exp497: "Join game" from the laptop's Steam friends list (callback 337) -> lobby -> walk PASS on both
       sides (host: other moved 809 uu, error 0.1; laptop: 516 uu, error 0.1), dropped 0.
     - Not checked yet: an invite sent from the host (Steam hides "Invite to game" while the friend lacks the game:
       recheck with the real app id), the F7 overlay dialog on the host.
   - Role chosen in the game (2026-12-16; `role = auto`, now the default, means transport steam): until the
     player chooses, only the bridge runs. A map load out of the main menu (Play / Continue) makes the player the
     host: decided in the LoadMap pre-hook, before PDCoopCore's travel hook, so that load listens (exp498: LOADMAP
     RB_Garage listen=true). An invite accepted or "Join game" used in the menu, or F8 there, makes it player 2. A
     text block of ours at the bottom of the menu says so (the HUD note list does not exist in the menu, and the
     version box squeezes text to a few pixels). The modules are built when the role is chosen (`begin(role)`).
     `run_pair.ps1 -Auto` (mock): the host's copy starts the game from the menu by itself (`autoStart`), player 2
     takes the invite in the menu. exp498/499/501-505 walk lan PASS.
   - The host's lobby note waits for the loading screen's `K2_OnLevelReady` (+1.5 s; 40 s without it): exp499
     shows it over the HUD in the garage, not on the loading screen.
   - Open: auto-find on the laptop (count 0), the host invite with the real app, switching role without a restart
     (an invite reaching a host or a player already in a game still asks for a restart).
7. **Playtest with the friend**, then release.

## Carried over from v1 (knowledge, not code)
Hook points, class paths, crash causes and fixes are in `HANDOFF.md` (local) and coop-anything
`games/pacific-drive/NOTES.md`: e.g. the pause crash 0x178 (remote controllers need a PlayerInput), damage via
`AC_PlayerHealthReceiverHelper` / car dispatcher, seat entry points and exit spot, door Blueprint events, BP-hook
quirks (re-hook after class reload, notify hooks off the game thread), worldrep rules (skip items / pawns / player
car / child actors; never change movement quantization on one side). Owner decisions that stay: mine damage on
player 2's side, shared pause menu, seats "variant a" (E on a door opens it, E on the seat sits), host orange /
player 2 blue.

## Risks
- Blocking a Blueprint function on player 2 can break a chain that something else needs: block narrowly, log
  every block, keep a switch per block.
- UE4SS v4 is new for this game: it loads (2026-12-14); old Lua mods are not ported, they are rewritten.
- Steam needs two accounts for a real test.
