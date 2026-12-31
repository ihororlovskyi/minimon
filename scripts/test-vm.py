#!/usr/bin/env python3
"""Tests what MiniMon does, in a disposable macOS VM: compares its readings with macOS and changes its settings.

  scripts/test-vm.py [--candidate WHAT] [--template NAME]

WHAT is a commit, a MiniMon.app or its ZIP; without it the last commit is built. Usually started by
`scripts/vm-test.sh functional`, which judges the report. Results go to build/vm/<time>-functional. Exit code: 0
everything passed, 1 a check failed, 2 nothing was started, 3 nothing failed but some checks could not run.
"""
import argparse
from pathlib import Path
import re
import shutil
import signal
import subprocess
import sys
import tempfile
import time

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parent / "vm"))
from tartvm import Failed, GUEST_DIR, Refused, Skipped  # noqa: E402
import vmtest  # noqa: E402

ROOT = Path(__file__).resolve().parent.parent
ESCAPE = 53
METRICS = ("CPU", "GPU", "RAM")
READINGS = ("CPU: ", "GPU: ", "RAM: ", "Swap used: ", "Uptime: ")
UNITS = {"bytes": 1, "byte": 1, "KB": 2 ** 10, "MB": 2 ** 20, "GB": 2 ** 30}
# Counts how often the icon changes its text in 12 seconds, while the load goes up and down.
CHANGES = '''cd {folder}
(for i in {{1..40}}; do
  yes > /dev/null & load=$!
  sleep 0.$((RANDOM % 3 + 1)); kill $load; wait $load 2>/dev/null; sleep 0.1
done) &
end=$((SECONDS + 12)); last=; changes=0
while (( SECONDS < end )); do
  now=$(./ui dump com.ihororlovskyi.minimon | grep -m1 '"AXMenuBarItem"')
  [[ "$now" != "$last" ]] && changes=$((changes + 1))
  last=$now
done
kill %1 2>/dev/null; pkill -x yes
echo $changes'''


def percent(app, metric):
  match = re.search(metric + r" (\d+)%", app.status())
  return int(match.group(1)) if match else None


def rows(app):
  """What the open menu says to VoiceOver, one text per row."""
  app.vm.press(app.bundle, "AXMenuBarItem", "")
  app.vm.wait_element(app.bundle, "AXMenuItem", "Quit MiniMon", 10)
  # A hidden row may stay in the tree of the menu, but it takes no place.
  texts = [item.get(key, "") for item in app.vm.elements(app.bundle) if item["h"] > 0 for key in ("label", "title", "value")]
  app.vm.ui("key", ESCAPE)
  return texts


def row(app, start):
  found = next((text for text in rows(app) if text.startswith(start)), None)
  if not found:
    raise Failed(f"the menu has no row {start!r}: {[text for text in rows(app) if text]}")
  return found


def choose(app, picker, item):
  """An item of a pop-up button in Settings."""
  app.settings()
  app.vm.press(app.bundle, "AXPopUpButton", picker)
  app.vm.press(app.bundle, "AXMenuItem", item)
  app.vm.wait_for(f"{picker} is {item}", lambda: app.vm.element(app.bundle, "AXPopUpButton", picker).get("value") == item)


def cpu(app):
  vm = app.vm
  cores = int(vm.run("sysctl -n hw.ncpu").text)
  vm.wait_for("a quiet VM", lambda: percent(app, "CPU") is not None and percent(app, "CPU") < 50, 180)
  quiet = percent(app, "CPU")
  load = vm.background(f"for i in {{1..{cores}}}; do yes > /dev/null & done; sleep 60; pkill -x yes")
  try:
    vm.wait_for("the icon shows the load", lambda: percent(app, "CPU") >= 90, 30)
    busy = percent(app, "CPU")
    in_menu = int(re.search(r"CPU: (\d+)% \(User \d+%, System \d+%\)", row(app, "CPU: ")).group(1))
    if in_menu < 90:
      raise Failed(f"the icon shows {busy}%, the menu {in_menu}%")
  finally:
    vm.run("pkill -x yes", check=False)
    load.kill()
  vm.wait_for("the load ends", lambda: percent(app, "CPU") < 50, 30)
  return f"{quiet}% quiet, {busy}% with {cores} busy cores, {in_menu}% in the menu, {percent(app, 'CPU')}% after"


