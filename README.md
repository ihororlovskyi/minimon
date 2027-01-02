<img src="assets/AppIcon.svg" width="96" alt="MiniMon icon: a chart line shaped like the letter M in a chip on blue glass">

# MiniMon

MiniMon shows CPU, GPU and RAM usage in the menu bar on Apple Silicon Macs running macOS 14 or later.

## Install

```sh
brew tap ihororlovskyi/tap
brew trust --cask ihororlovskyi/tap/minimon
brew install --cask ihororlovskyi/tap/minimon
```

<details>
<summary>Update</summary>

```sh
brew update && brew upgrade --cask minimon
```

</details>

<details>
<summary>Uninstall</summary>

```sh
brew uninstall --cask minimon
```

</details>

### Command-line installer (without Homebrew)

The script uses the system Ruby on macOS, needs write access to Applications and
runs without sudo. Review [install.sh](install.sh) before running it. Quit
MiniMon first.

```sh
curl -fsSL https://raw.githubusercontent.com/ihororlovskyi/minimon/main/install.sh | sh -s -- install
```

<details>
<summary>Update, a specific version and help</summary>

```sh
installer=https://raw.githubusercontent.com/ihororlovskyi/minimon/main/install.sh

curl -fsSL "$installer" | sh -s -- update
curl -fsSL "$installer" | sh -s -- install 0.0.8
curl -fsSL "$installer" | sh -s -- --help
```

With no arguments, `install` and `update` install the latest stable release if
MiniMon is missing or older. A release candidate counts as older than the stable
release of the same number and is replaced. An exact version (with or without
the leading v) can also downgrade.

</details>

<details>
<summary>Uninstall</summary>

```sh
curl -fsSL https://raw.githubusercontent.com/ihororlovskyi/minimon/main/install.sh | sh -s -- uninstall
```

Removes only `/Applications/MiniMon.app` and keeps preferences and permissions.

</details>

If the download fails, the pipe runs nothing but still exits with 0. In your own
scripts, save the file first. Open MiniMon from Applications after
installation. The installer refuses Homebrew receipts for MiniMon, SysBar and
ChipBar.

The script checks the ZIP against the GitHub release asset SHA-256, verifies
the staged bundle ID, version and code signature, then swaps it into place.
The digest checks download integrity. The ad hoc signature does not verify
publisher identity.

### Manual download

You can also download the ZIP from [GitHub Releases](https://github.com/ihororlovskyi/minimon/releases/latest), extract it, and move `MiniMon.app` to Applications. For manual downloads, verify the ZIP's SHA-256 against the release page before opening it.

MiniMon is ad hoc signed and is not notarized. If macOS blocks the first launch, follow [Apple's instructions](https://support.apple.com/guide/mac-help/mh40616/mac) and approve it only if you trust the download.

### Check for updates

Choose **Check for Updates…** to compare your version with the latest stable GitHub release. MiniMon only checks when asked. The result appears in the same window, and MiniMon never downloads or installs anything on its own.

When a newer version exists, **View Release on GitHub** opens its page and **Run in Terminal** shows the update command for your copy: Homebrew or the command-line installer. If iTerm is your default terminal, the command is placed at its prompt without Return, and macOS asks once to let MiniMon control iTerm. With other terminals, use **Copy Command** and **Open Terminal**. Clicking **Run in Terminal** again brings that terminal forward and does not prepare the command twice until you check again. You always start the command yourself. **About MiniMon** also shows the update found by the last check.

### Moving from SysBar

Quit SysBar before launching MiniMon. MiniMon copies its refresh interval and visibility settings once, preserving any MiniMon settings you already have. If you used Launch at Login, turn it off in SysBar and enable it in MiniMon.

Homebrew now uses the `minimon` cask name. Run `brew update` if your tap still lists `sysbar`.

## Read the charts

Open the menu for the recent history of system-wide CPU usage, GPU usage and memory pressure. It covers five minutes by default. Choose 5, 10, 15, 20 or 30 minutes or 1 hour as **Chart Period** in Settings. Every chart has 60 segments, so one segment covers 5 seconds in the five-minute view and one minute in the one-hour view. Each segment shows its highest sample, with the newest on the right. The text shows the latest reading. Unfilled segments indicate missing samples, including time before launch. MiniMon always keeps the last hour in memory, so a longer period shows earlier samples at once. History starts over when the app restarts.

- **RAM** shows memory usage. The number is the current percentage of RAM in use. The chart shows the highest macOS memory pressure in each segment. The height is the amount of pressure, as in the Memory Pressure graph of Activity Monitor. Green means Normal, amber means Warning and red means Critical. Missing readings leave gaps. The percentage stays neutral when macOS reports normal or unavailable memory pressure. Yellow indicates a warning and red indicates critical pressure. High usage alone does not trigger a warning.
- **Swap** shows the amount of swap currently in use.
- **Uptime** shows the time since the last restart, including sleep.
- **CPU** shows total utilization across all cores, even when the menu bar hides CPU or the Dock shows RAM. Green represents User (including nice time) and red represents System. Both layers come from the same peak sample. The first reading needs two samples. Missing readings leave gaps.
- **GPU** uses the utilization counter supplied by the graphics driver. A blue baseline indicates a measured zero. Missing counters show “Unavailable” in the menu and a dash in the menu bar.

**Enabled**, under About in the menu and first in Settings, switches the readings on and off. While it is off, the menu bar shows a small gray MiniMon icon and the charts are not recorded.

Point at **CPU**, **GPU** or **RAM** in the menu and choose how it appears in the menu bar. The same choice is under **Menu Bar** in Settings. New installations show CPU and GPU and hide RAM. **Value** shows the current percentage, **Chart** draws the same live history as in the menu edge to edge for the chosen **Chart Period**, and **Off** hides the metric. With all three off, a small MiniMon icon keeps the menu within reach. Choose an interval from 0.5 to 5 seconds under **History**.

## Show a live metric in the Dock

Open **Settings…** from the MiniMon menu and enable **Show in Dock**. Choose **CPU**, **GPU** or **RAM** to display one graph, or **All** to stack the three graphs in one square. The Dock icon has no text. Read the exact percentage in the menu. A gray slashed circle indicates that the selected history has no available samples. With **All**, a graph without samples stays black. The Dock follows the refresh interval even when its metric is hidden in the menu bar.

Thin lines divide the graphs. CPU stacks System (red) and User (green). GPU shows a cyan line with a shaded area. The RAM icon shows the amount of macOS memory pressure, with green, amber and red for Normal, Warning and Critical. On narrow tiles each pixel shows the highest pressure recorded in its interval. All Dock graphs follow **Chart Period**. A previous spike stays in the history even after the current reading returns to Normal.

The Dock icon starts off. MiniMon remembers both the switch and the selected metric across launches.

## Test it in a VM

`scripts/vm-test.sh run` installs, updates, restarts, removes and reinstalls MiniMon in a macOS VM, and `scripts/vm-test.sh functional` compares its readings with macOS there. Both need [Tart](https://tart.run) and leave your Mac alone. The setup and the meaning of the results are in [scripts/vm/README.md](scripts/vm/README.md).

See [CHANGELOG.md](CHANGELOG.md) for release notes.
