# Mining protocol (from `docs/game/decompiled/minescript.lua`)

Client: `Workspace.<player>.Pick.MineScript` (LocalScript inside the pickaxe tool).
Source of truth: `docs/game/decompiled/minescript.lua`.
Server side is not in the place dump, so server checks below are inferred.

## Flow

1. Mouse down → `OnActivated(position)` → `StartMining()`.
2. `GetTargetMineableBlock()`:
   - raycast from screen point, max 100 studs;
   - `hit.Parent == workspace.Mine`;
   - `IsPlayerWithinRange(player, hit, MaxDistance)`, `MaxDistance = 25`;
   - `hit:GetAttribute("MinePosition")` exists;
   - `Type` exists and is not `Oil`, `Lava`, `Grass`, `Void`.
3. Extra checks in `StartMining`:
   - `Type ~= "Bedrock"` and `IsBedrock ~= true`;
   - `block:GetAttribute(ATTR_WORLD_ID) == player:GetAttribute(ATTR_WORLD_ID)`;
   - `Dug.Value` is empty or equals `player.Name`;
   - no adjacent liquid block (`IsBlockBesideLiquid`).
4. `BlockEvent:FireServer(block.Name, { dug = true })`.
5. Progress bar runs `mineTime`:
   `BaseMineTime * (100 - ToolSpeedModifier) / 100 * Resources[Type].MineTimeModifier`.
   `BaseMineTime` comes from `UpdatePickaxe.OnClientEvent`, default `10` until the first event.
6. On completion `BlockMinedEvent:FireServer({ blockName = vec3_tostring(MinePosition) })`.
7. Mouse up / target lost → `BlockEvent:FireServer(name, { dug = false })`.

## Exploit notes

- `UpdatePickaxe` is server→client only. The old `FireServer` call did nothing.
- Server receives only the block name and `dug` flag; all target validation is client-side.
  The client must still be within `MaxDistance` and stay there, because the server likely
  re-checks distance on `BlockMinedEvent`.
- `Dug` acts as a soft lock: set by the server on `dug = true`, released on `dug = false`
  or completion. Test scripts should skip blocks claimed by other players.
- The advertised `mineTime` is credited by the server on its own schedule, so a
  completion fired immediately after the claim registers is sometimes refused.
  Measured 2026-12-10 on Copper Ore: a completion at ~0.10 s after the claim is
  refused (`Dug` stays ours, block stays, no loot), while the same completion
  repeated at ~0.22–0.33 s removes the block and drops loot. Dirt and Coal
  usually land on the first attempt at ~0.08–0.10 s. `Mining.breakBlock`
  therefore repeats `BlockMinedEvent` in place (up to `completeAttempts = 4`
  polls of `completePoll = 0.12` s) while the claim is still ours, instead of
  pacing every block on the full `mineTime`.
- The server **does** enforce the equipped pickaxe, and this is the real
  "only Dirt can be mined" cause. With no tool equipped, a Dirt completion is
  accepted while Coal and Copper Ore completions are refused: the claim still
  registers (`Dug = player`), `dug = false` releases it, and the block stays.
  Holding an Axe (a non-pickaxe) behaves like no tool. With `Pick`
  (Mithril Pickaxe) equipped the same blocks break once the server has credited
  the block's mine time (~0.2 s for Copper Ore). Measured in world 0, 8–15 studs
  away, character standing:

  | Block | No tool / Axe | `Pick` equipped |
  |---|---|---|
  | Dirt | breaks | breaks |
  | Coal | claim registers, completion refused | breaks |
  | Copper Ore | claim registers, completion refused | breaks |

  The client cannot always tell: an equip can desync (respawn, teleport, the
  game unequipping a tool), so the bot re-checks `Character.equippedPickaxe`
  right before the completion and force-cycles the tool once when it is missing.
  A claim the server ignores (`Dug` never flips) gets a paced retry after
  `claimRetryDelay = 0.35` s: the tool is the only client-side state that can
  make the server drop a claim, but most misses are just the server's copy of
  the position being one packet behind. Before the retry existed this cost 6
  lives of a 15 s cooldown on Copper Ore in one 45 s run.
  `"tool"` is a client-side reason like `"remotes"`: it is not counted as a
  server reject and does not put the block on cooldown.
- Claims are gated by world: `BlockMinedEvent` is refused when
  `block:GetAttribute("WorldId")` differs from the player's `WorldId`. Tested on
  a Sanctite block of world 1 while the player was in world 0: the claim
  registered (`Dug = player`) but the completion was always refused, even 2 s
  later and from 10 studs away. Writing `LocalPlayer:SetAttribute("WorldId", 1)`
  locally does not help (the next claim did not even register), so the check is
  server-side. `Mining.why` reports `"world"` for such blocks.
