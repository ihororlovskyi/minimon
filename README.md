<img src="assets/AppIcon.svg" width="96" alt="Minimon chip icon">

# Minimon

Minimon shows CPU, GPU and RAM usage in the menu bar on Apple Silicon Macs running macOS 14 or later.

## Install Minimon

### Homebrew (recommended)

```sh
brew tap ihororlovskyi/tap
brew trust --cask ihororlovskyi/tap/minimon
brew install --cask ihororlovskyi/tap/minimon
```

Keep using Homebrew for updates and removal:

```sh
brew upgrade --cask minimon
brew uninstall --cask minimon
```

### Command-line installer (without Homebrew)

Quit Minimon first. Choose one command below. The script uses the system Ruby
on macOS, needs write access to Applications and runs without sudo. Review
[install.sh](install.sh) before running it.

```sh
installer=https://raw.githubusercontent.com/ihororlovskyi/minimon/main/install.sh

curl -fsSL "$installer" | sh -s -- install
curl -fsSL "$installer" | sh -s -- install 0.0.8
curl -fsSL "$installer" | sh -s -- update
curl -fsSL "$installer" | sh -s -- uninstall
curl -fsSL "$installer" | sh -s -- --help
```

If the download fails, the pipe runs nothing but still exits with 0. In your own
scripts, save the file first: `curl -fsSLo install.sh "$installer" && sh install.sh`.

With no arguments the script installs the latest stable release, unless the
installed version is the same or newer. An exact
version (with or without the leading v) can also downgrade. Update installs
the latest stable version if missing or newer. Open Minimon from Applications
after installation. Uninstall removes only `/Applications/minimon.app` and
keeps preferences and permissions. The installer refuses Homebrew receipts
for Minimon, SysBar and ChipBar.

The script checks the ZIP against the GitHub release asset SHA-256, verifies
the staged bundle ID, version and code signature, then swaps it into place.
The digest checks download integrity. The ad hoc signature does not verify
publisher identity.

### Manual download

You can also download the ZIP from [GitHub Releases](https://github.com/ihororlovskyi/minimon/releases/latest), extract it, and move `minimon.app` to Applications. For manual downloads, verify the ZIP's SHA-256 against the release page before opening it.

Minimon is ad hoc signed and is not notarized. If macOS blocks the first launch, follow [Apple's instructions](https://support.apple.com/guide/mac-help/mh40616/mac) and approve it only if you trust the download.

Choose **Check for Updates…** to compare your version with the latest stable GitHub release. Minimon only checks when asked. If a newer version is available, you can open its release page. Minimon never downloads or installs updates.

### Moving from SysBar

Quit SysBar before launching Minimon. Minimon copies its refresh interval and visibility settings once, preserving any Minimon settings you already have. If you used Launch at Login, turn it off in SysBar and enable it in Minimon.

Homebrew now uses the `minimon` cask name. Run `brew update` if your tap still lists `sysbar`.

## Read the charts

Open the menu for the last five minutes of system-wide CPU usage, GPU usage and memory pressure. Each segment shows the highest sample in five seconds, with the newest on the right. The text shows the latest reading. Unfilled segments indicate missing samples, including time before launch. History stays in memory.

- **RAM** shows memory usage. The number is the current percentage of RAM in use. The chart shows the highest macOS memory pressure in each five-second interval. Green means Normal, amber means Warning and red means Critical. Heights represent these three states. Missing readings leave gaps. The percentage stays neutral when macOS reports normal or unavailable memory pressure. Yellow indicates a warning and red indicates critical pressure. High usage alone does not trigger a warning.
- **Swap** shows the amount of swap currently in use. Its optional menu bar indicator rounds to whole GB and is off by default. A dash means the reading is unavailable.
- **CPU** shows total utilization across all cores, even when the menu bar hides CPU or the Dock shows RAM. Green represents User (including nice time) and red represents System. Both layers come from the same peak sample. The first reading needs two samples. Missing readings leave gaps.
- **GPU** uses the utilization counter supplied by the graphics driver. A blue baseline indicates a measured zero. Missing counters show “Unavailable” in the menu and a dash in the menu bar.

Click the CPU, GPU, RAM or Swap row to toggle its menu bar indicator. The rows and graphs stay visible regardless of the checkmarks. Choose an interval from 0.5 to 5 seconds.

## Show a live metric in the Dock

Open **Settings…** from the Minimon menu and enable **Show in Dock**. Choose **CPU**, **GPU** or **RAM** to display one graph. The Dock icon has no text. Read the exact percentage in the menu. A gray slashed circle indicates that the selected history has no available samples. The Dock follows the refresh interval even when its metric is hidden in the menu bar.

CPU stacks System (red) and User (green). GPU shows a cyan line with a shaded area. Both cover the last 80 seconds of five-second peaks. The RAM icon shows five minutes of macOS memory pressure, with green, amber and red for Normal, Warning and Critical. On narrow tiles each pixel shows the highest pressure recorded in its interval. A previous spike stays in the history even after the current reading returns to Normal.

The Dock icon starts off. Minimon remembers both the switch and the selected metric across launches.

See [CHANGELOG.md](CHANGELOG.md) for release notes.
