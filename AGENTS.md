# mur

The project's design record and the rules for working on it, for people and
agents alike. `CLAUDE.md` is a symlink to this file.

## Layout model — columnar, not binary-split

mur's window layout is **columnar**, not a recursive binary/nested split
tree like i3/sway. This is a core design invariant: keep it that way.

- The workspace is partitioned into a rigid set of **lanes**, and each lane
  holds a dynamic stack of **slots**. A window maps directly to a
  `(lane, slot)` cell — there is no arbitrarily-nested container tree and no
  binary splitting. Do **not** reintroduce a binary/recursive split model.
- **Each column may hold multiple rows.** In the common orientation a lane is
  a column and its slots are the rows stacked within it.
- **Portrait and landscape work equally, but inverted.** Orientation is
  chosen from the monitor's aspect (`LayoutOrientation.forMonitor`):
  - **landscape** → lanes run left→right (columns), slots run top→bottom (rows);
  - **portrait** → lanes run top→bottom (rows), slots run left→right (columns).
  The lane/slot code is orientation-neutral; only the final geometry
  (`StackingLayout.resolveRect`) branches on orientation, so columns become
  rows and vice-versa when the monitor rotates.
- **Fit-or-center along the lane axis (naru-style, carousel disabled).**
  Lane weights are **absolute** desired widths, as a fraction of the lane-axis
  extent. The default column width is **`StackingLayout.defaultColumnWidth`
  (0.4)** — deliberately below `1.0` so columns render at their natural width
  and **center** instead of auto-expanding to fill (that was the whole point of
  the naru port). In `resolveRect`, if the used columns' total desired width is
  **below `StackingLayout.fillThreshold` (0.75)** the strip renders at those
  widths and is **centered**; from 0.75 up the columns scale by a shared
  factor to **fill** the axis edge to edge — up when the total is under 1,
  down when it's over (`StackingLayout.renderedTotal` gives the divisor and
  is shared by `laneExtents`, `StackingResize.setLaneWidth` and the key
  resize). So a strip using 75% of the screen doesn't leave two thin
  margins: one default column → 0.4 centered; two (0.8) → fill; three-plus
  → shrink to fit. It is a render-time rule, the stored weights aren't
  touched, so a narrower strip centres again. A lone full column shrunk by
  key jumps straight below 0.75 (anything above still renders full). A lone
  terminal (`1/3` via `setLaneAbsoluteWidth`) renders centered. "The
  screen is full" means total ≥ 0.75 everywhere else too
  (`widthForNewColumn`, `placeBeside`). The slot axis (rows within a
  column) still fills the column. `cellAt` mirrors the same math.
- **A window's minimum size wins.** Some apps refuse to go narrower than a
  minimum (Spotify: ~800px). The post-layout fill check
  (`scheduleFillCheck`) notices a window still bigger than its cell, keeps
  re-asking, and records `StackingLayout.minimumSizes` only when the answer
  is unambiguous: a visible workspace, the same oversized size for ~1.5s,
  and under 90% of the screen. A wrong minimum is never forgotten while the
  window lives and pins the column wide (Spotify once "learned" 2056px and
  covered the screen), so a slow app or a hidden workspace must not teach
  one. Then it lays out again. Learned minimums and maximums belong to the
  window, not the workspace (`WindowSizeLimits`, one store every
  workspace's layout reads): a window moved to another workspace is sized
  right there at once (kept per workspace, Spotify overlapped its new
  neighbour ~1.85s while the fill check learned it again), and
  `garbageCollect` drops a closed window's. `StackingLayout.laneExtents` (shared by `resolveRect` and `cellAt`)
  widens that column to the minimum, taking the room first from empty screen
  (a centred strip grows) and then from the other columns in proportion to
  their widths, never below their own minimums. Stored lane weights are not
  touched. Only the lane-axis component counts (width in landscape, height in
  portrait). The layout overview HUD (`StackingHud`) draws columns from
  `laneExtents` too, never from the raw weights, so it matches the screen.
  **A resize a learned minimum holds back asks the window again**
  (`LearnedMinimumProbe.swift`). The stability rule still lets a busy app
  teach a wrong one: Brave, while a window of it opened and closed every
  second, was learned 968pt wide, takes 600pt, and its column never gave
  creeper the room it was grown into. So a resize, by keys or mouse, that
  a column's learned minimum stops (`heldByLearnedMinimums`: the same
  resize again with only `minimum-window-width` as floor comes out
  narrower) sends those windows the width it wants and reads back: less
  than the learned minimum lowers it to what was taken, or drops it when
  all was taken, and the key press is made again from where it began. A
  real minimum answers itself and nothing moves. Each window is asked at
  most once a second (`learnedMinimumProbeInterval`), so a drag pressing
  on it doesn't write it on every event.