- Teleporting into solid rock can eject the character. `PivotTo` is safe; `LinearVelocity`
  with `PlatformStand` makes the character tumble.

## Supporting modules

`ReplicatedStorage.Modules.CommonUtils` (client helpers only, no remotes):

- `IsPlayerWithinRange(player, target, range)` — compares `HumanoidRootPart.Position` with target `Position` or `Vector3`, range is `Pick.MaxDistance`.
- `RaycastFromScreenPoint(point, distance)` — `camera:ScreenPointToRay`, collision group `RAYCAST`.
- Everything else (tables, formatting, storage cost) is unrelated to mining.

`ReplicatedFirst.Util`:

- `vec3_tostring(v)` = `x .. "," .. y .. "," .. z`; block names and `MinePosition` strings are built this way.
- `POSITIONS` are unit offsets in block coordinates.
- `BASEPLATE_ALTITUDE = 7998.5`; `GetWorldCoords(x, y, z) = (61.5 + 7x, 7998.5 - 7y, -56.5 + 7z)`.

`ReplicatedStorage.Modules.Mining.Mine`:

- `BLOCK_SIZE = 7`, `MAX_MINING_RANGE = 30`, `ATTRIBUTE_RESOURCE_ID = "Resource"`, `ATTRIBUTE_MINE_POSITION = "MinePosition"`.
- `IsBlockBesideLiquid` checks 6 offsets, skipping the one with `offset.Y == 1` (below the block).
  The bot instead runs `Mining.clearLiquid`: if any of the 6 neighbours is a `LiquidResource`, it
  `:Destroy()`s that liquid block locally, teleports the character to the liquid cell centre
  (`Blocks.standPoint(cell)` via `Movement.jump`), then mines the target normally. Nothing else is
  sent or changed. Client-only Destroy; the server keeps its copy and the request never mentions
  liquid.
- `ConvertWorldPosToBlock` uses `Mine.WorldspaceOffset = (-31, -16, -98.5)`, which differs from `Util.GetWorldCoords`; in the live game `block.Position` is authoritative.

## Block coordinates

- `Blocks.toBlock(position)` / `Blocks.worldOf(cell)` use the `Util.GetWorldCoords`
  formula (`BASE_X = 61.5`, `BASE_ALTITUDE = 7998.5`, `BASE_Z = -56.5`) plus
  `Blocks.offset`.
- `Blocks.calibrate()` measures the offset from the two blocks nearest to the field centre
  (`offset = MinePosition - rawBlock(block.Position)`) and accepts it only when both agree;
  otherwise the offset is kept at zero and the measurement is retried after the 5 s gate.
- `Blocks.standPoint(cell) = worldOf(cell) + (0, 0.5, 0)` — cell centre, so a teleport
  never lands on a half-cell boundary where `rawBlock` could round to a neighbour.

`ReplicatedStorage.Modules.Constants`:

- `ATTR_WORLD_ID = "WorldId"`, `ATTR_MINE_POSITION = "MinePosition"`.
- `PLACE_ID_STAGING` and `PLACE_ID_TESTING` are used by `CommonUtils.IsDevPlace`.

## Ore selection

`Ores.names()` builds the list from `Resources` (`Natural`), sorted by `BasePrice`.
The UI stores selected indices; `Ores.isSelected(name)` maps them to names.
Empty selection means nothing is selected.

## Target selection (no prediction)

There is no seed hashing and no depth heuristic. `Ores.nearest(position, radius)`:

- converts the player position to block coordinates (`Blocks.toBlock`);
- scans only the `±ceil(radius/7)` cube around the player with
  `Blocks.at(vec3ToString(cell))`, a hash lookup in the name -> instance index,
  instead of iterating every child of `Workspace.Mine`;
- keeps the sorted candidate list in `scanCache` for `Config.oreScanTtl = 1` s
  while the player stays in the same cell. `Ores.nearest` returns the next entry
  through a cursor (`scanCandidates`), so breaking one ore does not trigger
  another cube scan; the cursor skips blocks that are gone, no longer selected,
  out of range or ignored;
- `Ores.ignore(block)` only records a 5 s ignore timer and keeps the list, so the
  next best candidate is served from the cache;
- the list is rebuilt only when the cell changes, the TTL expires or the cursor
  is exhausted.

Radius is `Mining.reach() = Pick.MaxDistance - 4` (21 studs).

## Movement

Mining does not move the character. The server accepts any block within `Pick.MaxDistance`,
so teleporting to the block centre was unnecessary and caused `BlockMinedEvent` rejections.

