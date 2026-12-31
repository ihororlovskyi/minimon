#!/usr/bin/env python3
"""Tests the app of this repository in a disposable macOS VM.

  setup [--download]      once on a new Mac: the clean VM, and what is still missing
  doctor                  what is ready on this Mac; starts nothing
  run [--candidate PATH]  the life cycle: install, permissions, update to PATH (an .app or its ZIP), restart, uninstall
  functional [--candidate WHAT]
                          the functions: scripts/test-vm.py, which also takes a commit
  open [--candidate PATH] the same installation in a window, for a person; the VM stays
  prepare [--candidate PATH]
                          keeps a stopped VM with the released app, or with PATH, installed and authorized. When macOS asks
                          for an administrator, a person answers in the window of this VM, once

run and open take --profile ready, which starts from the VM of prepare instead of the clean one. --wait MINUTES waits
while two other VMs run. --template NAME takes another clean VM than the one in app.py.

Lifecycle PASS says nothing about the functions of the app, and Functional PASS nothing about what is listed as APART.

Call it through scripts/vm-test.sh. Exit code: 0 passed, 1 a check failed, 2 nothing was started, 3 nothing failed, but
something could not be tested.
"""
import argparse
from contextlib import contextmanager
import json
from pathlib import Path
import plistlib
import shutil
import signal
import subprocess
import sys
import tempfile
import time

sys.dont_write_bytecode = True
from account import OLDER, PASSWORD, USERNAME, username  # noqa: E402
from app import App  # noqa: E402
from functional import CODES, functional, save_verdict  # noqa: E402
from tartvm import (Busy, Failed, GIB, MIN_FREE_DISK, Refused, Report, Skipped, VM, check_host, check_mac, fingerprint,  # noqa: E402
                    free_disk, machines, tart, tart_path, wait_for_slot)

ROOT = Path(__file__).resolve().parent.parent.parent
READY = f"vmtest-{App.cask}-ready"

# Without each of these there is no Lifecycle PASS.
STEPS = ("install", "open", "authorize", "update", "authorize-update", "restart", "authorize-restart", "uninstall")
WORKS = "the app has the permissions and keys it needs"

GATEKEEPER = "com.apple.coreservices.uiagent"
# The image is about 30 GB to download, and the VM made from it takes about as much again.
DOWNLOAD_DISK = 70 * GIB


def identity(info):
  """The version as the app shows it and the commit it was built from."""
  rc = "-" + info["AppPrerelease"] if "AppPrerelease" in info else ""
  return f"v{info['CFBundleShortVersionString']}{rc}", info.get("AppCommit", "unknown")


def extract(archive, work):
  """The Info.plist of the app in a ZIP. All of the ZIP goes into /Applications, so it holds the app and nothing else."""
  subprocess.run(["ditto", "-x", "-k", str(archive), str(work / "unpacked")], check=True)
  plist = work / "unpacked" / (App.name + ".app") / "Contents/Info.plist"
  if not plist.exists():
    raise Refused(f"the candidate holds no {App.name}.app")
  if more := sorted(path.name for path in (work / "unpacked").iterdir() if path.name != App.name + ".app"):
    raise Refused(f"the candidate holds more than {App.name}.app: {', '.join(more)}")
  info = plistlib.loads(plist.read_bytes())
  if info["CFBundleIdentifier"] != App.bundle:
    raise Refused(f"the candidate is {info['CFBundleIdentifier']}, not {App.bundle}")
  return info


def unpack(candidate, work):
  """The candidate as a ZIP and its Info.plist."""
  path = Path(candidate)
  archive = work / "candidate.zip"
  if path.suffix == ".zip" and path.is_file():
    shutil.copyfile(path, archive)
  elif path.suffix == ".app" and path.is_dir():
    subprocess.run(["ditto", "--norsrc", "-c", "-k", "--keepParent", str(path), str(archive)], check=True)
  else:
    raise Refused(f"{candidate} is no .app and no ZIP. Build the candidate with the script of the app first.")
  return archive, extract(archive, work)