- **Resizing a column trades with the others.** Shrinking a column grows the
  other columns and growing one shrinks them, in proportion to their widths,
  so the strip FILLS the screen (`StackingResize.setLaneWidth`, shared by the
  mouse drag `snap` and the keys `resizeLaneWidth`): the others take what is
  left of the whole axis, so a centred strip narrower than the screen (two
  default 0.4 columns) fills it on the first resize. Every column keeps at
  least `minLaneWidth`, and a column whose window has a minimum width
  (`minimumSizes`) at that minimum: the resize starts from the widths on
  screen (`StackingResize.onScreen`), so a column pinned at its minimum
  over a smaller stored weight stays put while the others give. "In
  proportion" means each other column keeps its share of the room left,
  as it was on screen when the resize began (`LaneResizeShares`, kept
  while the same column is resized and nothing else changed the widths):
  shrinking back puts every column where it was, and further grows each
  by its share. Its weight used to shrink below the minimum it kept
  rendering at, so the column never widened again; and shares re-taken
  from every step's widths kept what the pinned column had taken from the
  others. Only a lone column, with no one to trade with, changes
  its own width and is re-centred. Rows already worked this way.
  **A mouse drag trades only with the side it drags towards**: dragging a
  column's right edge resizes it against the columns to its right only,
  the left edge against those to its left; the columns on the other side
  keep their widths on screen (`setLaneWidth`'s `others`), so the window's
  far edge stays put and the dragged edge stays under the cursor. Rows
  the same (`setSlotFraction`'s `others`): a bottom edge trades with the
  rows below, a top edge with the rows above. An edge with nothing beyond
  it (the outer edge of an end column, the column's top or bottom) trades
  with all the others, as the keys always do. Both sides used to give, and
  the whole window slid away from the pointer. Two earlier
  rules were wrong: "resize-towards-center", where the neighbours kept their
  widths and the strip re-centred, left a shrunk column's room empty; and
  "the strip keeps its total" left a 0.8 strip 0.8 wide for good, the windows
  never reaching the screen's edges.
- **Sizes the user picks are kept per layout shape** (`PreferredSizes.swift`,
  `~/.config/mur/preferred-sizes.json`). The shape is the orientation, the
  number of columns and the number of rows in each, in order
  (`landscape:1,2`; in portrait the rows, then the columns of each row:
  the same lanes and slots). Every resize by keys or mouse records the
  column widths and row weights for the current shape. When a workspace's
  shape CHANGES (a window opens, closes, moves) to one with a preference,
  the layout pass gives it those sizes, over the default rules below
  (fill on close, halfway, equal share, a terminal's third). Never while
  the shape holds (a resize isn't fought), never on a workspace's first
  layout, during the startup restore or a mouse resize. An emptied
  workspace keeps its last shape, so its next window gets the one-column
  preference. Kept across restarts: written half a second after
  a resize, and at once when mur quits (`flush`), so the last resize
  isn't lost with the pending write.
- **A closing column's space goes back to the survivors, which then FILL
  the screen.** When the last window in a column goes away, the remaining
  columns scale up **proportionally** until they cover the whole lane axis:
  no gap where the column was, and no slack at the edges either. They keep
  their sizes relative to each other, so a column that was twice its
  neighbour still is. `StackingLayout.redistributeWidthOfClosingLanes`
  normalises the surviving weights to sum to exactly 1 — `resolveRect`
  renders lane `i` at `w_i / max(1, total)`, so a total of 1 spans edge to
  edge. That also keeps the stored total from ratcheting up over a long
  session, since every close lands back on 1.
  This deliberately overrides fit-or-center **on close**: opening columns
  still centres a narrow strip (the naru feel, and it stays), but leaving
  the screen part-empty after a close reads as mur failing to react. Two
  earlier rules were both wrong here — "survivors keep their on-screen
  width", then "survivors preserve the total" (which left a 0.4-wide strip
  0.4 wide, the visible bug). Losing one ROW of a multi-row column still
  changes nothing: only a column closing redistributes.
- **A window opens on its parent process's workspace.** A window that
  opens while mur runs goes to the workspace of the nearest ancestor
  process owning a window mur manages (`workspaceOfParentProcess`, walking
  `sysctl`'s parent pids up to launchd), not to whichever workspace has
  focus by then: `just dev` in a terminal on workspace 2 opens its app on 2.
  The app's own windows don't count, and an ancestor on several workspaces
  picks the one it last had focus on (`lastFocusedWorkspaceNameByPid`).
  Without a windowed ancestor (Dock, Finder, `open`: their parent is
  launchd) the focused workspace stays the default. The startup scan still
  places by where the window already is.
- **A program started through `mur launch` opens on the workspace it was
  started from** (`PendingLaunches.swift`, `LaunchCommand.swift`). `mur
  launch -- <program> [<arg>...]` records the focused workspace (or
  `--workspace`) for the app the command opens (`--app`, else `open -b`,
  `open -a` or a program inside an `.app`; unknown → it fails without
  starting anything, so a launcher can fall back to running the program
  itself), then starts the program and returns. The next window of that
  app that will tile, within `PendingLaunches.span` (30s), registers on
  that workspace, placed as a new window: no `ClosedElsewhere` spot, no
  relaunch steer, no ghost cell, no restore by title; and takes focus.
  While it waits, the app's activation handing focus to another of its
  windows is declined (`declinesFocusAwaitingLaunch`). depot's browser
  launchers ask a running browser for a new window with `open -n -b …
  --args --new-window`: that window belongs to the browser already
  running and is titled "New Tab - Brave", so `ClosedElsewhere` matched
  a closed new tab and sent it to another workspace, and the activation
  pulled focus to the workspace of the browser's last window first.
- **A column opening beside a FULL screen takes an equal share.** If the
  existing columns already fill the lane axis (total ≥ 1), a newcomer gets
  their average width (`StackingLayout.widthForNewColumn`), so it renders
  at `1/(n+1)` and the others shrink proportionally — one full-width
  terminal plus a new one is 50/50, not 75/25. A narrow strip still opens
  the newcomer at its natural width and centres. Columns already on screen
  keep their widths when a window joins. The startup restore gives each
  column the width it had in the saved arrangement, and the defaults only
  to a column the arrangement doesn't know. **A window restored into a
  column that already has a window keeps that column's width** (a row's
  height in portrait; `restoredLaneWidth`): the restored window's saved
  width used to replace the one on screen. "On screen" is every window
  there before the batch, those an earlier batch of the same restore put
  there too: they are rebuilt with it. Only when that is less than
  the window's minimum (`minimumSizes`, `minimum-window-width`) does the
  column grow, to exactly the minimum, the others giving the room
  (`laneExtents`).

- **A moved window keeps its size** (`MovedWindowSize.swift`). Sizes are
  converted through the rect the window rendered at, in points, so they
  survive a strip of another width or a monitor of another size.
  - **To another workspace** (`move-node-to-workspace`/`-monitor`, a
    `stacking-move` over the edge, a drag to another monitor) it gets a
    **column of its own at its old width** (`mountInOwnColumn` →
    `StackingLayout.placeInOwnLane` / `keepLaneWidth`): the other columns
    shrink in proportion, only as far as needed to make room (a strip that
    still fits stays centred), never below `minLaneWidth`. Rows instead of
    columns in portrait. It opens where it enters (`laneInsertionIndex`):
    a move right lands leftmost, left rightmost, up/down beside the column
    it was above or below, a drop where it was dropped. It used to join
    the entered column as a row, at that column's width.
  - **Back on a workspace it has been on, it goes where it was among
    its windows** (`mountWhereItWas`), by `move-node-to-workspace`/
    `-monitor` and by a `stacking-move` over the edge (the arrow keys:
    `rememberedFirst`, the edge it crosses only where it has no spot
    there). A drop still goes where it is dropped.
    Every workspace keeps the arrangement entry of a window that moved
    away (`ArrangedWindow.away`), with where every window there was seen
    from it, and the move places it against all of them that are still
    there (`StackingLayout.relativeSpot`, `bestPlacement`): a row of its
    old column at an equal share, or a column of its own at its size.
    An away entry is the window's own: no other window takes it (a new
    window of the app, the restore's claims), it stays while the window
    is open and goes when it closes. What the window saw of the grid as
    it left (`WorkspaceVisits`, recorded by the move itself) wins over
    the file: the file is saved by a later sweep, or not at all (a
    sweep whose Claude scan misses its deadline, the startup restore),
    and the left window of two, moved away and back, came back on the
    right where an older save said. The file is the fallback across a
    restart. Without either, or with none of the windows it remembers
    there, the rules below.
  - **Or a row of the column at its old index, if its size hardly
    changes** (`mountMovedWindow`, `landingOfMovedWindow`): by
    `move-node-to-workspace`/`-monitor` (no entry point; a drop or an edge
    crossing still goes where it enters), when the target has as many
    columns as the source had and the window's cell there (that column's
    width, an equal share of its height) is within
    `move-to-workspace-size-tolerance` percent (default 25) of its size on
    both axes. It goes below the row at its old row index, or after the last
    row; the column keeps its width. Otherwise it gets its own column after
    the others (a row below them in portrait).
- **One key press resizes by `resize-step` percent** of the screen axis
  (default 5, clamped 1…50; `StackingResize.keyStep`): `stacking-resize`
  and `stacking-resize-lane` move a column's width and a row's height by it.
  The fraction ladder is left only for `resizeLane` and for callers that
  pass no step (`stacking-move`'s make-room shrink).
- **A key resize snaps to a grid** (`resize-snap-to-grid`, default true;
  `resize-grid-divisions`, default 210, 0 turns it off;
  `StackingResize.gridStep`, `keyResizeStops`). The grid divides the room
  the windows share on an axis (gaps left out) into that many parts. A
  press goes to the next stop in its direction, the same stops whichever
  way they're reached: every multiple of `resize-step`, on its closest
  line, and every k/n for n up to 7 (`keyResizeFractions`), exact, so n
  equal columns or rows (1/2 … 1/7) are always reachable. 210 = 2·3·5·7
  holds all of those as lines but the quarters; a grid stop within half a
  line of a fraction gives way to it. A lone column shrinking from full
  width goes to the last line below `fillThreshold`. Earlier readings were
  wrong: 210 points per cell moved every press at least 210pt; stepping
  from wherever the size was, on a grid of the whole screen with the gaps
  in it, never made two columns equal.
  **A mouse resize never snaps**: the edge follows the cursor.
  - **Into another column of the same workspace** (a lone window's
    `stacking-move` merge, a drag into another column) the window's row
    **meets the column halfway** (`halfwayRowShare`, `keepSlotShare`): its
    height is halfway between the one it had and an equal share of the
    column, so a window that filled its old column doesn't squash its new
    column mates and a short one isn't blown up. It used to keep its old
    height, at most an equal share. Extracted into a new column, it keeps its rendered width and the
    others shrink (`keepColumnWidth`).
  - **The column it joins meets it halfway, for now** (`JoinedColumnMemory`,
    `meetHalfway`): the column takes the width halfway between its own and
    the window's (the size remembered at the start of its moves, see
    below), via `keepLaneWidth`, and remembers its old width by the windows
    it held. When the SAME window moves on — into another column, a column
    of its own, another workspace — the column it leaves gets its old width
    back (`restoreColumnLeft`). Otherwise the halfway width is final:
    another window's move (`startMove`) or a resize forgets it. Heights in
    portrait. It used to keep its own width outright.
  - **A column a move empties hands its room to the others** when the
    strip filled the screen before the move (total at least
    `fillThreshold`): they scale in proportion to fill it again
    (`fillAfterMove`, once per move, after the halfway width), as on a
    close. A move that empties no column only refills a strip it left
    narrower than the threshold: a full strip stays full. A narrower strip
    stays centred. The column given back its width (`restoreColumnLeft`)
    grows with the others: its old width is scaled by how much the other
    columns have grown since it was joined (`JoinedColumnMemory.Entry.others`).
  - **Back in a column of its own, it gets back the size it had when the
    move began** (`MoveSizeMemory`). One window is remembered at a time:
    its first move (`stacking-move` on either axis, `move-node-to-*`, a
    drop) records the size it rendered at, its later moves keep that size,
    and another window's move replaces it. So a 600pt column merged into a
    400pt one as a row, then pulled out again (`keepColumnWidth`) or sent to
    another workspace (`mountInOwnColumn`), is 600pt again, the others
    shrinking in proportion as above. Without it the window came out at the
    width of the column it had passed through. Joining a column as a row
    still uses its current height. A resize (`stacking-resize`,
    `stacking-resize-lane`, a mouse resize) forgets it: those are the
    sizes the user wants now.

- **No window narrower than `minimum-window-width`** (default 380pt, 0
  turns it off; `StackingLayout.minimumWindowWidth`, set from the config
  by every layout pass). It is a floor under every window's own minimum:
  a column in landscape (`laneMinimums`), a window of a row in portrait
  (`slotExtents`), and the higher of it and the window's learned minimum
  wins. Only as far as the screen allows: n windows side by side get at
  most `usable / n` each from it, so a crowded strip shares the screen
  evenly instead of running off it. A window's own minimum is never cut.

- **A window whose minimum can't fit moves, or floats**
  (`OverflowingWindows.swift`, run by every layout pass before the
  geometry). When the rows of a column can't all be as tall as their
  windows' learned minimums (wide in portrait), or the columns can't all
  be as wide as theirs, the most recently placed or focused window
  involved (`zOrder`) moves: to a column of its own beside its column (a
  row below in portrait) if it shared one, else to the last row of
  another column, the nearest first. A move is made only if everything
  fits afterwards, so nothing ping-pongs. Fitting nowhere, it floats,
  recorded as an explicit float (like an alert) until the user tiles it:
  80% of the screen on each axis, no bigger than its learned maximum, no
  smaller than its minimum, centred (`overflowFloatFrame`).

- **The rows fill the column** (the widths fill the row in portrait).
  `slotExtents` shares the slot axis by slot weight, but pins a row whose
  window can't be shorter (`minimumSizes`) or taller (`maximumSizes`) at
  that size, and the other rows take up the difference. The fill check
  learns a maximum when a window with column mates settles more than
  `maxSnapShortfall` short of its row; less is a window snapping to its own
  increments. A lone row always gets the whole column.

- **No empty columns.** A lane only exists while a window can actually
  render in it. `layoutWorkspaceWithStacking` prunes cells whose window is
  gone, has moved workspace, or sits in a macOS-native shim container
  (minimized / fullscreen / hidden app) before resolving geometry, and
  `remove()`'s `compactGaps()` closes ranks. On top of that, a *tiled*
  window minimized behind mur's back (⌘M, or an app minimizing itself) is
  auto-restored by `normalizeLayoutReason` so its column never goes empty
  — mur gives up after `autoUnminimizeGiveUpAfter` (2s) if the app insists.
  An explicit `macos-native-minimize` opts out (it records the window in
  `intentionallyMinimizedWindowIds`) and frees the cell instead.
- **A window that leaves and comes back returns to its spot.** Hiding an
  app (⌘H), minimizing, or native fullscreen frees the window's cell; it
  used to come back through the new-window heuristic and land under
  whichever column had focus. `StackingLayout.park` now records the windows
  around it (above / below in its column, the columns left / right) — not
  indices, which compaction rewrites — and `unpark` puts it back beside
  them, a lone column at its old width with the others scaled back to the
  total they had.
- **One window per cell; a window never starts floating.** Two windows may
  never share a `(lane, slot)` — they'd resolve to identical rects and render
  as one window swallowing the other. `StackingLayout.place` enforces this by
  pushing the occupant (and everything below it in the lane) down a slot, so a
  placement INSERTS rather than lands on top. A new window is mounted into the
  grid **synchronously at registration** (`tryRegisterInStackingLayout`) —
  never parked as floating to be mounted later. An earlier "float first,
  mount a beat later" scheme left windows floating whenever the later mount
  never came (a window back from minimize/fullscreen re-registers with no
  restore queued). The double move it guarded against (sync heuristic cell,
  then the async restore's remembered cell) is avoided instead by
  `openedLaterIds`: outside restore mode, a window opened while mur is running
  keeps the cell it was mounted in and is only *remembered* by title.
  A window that registers while mur runs and goes straight back to a spot
  remembered for it (unparked, `ClosedElsewhere`, its app's ghost cell)
  skips the restore even in restore mode (`placedAtItsSpotIds`): the
  restore placed it again, and a filemanager reopened in the minute after
  mur's reinstall moved twice. The saved entry had been claimed by the
  window that closed, so the restore fell back to the window memory's
  cell by index, older than the screen. **The startup batch is the
  windows there when mur starts** (`startupBatchIds`, read from the window
  server before the startup scan), not the windows the startup task
  registers: `isStartup` is that task's task-local, and the focused-window
  lookup and the new-window fast path register windows at startup too.
  Such a window counted as opened while mur ran, took its app's ghost
  cell (nothing is placed yet, so every saved entry is a ghost) and was
  marked back in its spot: two RustRover windows swapped columns' worth of
  places, one became a row of the other's column, and the restore left
  them so. **The restore never touches a window floated on purpose**
  (`explicitlyFloatingWindowIds`): it took every window of the batch and
  bound a floating one back as tiled, so an alert or a window of one
  width (TailRemote) open at a restart came back in its saved cell.
- **Only the user floats a window.** A window floats only if it was floated
  through mur — `layout floating` (also from `on-window-detected`) or
  `stacking-float` — and recorded in `explicitlyFloatingWindowIds`. Such a
  window is never mounted into the grid (`tryRegisterInStackingLayout`),
  and every layout pass takes it back out of a cell any other path gave it
  (`pruneStackingLayout`). `on-window-detected` runs before the
  registration mount, and the registration mount, then the restore, put a
  System Settings window its rule had just floated back in a cell.
  `layout tiling` and `stacking-place` take it back out. One kind of
  window floats from the start, as if the user had floated it: an **AppKit
  alert** (`isAlertHeuristic`: a modal `AXDialog` described as "alert"),
  such as Ghostty's "review windows before quitting?" prompt, which used
  to take a column as a terminal. Its other prompts (close, quit, unsafe
  paste) are sheets on the terminal window and never reach mur. A modal
  dialog that isn't an alert (IntelliJ's native Open panel) still tiles.
  **Finder's progress window** ("Moving 3 items to Trash", copying; a
  standard window with `AXIdentifier` "Progress", titled with the
  destination, `isFinderProgressHeuristic`) floats from the start the same
  way: it used to take a row of a column, 88pt tall. Both are centred on
  their workspace's monitor when they open (`onscreenFrame`).
  So does a window whose minimum size fits nowhere in the grid (see
  above), and a **window made at one size** (`isFixedSizeHeuristic`: a
  standard window whose zoom button is disabled, with no fullscreen
  button to use): ProtonVPN's login window, 340x628, took a row of a
  column it couldn't fill; About This Mac, Calculator, settings windows,
  Join Network, picture-in-picture players and Spotify's miniplayer are
  the same (`axDumps/`, `Mur.isFixedSize`). Buttons don't always say:
  TailRemote's window has its zoom button enabled, is 500pt wide whatever
  it is asked and takes heights only from about 565 to 665, and System
  Settings or VS Code without native fullscreen have the same buttons. So
  a standard window without a fullscreen button whose zoom button doesn't
  decide (`mayBeOfOneSize`) is asked (`SizeProbe`): 32pt smaller on both
  axes, then larger, read back, then its own size again. **A window fixed
  on either axis floats**: one width can't follow its column, one height
  its row (System Settings, 723pt wide whatever it is asked, floats too).
  The real suite checks the probe on `NSWindow`s with equal `minSize` and
  `maxSize` widths (`aWindowOfOneWidthIsFoundByTheProbe`). It is read from the window
  itself at every registration, never remembered for its app: the
  "non-resizable" auto-float this replaces measured a window once,
  floated it, and then floated every later window of its app, which left
  ordinary Ghostty windows floating. Otherwise mur never floats on its
  own judgement: there is no float-by-default app list and no dialog
  float. Inherited tree code still binds some
  windows as floating (a window back from minimize/fullscreen, the
  closed-windows cache), so every full refresh runs
  `tileWindowsNotExplicitlyFloating`, which tiles any floating window not in
  the set. The one exception is a **ghost** (`GhostWindows.swift`): a window
  the window server draws transparent, (next to) 0×0, or not at all — Dimify
  keeps its closed settings window that way. A window missing from the window
  server's list counts only once it has been missing for
  `unlistedGhostGrace` (1s): the window server lists a new window after
  Accessibility does, and a refresh in between took a window that had just
  opened out of its tile. Every full refresh parks ghosts
  out of the grid, leaves them floating without recording them as explicit
  floats, and tiles them back into their old cell once they're drawn again. A window **too small to
  tile** (`SmallWindows.swift`: either side under `minTileableSide`, 64pt,
  by Accessibility or else the window server) registers as a popup and
  never gets a cell: a browser's link-hover URL bubble is a window of its
  own and used to take a column. Size is the only test, not how long the
  window lives; `validateStillPopups` tiles it once it has grown. The
  bubble had two more ways in, both shut: only an Accessibility `AXWindow`
  is a window (the bubble and tooltips are `AXHelpTag`), and a window
  whose Accessibility element can't be found is a popup
  (`getAxUiElementWindowType`, which used to answer "window"). Brave
  destroys the bubble's element on every hide and makes a new one under
  the same window id on the next show; asked in between, the type said
  "window", the window server hadn't listed it yet so its size was
  unknown, and it got a tile several times a second. **In the grid ⇒ tiled in the tree**
  (`tileInTreeIfInGrid`, enforced on every layout): the inherited dialog
  heuristic floats a window that registers while it looks like a dialog
  (Spotify while hidden or launching), the grid mounted it anyway, and it
  rendered tiled while drag / `resize` / `list-windows` called it floating. **Floating is never persisted or
  restored**: `WindowMemory.recall` treats an old floating entry as a miss.
  Replaying floating state is how windows that were only briefly floating
  (the float-first mount, an auto-float) stayed floating across every
  restart. **Windows floated on purpose keep their workspace**
  (`FloatingWindows.swift`, `~/.config/mur/floating-windows.json`): every
  window in `explicitlyFloatingWindowIds` is saved by the sweep with its
  workspace, its top-left as a fraction of its monitor (a hidden one's
  from before it was parked) and its size. A window registering takes its
  entry by pid and window id (the very same window, across mur's restart),
  or, when it floats from the start anyway, by app and title (its app
  restarted), and goes back floating to that workspace and spot. Only the
  same window floats again because it did. They came back on whichever
  workspace was on screen. **A floating window that opens lines up with
  the others, once** (`alignFloatingWindows`, `FloatingRow`): every
  floating window of the workspace goes side by side in one row, in their
  order on screen with the new one last, centred on the monitor and on
  their heights; too wide, they overlap evenly from edge to edge. Only
  when one opens (from the start, or floated by an `on-window-detected`
  rule) on a workspace on screen: moved afterwards, they stay put, and a
  window going back to its saved spot doesn't line them up. The
  restore also ranks remembered lanes against the **current** layout's free
  lanes, never back to column 0, so a newcomer can't be ranked onto an
  existing column.

- **Spring animations.** Windows glide to their target rects via
  `WindowAnimator` rather than an instant `setAxFrame`: one critically
  damped spring per window (stiffness 7200, settling in about 65ms; `RectSpring`, closed form),
  driven at up to 60 fps, with the driven windows listed in `animatingIds`
  so the AX move/resize observers ignore our own frames. Windows that start
  together from rest stay in lockstep. **The windows of an animation
  move together** (`FrameBarrier`): each app applies its frames on its own
  AX thread, and a slow one fell behind while the resized window (the
  active app) ran ahead, so column mates and neighbours trailed and then
  jumped. The clock now advances only once every animating window has
  applied its last frame, waiting at most `frameWait` (100ms) for one app
  per frame. **A retarget keeps the window's
  position and velocity** and leaves the other windows' springs alone: the
  old shared clock restarted every animating window from rest on any new
  target, which stuttered, worst during a mouse resize (every event
  retargets the neighbours). An in-between frame is one size and one
  position write, in the order that keeps the window inside the space it
  moves through (`sizeFirst`); only the final frame does the full
  size → position → size. A window dropped after a drag glides from where it
  was dropped. Frames round each EDGE to the pixel (`snappedToPixels`),
  not origin and size apart, so neighbours never sit a pixel open or over.
  **During a mouse resize the other windows don't spring**: they're written
  straight to their rects on every event, since a spring trailed the cursor
  and left the next column open or overlapping. The notifications of our own
  writes are ignored for `echoSpan` (0.2s) after the last one, so the end of
  an animation no longer sets off a refresh that writes every window again.
  **An unchanged frame isn't written**: a window not animating whose target
  is the frame mur last wrote to it in full (`Window.placedFrame`) is
  skipped, since a full refresh (every mouse-up, focus change, command)
  cost a read and 3-5 AX writes per window. Any other write of mur's, and
  any move or resize that isn't our echo (`frameChangedElsewhere`, also the
  fill check finding it elsewhere), forgets that frame, so a window moved
  behind mur's back is still put back. Likewise `hideInCorner` skips a
  window already in the same corner of the same monitor (`HiddenSpot`),
  and its corner write counts as our echo.
  **The fill check gives up on a stale target** (`scheduleFillCheck`): it
  runs 350ms after a layout, and during a resize by keys or mouse a newer
  layout has moved on by then; writing the old target shrank the window
  back for a moment. It also skips while a mouse resize lasts. A size read
  as (next to) 0×0 (`isPlausibleWindowSize`) is never used as a resize
  sample or a drop position. Switched off (`enable-window-animations =
  false`), no frame is ever interpolated: running springs finish at once on
  the next tick, and a window being hidden in its corner drops its spring
  first (a running one pulled it back on screen). Master switch: the `enable-window-animations` config key
  (default true; `WindowAnimator.enabled` reads it).

Implementation lives in `Sources/AppBundle/layout/StackingLayout.swift`
(`LayoutOrientation`, `LayoutShape`, `TileSpan`, `StackingLayout`), driven by
`layoutWorkspaceWithStacking()` in `Sources/AppBundle/layout/layoutRecursive.swift`.
It is gated by the `experimental-stacking-layout` config flag, which now
**defaults to true** (`Config.swift`). AeroSpace's legacy tree
(`Sources/AppBundle/tree/TilingContainer.swift`, `layoutRecursive`/
`layoutTiles`/`layoutAccordion`) remains only as the dormant fallback when the
flag is off; it is not mur's model.

## The refresh loop must always finish

Everything mur does in the background — noticing a window closed, pulling
a mouse-dragged window back into its cell, pruning a dead cell so the
survivors grow — happens inside a *refresh session*. Two rules keep that
loop alive, and both were learned from bugs that looked like layout bugs:

- **Bound every AX wait.** An app can stop answering the Accessibility API
  while still running and still listed in `runningApplications`. An
  unbounded `await` on such an app never returns, and
  `refreshAllAndGetAliveWindowIds` waits for *every* app, so one wedged
  app stopped every refresh in the process. `refreshOneApp` wraps
  registration AND the query in `withAxDeadline` (2s), then skips that app
  for `unresponsiveAppRetryAfter` (10s) so the cost is paid once, not on
  every refresh. A timed-out app reports **the windows mur already knows**,
  never `[]` — the caller garbage-collects anything missing from the
  result, so an empty list would read as "this app closed all its windows".
  The AX hop inside (`refreshAndGetAliveWindowIds`) has its own shorter
  1.5s timeout: it throws `AxDeadlineError` and an AX error answers nil,
  so both fall back to the known windows too. It used to answer `[]`, and
  an app busy for 1.6s (Brave, an indexing IntelliJ) lost every window.
  Every Accessibility element mur keeps (the app's, each window's) has a
  1s messaging timeout (`axMessagingTimeout`): AX's default is about 6s,
  it is per element (a window element doesn't inherit the app's), and
  `normalizeLayoutReason` reads two attributes of every window, one after
  another, so a hung app with three windows held a refresh for half a
  minute. That pass also skips the windows of an app in
  `unresponsiveApps`.
- **Registering an app is one attempt per call** (`MacApp.getOrRegister`).
  A registration that ends without an app (no AX subscription took: the
  process died, or refuses AX) stores nothing, and the inherited loop went
  straight back to the top and started another AX thread. `withAxDeadline`
  stops waiting but doesn't cancel, so that loop never ended: a Brave
  process that had quit spun up ~1500 threads at a time, 115% CPU, for a
  day. A failed attempt now answers nil; the next refresh tries again.
- **Coalesce, don't preempt.** `scheduleCancellableCompleteRefreshSession`
  used to cancel the refresh in flight on every incoming event. mur's own
  layout feeds that queue — `setAxFrame` → `AXMoved`/`AXResized` →
  another refresh — so refreshes cancelled each other indefinitely.
  Measured live: **every** background refresh ended in
  `CancellationError`, some after 1ms. Now a refresh runs to completion
  and whatever arrives meanwhile is kept as ONE follow-up. That is sound
  because refreshes are idempotent (state is recomputed, not accumulated)
  and it terminates because a refresh that changes nothing emits no
  notifications. `runLightSession` still cancels — an explicit command
  outranks a background refresh.

- **A new window doesn't wait for the refresh queue.** `syncWindowsOfApp`
  asks only the app that reported the window, registers it and lays out at
  once, even while a full refresh is in flight. It used to be skipped then,
  and a refresh is in flight most of the time, so a new window waited for
  one or two full refreshes before it moved into its cell. A refresh doesn't
  garbage-collect a window registered after it started asking the apps
  (`MacWindow.registeredSerial`): its answer may be older than the window.
  The log says how long each new window took (`laid out Nms after it was
  reported`). The fast path, a full refresh and `getFocusedWindow` often ask
  for the same new window at once, so **a window registers once**
  (`SingleFlight` in `MacWindow.getOrRegister`): a second caller waits for
  the first and takes its window, and does the work itself only if the
  first failed. Each used to run every step before the duplicate check,
  taking a `ClosedElsewhere` record apiece (three "opened on" lines in one
  second for one window).

- **A layout pass overtaken by a newer one stops** (`layoutPassIsStale`).
  `layoutWorkspaces` waits on the apps (a window's frame before hiding it,
  a floating window's), and passes run outside the refresh queue
  (`syncWindowsOfApp`, the fill check) where a command's light session
  doesn't cancel them. So a command's pass could start and finish while an
  older one waited, and the old one then went on with what it had decided:
  hiding the windows of the workspace the user had just switched to. Every
  pass takes the next number; after each wait, a pass that isn't the
  newest returns (the newer one laid out everything from the current
  state), and the hide loop skips a workspace that came on screen.
  `hideInCorner` lives on `Window` so the fake suite runs it.

- **Closing and mouse resizing are fast too.** The same fast path handles a
  window closing, and asks the app again (40ms, 120ms) when it still lists
  the window it reported destroyed. A mouse resize runs ONE session at a
  time and keeps only the newest event for after it: each event used to
  cancel the session before it, so the neighbouring columns and rows were
  laid out only when the cursor paused.

- **One window-server list per refresh** (`windowLevelCache.swift`).
  After a full refresh has asked the apps, its popup check
  (`validateStillPopups`, a window level per popup) and its ghost check
  (`updateGhostWindows`) share one `CGWindowListCopyWindowInfo` of every
  window (`WindowServerListOfRefresh`, a task-local), and a window the
  list has no level for isn't asked about again in that refresh. The level
  cache is filled from the list of EVERY window, so a minimized or hidden
  popup has its level. It used to be rebuilt from the on-screen windows on
  every miss, so each off-screen popup rebuilt it on every refresh, and the
  ghost check listed every window again. Outside that scope (registration,
  the new-window fast path) each call asks afresh: the window server lists
  a new window late.

Symptom to recognise: mur ignores a window closing or a dragged window,
and then **any CLI command fixes it instantly** — because a command runs a
non-cancellable light session. That is never a layout bug; the layout code
is fine and never ran. `mur stacking-info` is itself such a poke, so it
destroys the evidence: measure window frames with System Events (or watch
the screen) instead of asking mur.

Window destruction is also subscribed on the **application** element, not
only per window (`MacApp`'s app-level handlers). `kAXUIElementDestroyed`
delivered to a dying window's own element is unreliable — for some apps it
never arrives, and the close then went unnoticed until an unrelated event
woke mur up.

## Going back to the previous window (`FocusStack.swift`)

mur keeps a **focus stack**: every window it focuses (`setFocus`) goes to
the top, and a closed window just drops out. **A close never moves focus by
itself**: focus goes where macOS and the closed window's workspace put it,
as in AeroSpace. Going back is the user's call: `focus-back-and-forth`
focuses the most recent window that still exists, other than the focused
one, on whichever workspace it is. After a close that is the window before
the closed one; pressed again, it flips back. Minimized and hidden windows
are skipped but stay in the stack. AeroSpace's version kept ONE previous
focus and failed once that window had closed.

Two earlier designs were wrong. Popping automatically to the previous window
on every close (#28) moved focus at another program's whim: macOS can't tell
a window the user closed from one another process closed (depot quitting an
app it reinstalls, a script, a crash). Telling them apart by the user's
input just before the close was only a guess, wrong whenever the user
happened to be typing. Don't bring either back.

## An app started in the background doesn't take focus (`BackgroundLaunch.swift`)

depot quits an app it reinstalls and reopens it with `open <bundle>`. The
app activates as it starts, and mur, which follows macOS's focus
(`updateFocusCache`), used to follow it onto its workspace, away from what
the user was doing. Now, for `BackgroundLaunch.grace` (10s) after such a
launch, and until the user clicks, mur declines that focus move: it stays
where it is and gives macOS's focus back to the focused window.

A launch counts as **background** when LaunchServices recorded no app that
asked for it (`parentASN`, as `lsappinfo` shows it: Dock, Spotlight, Finder,
Raycast, loginwindow are user launches) **and** the process's parent is
launchd, which is what `open` (depot, a script, a terminal), launchd and
login agents produce. An app run straight from a terminal (`just dev`) has
no `parentASN` either, but its parent is the shell, so it keeps focus. The
LaunchServices calls (`_LSASNCreateWithPid`, `_LSCopyApplicationInformation`)
are private, looked up with `dlsym`: a macOS without them makes the origin
unknown, and an unknown origin is followed as before. One trade-off:
`open -a X` typed in a terminal looks exactly like depot, so it doesn't
take focus either.

## Restore is workspace-aware

**Positions are saved as relative arrangements, not indices**
(`Arrangement.swift`, `~/.config/mur/arrangement.json`): per workspace, an
array of columns, each an array of window identities (app + normalised
title, plus cwd for terminals). Lane/slot numbers are rewritten by every
compaction, so a window remembered as "lane 4" came back wherever lane 4
happened to be. A closed window stays in the array as a **ghost**:
`Arrangement.merge` keeps the live screen as the truth and re-inserts each
ghost beside its old neighbours. A window of that app opening later (an
app restart) takes the ghost's spot synchronously at registration
(`takeGhostCell` → `StackingLayout.placeBeside`). Of an app's ghosts it
takes the one with its title, else the most alike, else the one closed
last (`Arrangement.bestGhost`, `ArrangedWindow.closedAt`, stamped by the
save that first finds the window gone); it used to take the first in
column order, and a reinstalled filemanager came back every time into
column 0, where an old untitled window of it had once been. An untitled
ghost of an app with a titled entry on the workspace is dropped: a
window caught before it had a title. The startup restore
`claimAll`s entries by identity, then terminal cwd, then app — **in passes
over the whole batch**, so every exact match is made before any app guess.
Claiming window by window let a Brave window whose tab title had changed
take, as its guess, the entry the other Brave window matched exactly, and
the two swapped workspaces. An app guess takes the entry whose title is most
alike (`Arrangement.bestTitleMatch`: shared words, ignoring words all the
app's entries have, like "Brave"), not the first in workspace-name order;
`ghostWorkspace` uses the same ranking. A renamed window (browser tab)
claims its app's ghost, so ghosts don't pile up.

**Each entry carries more than its identity** (`ArrangedWindow`'s
non-identity fields; `==` stays app + title + cwd):
- **pid + window id**: both survive mur's own restart, so `claimAll`'s first
  pass matches the very same window (`isSameWindow`) whatever its title has
  become. Titles alone mismatched retitled terminals and browsers.
- **`live`**: open at the last save, or a ghost. Every pass takes open
  entries before ghosts, and the cwd pass takes the most alike title: two
  terminals in one repo, rows of one column, used to take ghost entries of
  that cwd in other columns and come back as two columns.
- **`height`**: the row's slot weight, set back when every row of a column
  has one.
- **`key` + `relative`**: where every other window of the workspace was,
  seen from this one (`RelativeOffset`: two columns right, a row up in
  its column; lanes and slots, so rows and columns of each in portrait),
  by the other entry's `key`, a name each entry keeps for good (titles
  change and repeat). Every save rewrites the offsets between the windows
  on screen; what a window said of a ghost stays as it was when both were
  last open. A window coming back is placed against ALL of them
  (`RelativePosition.bestPlacement`): the spot putting the fewest on the
  wrong side, then keeping their distances closest. That covers a ghost in
  `merge`, `takeGhostCell`, and the restore (`placeRestoredGroup`, which
  places the group one window at a time among the windows already there).
  Anchoring on one neighbour, or ranking the restored windows into the
  free lanes, put a window right of or under the ones there whatever the
  others said. `ParkedCell` (unpark, `ClosedElsewhere`) goes through the
  same scoring (`placeRelative`), its lists read as offsets.
- **`claudeSession`** (terminals): the Claude Code conversation the
  window runs (`ClaudeSessions.swift`), claimed right after pid + window
  id. Terminals in one repo, often rows of one column, share app and cwd,
  and a relaunched one is titled "Claude Code" until the conversation
  renames it, so nothing else says which row is whose. A window is tied to
  its conversation by the `--resume <id>` its Ghostty process was started
  with, else by its title against the running conversations' titles
  (`~/.claude/sessions/<pid>.json` lists them; the title is the
  transcript's last `ai-title`), else as the one window and conversation
  left in its cwd. `terminal-sessions.json` saves the same id per window:
  it used to save the newest transcript of the cwd for every terminal
  there, and the relaunch started one terminal per cwd, so a column of two
  claude terminals came back as one. Now every saved conversation that
  isn't running is relaunched, and shells as many as the cwd is short.

**A late window is rebuilt with what was restored before it**
(`restoredThisRun`). While restore mode lasts, a batch for a workspace
re-places the windows already restored there too, all ranked by their
saved positions, so a slow window lands between its old neighbours or as
a row of its old column, not in a new column at the end. The old
`WindowMemory` / terminal-session spans are only the fallback for a window
the arrangement has never seen.

**The workspace on screen comes back first** (`LastWorkspace.swift`,
`~/.config/mur/workspaces.json`). The focused workspace and each monitor's
visible one are saved on every workspace / monitor focus change and before
quitting, and `restoreLastWorkspaces` shows them at startup BEFORE the
window scan, so the restore moves the other windows away from the user's
workspace instead of mur starting on the first one.

macOS has no workspaces to read back, so at startup **every** window is
registered into whichever workspace happens to be active. The workspace a
window belongs to therefore only exists in mur's own memory
(`WindowMemory` entries and `TerminalSession`s both store a workspace
name), and `runCoordinatedRestore` must move each window to its
remembered workspace. Any path that loses that name drops the window on
the active workspace — the "windows jump back to the first workspace"
bug. The three fallbacks all carry a workspace now:

- a terminal is identified by **cwd**, resolved through
  `resolveTerminalCwd` (never `window.cwd` alone): a session mur itself
  relaunched hasn't published `AXDocument` until its shell reaches the
  prompt (and one run with `-e claude`, as mur used to, never does). Adoption of a spawn record
  is sticky (written into `lastKnownTerminalCwd`) because several callers
  ask and the record is consumed once. The store keeps **one session per
  terminal window**, grouped by cwd — several terminals in one repo is
  normal, and a single slot per cwd restored them all into the same cell,
  stacking them as rows of one column on every restart. Within a cwd the
  **title** tells them apart (`pickTerminalSession`: same normalised title
  first, then the next unclaimed one in screen order), and each saved
  session is claimed at most once per run. Ghostty exposes no settable
  per-window metadata over AX (`AXIdentifier` is the same on every window);
  its AppleScript window ids look like pointers and aren't a stable handle;
- a title miss falls back to the app's remembered cells
  (`recallTiledByApp`), handed out **workspace-major** — ordering by cell
  alone interleaves workspaces, since every workspace has a lane 0;
- an unrecognised window with no cell left to hand out goes to
  `dominantWorkspace(appId:)` — where that app lives — instead of staying
  put. Restore mode only: a window opened later really is new, and belongs
  on the workspace the user is looking at.

Outside restore mode a window is **never** steered to a remembered
workspace — a window the user opens joins the workspace it opened on
(moving it made it vanish the moment it appeared). In restore mode, a
window that opened after the startup batch is steered only on a match that
names it (title / terminal session), never on the app-pool guess.

**A relaunched app's windows go back to their workspaces**
(`RelaunchedApps.swift`). `depot` quits an app it replaces and reopens it
with `open <bundle>`: the new process's parent is launchd, so every window
used to land on the focused workspace. mur records when each app quits
(`MacApp.destroy`); a window that app opens within `relaunchWindow` (10
min) registers on the workspace of its ghost in the arrangement
(`ArrangementStore.ghostWorkspace`): the ghost with the same title, else
the app's ghosts if they're all on one workspace. **A freshly launched
app counts too** (`isFreshLaunch`): a window within `freshLaunchSpan` (60s)
of its process starting goes to its ghosts' workspace however long ago the
app quit, whoever quit it and whether mur saw it go, up to as many windows
as it has ghosts (`ghostCount`). Only the 10 minutes after a quit used to
count, and an app reopened later piled up on the focused workspace. A
launch from a windowed process (`just dev` in a terminal) still follows
its parent. Only then is a window steered outside restore mode.

**A window closed on a workspace the user isn't on comes back there**
(`ClosedElsewhere.swift`). The user closes windows where they are, so a
tiled window that goes away on another workspace was closed by something
else: an app restarting, an update, a script. mur remembers its app (bundle
id, app name, binary name), pid, title, workspace, column, row and the
windows around it. A window that opens on the focused workspace within
`ClosedElsewhere.span` (10 min) goes back, at registration, if a close
matches:
- the app matches by bundle id or, when the id changed, by app name or
  binary name; the title by `matchingTitle` (accents folded, only letters,
  numbers and single spaces, trimmed);
- app and title beat either alone. The app alone (the title differs or
  isn't set yet) counts only once the closed window's process is gone: a
  new window of an app still running is the user's;
- one candidate is taken as is; among several, the best match, then the
  most recent close. Each close brings back one window.
It takes its old spot (`placeReturningWindow`): beside the windows that
were around it, else at its column and row by index. Only a window that
will tile takes a record: the type is read first, and a popup takes none
(`takeClosedElsewhereSpot`), since Brave's link-hover bubble, showing right
after Brave restarted, matched a closed Brave window on the app alone and
took its spot. A closed window can't be asked its title, so mur keeps the
last one it read (`lastKnownWindowTitles`, at registration and every state
save). The records are kept in `~/.config/mur/closed-elsewhere.json`,
written half a second after a close or a return (one write for an app
quitting with ten windows, not ten on the main thread) and at once when
mur quits (`flush`, beside `PreferredSizes`'), so a mur restarted in
between still knows them; records older than the span are dropped on load.

**A background launch has no time limit** (`BackgroundLaunchWindows`,
`isLaunchWindow`). A process no app asked for, with launchd as its parent
(`wasStartedInBackground`: depot, `open`, a script), isn't the user
opening a window: its first windows go back to its app's ghosts however
late they come, as many as the app had ghosts when the first one
registered. Later ones (⌘N) are the user's, and so are those of a
process started before this mur (`murStartedAt`). `open -a X` typed in a
terminal looks the same, and its windows go back too. The spans below
are left for launches the user made (Dock, Spotlight, Finder).

**Time away doesn't count** (`AwayTime.swift`). Those spans (a close
elsewhere's 10 minutes, a relaunch's 10 minutes, a fresh launch's 60s)
exist to tell a window coming back from one the user just opened, and
the user opens nothing while away: they count only time with the screen
unlocked, no screensaver and the displays awake (`WorkspaceEvent.away` /
`.back`, NSWorkspace's screen sleep and the distributed center's lock
and screensaver notifications). depot reinstalled filemanager under the
screensaver: its process started at 21:13, its window reached mur at
21:37 when the user was back, every span long past, and it opened on the
focused workspace.

**A window that raises its app's count is new, and stays where it opened**
(`AppInstanceCounts.swift`). Restore mode and a relaunched app both steer
windows mur is waiting for — and a ⌘N Ghostty window in a saved repo
matched a saved terminal by cwd just as well, and was moved off the
workspace it opened on. mur counts each app's windows (registration up,
`garbageCollect` down) and knows how many it waits for
(`expectedWindowCount`): the app's open entries in the arrangement during
restore, its peak count in the `quitSpan` (10s) before it terminated after a
relaunch. A window that brings the count above that is new: it skips the
relaunch steer and the restore's claim and stays in its cell. At or below,
it may be one coming back and is steered as before.

**Restore is a window of time, not one batch** (naru's `RESTORE_SETTLE`).
The coordinated restore is debounced 90ms, which catches every window that
already existed — but not the ones mur is *waiting* for: a terminal mur
relaunches takes seconds to map, a browser reopening tabs longer. So
restore mode stays on for `restoreSettle` (60s) and ends early once every
remembered window has been claimed (`unclaimedRestoreEntries`).
Nothing is saved while it lasts, so a move the user makes then — hotkey,
menu, CLI, drag (`movedByUser`) — ends it (`endRestoreMode`) and is saved
like any other; otherwise the next restart undid it. Quitting saves the
screen first (`persistWindowStateBeforeQuit`): a debounced save still
pending died with the process.

**A popup never runs the restore** (`needsCoordinatedRestore`), and a
batch with no window left in it runs only if it is the first
(`coordinatedRestoreHasWork`). Brave's hover bubble registers several
times a second, and each one used to save the window memory, restart the
persist ladder, lay out and refresh everything. `WindowMemory.save()`
writes only when an entry changed (an unchanged one's `lastSeen` date at
most daily), and `prune` keeps each app's `maxEntriesPerApp` (64) most
recently seen entries, none older than 30 days: every tab title a browser
ever had stayed in the file (1.9MB, half of it Brave). Version-4 files,
without dates, still load.

**A save sweep is never cancelled** (`CoalescingRunner`). A new request
cancels only the debounce wait; a sweep already running finishes and ONE
more follows, as the refresh loop does. A cancelled task reads every
`window.title` as "", and the cancelled sweep went on to save entries
keyed by a blank title, turning the arrangement's real entries into
ghosts. The sweep (`persistWindowStateNow`, `captureArrangement`,
`captureAllTerminalSessions`) still gives up before any save once
cancelled.

**Every move and resize is saved at once, without asking any app**
(`persistLayoutNow`, `persistLayoutSoon`). A move or a resize changes
where windows are, never what they are, so the window memory and the
arrangement are saved at the end of the main-actor turn that made it,
under what the last sweep read (`cachedWindowStateSnapshot`: the last
titles, cwds and Claude conversations): no Accessibility read, no Claude
scan. A save that would write the same bytes writes nothing (the
arrangement and the terminal sessions encode with sorted keys and
compare; the window memory writes only when an entry changed). The full
sweep follows `fullSweepAfterLayoutChange` (5s) after the last move, to
refresh titles and conversations, and terminal sessions are left to it:
saving a terminal without its conversation makes it a shell. The sweep
used to be the only save: one per burst of moves, 400ms later, with every
title read and the Claude scan (`pgrep`, `lsof`) each time, and no
arrangement at all when that scan missed its deadline. No database: the
state is a few hundred kilobytes of JSON, and the cost was never the
writing.

**A sweep reads each window once, and no app can hold it**
(`WindowStateSnapshot.swift`). `takeWindowStateSnapshot` reads every
title and every terminal's cwd ONCE, all apps at the same time, each app
bounded by `saveSweepAppDeadline` (1s) and an app the refresh found
unresponsive (`isUnresponsiveApp`) not asked at all; the Claude scan
(`~/.claude/sessions`, transcript titles, `pgrep`/`lsof`) runs once,
bounded by `saveSweepClaudeDeadline` (3s), and only when a terminal is
tiled. The window memory, the arrangement and the terminal sessions all
save from that snapshot. Each used to read every title again (3-4 AX
reads per window per sweep, every cwd 3 times, the Claude scan twice),
with no deadline: a hung app held the sweep, and quitting, which waits
for the sweep before `bringParkedWindowsBack`, stalled with it. A title
that wasn't read in time falls back to the last one read
(`lastKnownWindowTitles`); a window with neither is left out of the save,
never saved under a blank title. A Claude scan that misses its deadline
skips the arrangement and terminal-session saves for that sweep rather
than saving every terminal without its conversation.

**Windows macOS reopened at login are restored too** (`LoginRestore.swift`).
With "Reopen windows when logging back in", loginwindow relaunches the last
session's apps in a burst right after login, and mur, starting at login
alongside them, runs its first restore before their windows exist. Those
windows used to count as opened by the user (`openedLaterIds`): left on the
active workspace, never steered on an app-pool guess. A window whose app
launched within `loginBurst` (60s) of the console login (utmpx) is treated
as part of the startup batch instead, while restore mode lasts.

## Layout templates (`save-layout` / `open-layout`)

`mur save-layout <name>` writes a workspace as a template,
`~/.config/mur/layouts/<name>.toml` (`LayoutTemplate.swift`): columns with
their widths, rows with their share of the column, and per cell an app
bundle id plus a `launch` shell command that opens ONE new window of it.
`mur open-layout <name> [dir]` (`LayoutLaunch.swift`) takes the next empty
workspace, runs each `launch` in `dir` (also `$MUR_DIR`; the CLI sends its
cwd as `--cwd` because the server's is its own), and gives each new window
its cell. A template names no window, unlike `Arrangement`: it's what to
launch and where to put what appears. Paths under the base directory
are saved as `$MUR_DIR`.

- **A window is matched by bundle id at registration** (`claimTemplateCell`
  in `tryRegisterInStackingLayout`). Nothing else identifies it yet, so the
  windows of ONE app launch one at a time, each after the previous one
  appeared (or after 90s); different apps launch in parallel. Placed
  windows skip the coordinated restore (`templatePlacedIds`).
- **Placement is by rank**, not index (`placeFromTemplate`): arrival order
  is arbitrary and every `place()` compacts, so a window joins the lane
  holding its column below the rows above it, or opens a lane after the
  columns to its left. Sizes are reapplied after each one.
- **Launch guesses, each verified live:**
  - Ghostty: `--input='<cmd>'$'\n'`, which types the command into the
    user's own shell. Not `-e`: that opens a second surface as a tab beside
    the command's, and a command run in place of the shell has no shell
    integration (so mur can't read its cwd) and closes the window when it
    exits.
  - JetBrains IDEs and editors: `open -b <id> "$MUR_DIR"`. `open -n … --args
    <dir>` makes RustRover do nothing at all.
  - Chromium browsers: `--new-window <url>`, with the URL read over
    AppleScript. In a `tell` block, `tab` means the browser's tab class,
    not the tab character, so use `character id 9`. The AppleScript call needs
    `NSAppleEventsUsageDescription` in Info.plist: without it macOS refuses
    without asking.

## Restoring a claude session

A restored terminal is relaunched with `claude
--dangerously-skip-permissions --resume <session-id>` (restored
conversations skip the permission prompts), not a bare `--resume` — which opens the interactive session PICKER and leaves
every restored terminal sitting at a chooser. The id is resolved
(`claudeSessionId(forCwd:)`, ported from naru's `session/claude.rs`) from
`~/.claude/projects/<encoded-cwd>/<id>.jsonl`, newest transcript first,
where the encoding replaces every non-alphanumeric character with `-`.
That encoding is **lossy** (`/a/b` and `/a.b` both give `-a-b`), so a
candidate is confirmed against the `cwd` recorded inside the transcript
before its id is trusted. Transcripts run to megabytes; only a bounded
head is read.

**The command is typed into the user's shell, never run with `-e`**
(`terminalRelaunchArguments`): `open -na Ghostty.app --args
--working-directory=<cwd> --input='claude --resume <id>\n'`. Ghostty runs
an `-e` command without the user's shell, with the PATH of whoever ran
`open`, and mur started at login or from Finder has launchd's
(`/usr/bin:/bin:/usr/sbin:/sbin`): `claude` wasn't found, the surface
closed, that Ghostty instance quit, and after a forced restart not one
claude terminal came back. Started from a terminal (`just start`) mur had
the full PATH, which hid it. A conversation mur relaunched stays in
`terminal-sessions.json` until a window is seen running it
(`keepingRelaunched`): the first sweep after the restore rewrote each cwd
with only the terminals open there, so the failed relaunches were dropped
and the next restart had nothing left to restore.

**The command is typed once** (`RelaunchInput.swift`). A relaunch is a
Ghostty instance of its own, and its arguments are that instance's
configuration: given as `--input=<command>`, every window, tab or split
opened in it later (⌘N) typed `claude --resume <id>` again and resumed the
same conversation. The command goes in a private file
(`~/.config/mur/relaunch/resume-<id>.input`, passed as
`--input=path:<file>`), emptied once the conversation runs or after
`relaunchInputSpan` (120s), so later surfaces are plain shells in the same
directory. Emptied, never deleted while an instance names it: Ghostty
refuses a surface whose input path is missing. The file name keeps the
window tied to its conversation through the process's arguments.

## Window system seam: logic never calls macOS directly (`windowSystem/`)

Every window/OS operation mur performs goes through **one protocol,
`WindowSystem`** (`Sources/AppBundle/windowSystem/WindowSystem.swift`), and
the current implementation is the global `windowSystem`:
`RealWindowSystem` in the app (Accessibility, `CGWindowListCopyWindowInfo`,
`sysctl`, LaunchServices, AppKit), `FakeWindowSystem`
(`Sources/AppBundleTests/windowSystem/`) in the tests, installed by
`setUpWorkspacesForTests`. The rules:

- **Never call AX, `CGWindowList*`, `NSWorkspace`, `NSRunningApplication`,
  `sysctl`, `NSEvent` input state or private APIs from logic.** Ask
  `windowSystem`. A direct call is behaviour no test can reproduce.
- **Adding an OS operation means adding it in three places**: the protocol,
  `RealWindowSystem` (behaving exactly like the call it replaces), and
  `FakeWindowSystem`.
- **A real-world quirk gets modelled.** When a bug turns out to come from
  how macOS or an app behaves (an app refusing a size, a notification that
  never comes, an element that vanishes), model it in the fake, with a note
  saying where it was observed, add a fake-suite test reproducing the bug
  there, and, where a throwaway window can show the behaviour, a scenario
  in `WindowSystemScenarios` so the real suite checks the model against
  macOS.
- **Tests run against the fake first, then against the real machine.**
  `bash swift-test.sh` runs everything but `RealWindowSystemTest` (fast,
  deterministic, runs anywhere, the pipeline included); if that passes, it
  runs the real-OS suite with `MUR_REAL_SUITE=1`. That suite runs the same
  scenarios through `RealWindowSystem` and skips itself, saying why, unless
  the machine is compatible: an unlocked GUI session whose test process
  is trusted for Accessibility. Locked, the window server draws no new
  window: every scenario failed, so it skips (and the daemon itself waits
  for the unlock, `waitForScreenUnlock`, so a CLI that can't connect right
  after an install on a locked Mac is that, not a crash). A fake that no longer behaves like macOS fails it.
- **The real suite never touches the user's windows.** Its windows belong
  to `MurTestWindows` (an executable target), started per scenario from a
  temporary app bundle whose Info.plist says `LSBackgroundOnly`, and closed
  when it ends. It has to be background-only: started as a bare executable
  (a regular app) or as an `LSUIElement` accessory app, a mur daemon
  running on the machine registered it and tiled its test windows into the
  user's workspace. Check `~/Library/Logs/mur.log` for
  `com.mur.test-windows` after changing the helper.

What the fake models, each observed (details in `FakeWindowSystem.swift`):
a frame write is answered by the app before the call returns (clamped to
its minimum size, snapped down to its size steps); every change is echoed
later as `AXResized`/`AXMoved`, once per change (a size write keeping the
top-left posts no `AXMoved`; a snapping app posts `AXResized` twice; a
write that changes nothing posts nothing); a hung app fails every AX call
with `cannotComplete` while running and drawn, and before it fails a read
takes AX's messaging timeout (`answerDelay`, honoured by `TestWindow.title`); `AXUIElementDestroyed` on a
window's own element is unreliable, on the app element it always comes, and
a destroyed element names no window; Brave's hover bubble (`AXHelpTag`)
loses its element and gets a new one under the same window id; the window
server lists a new window only after Accessibility does; ghosts (drawn
transparent at 0×0, or not listed); minimized and hidden windows stay in
AX's list but leave the screen. Nothing happens on its own in the fake:
`settle()` is "a moment later".

**Animations play out on the fake as on the screen.** The animator's
clock (`WindowSystem.now`) and display frames (`startFrameTicker`) are on
the seam, so the real `WindowAnimator` springs drive the fake's windows
frame by frame on a clock the test moves (`advance(by:)`, 60 Hz;
`runAnimations()` to the end). A test reads a window halfway through its
move where the screen would show it. Each in-between frame is the real
write (`setAxFrameForAnimation`: one size, one position, in `sizeFirst`
order), answered by the app (minimum, steps) and echoed. An app applies
frames on its own thread at its own pace (`App.frameLatency`,
`onAppThread`, a newer frame cancelling one not yet applied, a full
`setAxFrame` cancelling it too), which is what the frame barrier waits
for. Without it, a test saw a window jump to its target, or not move at
all while a real display link ran on wall-clock time.

**Several apps, mur restarting, an app relaunching**
(`AppRelaunchOnFakeTest`). `TestApp(pid:bundleId:)` makes an app of its
own (one instance per pid for the whole run) and `TestWindow.new(app:title:)`
a window of it, so logic that tells apps apart (an app's ghosts, its
relaunch) runs on the fake. The scenarios save through the real sweep
(`persistWindowStateNow`), register as mur does
(`tryRegisterInStackingLayout`, `restoreWindowStateOnRegister`) and wait
for the coordinated restore (`coordinatedRestoreFinished`;
`resetCoordinatedRestoreForTests` between tests). Under the tests every
state file is under a directory of their own (`murStateDirectory`): the
window memory and terminal sessions pointed at `~/.config/mur`, so a test
running the restore read and wrote the user's. A complete refresh is not
started under the tests (`scheduleCancellableCompleteRefreshSession`): it
asks every app running on the machine, which is not behind the seam yet.

**Running applications are on the seam** (`RunningApp`, `runningApps`,
`runningApp(pid:)`, `frontmostApp`, `observeWorkspace`). `MacApp` holds a
`RunningApp`, never an `NSRunningApplication`; the refresh lists apps,
`getNativeFocusedWindow` finds the frontmost one and `GlobalObserver` hears
NSWorkspace's notifications (`WorkspaceEvent`) through it. The fake keeps
an app table: `addApp` (running before mur), `launchApp`, `quitApp` (its
windows close with it), `activateApp`, `hideApp`, each event delivered on
`settle()`. The real suite checks how an app is described and that it goes
when it quits (`anAppIsDescribedAndItsQuitIsSeen`); an app started as a
plain process has no `launchDate`, which the fake had wrong until it did.
NSWorkspace sends its app notifications only to an app, and the test
process is none, so their delivery isn't checked on the real machine.

**Known gaps — still direct, to migrate:**
- `MacApp`/`MacWindow`'s per-app AX threads (cached `AXUIElement`s,
  subscriptions, `AxSubscription`, the window-type heuristics on
  `AxUiElementMock`). They are stood in for one level up: `TestApp` /
  `TestWindow` replace them in the tests, and `TestWindow`'s frame, title,
  minimized and fullscreen state live in the fake, so a layout's writes
  meet the app's minimum size and steps.
- `GlobalObserver`'s global event monitors (`NSEvent`: mouse up, mouse
  moved).
- Screens: `NSScreen` behind `Monitor` (which has its own test monitor).
- Input posting (`MoveMouseCommand`'s `CGEvent`), hotkeys, menu bar
  (`NSWorkspace.open`).

## Linting: bugs only

`.swiftlint.yml` is a **bug detector, not a style guide**. Every rule in it
names something that can misbehave at runtime — a swallowed error, a leaked
observer, a comparison that's always true, a test that silently never runs —
and `strict: true` makes each one an error. Formatting is SwiftFormat's job
(`./format.sh` rewrites the code instead of complaining about it), so no
spacing / ordering / naming / line-width rule belongs in the lint config.
The bar for adding a rule: it must name a defect. Rules deliberately left
off (`force_cast`, `force_unwrapping`, `implicitly_unwrapped_optional`,
`async_without_await`, `optional_data_string_conversion`) are listed in the
file with the reason — don't re-add one without answering it.

`bash lint.sh` runs the whole gate: SwiftFormat → SwiftLint → **periphery**
(unused-code detection, also `--strict`). The pipeline runs all three too, in
slipway's Swift builder: periphery scans the index of the tests' build, with
the options in `.periphery.yml` (the one config, `lint.sh` reads it as
well), so dead code fails a pull request and slipway's Claude Code repair
gets to fix it. Periphery counts as part of the
bug set: dead code is code no test covers and no reader can trust. Two
fields carry `// periphery:ignore` with a reason — a Hashable key component
and an on-disk schema marker, both genuinely used, just not by a reader in
this codebase.

`fireAndForget { … }` (in `Common/util/commonUtil.swift`) exists because of
one of these rules: `Task { try await … }` parks whatever the body throws
in a result nobody reads. mur's convention is that `throws` carries only
`CancellationError`, so the helper ignores exactly that and logs anything
else. Pass `@MainActor in` where the `Task` it replaced inherited main-actor
isolation — the helper's body is `@Sendable`, so it starts nonisolated
otherwise.

## Installing (`just install`)

`just install` builds the debug bundle, installs it as
**`/Applications/Mur.app`** (`install-app.sh`), symlinks the CLI shipped
*inside* that bundle to `/usr/local/bin/mur`, and restarts the daemon
from the installed copy. So the app is launchable from Finder/Spotlight
and the CLI keeps working if the source tree moves.

`install-app.sh` assembles the bundle by hand from the SwiftPM products
(executable + Info.plist + signature + an `AppIcon.icns` built
with `sips`/`iconutil` — `actool` needs an Xcode IDE plugin host that is
often broken); `build-release.sh` is not used because it wants a codesign
certificate, a universal build and a clean worktree.

There is **one bundle**: `/Applications/Mur.app`, `com.mur.MurApp`, local
and released alike. `build-debug.sh` only leaves the products in `.debug/`
(`MurApp`, `mur`); the old `.debug/MurApp.app` (`bobko.aerospace.debug`,
signed ad hoc) was a second app with a second grant, lost at every
rebuild, and is gone. Until the grant exists, hotkeys register but the
commands they run do nothing. `just uninstall` removes the app and the CLI.

**A missing grant looks exactly like a broken layout engine.** With no
Accessibility, `mur list-windows --all` prints nothing, no window ever
tiles, and every hotkey is inert — nothing in that picture points at
permissions. Check the window list FIRST when mur "stops working": empty
means TCC, not layout. The confusing part is that launching the binary
from a terminal inherits *that terminal's* grant, so the same build works
from the shell and is dead when launched from Finder or launchd.

An ad-hoc signature has no stable designated requirement, so TCC keys the
grant to the binary's cdhash and every install would revoke it. So
`script/sign-app.sh` (called by `install-app.sh`) signs with `mur-dev` (or
`MUR_CODESIGN_IDENTITY`), a leaf issued by the homelab code-signing CA on
n5, and gives the bundle the **cask's own designated requirement**:
`identifier "com.mur.MurApp" and certificate root = H"<CA root>"`
(slipway/src/desktop.rs). A local install and a depot release are then the
same app to TCC, and one grant covers both. A leaf with codesign's default
requirement (`certificate leaf = …`) would survive rebuilds but lose the
grant at every switch between a local build and `depot sync`.
`just cert` (`script/issue-dev-cert.sh`) issues `mur-dev` on a new Mac, or
renews it: the key is made locally and n5 only signs the CSR (sudo there,
through the askpass dialog). It is good for 825 days; `sign-app.sh` warns
in the last 30. A renewed leaf keeps the grant, since the requirement names
the root.

When mur is untrusted the menu-bar item reads
`⚠️ mur: grant Accessibility` instead of the workspace list
(`updateTrayText`), because the old signal was a `print` that nobody sees
when the app was launched from Finder.

A release build without the grant **waits for it, never quits**
(`checkAccessibilityPermissions`): one prompt, the menu-bar warning, and
startup carries on the moment the grant arrives. The inherited AeroSpace
path reset the grant and quit, which raised a new prompt on every launch,
and its reset named `bobko.aerospace` rather than mur's bundle.

**Never call `NSApplication.terminate` from a main-actor task.** That task
is a main-queue block, `MurAppDelegate` replies to `.terminateLater` from
another one, and the nested run loop `terminate` spins never drains the main
queue from inside a main-queue block: mur hangs in `terminate`. Use
`terminateApp()`, which calls it from a run-loop block.

A **MurApp** entry in the Accessibility list is the old debug bundle
(`bobko.aerospace.debug`): remove it with the minus button in System
Settings → Privacy & Security → Accessibility (`tccutil` can't name a
bundle id once the bundle is gone).

## Hidden windows come back when mur stops (`HiddenWindows.swift`)

mur hides the windows of every workspace that isn't on screen by moving
them to a monitor's corner, with 1px left showing (`hideInCorner`). Only mur
knows they're there, so every way it stops has to put them back:

- **Signals** (`interceptTerminationSignals`): SIGTERM, SIGINT and SIGHUP,
  in every build. These are `pkill`, `brew upgrade` and ^C. A dispatch
  source on the main queue handles them, not a C signal handler, because the
  cleanup is async main-actor work. This used to cover only SIGINT and
  "SIGKILL" (which can't be caught), and only in debug builds, so a plain
  `kill` left every hidden window in its corner.
- **macOS quitting it** (logout, restart, shutdown, Quit):
  `MurAppDelegate.applicationShouldTerminate` answers `.terminateLater`
  until the windows are back.
- **What nothing can catch** (a crash, SIGKILL): at startup,
  `reclaimParkedWindow` moves any window found almost entirely off screen
  back into view. If its workspace isn't the visible one, the layout hides
  it again, this time remembering an on-screen spot.

`bringParkedWindowsBack` moves only the windows that are off screen, at
their own size. Windows already showing stay put. It is bounded per window,
in parallel, so one wedged app can't hold up the quit. (AeroSpace's version
moved *every* window to the screen centre at its last floating size, and
the first failing AX call aborted the loop.)

## Restarting the daemon after a build

`just install` builds, bundles, signs and restarts; `just restart` only
restarts. Both launch the app detached with `nohup` in a new session
(`just start`) — **not** with `open <bundle>` or a plain background job of
the shell: a path that keeps the app attached to the invoking shell session
breaks global hotkey registration, and the keybindings appear active but
never fire.
`run-debug.sh` runs the bare `.debug/MurApp` in the foreground, borrowing
the terminal's Accessibility grant: fine for a quick look, never for the
daemon you use.

## State files are private (`PrivateFiles.swift`)

`~/.config/mur` holds every window and tab title, terminal cwds and Claude
session ids, and `~/.config` is usually world-readable. So the directory is
0700 and its files 0600: every write under it goes through
`writePrivately` (a 0600 temp file renamed into place, so no 0644 moment),
and `tightenPrivateDirectory` narrows an older directory at startup. Never
write there with `Data.write(to:)` or `String.write(to:)`: they use the
umask's 0644.

## The daemon's log (`DaemonLog.swift`)

However mur is launched (`just start`, login, Finder, depot) its stdout and
stderr are `/dev/null`, so `redirectStderrIfDiscarded` points them at
`~/Library/Logs/mur.log` (`just logs` follows it; rotated to `.1` past 5MB).
It is created 0600 and never through a symlink: it holds window titles and
cwds. It used to be `/tmp/mur.log`, 0644 in a shared directory. Outside
startup mur logs every window that **joins a grid** (where, and why:
unparked, terminal, ghost cell, heuristic), **leaves its tile** (minimized,
hidden, fullscreen, closed) and every ghost parked or drawn again. A column
that keeps halving and filling is a window coming and going: these lines
say which one.

## No restart wrapper — mur handles its own failures

mur is **not** run under a crash-restarting supervisor (launchd
`KeepAlive`) and has no self-aborting main-thread watchdog. Both existed
briefly and the watchdog itself was the crash: its check closure was
written inside a `@MainActor` function, so Swift 6 treated it as
main-actor isolated and trapped in `dispatch_assert_queue` when it ran on
a global queue — 30s after every launch, which launchd turned into a
crash loop (and every relaunch of an ad-hoc-signed build re-raised the
Accessibility prompt). A restart loop also hides bugs instead of fixing
them. Failures are caught and handled inside mur: bound the wait
(`withAxDeadline`), log and carry on (`fireAndForget`), degrade instead of
trapping (e.g. `laneWeight` tolerating a short weights array).

## Building

Build with **`just build`** (or `just install`, which calls it). It strips
swiftly from `PATH` and unsets `TOOLCHAINS`, so the build runs on Xcode's
default Swift — currently 6.3.3, comfortably past the 6.2 the package
needs. `build-debug.sh` on its own routes `swift` through
`swiftly run swift`, which obeys the checked-in `.swift-version`
(`6.3.0`); swiftly has no toolchains installed here, so that path fails
with "doesn't match any of the installed toolchains".

Do **not** build with `TOOLCHAINS=org.swift.6200202509111a` (older advice
that used to live here, from when the default `swift` was 5.10). It works
in isolation, but the 6.2 modules it leaves in `.build` are then rejected
by the 6.3.3 compiler `just build` uses — "module compiled with Swift 6.2
cannot be imported" — and the only way out is `rm -rf .build`.

**Dependencies are `from:`, never `exact:`.** slipway's nightly bump
raises a `.package(url:, from:)` to the newest release no advisory names
and refreshes `Package.resolved` (which is what pins the build); it leaves
`exact:` alone, which is how the upstream AeroSpace pins went stale. The
pipeline builds with the Swift of the macOS SDK slipway mounts, so a
`.swift-version` here doesn't decide it.

`bash swift-test.sh` and `bash lint.sh` need the same treatment as
`just build`:

```bash
export PATH="$(echo "$PATH" | tr ':' '\n' | grep -v '/.swiftly/' | paste -sd: -)"
```