- Farm mines only blocks already in reach; otherwise it digs the block under the feet.
- After a shaft block breaks the character falls naturally (`Movement.waitLanded`).
- All movement goes through `Movement.to`: `Movement.jump` is only an alias. With
  `Config.instantMove = false` (default) the root is anchored and tweened at
  `Config.tweenSpeed` for `distance / speed` seconds (clamped to 0.05..5), then settled;
  with `Config.instantMove = true` the move is a single `PivotTo`. There is no separate
  "teleport" path any more, so loot, pits, plan steps, empty field and auto-sell surface
  moves all use the same method.
- Destination buffer: after a tween (and after an instant `PivotTo`) the character stays
  anchored at the target for `Config.moveBuffer = 0.1` s before `Movement.release` resumes
  physics. Prevents sliding/falling in the same frame the move ends.
- Every move sets `Movement.lastMoveAt`; Farm waits `moveCooldown` (0.5 s) before the next
  `BlockEvent`, so mining never starts in the same tick as a position change.
- Stability: `Movement.release` zeroes `AssemblyLinearVelocity`/`AssemblyAngularVelocity`
  before un-anchoring, so tween momentum does not carry into the humanoid. Block targets use
  `Blocks.standPoint(cell)` (cell centre `+0.5` Y), never a cell boundary: a `+3.5` lift is
  exactly half a cell and `rawBlock` rounds it to the neighbouring cell. Loot drop parts
  (not cells) still use the old `Config.teleportLift = 3.5` lift.
- `HumanoidRootPart` is anchored during tweens, during the `BlockEvent`/`BlockMinedEvent`
  window, and while the `Mine` container has no blocks at all (see the empty-field rule below).
- Empty field (`Mine` has zero children): there is nothing to dig and no ground, so digging down
  can never succeed. Farm jumps once to `Config.fieldCenter` + `Config.emptyMineLift` studs, keeps
  the character anchored, and re-checks every `Config.emptyMineWait` seconds. The jump only fires
  again when the character is more than 4 studs from that point, so the loop no longer teleports
  and falls every tick. `Movement.releaseHold()` runs on the first tick that sees blocks again.
- Blocked floor: Farm looks at the block under the feet before mining anything.
  If `Mining.why(below)` is non-nil (`blocked`, `dug`, `bedrock`, ...), digging
  straight down can only fail. Farm logs `floor blocked (<reason>), planning route` and hands
  over to the escape planner. If there is no block at all the bot is falling; it logs nothing,
  resets the plan and waits for the landing before deciding anything.
- Escape planner (`Plan` in `src/main.lua`) — the bot mines a one-cell shaft surrounded by
  solid rock, so there is usually no free cell to teleport into; it has to dig one.
  Escaping is therefore solved as a grid search, not as "find an empty neighbour":
  - node = a cell the bot stands in;
  - edge = one of the 6 neighbours. An empty cell above (own shaft) costs
    `planHop + planUpCost`; a solid block costs `Mining.mineTime(block) + planHop`.
    Anything `Mining.why` rejects is impassable (bedrock, blocked type, foreign
    `Dug`, and the short cooldown a refused claim/completion puts on the block),
    and so is an empty cell reached sideways or downwards (that would be a fall);
  - goal = a cell with `Config.planClearance = 3` diggable blocks in a row below it, so the
    bot does not stop on a column it cannot continue;
  - Dijkstra (binary heap) with early exit inside a `planRadius = 7` cell box,
    `planMaxNodes = 4000` cap and a `task.wait()` every 500 pops.
- The planner ignores the ore selection: escape may use any resource. The plan is built once
  and cached in `Plan.current`; it is rebuilt only when `Plan.expected` no longer matches the
  real cell (loot, server, fall), after two failed digs, on a mode stop and on a reset.