def app_info(vm, app):
  return plistlib.loads(vm.run(f"plutil -convert xml1 -o - '{app.path}/Contents/Info.plist'").stdout)


def installed(vm, app):
  return "{}, commit {}".format(*identity(app_info(vm, app)))


# Checks


def block_hosts(vm, hosts):
  for host in hosts:
    vm.run(f"echo '127.0.0.1 {host}' | sudo -n tee -a /etc/hosts >/dev/null")
  vm.run("sudo -n dscacheutil -flushcache")
  return ", ".join(hosts) + " lead nowhere"


def install_release(vm, app):
  cask = "ihororlovskyi/tap/" + app.cask
  vm.run(f"brew tap ihororlovskyi/tap && brew trust --cask {cask}", timeout=180)
  vm.run(f"brew install --cask {cask}", timeout=600)
  vm.run(f"codesign --verify --deep --strict '{app.path}'")
  return installed(vm, app)


def open_past_gatekeeper(vm, app):
  """The way of a user: Open in the context menu of Finder, then Open in the warning."""
  if vm.run("spctl --status").text != "assessments enabled":
    raise Failed("Gatekeeper is off in the template")
  vm.run(f"open -R '{app.path}'")
  vm.wait_element("com.apple.finder", "AXImage", app.name)
  time.sleep(1.5)
  vm.ui("right-click", "com.apple.finder", "AXImage", app.name)
  item = vm.wait_for("Open in the context menu", lambda: next(
    (item for item in vm.elements("com.apple.finder") if item.get("id") == "cmdOpen:" and item["w"] > 0), None))
  vm.ui("click", item["x"] + item["w"] // 2, item["y"] + item["h"] // 2)
  vm.press(GATEKEEPER, "AXButton", "Open")
  vm.wait_for("the app runs", app.running)
  return "Gatekeeper is on, the first open goes through its warning"


def install_candidate(vm, app, archive):
  app.quit()
  path = vm.put(archive, "candidate.zip")
  vm.run(f"rm -rf '{app.path}' && ditto -x -k {path} /Applications && codesign --verify --deep --strict '{app.path}'")
  return installed(vm, app)


def rebuild(vm, app):
  """Without a candidate: the released app with another build number and signature is a new build for macOS."""
  app.quit()
  vm.run(f"plutil -replace CFBundleVersion -string {int(time.time())} '{app.path}/Contents/Info.plist' && "
         f"codesign --force --deep --sign - '{app.path}'")
  return "the released app, signed again"


def login_approved(vm, bundle):
  """With the Settings of the app open. When macOS wants a person to approve Launch at Login, there is nothing to get around."""
  texts = [str(item.get(key, "")) for item in vm.elements(bundle) for key in ("title", "label", "value")]
  if any(sign in text for text in texts for sign in ("Approval Required", "System Settings, General, Login Items")):
    raise Skipped("macOS wants a person to approve the app. In the window of `open`: switch on Launch at Login in the Settings of "
                  "the app, then the app in System Settings, General, Login Items")


def start_at_login(vm, app):
  try:
    app.start_at_login()
  finally:
    login_approved(vm, app.bundle)


def login_for_person(vm, app):
  start_at_login(vm, app)
  app.switch("Launch at Login", False)
  return "macOS asks nothing; switched off again"


def login_page(vm):
  vm.run("open 'x-apple.systempreferences:com.apple.LoginItems-Settings.extension'")
  vm.wait_element("com.apple.systempreferences", "AXWindow", "Login Items")
  return "open in the window"


def restart(vm, app):
  """A real restart with a login of the test account. The app has to come back by itself."""
  start_at_login(vm, app)
  vm.reboot()
  if vm.run("stat -f %Su /dev/console").text != username():
    raise Failed("the test account is not logged in after the restart")
  vm.wait_for("the app starts at login", app.running, 60)
  return "restarted, logged in, the app started by itself"


def needs_brew(vm, app):
  """The VM of `prepare --candidate` got the app from an archive, so Homebrew has nothing to remove there."""
  if vm.run(f"test -d /opt/homebrew/Caskroom/{app.cask}", check=False).returncode == 1:
    raise Skipped("the app of the ready VM did not come from Homebrew. The clean profile tests this")


def uninstall(vm, app):
  app.quit()
  vm.run(f"HOMEBREW_NO_AUTO_UPDATE=1 brew uninstall --zap --cask ihororlovskyi/tap/{app.cask}", timeout=180)
  # The answer has to come from the guest: a lost connection is no proof.
  vm.run(f"test ! -e '{app.path}'")
  return "removed"


def first_install(report, vm, app, candidate=None, authorize=None):
  """The released app, or a candidate, in the clean VM, up to the point where it may do its work."""
  if app.hosts:
    report.check("hosts", "no way to the real service", lambda: block_hosts(vm, app.hosts))
  needs = ["hosts"] if app.hosts else []
  if candidate:
    report.check("install", "the candidate", lambda: install_candidate(vm, app, candidate), needs)
  else:
    report.check("install", "released version from Homebrew", lambda: install_release(vm, app), needs)
    report.check("open", "first open through Finder", lambda: open_past_gatekeeper(vm, app), ["install"])
  report.check("authorize", WORKS, authorize or app.authorize, ["install" if candidate else "open"])


def from_ready(report, vm, app):
  """A clone of the VM of `prepare`: nothing is installed or allowed again."""
  report.check("installed", "the app is installed already", lambda: installed(vm, app))
  report.check("authorize", WORKS + ", kept by the clone", app.confirm, ["installed"])


def not_in_ready():
  raise Skipped("the ready VM holds the app already. Only the clean profile tests this")


def update(report, vm, app, archive, needs):
  report.check("update", "a new build replaces it",
               lambda: install_candidate(vm, app, archive) if archive else rebuild(vm, app), [needs])
  report.check("authorize-update", WORKS + " after the update", app.new_build, ["update"])


# Commands


def start(args, output, work, window=False, name=None):
  template = READY if args.profile == "ready" else args.template
  if args.profile == "ready" and template not in machines():
    raise Refused(f"no VM {template}. Make it once: scripts/vm-test.sh prepare")
  archive, info = unpack(args.candidate, work) if args.candidate else (None, None)
  if args.wait:
    wait_for_slot(args.wait)
  host = check_host(template)
  facts = {"app": App.name, "profile": args.profile, "started": time.strftime("%Y-%m-%d %H:%M:%S %z"), "host": json.dumps(host)}
  if archive:
    facts["candidate version"], facts["candidate commit"] = identity(info)
    facts["candidate archive sha256"] = subprocess.check_output(["shasum", "-a", "256", str(archive)]).decode().split()[0]
  # Nobody listens to the VM of `prepare`, which has a name.
  vm = (App.window_vm if window and not name else VM)(template, name or f"vmtest-{App.cask}-{time.strftime('%y%m%d-%H%M%S')}", output, window)
  return vm, App(vm), Report(output, facts), archive, template


@contextmanager
def disposable(vm, report, template):
  """Starts the clone and deletes it whatever happens."""
  original = fingerprint(template)
  try:
    vm.start()
    report.vm = vm
    report.facts["macOS"] = vm.run("sw_vers -productVersion").text
    yield
  finally:
    report.vm = None
    try:
      vm.destroy()
    except (Failed, subprocess.TimeoutExpired, OSError) as reason:
      print(f"The clone {vm.name} may be left: {reason}", file=sys.stderr)
    report.facts["template unchanged"] = fingerprint(template) == original
    report.facts["test clone deleted"] = vm.name not in machines()


def note_version(report, vm, app):
  report.facts["candidate version"], report.facts["candidate commit"] = found = identity(app_info(vm, app))
  return ", ".join(map(str, found))


def missing(report, steps):
  there = {item["id"] for item in report.items}
  return [name for name in steps if name not in there]


def finish(report, output, steps=()):
  """`steps` are the checks that have to be in the report. One that never ran is as open as one that was skipped."""
  report.facts["finished"] = time.strftime("%Y-%m-%d %H:%M:%S %z")
  report.save()
  print(", ".join(f"{count} {name}" for name, count in report.counts().items()) + f"\n{output}/report.md")
  if report.counts()["failed"] or False in (report.facts.get("template unchanged"), report.facts.get("test clone deleted")):
    return 1
  skipped = [item["id"] for item in report.items if item["result"] == "skipped"] + missing(report, steps)
  if skipped or not report.items:
    print("NOT TESTED: " + (", ".join(skipped) or "everything"))
    return 3
  return 0


def run(args, output, work):
  vm, app, report, archive, template = start(args, output, work)
  with disposable(vm, report, template):
    if args.profile == "ready":
      from_ready(report, vm, app)
      there = "installed"
      report.check("install", "released version from Homebrew", not_in_ready)
      report.check("open", "first open through Finder", not_in_ready)
    else:
      first_install(report, vm, app)
      there = "install"
    if not archive:
      report.check("version", "version and commit of the app", lambda: note_version(report, vm, app), [there])
    # An app that still waits for a person can be updated, started at login and removed all the same.
    update(report, vm, app, archive, there)
    report.check("restart", "restart of macOS and login", lambda: restart(vm, app), ["update"])
    report.check("authorize-restart", WORKS + " after the restart", app.confirm, ["restart", "authorize-update"])
    report.check("uninstall", "uninstall with Homebrew",
                 lambda: (args.profile == "ready" and needs_brew(vm, app)) or uninstall(vm, app), [there])
  code = finish(report, output, STEPS)
  result = next(word for word, number in CODES.items() if number == code)
  rows = [{"function": item["title"], "result": item["result"], "checks": [item["id"]]} for item in report.items]
  rows += [{"function": name, "result": "missing", "checks": [name]} for name in missing(report, STEPS)]
  print(save_verdict(output, "Lifecycle", App, result, code, rows, report.facts))
  for title in App.apart:
    print(f"APART   {title}")
  print(f"Lifecycle {result}\nFunctional NOT RUN: scripts/vm-test.sh functional")
  return code


def open_for_person(args, output, work):
  vm, app, report, archive, _ = start(args, output, work, window=True)
  keep = False
  try:
    vm.start()
    report.vm = vm
    (from_ready if args.profile == "ready" else first_install)(report, vm, app)
    there = "installed" if args.profile == "ready" else "install"
    # The questions of macOS stay open in the window, and they are about the build the person came for.
    build = there
    if archive:
      report.check("update", "the candidate replaces it", lambda: install_candidate(vm, app, archive), [there])
      build = "update"
    report.check("login", "Launch at Login", lambda: login_for_person(vm, app), [build])
    if archive or App.PERMISSIONS:
      report.check("question", "the question of macOS", app.for_person, [build])
    # System Settings has one window. for_person() is skipped only when a question is open, and one about a permission is there.
    asked = app.PERMISSIONS and report.result("question") != "passed"
    if report.result(build) == "passed" and report.result("login") == "skipped" and not asked:
      report.check("page", "the place to approve Launch at Login", lambda: login_page(vm))
    keep = report.result(there) == "passed" and not report.counts()["failed"]
  finally:
    report.vm = None
    if not keep:
      vm.destroy()
  code = finish(report, output)
  if keep:
    print(f"{vm.name} is open and stays. When you are done: tart stop {vm.name} && tart delete {vm.name}")
  return code


def shut_down(vm, app):
  app.quit()
  vm.shut_down()


def prepare(args, output, work):
  if READY in machines():
    raise Refused(f"{READY} exists. To make a new one delete it yourself: tart delete {READY}")
  person = bool(App.PERMISSIONS)
  vm, app, report, archive, _ = start(args, output, work, window=person, name=READY)
  keep = False
  try:
    vm.start()
    report.vm = vm
    first_install(report, vm, app, archive, app.ask_person if person else None)
    report.vm = None
    keep = report.check("keep", "the VM is shut down and kept", lambda: shut_down(vm, app), ["authorize"])
  finally:
    report.vm = None
    if not keep:
      vm.destroy()
  code = finish(report, output)
  if keep:
    print(f"{READY} is ready. A test only clones it.")
  return code


def setup(args):
  template, image = args.template, App.image
  downloaded = image in machines("oci")
  if template in machines():
    print(f"Kept the VM {template}")
  elif not args.download:
    raise Refused(f"no VM {template}. `setup --download` gets {image}, about 30 GB, and makes it.")
  else:
    # A VM shares the blocks of a downloaded image until it writes.
    needed = MIN_FREE_DISK if downloaded else DOWNLOAD_DISK
    if free_disk() < needed:
      raise Refused(f"{free_disk() / GIB:.0f} GiB free on disk, {needed / GIB:.0f} needed for the image and the VM")
    print(f"Making {template} from {image}" + ("" if downloaded else ", a download of about 30 GB"), flush=True)
    # The download is long and makes no VM, so nobody has to wait for it.
    if not downloaded and (result := tart("pull", image)).returncode:
      raise Refused("tart pull: " + result.stderr.decode()[-1000:])
    # A clone that did not work goes again, so the next setup does not take it for the clean VM.
    VM(image, template, ROOT).clone()
  return doctor(args)


def doctor(args):
  """Every line is a name and a state. Nothing starts and nothing changes. BUSY is no fault of the setup: --wait queues."""
  problems = []

  def look(name, probe):
    try:
      print(f"ok      {name}: {probe()}")
    except Busy as reason:
      print(f"BUSY    {name}: {reason}")
    except (Refused, OSError, subprocess.SubprocessError) as reason:
      problems.append(name)
      print(f"MISSING {name}: {reason}")

  def compiler():
    if subprocess.run(["xcrun", "--find", "swiftc"], capture_output=True).returncode:
      raise Refused("no swiftc. Run xcode-select --install")
    return "swiftc"

  def host():
    check_mac(args.template)
    return f"a VM can start, {free_disk() / GIB:.0f} GiB of disk free, {MIN_FREE_DISK / GIB:.0f} needed"

  look("Tart", tart_path)
  look("compiler", compiler)
  look("test account", lambda: username() and f"the name ({USERNAME} or {OLDER}) and {PASSWORD} are set, Git ignores the file")
  look("host", host)
  return 2 if problems else 0


def main():
  parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
  commands = parser.add_subparsers(dest="command", required=True)
  for name in ("setup", "doctor", "run", "functional", "open", "prepare"):
    command = commands.add_parser(name)
    command.add_argument("--template", default=App.template, metavar="NAME", help="the clean VM, only ever cloned")
    command.set_defaults(candidate=None, profile="clean", wait=0)
    if name == "setup":
      command.add_argument("--download", action="store_true", help="get the image of macOS, about 30 GB")
    if name in ("run", "functional", "open", "prepare"):
      command.add_argument("--wait", type=float, metavar="MINUTES", help="wait while two other VMs run")
    if name in ("run", "open", "prepare"):
      command.add_argument("--candidate", metavar="PATH", help="an .app or its ZIP")
    if name in ("run", "open"):
      command.add_argument("--profile", choices=["clean", "ready"])
    if name == "functional":
      command.add_argument("--candidate", metavar="WHAT", help="a commit, an .app or its ZIP; without it the last commit")
  args = parser.parse_args()
  signal.signal(signal.SIGTERM, lambda *_: sys.exit(143))
  try:
    if args.command in ("setup", "doctor"):
      return {"setup": setup, "doctor": doctor}[args.command](args)
    if args.command == "functional":
      if args.wait:
        wait_for_slot(args.wait)
      return functional(App, ROOT, args.template, args.candidate)
  except Refused as reason:
    print(f"Not started: {reason}", file=sys.stderr)
    return 2
  output = ROOT / "build/vm" / time.strftime("%Y%m%d-%H%M%S")
  output.mkdir(parents=True)
  work = Path(tempfile.mkdtemp(prefix="vmtest."))
  try:
    return {"run": run, "open": open_for_person, "prepare": prepare}[args.command](args, output, work)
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