def used_memory(vm):
  """The same sum as the app shows, from vm_stat."""
  text = vm.run("vm_stat").text
  size = int(re.search(r"page size of (\d+)", text).group(1))
  pages = sum(int(re.search(name + r": +(\d+)", text).group(1))
              for name in ("Anonymous pages", "Pages wired down", "Pages occupied by compressor"))
  return round(100 * pages * size / int(vm.run("sysctl -n hw.memsize").text))


def ram(app):
  vm = app.vm

  def agree():
    shown, real = percent(app, "RAM"), used_memory(vm)
    return (shown, real) if shown is not None and abs(shown - real) <= 3 else None

  before = vm.wait_for("the icon agrees with vm_stat", agree)
  level = {"1": "Normal", "2": "Warning", "4": "Critical"}[vm.run("sysctl -n kern.memorystatus_vm_pressure_level").text]
  text = row(app, "RAM: ")
  if f"Memory pressure: {level}." not in text or f"memory pressure {level}" not in app.status():
    raise Failed(f"macOS says {level}, the menu {text!r}, the icon {app.status()!r}")
  size = int(vm.run("sysctl -n hw.memsize").text) // 5
  holder = vm.background(f"/usr/bin/python3 -c 'import os, time; b = os.urandom(1 << 20) * ({size} >> 20); time.sleep(60)'")
  try:
    vm.wait_for("the icon shows more memory in use", lambda: percent(app, "RAM") >= before[0] + 10, 40)
    after = vm.wait_for("the icon agrees with vm_stat", agree)
  finally:
    vm.run("pkill -f os.urandom", check=False)
    holder.kill()
  return f"{before[0]}% and then {after[0]}%, vm_stat {before[1]}% and {after[1]}%, pressure {level}"


def swap(app):
  used = re.search(r"used = ([\d.]+)M", app.vm.run("sysctl -n vm.swapusage").text).group(1)
  text = row(app, "Swap used: ")
  number, unit = re.search(r"used: ([\d.,]+)\s(\w+)", text).groups()
  shown = float(number.replace(",", "")) * UNITS[unit] / 2 ** 20
  if abs(shown - float(used)) > max(1, 0.05 * float(used)):
    raise Failed(f"macOS uses {used} MB, the menu says {text!r}")
  return f"{text}, macOS {used} MB"


def uptime(app):
  text = row(app, "Uptime: ")
  shown = sum(int(number) * {"d": 1440, "h": 60, "m": 1}[unit] for number, unit in re.findall(r"(\d+)\s?([dhm])", text))
  real = int(app.vm.run("/usr/bin/python3 -c 'import time; print(int(time.clock_gettime(time.CLOCK_MONOTONIC_RAW) // 60))'").text)
  if abs(shown - real) > 1:
    raise Failed(f"macOS is up for {real} min, the menu says {text!r}")
  return f"{text}, macOS {real} min"


def counter(vm):
  """The counter the app reads, or None."""
  # Without check a command that failed would look like a missing counter.
  values = re.findall(r'"Device Utilization %"=(\d+)', vm.run("ioreg -r -c IOAccelerator -l").text)
  return max(map(int, values)) if values else None


def gpu(app):
  real = counter(app.vm)
  if real is None:
    raise Skipped("the graphics card of a VM has no counter of its load")
  shown = percent(app, "GPU")
  if shown is None or abs(shown - counter(app.vm)) > 20:
    raise Failed(f"macOS says {real}%, the icon {app.status()!r}")
  return f"{shown}%, macOS {real}%"


def gpu_missing(app):
  if counter(app.vm) is not None:
    raise Skipped("this VM has the counter, so nothing is missing")
  if "GPU Unavailable" not in app.status() or not row(app, "GPU: ").startswith("GPU: Unavailable"):
    raise Failed(f"the icon says {app.status()!r}, the menu {row(app, 'GPU: ')!r}")
  return "Unavailable in the menu bar and in the menu"