- Execution: one dig per tick. Logs `plan: N steps Xs -> x,y,z` when built, then digs the
  target block and teleports to `Blocks.standPoint(target)` (cell centre). Empty steps (the
  bot's own shaft) are not teleported into on their own — gravity drops the bot straight back
  down a one-cell shaft — the climb is used only as launch height for the next dig in the
  same tick.
- Preventive trigger: even when the floor is diggable, Farm plans a route as soon as the next
  `planClearance` blocks under the column are not all diggable (`Plan.clear`). "Diggable"
  here is `Mining.why(block) == nil`, so a route is never planned through a block that is
  still on a claim/reject cooldown. When the floor itself is only cooling down, the farm
  waits out `Mining.blockedFor(below)` (up to 1 s per tick) instead of planning: every route
  starts in the player's cell, so the planner had no route, requested a surface reset and
  returned to the same cooled floor — a livelock that looked like "only Dirt can be mined".
- Goal validity: the path mines its own cells, so a goal that sits directly on top of the
  route would lose its floor. Such a goal is rejected (the ancestor chain is compared with
  `goal + (0, 1, 0)`), which is why the planner digs sideways instead of mining a staircase
  straight up in the same column.
- No route (capped search or every cell impassable): logs `plan: no route, requesting
  surface reset` and sets `Mining.resetRequested`, which clears `Plan` and the cached
  mapping and teleports to the surface reset point. The same cell is not reset-spammed: within
  `Config.planRetry = 5` s a repeated failure only logs `plan: still no route, waiting` and
  waits 1 s, since other players can change the block layout.

## Surface pits

The mine field centre is `89.5, 7998.5, -21.5` (`Config.fieldCenter`). While the player is on
the surface (`Blocks.toBlock(root.Position).Y < surfaceDepth = 2`):

1. If the player is farther than `fieldRadius = 14` studs from the field centre horizontally,
   `Movement.jump` moves them there once and the tick ends. Pit detection only runs inside the
   field.
2. Block names are built from `MinePosition`, which can be shifted from the world formula by a
   constant. `Blocks.calibrate()` measures that offset once (see "Block coordinates").
3. `Surface.depth(mine, x, z, topY)` counts empty cells from `topY` down to the first solid
   block, capped at `surfaceMaxDepth = 10`. If no floor is found the column is outside the
   generated mine and is ignored.
4. `Surface.scan` is the single pit finder used by both the surface entry and the reset:
   it scans a `±6` block square, collects every column with `depth >= minDepth`, sorts by
   depth (deepest first, ties by distance), then runs the star check only until the first
   valid candidate.
5. `Surface.safe(mine, cell, depth)` is the teleport guard. A cell is accepted only when:
   - the cell itself is empty;
   - the floor block at `cell.Y + depth` exists in `Workspace.Mine`;
   - `Surface.star` hits solid mine blocks in **all 8** horizontal directions.

   `Surface.star` is the side "raycast" in a star pattern: for each of the 8 directions in
   `Surface.dirs` (4 straight + 4 diagonal) it walks outward up to
   `surfaceProbeDepth = 6` blocks at the floor level until a solid block is met, and counts
   the directions that hit. Requiring 8/8 rejects map edges, floating single columns and
   holes that are not surrounded by generated terrain, so a teleport target is always
   inside the generated mine.
6. `Surface.find(position)` runs the scan on the player's own layer with
   `surfaceMinDepth = 2` (normal surface column has depth 1; a one-block hole already has
   depth 2) and returns the pit cell. `Surface.resetPoint()` runs the same scan on the
   fixed surface layer `y = -1` around the field centre with `minDepth = 1` and returns
   `Blocks.worldOf(cell) + teleportLift`.
7. If the player is not above the pit, `Movement.jump` moves them to the mouth — the same
   block cell at the player's current Y — and the tick ends. The next tick the character
   drops in.
8. Above the mouth, the bot mines the block under the feet and waits to land. If there is no
   block under the feet it simply falls.

The scan is not cached: it is one small loop and the normal dig-down path handles anything
the pit cannot.

## Client modes

- `FarmMode` — loot first, then the best selected block in reach, otherwise dig straight down.
- `MushroomMode` — nearest `HarvestableNode`, moves there, fires `InteractEvent`.

## Loot

Drops are `workspace.TargetFilter/{BlockName}_Drop` models with `DropScript.Player`.
`Loot.sync` keeps own selected drops in `Loot.pending`.

`Loot.collectAll(character)` runs first on every Farm tick:

1. sorts pending drops by `BasePrice`;
2. teleports to each drop with `Movement.jump`;
3. waits `lootDwell` for the touch;
4. removes collected drops and moves to the next;
5. auto sell is independent of this loop: a 1 s watcher calls `Sell.try("watch")` even when
   no mode is running.

No radius limit, no batching: the character always goes to its own loot before mining again.

## Stats used by the bot

From `docs/game/decompiled/tools-pickaxes.lua`:

- `BaseMineTime` — real wait time for the equipped pickaxe, resolved from the
  `ATTR_TOOL_MATERIAL` attribute, then the tool name, then the `Head` part; also updated from
  `UpdatePickaxe`.
- `Tier`, `InstaMine`, `DoubleDropChance` — informational; tier does not gate ore access.

From `docs/game/data/player-stats.txt` (LocalPlayer attributes):

- `ToolSpeedModifier` — reduces mine time: `base * (100 - value) / 100`.
- `WorldId` — must match the block's `WorldId` or the server rejects the block.
- `Luck`, `DoubleDropChance`, `WalkSpeed` — not used by the bot.

Wait time (bot formula, matched to the official client):

```lua
mineTime   = BaseMineTime * (100 - ToolSpeedModifier) / 100 * MineTimeModifier
preSwing   = 0                        -- official client fires BlockEvent on click
jitter     = random(0.005 .. 0.015)   -- per-block variance
penalty    = 0, 0.02, 0.03, 0.045, 0.068, 0.10   -- share of mineTime, by reject streak
safety     = 0.03 + min(ping * 0.1, 0.02)
ping       = GetNetworkPing()         -- RTT, rolling 8-sample min
waitTime   = mineTime * (1 + penalty) + safety + jitter
```

The penalty is a fraction, not seconds: `min(0.10, 0.02 * 1.5 ^ (streak - 1))`.
The first rejection adds 2% of that block's own mine time (80 ms on a 4 s
block), the next one 3%, then 4.5%, 6.8%, and 10% at streak 5. Any accepted
break zeroes the streak and the penalty with it.

