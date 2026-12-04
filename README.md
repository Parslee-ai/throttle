# Throttle

A macOS menu bar app that shows how much of your Claude, Codex, and Antigravity
subscription limits you have left, across every account you own, at a glance.

Claude has a weekly window and a separate weekly window per top-tier model.
Codex has a weekly window plus occasional extra lanes. Antigravity reports named
quota pools with their window lengths, alongside per-model quota with no reported
window length. Throttle keeps those names and shows a duration only when the
provider reports one; it does not guess five-hour or weekly limits for model
quota. Every account stays in the menu bar.

The bar shows one account at a time: the provider glyph, the account's number,
and each window as a short tag with the percent left, such as
`1: WK 89% / FB 79%`. A window reads green, turns yellow at 20 % left
or less, and red when nothing is left. The bar rotates to the next account every
ten seconds, counting through the same numbers the window shows. Clicking opens
a window that lists every account, grouped by provider and numbered, with a
column per window: its name, the percent left, a bar, and when it resets. The
window follows the system's light or dark appearance. Double-click an account's
name, or choose **Rename…** from its menu, to give it a name of your own.

Throttle reads; it does not spend. Checking your limits never sends a prompt,
spends a token, or changes anything on your account. The one exception is a
banked limit reset: when an account has resets available, its row shows a
**Use reset** button, and Throttle spends one only after you click it and
confirm. An account may hold more than one kind of reset, such as a full reset
and a refill for one model; the row shows how many of each are left, and
Throttle spends the one you click. It then reads that account's limits again
and shows the provider's fresh numbers. If a Claude or Antigravity reset gets no
answer, you can retry it for ten minutes and the retry can never spend a second
one; after that, Throttle offers nothing until it has read the account again.

## Install

Download the latest `.pkg` from the
[Releases page](https://github.com/Parslee-ai/throttle/releases) and install it.
Throttle installs to `/Applications` and runs as a menu bar item with no Dock
icon and no main window.

### Notarized release

Double-click the `.pkg` and follow the installer. macOS verifies the signature
and notarization with Apple, and nothing else is needed.

### Unsigned release

Releases that are not signed need the quarantine flag cleared before macOS will
run them. Right-click → Open no longer works for this on macOS 15 and later, so
run these two commands instead:

```bash
xattr -dr com.apple.quarantine ~/Downloads/Throttle-<version>.pkg
sudo installer -pkg ~/Downloads/Throttle-<version>.pkg -target /
xattr -dr com.apple.quarantine /Applications/Throttle.app
```

Release notes say which kind of build a given release is.

## Updates

Click **Check for Updates** in the menu bar window. Throttle contacts GitHub
only when you click it, never on its own. If a newer release is out, click
**Install** and Throttle:

1. downloads that release's signed installer package from this repository's
   GitHub Releases,
2. verifies it: the exact size and SHA-256 checksum GitHub lists for it, a
   signature from the same developer as the copy of Throttle you are running,
   Apple's notarization, and that it is a Throttle package of exactly that
   version with no install scripts,
3. asks for your administrator password with the standard macOS prompt,
4. copies the package somewhere only the administrator can write, checks that
   copy all over again against the same exact bytes, product and version, and
   only then installs it,
5. relaunches.

If you cancel the password prompt, nothing changes and you can install again
later. If anything fails, the downloaded package is deleted and **Try Again**
starts over with a fresh download that is verified from scratch. Builds that
are not signed with a Developer ID (built from source, or unsigned releases)
cannot verify an update, so they say so; download new versions from the
Releases page instead.

## Adding accounts

Click the menu bar item, then **Add account**, and choose **Claude**,
**Codex**, or **Antigravity**. Throttle opens that provider's real login page in
your default browser. Sign in there, approve the request, and the account
appears in the list. There is no embedded web view and no password is ever typed
into Throttle.

You log in once per account. Throttle stores the resulting tokens in your
macOS Keychain and refreshes them on its own from then on. If a refresh ever
fails, the account stays in the list and shows a **Log in again** button rather
than disappearing or showing stale numbers as if they were current.

Add as many accounts as you like across any provider. Accounts are grouped by
provider. The **Reset time** sort menu sits in the title bar immediately left of
**Add account**: **ASC** (the default) puts earlier resets first; **DSC** puts
later resets first. Both use each account's earliest reported reset across all
displayed usage windows, including collapsed lanes and stale or elapsed cached
dates. Unknown reset times stay last in both directions, and ties retain saved
account order. Popup numbering and menu bar rotation follow the same order.
Changing direction fetches nothing and leaves saved account positions unchanged;
manual drag and Move up/down controls are not offered.

## What Throttle reads

Throttle reads these usage endpoints per account per poll:

| Provider | Endpoint |
| --- | --- |
| Claude | `https://api.anthropic.com/api/oauth/usage` |
| Codex | `https://chatgpt.com/backend-api/wham/usage` |
| Antigravity | `https://daily-cloudcode-pa.googleapis.com/v1internal:retrieveUserQuotaSummary` and `https://daily-cloudcode-pa.googleapis.com/v1internal:fetchAvailableModels` |

**These endpoints are undocumented.** None of the vendors publishes or supports
them; they can change shape or disappear without notice, and Throttle will show
an error on affected accounts until updated. This is the tradeoff for reading
subscription usage when no official API exists.

Claude requests identify as the Claude Code CLI (required for banked resets);
Antigravity requests carry an Antigravity client header and read model inventory
alongside a successful quota summary, or on its own when the summary is
unavailable or has no usable buckets. Both providers' client headers are
undocumented and may stop working.

Throttle polls every five minutes per account by default, never faster than
once a minute, and backs off when a provider asks it to. The ten-second menu bar
rotation reads cached data and never triggers a network request.

Nothing leaves your Mac except those usage reads, a per-launch profile read for
Claude and Antigravity, confirmed resets, OAuth token exchanges, and (only on
click) GitHub Releases update checks. Reset and project ids are never written to
disk. There is no analytics, crash reporting, or automatic update check.

## Building from source

Requires Xcode 26 or later and macOS 14 or later.

```bash
scripts/build.sh   # Release build -> build/Throttle.app
scripts/test.sh    # unit tests
```

There are no third-party dependencies. Everything is Apple frameworks.

A Debug build is a separate app as far as your Mac is concerned. Its bundle
identifier is `ai.parslee.throttle.dev`, so it keeps its own accounts (under
`~/Library/Application Support/Throttle Dev`), its own Keychain items and its
own settings, and never sees the accounts of an installed Throttle. It never
launches at login and never updates itself; both controls are disabled in it.

## License

MIT. See [LICENSE](LICENSE).