def look(app, visible, seconds=10):
  """The icon names the visible metrics and is as wide as they need."""
  width = -(-110 * len(visible) // 3)

  def right():
    item = app.vm.element(app.bundle, "AXMenuBarItem", "")
    names = [name for name in METRICS if name + " " in item.get("label", "")]
    # The system adds the same margins to every item.
    return names == list(visible) and (not visible or width <= item["w"] <= width + 20)

  try:
    app.vm.wait_for(f"the icon shows {visible}", right, seconds)
  except Failed:
    raise Failed(f"not {visible} in the menu bar: {app.vm.element(app.bundle, 'AXMenuBarItem', '')}")


def capture(app, item, name):
  """The pixels of an element."""
  return app.vm.run(f"screencapture -x -t bmp -R{item['x']},{item['y']},{item['w']},{item['h']} {GUEST_DIR}/{name}.bmp && "
                    f"cat {GUEST_DIR}/{name}.bmp").stdout


def difference(one, two):
  if len(one) != len(two):
    raise Failed(f"two pictures have different sizes: {len(one)} and {len(two)} bytes")
  return sum(a != b for a, b in zip(one, two)) / len(one)


def drawn_apart(chart, values):
  """VoiceOver says the same for a value and a chart, so only the picture tells them apart: a chart has to differ from the
  value by much more than two pictures of the value differ from each other."""
  noise = difference(*values)
  apart = min(difference(chart, value) for value in values)
  if apart < max(0.02, 2 * noise):
    raise Failed(f"the chart differs from the value in {apart:.1%} of the bytes, two values in {noise:.1%}")


def modes(app):
  def icon():
    # One width for all pictures: that of the three metrics. A wider number must not count as a chart.
    item = app.vm.element(app.bundle, "AXMenuBarItem", "")
    return capture(app, {**item, "w": 110}, "icon")

  for metric in METRICS:
    choose(app, f"Menu Bar: {metric}", "Value")
  # So the readings do not change between two pictures.
  choose(app, "Interval", "5 sec")
  look(app, METRICS)
  for metric in METRICS:
    others = [name for name in METRICS if name != metric]
    choose(app, f"Menu Bar: {metric}", "Off")
    look(app, others)
    app.vm.screenshot(f"modes-{metric}-off")
    choose(app, f"Menu Bar: {metric}", "Chart")
    look(app, METRICS)
    app.vm.screenshot(f"modes-{metric}-chart")
    chart = icon()
    choose(app, f"Menu Bar: {metric}", "Value")
    look(app, METRICS)
    values = icon(), icon()
    drawn_apart(chart, values)
  choose(app, "Interval", "1 sec")
  for metric in METRICS:
    choose(app, f"Menu Bar: {metric}", "Off")
  look(app, ())
  if app.status() != "MiniMon":
    raise Failed(f"with everything off the icon says {app.status()!r}")
  for metric in METRICS:
    choose(app, f"Menu Bar: {metric}", "Value")
  return "each metric as a value, a chart and hidden; all hidden leaves the icon"


def submenu(app):
  def pick(mode):
    """The three metrics have submenus with the same items. CPU is the first row, so its items are found first."""
    app.vm.press(app.bundle, "AXMenuBarItem", "")
    app.vm.wait_element(app.bundle, "AXMenuItem", "Quit MiniMon", 10)
    app.vm.press(app.bundle, "AXMenuItem", mode)

  pick("Off")
  look(app, ("GPU", "RAM"))
  pick("Value")
  look(app, METRICS)
  return "Off and Value in the submenu of CPU"


def period(app):
  for title, minutes in (("10 min", 10), ("1 hour", 60), ("5 min", 5)):
    choose(app, "Chart Period", title)
    app.vm.wait_for(f"the menu says {minutes} minutes",
                    lambda: f"Chart: {minutes} second peaks over {minutes} minutes." in row(app, "CPU: "), 15)
  return "10 min, 1 hour and 5 min, each in the row of CPU"


def interval(app):
  changes = {}
  for title in ("5 sec", "0.5 sec"):
    choose(app, "Interval", title)
    time.sleep(5)
    changes[title] = int(app.vm.run(CHANGES.format(folder=GUEST_DIR)).text.splitlines()[-1])
  choose(app, "Interval", "1 sec")
  # The first look counts as a change too.
  if changes["5 sec"] > 4 or changes["0.5 sec"] < 8:
    raise Failed(f"changes of the icon in 12 s: {changes}")
  return f"changes of the icon in 12 s: {changes}"


def tile(app):
  return next((item for item in app.vm.elements("com.apple.dock") if item["role"] == "AXDockItem" and item.get("title") == "MiniMon"), None)


def picture(app):
  return capture(app, app.vm.wait_for("the icon in the Dock", lambda: tile(app)), "tile")


def dock(app):
  # The Dock keeps the plain icon of an app that left it among the recent ones, which is no work of the app.
  app.vm.run("defaults write com.apple.dock show-recents -bool false && killall Dock")
  app.vm.wait_for("the Dock", lambda: app.vm.elements("com.apple.dock"), 30)
  if tile(app):
    raise Failed("the icon is in the Dock before it was switched on")
  # A chart with nothing in it looks the same for every metric.
  app.vm.run("for i in {1..4}; do yes > /dev/null & done; sleep 20; pkill -x yes", check=False)
  app.switch("Show in Dock", True)
  pictures = {}
  for title in ("CPU", "RAM", "GPU", "All"):
    choose(app, "Dock Icon", title)
    time.sleep(2)
    pictures[title] = picture(app)
    app.vm.screenshot(f"dock-{title}")
  for first, second in (("CPU", "RAM"), ("RAM", "GPU"), ("GPU", "All"), ("CPU", "All"), ("CPU", "GPU"), ("RAM", "All")):
    different = difference(pictures[first], pictures[second])
    if different < 0.02:
      raise Failed(f"the pictures of {first} and {second} differ in {different:.1%} of the bytes")
  app.switch("Show in Dock", False)
  app.vm.wait_for("the icon leaves the Dock", lambda: not tile(app))
  return "CPU, RAM, GPU and All each have a picture of their own; switched off, the icon leaves"


def enabled(app):
  app.menu("Enabled")
  app.vm.wait_for("the icon says off", lambda: app.status() == "MiniMon, off")
  shown = [text for text in rows(app) if text.startswith(READINGS)]
  if shown:
    raise Failed(f"the menu still shows {shown}")
  app.menu("Enabled")
  app.vm.wait_for("a new reading", lambda: percent(app, "CPU") is not None)
  missing = [start for start in READINGS if not any(text.startswith(start) for text in rows(app))]
  if missing:
    raise Failed(f"switched on again, the menu has no {missing}")
  return "off: no readings; on: they come back"


def updates(app):
  vm = app.vm
  address = vm.run("curl -fsS -o /dev/null -w '%{redirect_url}' https://github.com/ihororlovskyi/minimon/releases/latest").text
  tag = address.rsplit("/", 1)[1]
  latest = [int(part) for part in tag.lstrip("v").split(".")]
  info = vmtest.app_info(vm, app)
  own = [int(part) for part in info["CFBundleShortVersionString"].split(".")]
  # A release candidate is older than the release of the same number.
  expected = (f"MiniMon {tag} is ready to install." if own < latest or (own == latest and "AppPrerelease" in info)
              else "This version is newer than the latest stable release." if own > latest else "MiniMon is up to date.")
  app.menu("Check for Updates…")

  def answer():
    texts = [item.get("value", "") for item in vm.elements(app.bundle) if item["role"] == "AXStaticText"]
    if any("limiting requests" in text for text in texts):
      raise Skipped("GitHub limits the requests of this network")
    return next((text for text in texts if text == expected), None)

  return vm.wait_for(f"the answer {expected}", answer, 30)


def restart(app):
  choices = {"Menu Bar: CPU": "Chart", "Menu Bar: GPU": "Off", "Menu Bar: RAM": "Value", "Interval": "2 sec",
             "Chart Period": "15 min", "Dock Icon": "RAM"}
  for picker, item in choices.items():
    choose(app, picker, item)
  app.switch("Show in Dock", True)
  text = vmtest.restart(app.vm, app)
  look(app, ("CPU", "RAM"))
  app.vm.wait_for("the icon in the Dock", lambda: tile(app))
  app.settings()
  kept = {picker: app.vm.element(app.bundle, "AXPopUpButton", picker).get("value") for picker in choices}
  if kept != choices:
    raise Failed(f"chosen {choices}, after the restart {kept}")
  return text + "; every choice stays"


def build(commit, work):
  """The app of a commit, ad-hoc signed, from a private copy, so edits made meanwhile cannot get in."""
  source = work / "source"
  known = subprocess.run(["git", "-C", str(ROOT), "rev-parse", "--verify", "--quiet", commit + "^{commit}"], capture_output=True)
  if known.returncode:
    raise Refused(f"{commit} is no commit, no .app and no ZIP")
  sha = known.stdout.decode().strip()
  print(f"Building {sha[:7]}", flush=True)

  def step(*command):
    result = subprocess.run(command, capture_output=True)
    if result.returncode:
      raise Refused(f"{' '.join(command)}\n{(result.stdout + result.stderr).decode(errors='replace')[-2000:]}")

  step("git", "clone", "--quiet", "--no-checkout", str(ROOT), str(source))
  step("git", "-C", str(source), "checkout", "--quiet", "--detach", sha)
  version = re.search(r'MARKETING_VERSION: *"?([0-9.]+)', (source / "project.yml").read_text())
  if not version:
    raise Refused(f"{sha[:7]} has no MARKETING_VERSION in project.yml")
  step(str(source / "scripts/build-release.sh"), version.group(1))
  return source / "build/export/MiniMon.app"


def ready(app):
  app.open()
  # A new installation hides RAM.
  choose(app, "Menu Bar: RAM", "Value")
  return app.authorize()


def test(report, vm, app, archive):
  report.check("install", "the candidate", lambda: vmtest.install_candidate(vm, app, archive))
  report.check("ready", "the icon shows readings", lambda: ready(app), ["install"])
  for name, title, body in (
    ("cpu", "CPU under load", cpu),
    ("ram", "RAM and memory pressure", ram),
    ("swap", "Swap", swap),
    ("uptime", "Uptime", uptime),
    ("gpu", "GPU load", gpu),
    ("gpu-missing", "a missing GPU counter", gpu_missing),
    ("modes", "Value, Chart and Off in Settings", modes),
    ("submenu", "the modes in the menu", submenu),
    ("period", "Chart Period", period),
    ("interval", "Interval", interval),
    ("dock", "Show in Dock", dock),
    ("enabled", "Enabled switch", enabled),
    ("updates", "Check for Updates", updates),
    ("restart", "choices after a restart of macOS", restart),
  ):
    report.check(name, title, lambda: body(app), ["ready"])


def main():
  parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
  parser.add_argument("--candidate", default="HEAD", metavar="WHAT", help="a commit, an .app or its ZIP")
  parser.add_argument("--template", default=vmtest.App.template, metavar="NAME", help="the clean VM, only ever cloned")
  args = parser.parse_args()
  args.profile, args.wait = "clean", 0
  signal.signal(signal.SIGTERM, lambda *_: sys.exit(143))
  output = ROOT / "build/vm" / time.strftime("%Y%m%d-%H%M%S-functional")
  output.mkdir(parents=True)
  work = Path(tempfile.mkdtemp(prefix="vmtest."))
  try:
    vmtest.check_host(args.template)
    if Path(args.candidate).suffix not in (".app", ".zip"):
      args.candidate = build(args.candidate, work)
    vm, app, report, archive, template = vmtest.start(args, output, work)
    with vmtest.disposable(vm, report, template):
      test(report, vm, app, archive)
    return vmtest.finish(report, output)
  except Refused as reason:
    print(f"Not started: {reason}", file=sys.stderr)
    if not any(output.iterdir()):
      output.rmdir()
    return 2
  finally:
    shutil.rmtree(work, ignore_errors=True)
    shutil.rmtree(output / ".tools", ignore_errors=True)


if __name__ == "__main__":
  sys.exit(main())