The official client (`decompiled/minescript.lua`) fires `BlockMinedEvent` from
`ToolStatusGui.Completed`, i.e. when a progress bar of exactly `mineTime` seconds
finishes, and adds **no ping margin**. Both remotes travel the same path, so the
server measures the same `BlockEvent` → `BlockMinedEvent` delta; the small base and
the capped ping term only cover packet-order jitter and the frame quantization of
`task.wait`.

Total time from `BlockEvent` to `BlockMinedEvent`: `waitTime`. Everything the
bot waits after `BlockEvent` counts against the server's mine time, so there is
no extra post-event delay.

Characteristic acquisition order:

1. `BaseMineTime` — server-authoritative from `UpdatePickaxe.OnClientEvent`. Bot waits up to
   `mineWaitForServer` (1.5 s) after equipping a new tool for the event. Falls back to
   `Tools.Pickaxes[key].BaseMineTime`, then `Config.defaultMineTime`.
2. `ToolSpeedModifier` — re-read from `LocalPlayer` attributes on every mine (buffs change it).
3. `MineTimeModifier` — from `Resources[typeOf(block)]`.
4. Handle buffs are NOT added to mine time — the server already folds them into `ToolSpeedModifier`.

Why rejections happen and how the algorithm addresses them:

| Cause | Fix |
|---|---|
| No pickaxe (or a non-pickaxe tool) equipped | `Character.equippedPickaxe` is re-checked immediately before the completion; on failure the tool is force-cycled and the claim+completion is retried once, and `"tool"` is reported without a cooldown or penalty |
| Claim sent in the same tick as the previous completion | The server ignores it (measured: a Copper claim right after a Dirt completion never flipped `Dug`; the same claim 0.3 s later flipped in 0.11 s). `Mining.breakBlock` paces every claim at least `claimGap = 0.2` s after the last successful break |
| Claim or completion refused for any other reason | A refused claim gets one retry after `claimRetryDelay = 0.35` s; only then `"claim"` gets the 15 s cooldown. A completion that survived the in-place repetitions gets `"reject"` and the 3 s cooldown |
| `BlockMinedEvent` too early after `BlockEvent` | The server is still crediting the block's mine time (Copper needs ~0.2 s from the claim, Dirt/Coal usually pass at ~0.1 s). The completion is repeated in place up to `completeAttempts = 4` × `completePoll = 0.12` s while `Dug` is still ours; the claim is not re-sent |
| Claim never sent | `BlockEvent` is fired in both modes; the path checks `Dug == LocalPlayer.Name` and retries once before returning `"claim"` instead of completing a block it does not own |
| Network lag spikes | capped ping cushion (`min(ping * 0.1, 0.02)`) plus the proportional `penalty` in the timed path |
| Predictable timing | `jitter` adds 5–15 ms; no pre-swing delay (the official client has none either) |
| Wrong margin for the actual server | `Mining.penalty` is `min(10%, 2% * 1.5 ^ (streak - 1))` of the block's own mine time: a few frames after the first reject, never a fixed second-sized buffer |
| Stale `BaseMineTime` from table | Server value waits on equip, takes priority over table |
| Stale `ToolSpeedModifier` | Re-read from player attributes every mine |
| Cancel sent too late | The completion is repeated for at most `completeAttempts × completePoll ≈ 0.5` s, then the block is cooled |

The client fires `BlockEvent` **first**, waits for `Dug` to flip, then fires
`BlockMinedEvent`. The claim is what registers the player as the miner of that block; a
completion without a claim is refused. Both modes send the claim, and claims are paced by
`claimGap`:

```lua
-- at least claimGap (0.2 s) after the previous successful break
blockEvent:FireServer(block.Name, { dug = true })   -- claim, both modes
-- poll Dug == LocalPlayer.Name (instant) or task.wait(waitTime) (timed)
if not Character.equippedPickaxe(character) then     -- or: completion is refused
    Mining.prepare(character, true)                   -- for every ore, Dirt passes
end
-- the first completion is often refused for ores; repeat it while Dug is ours
for _ = 1, Config.completeAttempts do
    minedEvent:FireServer({ blockName = name })      -- completion
    -- poll removal for completePoll (0.12 s); break when the block is gone
end
```

A claim fired in the same tick as the previous block's completion is dropped by the
server: the block's `Dug` never flips and nothing can be completed. The same claim sent
0.3 s later flips in ~0.11 s. This is why `Mining.breakBlock` waits out `Config.claimGap`
before every claim, and why a refused claim gets one retry after `claimRetryDelay = 0.35` s
instead of a cooldown.

A completion is a different story: the claim always registers, but the server only
accepts the completion once it has credited the block's own mine time. Copper Ore needs
~0.2 s from the claim; Dirt and Coal usually pass at ~0.1 s. Repeating the completion
(without re-claiming, because `Dug` is still ours) is what makes it reliable.

The forced pickaxe cycle is safe: on `Humanoid:UnequipTools` the game moves `Pick` to the
backpack and **auto-equips the same instance back after ~0.17 s**. Waiting in the cycle is
therefore harmless; the cycle is only used when the equipment is actually missing.

Two separate failures looked like "only Dirt can be mined":

1. The claim lived only in the instant branch (commit `4a4e573`), so timed mode completed
   blocks it had never claimed: every swing was refused, 5 rejects → surface reset → the
   same blocks again.
2. A pickaxe missing on the server side. Dirt breaks with bare hands, so the bot looked
   fine while every Coal/Copper/Hellstone claim and completion was refused. The claim was
   sent and registered, so it did not look like a claim failure either.
   `Character.equippedPickaxe` plus the force-cycle retry in `Mining.mine` is the fix.

Rejection streak: `Mining.rejects` counts consecutive `server rejected` results and is
zeroed by any successful break, which also zeroes `Mining.penalty`. The log line
carries `streak=N` and `penalty=<percent>`. At
`Config.maxRejects = 5` the bot sets `Mining.resetRequested`; on the next Farm tick it:

1. clears cached mapping and scan state: `Blocks.calibrated = false`,
   `Blocks.lastCalibrate = 0`, `Surface.pit = nil`, `Ores.clearCache()` (scan cell,
   cached target, ignore timers), then recalibrates. The previous `Blocks.origin` is
   kept until a stable new one is found;
2. calls `Surface.resetPoint()`: scans only the fixed surface layer `y = -1` within
   `surfaceScanRadius` of the field centre, accepts a cell only when `Surface.depth`
   says depth >= 1 (cell empty, solid floor below), re-checks the cell/floor and the 8-ray
   star, then returns `Blocks.standPoint(cell)`;
3. logs `reset point x,y,z depth=N` and `mining reset: teleport to ..., caches cleared`,
   jumps there and waits for the landing.

If no validated cell exists it logs
`mining reset: no safe point inside the mine, staying put` and does not move. The scan
never leaves the field, so the reset cannot teleport outside the map.

Position formula (same as `ReplicatedFirst.Util`):

```
block  -> world: (61.5 + 7x, 7998.5 - 7y, -56.5 + 7z)
world  -> block: (floor((X - 61.5)/7 + 0.5),
                  -floor((Y - 7998.5)/7 + 0.5),
                  floor((Z + 56.5)/7 + 0.5))
```

## Pickaxe handle detection

`Mining.detect(pickaxe)` resolves and caches both values:

- pickaxe: `ATTR_TOOL_MATERIAL` attribute, then tool name, then `Head` part material + colour
  against `Tools.Pickaxes`;
- handle: `ATTR_TOOL_WOOD_MATERIAL` attribute, then `Handle` part colour against
  `Tools.ToolHandles`.

Attribute values are normalized (`pickaxe`, `pick`, `axe`, `wood`, `handle` stripped, punctuation
removed), so `Stone` matches `Stone Pickaxe` and `Oak Wood` matches `Oak`.

`Stone` is both a handle and a pickaxe head material; handles are never read from the
`Material` attribute, only from `WoodMaterial`.

Handle buffs are not added to mine time: the server already folds them into `ToolSpeedModifier`.

## Drops (from `docs/game/instructions/block-drops.md`)

Drops live in `workspace.TargetFilter`, one model per broken block, named `{BlockName}_Drop`.
Inside there is a `BasePart`, a `DropScript`, and under it a `StringValue` named `Player` —
the player who broke the block.

