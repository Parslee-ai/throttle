# Detail window: account rows and usage bars

Clicking the menu bar item opens a 1000-point-wide window headed `Throttle` with
a right-aligned Reset time sort control immediately left of `Add account`.
Its only options are `ASC` (default) and `DSC`, with the current direction visible.
With no accounts it says `No accounts yet` and explains how
to add one. With accounts it lists them grouped by provider and numbered, each row
with a column per window: its name, the percent left, a bar, and when it resets,
plus the plan, an actions menu, and a state when something is wrong (signed out,
rate limited, error, stale). The footer shows when it last updated and holds the
update button, `Refresh all`, Settings and Quit. It follows light and dark mode.

## Sub-features

- `window-open` opens from the menu bar item and closes when Throttle loses focus.
- `window-empty` shows the empty state and `Not updated yet` with no accounts.
- `window-footer` shows the update button (disabled in Debug), Refresh all,
  Settings and Quit.
- `window-rows` groups accounts by provider, numbers them, and draws one column
  per reported window.
- `window-bars` colors each bar and percent by band, and shows the reset time.
- `window-order` offers only ASC and DSC in the header. ASC sorts earliest
  first; DSC reverses the same minimum reported reset across all displayed
  windows, including collapsed lanes. Unknown dates stay last in both directions,
  ties retain saved account order, and stale or elapsed cached dates count.
  Popup numbers and menu rotation agree. Neither direction offers Move up/down
  or row drag/drop. The accessible label is `Reset time sort`, with `ASC` or
  `DSC` in its value; Help explains both directions and unknowns-last.
- `window-model-quota` preserves named scopes and reported durations. Unknown-duration
  model quotas show the model name without an invented hour/day label; exhausted
  model lanes precede healthy model lanes. Repeated scopes in the bar include
  their duration tags. The existing grid wraps the readings without a new screen.
- `window-states` shows signed-out, forbidden, rate-limited, error and stale rows.

## How to get to it (user POV)

- Click the Throttle item in the menu bar.

## Driving it with throttle-verify

Preconditions:

- Baseline preconditions from `README.md`; doctor exits 0.

- **Open and record (live).** Click the item. Run `$S window empty-state`.
  `empty-state.txt` lists `AXStaticText | name=Throttle`,
  `AXMenuButton | name=Add account`, `name=No accounts yet`, the sentence that
  starts `Use “Add account”`, `name=Not updated yet`, and four buttons whose help
  is `Not available in a development build` (enabled=false), none (Refresh all),
  `Settings`, `Quit Throttle`. It ends `windows open at end: 0`. With Screen
  Recording granted, `empty-state.png` shows the same window.
- **Rows, bars and states (hosted view).** Run `$S snapshots`. Check:
  `popup-dark.png` / `popup-light.png` (five Claude and three Codex accounts,
  grouped and numbered), `popup-states-*` (stale, signed out, forbidden, rate
  limited, error), `popup-wrap-*` (more windows than fit, lanes),
  `popup-claude-above-codex-*` and `popup-parsed-claude-*` (real parsed payloads
  share the first column), `popup-three-providers-*` (Claude, Codex, and
  Antigravity rows with windows, lanes, and banked reset kinds), `popup-eight-*`
  and `popup-scrolling-*` (long lists), `panel-development-*` (the Debug footer).
- **Ordering (live, independent verifier).** Use only authorized Debug accounts.
  Confirm the compact control sits immediately left of Add account and exposes
  exactly ASC and DSC, a visible current selection, accessible label/value and
  help. Select each direction and compare row numbering with menu bar rotation.
  Expand collapsed lanes to check each account's earliest reported datetime;
  include stale/elapsed, ties and unknown dates when available, otherwise report
  those cases as synthetic only. Unknown dates stay last even in DSC. Check that
  Move up/down is absent and dragging cannot reorder in either direction. Confirm
  a normal cache update recomputes order without changing the active account.
  Select DSC, quit and relaunch the Debug app, and confirm DSC persists; restore
  ASC afterward. Do not fetch merely to test selection; observe that selection
  causes no request. A hosted fixture is not live header/order proof.
- **Proof.** The live record and PNG for the empty state; the named hosted PNGs
  for rows. `ColorsTests`, `FormattingTests` and `AccountOrderTests` assert the
  bands, labels and order the PNGs show.

## Gotchas

- The window closes as soon as another app becomes active, including between two
  `osascript` calls. Open, act and record in one call, as the helper does.
- Footer buttons have no accessible name. Use `help`; `Refresh all` has none.
- A Settings panel left open stays open the next time the window opens. The
  helper dismisses it first and notes that in the record.
- `Refresh all` with no accounts sends nothing, but with accounts it reads every
  provider. Do not click it on an instance that has accounts.

## Antigravity model quota Refresh proof

When explicitly authorized, use only existing isolated development accounts and
Interceptor with the test-profile preflight and exact development PID. Click the
real Refresh all footer control after the cadence/backoff horizon allows it.
Capture only that app window privately, view it, and check named model readings
including depleted quota alongside scoped reported-duration summary windows.
Do not spend a reset, inspect credentials or copy release stores. Unknown-duration
inventory is not proof of weekly/five-hour parity with the official client.
`AntigravityLiveQuotaTests` and `AntigravityInventoryRefreshTests` cover the
parser, paired provider reads, durable cache and actual AppModel Refresh seams;
fixture renders never replace the real-account observation.
