# Multi mine

Opt-in switch on the `Mining` UI page (`Mining` page → `Multi mine` section).
Saved as `multiMine`; disabled by default. It is used only for the ore target
that `Ores.nearest` selected — the down-dig and planner steps always use the
single-block path.

## What it does

`Multi.mine` mines the target plus its four horizontal neighbours — a plus
inside the 3x3 cell layer, 5 blocks:

```
    .
  . X .
    .
```

A block is included when it still exists, `Mining.why` returns nil (not bedrock,
blocked type, foreign `Dug`, wrong world, still on claim cooldown) and it is
inside `Mining.reach()`.

## Claim serialization

The server allows only one outstanding claim per player: firing `dug = true`
for a whole batch and completing it after the advertised mine time leaves every
claim except one refused. The old Experimental batch did exactly that, so it was
removed.

`Multi.mine` therefore mines one block at a time through the same
`Mining.breakBlock` helper as the normal path:

1. `BlockEvent(block.Name, { dug = true })` — sent in both modes; it is the claim.
   Claims are paced by `Config.claimGap = 0.2` s after the previous successful
   break: a claim sent in the same tick as the previous completion is dropped by
   the server.
2. Instant mode polls `Dug` until it equals `LocalPlayer.Name`; timed mode waits
   `mineTime` and then verifies `Dug` is still ours. A block that never
   registered as ours is reported as `"claim"`, not completed.
3. Before the completion the tool is re-checked: without an equipped pickaxe
   the server refuses every ore completion but still breaks Dirt. A missing
   tool aborts the chain with `"tool"` instead of cooling the blocks.
4. `BlockMinedEvent({ blockName = "x,y,z" })`, repeated in place while the claim
   is still ours (up to `completeAttempts = 4` × `completePoll = 0.12` s). The
   first completion is often refused: the server credits the block's own mine
   time server-side, ~0.2 s for Copper Ore.
5. Break out of the repetition as soon as the block disappears.

With `Instant mine` on, Dirt and Coal land in ~0.10–0.15 s, Copper Ore in
~0.22–0.35 s; the server does not need the full advertised `mineTime`, but the
first completion is often too early. Including `claimGap`, a tight chain runs at
~2–4 blocks/s before movement and loot are counted.

## Failure handling

- A refused claim is retried once by `Mining.mine` after
  `claimRetryDelay = 0.35` s — most misses are the server's copy of the position
  or claim lock being one packet behind.
- A refused completion is repeated inside `Mining.breakBlock` without a new
  claim, so it costs no cooldown. If every repetition is refused the block is
  hidden with `rejectCooldown = 3` s (`"reject"`).
- A block whose claim still never registers gets a `claimCooldown = 15` s entry
  in `Mining.blocked`. `Mining.why` reports `"claim"` while it is active, so
  target selection and the planner skip that block instead of retrying it.
- A completion the server refuses is hidden with `rejectCooldown = 3` s
  (`"reject"`), so the next attempt targets a different block. The adaptive
  penalty still grows as usual.
- A partial result (some blocks mined, some refused) is logged and is not
  counted as a rejection streak.
- A batch where nothing was mined counts as one rejection: `Mining.punish()`
  and the normal surface reset at `maxRejects` — unless the cause was a missing
  pickaxe (`"tool"`), which is a client-side problem and costs nothing.
- `Multi.mine` returns true when at least one block was mined; Farm then keeps
  the target. When it returns false the target is ignored for 5 s.