`Loot.collectAll` only picks drops where `DropScript.Player.Value` matches `LocalPlayer`
(instance, name, user id or string). Drops are pushed into `Loot.pending` from
`TargetFilter.ChildAdded` (`Loot.offer`, one delayed re-check after
`lootOwnerDelay = 0.2` s because `Player` can replicate after the model) and removed on
`ChildRemoved`. There is no periodic scan of the drop container any more. The character
teleports to the drop, waits for the touch, and repeats for the next drop.

## Cross-check: Delta decompile

`decompiled/local-pickaxe-mining.lua` is the same `MineScript` decompiled by Delta. It confirms:

- start `BlockEvent:FireServer(block.Name, { dug = true })`;
- finish `BlockMinedEvent:FireServer({ blockName = vec3_tostring(MinePosition) })`;
- cancel `BlockEvent:FireServer(vec3_tostring(MinePosition), { dug = false })` — the cancel argument
  is `MinePosition`, not `block.Name`;
- mine time `base * (100 - ToolSpeedModifier)/100 * MineTimeModifier`, with client fallback base `10`
  until the first `UpdatePickaxe`;
- `MaxDistance` is read once on equip;
- no extra validation beyond type, range, `MinePosition`, world id, `Dug`.

The bot sends the cancel with `MinePosition` and compares `WorldId` strictly (`tostring` both sides).


## Stat sources

Only two numbers change the mine wait:

- `BaseMineTime` — sent by the server in `UpdatePickaxe` (`Players.<player>.Backpack.Pick.UpdatePickaxe`).
  Never call `FireServer` on it. Client fallback before the first event is `10`.
- `ToolSpeedModifier` — attribute of `LocalPlayer`, already includes pickaxe tier, handle buffs and upgrades.

The pickaxe tool instance is named `Pick`, not `Stone Pickaxe`. The real type and handle are in
attributes listed by `Modules.Inventory.Backpack`:

```lua
local v_u_7 = {
    v_u_3.ATTR_ITEM_COUNT,
    v_u_3.ATTR_TOOL_MATERIAL,        -- pickaxe head material
    v_u_3.ATTR_TOOL_WOOD_MATERIAL,   -- handle material
    v_u_3.ATTR_TOOL_RESOURCE_TYPE,
}
```

Detection order in `src/main.lua`:

| Value | Sources |
|---|---|
| pickaxe | `ATTR_TOOL_MATERIAL` (fuzzy), tool name, `Head` part material + color, tooltip text |
| handle | `ATTR_TOOL_WOOD_MATERIAL` only (fuzzy), tooltip text, `Handle` part color + material |

Attribute matching normalizes names: lowercase, drops `pickaxe`, `pick`, `axe`, `wood`, `wooden`,
`handle`, removes punctuation. So `Material = "Stone"` maps to `Stone Pickaxe` and
`WoodMaterial = "Oak Wood"` maps to `Oak`.

Important: `Stone` is both a legitimate handle and the head material of `Stone Pickaxe`. A blind
scan of every tool attribute therefore misidentifies the handle. Handles are read only from
`ATTR_TOOL_WOOD_MATERIAL` (plus tooltip and part color), never from `Material`.

Tooltip fallback: `Mining.tooltipText` reads `Tool.ToolTip`, tries the game's
`TooltipBuilder`/`Backpack.Tooltip`/`NativeTooltip` modules, and scans visible `Tooltip` frames.
Any returned table/string is flattened and searched for a `Tools.Pickaxes` key and for
`"<handle> handle"`/`"<handle> wood"` phrases. Results are cached per tool signature.

Base time preference: server `UpdatePickaxe` value, then `Tools.Pickaxes[key].BaseMineTime`,
then `Config.defaultMineTime`. The bot forces one unequip/equip after binding so the server event
is received, waits up to 6 heartbeats, and logs
`pickaxe ready base=... source=server|table|default handle=...`.

## Performance notes

- `Surface.scan` collects depth candidates once, sorts by depth/distance and runs the 8-ray
  star check lazily only until the first valid candidate.
- `Ores.nearest` sorts the cube once and keeps the list for `oreScanTtl`; a cursor serves the
  next candidate, `Mining.why` is only called until one passes, `Ores.ignore` no longer throws
  the list away, and range checks use squared distance (no `Vector3` per block).
- The selected-ore set is rebuilt only when the selection widget version changes
  (`Ui.selection.getVersion`), not on a timer.
- `Blocks.model()` caches the `Workspace.Mine` instance; the per-tick path no longer repeats the
  `FindFirstChild("Mine")` name lookup. The empty-field check
  (`FindFirstChildWhichIsA("BasePart")`) runs at most once per second.
