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
2. Instant mode polls `Dug` until it equals `LocalPlayer.Name`; timed mode waits
   `mineTime` and then verifies `Dug` is still ours. A block that never
   registered as ours is reported as `"claim"`, not completed.
3. `BlockMinedEvent({ blockName = "x,y,z" })`.
4. Poll removal for up to `mineRejectGrace = 0.6` s.

With `Instant mine` on, a pair costs about 0.09–0.11 s, so 5 blocks take
roughly half a second.

## Failure handling

- A block whose claim never registers gets a `claimCooldown = 15` s entry in
  `Mining.blocked`. `Mining.why` reports `"claim"` while it is active, so
  target selection and the planner skip that block instead of retrying it.
- A completion the server refuses is hidden with `rejectCooldown = 3` s
  (`"reject"`), so the next attempt targets a different block. The adaptive
  penalty still grows as usual.
- A partial result (some blocks mined, some refused) is logged and is not
  counted as a rejection streak.
- A batch where nothing was mined counts as one rejection: `Mining.punish()`
  and the normal surface reset at `maxRejects`.
- `Multi.mine` returns true when at least one block was mined; Farm then keeps
  the target. When it returns false the target is ignored for 5 s.