- `Blocks.at(name)` serves every cell lookup from a `Name -> instance` index built once per mine
  and kept current through `ChildAdded` / `ChildRemoved`. `FindFirstChild` walks the container's
  children, so one 343-cell scan over a full mine was millions of name comparisons — the frame
  drop at a break happened when the player's cell changed and the scan re-ran. The index build
  itself yields every 4000 children.
- Log rendering is deferred (`Log.dirty` + `Log.flush` on a 0.25 s timer) with one `os.date` per
  second. Blocks log once (`Mining.mine`), not twice.
- `Mode:start` measures step time: a step that mined or teleported already spent its budget and
  is not followed by another `loopDelay`; only idle ticks sleep.
- `Mining.detect` rebuilds the tool signature at most once per second; `Mining.prepare` has a fast
  path when the same pickaxe is already equipped; `Mining.maxDistance()` is re-read per equip.
- `Mining.why` caches its answer per block for 0.3 s; the Farm floor check, `Mining.mine` and
  the planner ask about the same block several times in one tick.
- `Mining.reach` is cached on equip instead of reading `Pick.MaxDistance` through
  `FindFirstChild` on every range check; range tests use squared distance.
- Loot is event-driven (`Loot.bind` on `TargetFilter.ChildAdded` / `ChildRemoved`); the old
  per-tick scan walked every drop in the container, other players' included.
- `Blocks.calibrate` yields every 4000 children so the initial field pass does not
  stall a frame. `Plan` runs at most once per stuck situation, not per tick; the preventive
  `Plan.clear` check is cached for 0.25 s per cell.
- `MushroomNode.nearest` refreshes its `HarvestableNode` list once per second (pruned in place)
  instead of copying `workspace:GetChildren()` on every tick.
- A full ore scan logs `ore scan ... N ms` when it exceeds `slowScanWarn = 8 ms`, so a remaining
  frame drop can be attributed instead of guessed.
- Frame watchdog: `RunService.Heartbeat` compares frame gaps and logs
  `frame N ms after <label>` above `frameWarn = 0.12` s. Labels are set before the
  non-yielding phases (`ore scan`, `plan build`, `plan`, `block index`,
  `calibrate`, `surface scan`, `loot`, `mine`, `sell`, `forge`).
- Per-block wall clock = `waitTime` + the block-removal round trip: the next `BlockEvent` waits
  until the server removes the previous block (the official client's target raycast does the
  same), and removal is detected once per frame instead of on a 0.02–0.05 s poll.
- StreamingEnabled caveat: if `workspace.StreamingEnabled` is true, a missing client block does
  not mean the block is missing on the server. `Surface.depth` and `Plan` would treat unloaded
  rock as air and dig into it. The bot assumes streaming is off.

## Throughput ceiling (measured 2026-12-10, ultra-fast branch)

The limiter is the **order in which the server processes the two remotes**, not a per-second
budget. A completion is accepted only while the claim it belongs to is still the player's at the
moment the completion is handled. A new claim replaces that lock, so a completion still in flight
is dropped by the next claim, and a claim that has not been applied yet cannot be completed.

- Two windows of roughly 0.04 s: claim -> completion, and completion -> next claim. Success on
  Dirt, 30-120 blocks per run: 0.03/0.03 = 26%, 0.035/0.03 = 57%, 0.04/0.04 = 98%,
  0.045/0.04 = 100%. The post-completion window is the stricter of the two (0.045/0.03 = 70%).
- A steady 0.04/0.04 cadence - two remote events per block, one block every ~0.08 s - ran 100+
  blocks in a row at ~10 blocks/s in a bare loop, and ~9 blocks/s in `src/main.lua` (the rest is
  the dirt scan, the pickaxe check and the frame rounding of `task.wait`).
- Bursts do not beat it. 30 claim+completion pairs fired 10 ms apart broke 11 blocks in 0.3 s and
  then every completion was refused, because pairs fired faster than the windows collide with each
  other. The burst looks like ~34/s for a third of a second, but the average is below the paced
  loop, so `src/main.lua` paces instead of bursting.
- Do not busy-spin on `os.clock` to shave the `task.wait` frame rounding. A spin between the claim
  and the completion starves the remote flush; the two events end up in one batch and after ~47
  blocks every completion is refused for a minute or two. The flag clears by itself - a single
  slow claim (0.2 s settle) works again afterwards.
- One outstanding claim per player is real: 10 claims 50 ms apart leave `Dug` on the last block
  only, and a completion wave over all 10 breaks just that one.
- Claim payload is `block.Name`; completion and release payloads are
  `Util:vec3_tostring(MinePosition)` ("x,y,z" without spaces). Both matter only in mines whose
  block names are formatted with spaces ("244, 0, -9").
