#!/usr/bin/env python3
"""Tests the app of this repository in the macOS VM `apps-shared`, which it shares with other apps.

  setup [--download]      once on a new Mac: the VM, and what is still missing
  doctor                  what is ready on this Mac; starts nothing
  status                  which apps are in the VM, who works and who waits; starts nothing
  run [--candidate PATH]  the life cycle: install, permissions, update to PATH (an .app or its ZIP), restart, uninstall
  functional [--candidate WHAT]
                          the functions: scripts/test-vm.py, which also takes a commit
  open [--candidate PATH] the app in a window, for a person; the VM runs until they shut it down
  prepare [--candidate PATH]
                          the same, and waits until a person has answered macOS about permissions. macOS keeps the answer for
                          builds signed with the same certificate

Each command that tests first removes the earlier version of this app and leaves its own in the VM. It changes no other app.
One job and one VM at a time: --wait MINUTES waits for the turn and while another VM runs.

Lifecycle PASS says nothing about the functions of the app, and Functional PASS nothing about what is listed as APART.

Call it through scripts/vm-test.sh. Exit code: 0 passed, 1 a check failed, 2 nothing was started, 3 nothing failed, but
something could not be tested.
"""
import argparse
from pathlib import Path
import plistlib
import re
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
import shared  # noqa: E402
from tartvm import (Busy, Failed, GIB, GUEST_DIR, MIN_FREE_DISK, Refused, Skipped, VM, check_mac, free_disk, machines, tart,  # noqa: E402
                    tart_path)

ROOT = Path(__file__).resolve().parent.parent.parent
TAP = "ihororlovskyi/tap"

# Without each of these there is no Lifecycle PASS.
STEPS = ("others-before", "previous", "install", "open", "authorize", "update", "authorize-update", "restart", "authorize-restart",
         "uninstall", "again", "stays", "others")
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


def exists(vm, path):
  """The answer has to come from the guest: a lost connection is no proof."""
  answer = vm.run(f"if test -e '{path}'; then echo yes; else echo no; fi").text
  if answer not in ("yes", "no"):
    raise Failed(f"nobody knows whether {path} is there: {answer}")
  return answer == "yes"


def block_hosts(vm, hosts):
  for host in hosts:
    vm.run(f"grep -qxF '127.0.0.1 {host}' /etc/hosts || echo '127.0.0.1 {host}' | sudo -n tee -a /etc/hosts >/dev/null")
  vm.run("sudo -n dscacheutil -flushcache")
  return ", ".join(hosts) + " never lead out of the VM"


def tap(vm):
  """The casks as they are published. A test of an update writes into one of them, and the VM keeps what an earlier job left."""
  vm.run(f"brew tap {TAP} && cd \"$(brew --repository {TAP})\" && git fetch -q origin && git reset -q --hard origin/HEAD && "
         f"brew trust --cask {TAP}/{App.cask}", timeout=180)


def remove_previous(report, vm, app):
  """The version of an earlier job goes with its settings. Permissions of macOS stay: they belong to the signature of the app."""
  was = "none"
  if exists(vm, app.path):
    try:
      was = installed(vm, app)
    except (Failed, KeyError, ValueError):
      # An installation that was broken off goes too.
      was = "an app without a readable version"
  report.facts["version before"] = was
  app.quit()
  if exists(vm, f"/opt/homebrew/Caskroom/{App.cask}"):
    tap(vm)
    vm.run(f"HOMEBREW_NO_AUTO_UPDATE=1 brew uninstall --zap --force --cask {TAP}/{App.cask}", timeout=180)
  vm.run(f"rm -rf '{app.path}'; defaults delete {App.bundle} 2>/dev/null; true")
  app.forget()
  if exists(vm, app.path):
    raise Failed(f"{was} is still there")
  # macOS keeps settings in memory and can forget them a moment after their file is gone.
  vm.wait_for("no settings", lambda: vm.run(f"defaults read {App.bundle}", check=False).returncode == 1, 10)
  return f"{was} removed" if was != "none" else "no earlier version"


def install_release(vm, app):
  tap(vm)
  vm.run(f"brew install --cask {TAP}/{App.cask}", timeout=600)
  vm.run(f"codesign --verify --deep --strict '{app.path}'")
  return installed(vm, app)


def open_past_gatekeeper(vm, app):
  """The way of a user: Open in the context menu of Finder, then Open in the warning."""
  if vm.run("spctl --status").text != "assessments enabled":
    raise Failed("Gatekeeper is off in the VM")
  vm.run(f"open -R '{app.path}'")
  vm.wait_element("com.apple.finder", "AXImage", app.name)
  time.sleep(1.5)
  vm.ui("right-click", "com.apple.finder", "AXImage", app.name)
  item = vm.wait_for("Open in the context menu", lambda: next(
    (item for item in vm.elements("com.apple.finder") if item.get("id") == "cmdOpen:" and item["w"] > 0), None))
  vm.ui("click", item["x"] + item["w"] // 2, item["y"] + item["h"] // 2)
  # macOS remembers a build that was opened in this VM before.
  warning = lambda: vm.element(GATEKEEPER, "AXButton", "Open")
  vm.wait_for("the warning or the app", lambda: warning() or app.running(), 30)
  asked = bool(warning())
  if asked:
    vm.press(GATEKEEPER, "AXButton", "Open")
  vm.wait_for("the app runs", app.running)
  return "Gatekeeper is on, " + ("the first open goes through its warning" if asked else "and knows this build from an earlier job")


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


def uninstall(vm, app):
  app.quit()
  vm.run(f"HOMEBREW_NO_AUTO_UPDATE=1 brew uninstall --zap --cask {TAP}/{App.cask}", timeout=180)
  if exists(vm, app.path):
    raise Failed("the app is still there")
  return "removed"


def install(report, vm, app, archive=None):
  """The released app the way a user gets it, or a candidate."""
  def release():
    text = install_release(vm, app)
    if not vm.tested:
      # Without a candidate this is the tested version. Homebrew can have a newer one when it has to come back.
      keep(report, vm, copy_out(vm, app, report.output / "released.zip"))
    return text

  title, body = "released version from Homebrew", release
  if archive:
    title, body = "the candidate", lambda: install_candidate(vm, app, archive)
  report.check("install", title, body, ground())


def ground():
  """Without these nothing is installed: no version over one that could not be removed, and no app with a way to the real service."""
  return ["previous", *(["hosts"] if App.hosts else [])]


def previous(report, vm, app):
  report.check("previous", "the earlier version goes first", lambda: remove_previous(report, vm, app))
  if App.hosts:
    report.check("hosts", "no way to the real service", lambda: block_hosts(vm, App.hosts))


def copy_out(vm, app, archive):
  """The installed app as an archive of the same form as a candidate."""
  path = f"{GUEST_DIR}/released.zip"
  vm.run(f"rm -f {path} && ditto --norsrc -c -k --keepParent '{app.path}' {path}", timeout=120)
  archive.write_bytes(vm.run(f"cat {path}", timeout=300).stdout)
  return archive


def put_back(vm, app, archive):
  """After the uninstall the tested version comes back, because it stays in the VM."""
  text = install_candidate(vm, app, archive)
  app.open()
  return text


# Commands


def keep(report, vm, archive):
  """What has to be in the VM at the end, also after a job that was cut short. Without a candidate `install` does this."""
  if not archive:
    return

  def back(vm):
    if missed := [need for need in ground() if report.result(need) != "passed"]:
      raise Failed("nothing was installed: " + ", ".join(missed) + " did not pass")
    return put_back(vm, App(vm), archive)

  with tempfile.TemporaryDirectory() as folder:
    info = extract(archive, Path(folder))
    signed = subprocess.run(["codesign", "-dvvv", f"{folder}/unpacked/{App.name}.app"], capture_output=True, text=True).stderr
  if not (code := re.search("^CDHash=(.+)$", signed, re.M)):
    raise Refused(f"the candidate has no signature: {signed.strip()}")
  vm.tested = "{}, commit {}, code {}".format(*identity(info), code[1])
  vm.put_back = back


def take(args, work):
  """The candidate and what the report says about it, before the job has its turn."""
  if not args.candidate:
    return None, {"app": App.name}
  archive, info = unpack(args.candidate, work)
  version, commit = identity(info)
  return archive, {"app": App.name, "candidate version": version, "candidate commit": commit,
                   "candidate archive sha256": subprocess.check_output(["shasum", "-a", "256", str(archive)]).decode().split()[0]}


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
  if report.counts()["failed"]:
    return 1
  skipped = [item["id"] for item in report.items if item["result"] == "skipped"] + missing(report, steps)
  if skipped or not report.items:
    print("NOT TESTED: " + (", ".join(skipped) or "everything"))
    return 3
  return 0


def run(args, output, work):
  archive, facts = take(args, work)
  with shared.session(args.wait, output, facts) as (vm, report):
    app = App(vm)
    keep(report, vm, archive)
    previous(report, vm, app)
    install(report, vm, app)
    report.check("open", "first open through Finder", lambda: open_past_gatekeeper(vm, app), ["install"])
    report.check("authorize", WORKS, app.authorize, ["open"])
    if not archive:
      report.check("version", "version and commit of the app", lambda: note_version(report, vm, app), ["install"])
    # An app that still waits for a person can be updated, started at login and removed all the same.
    report.check("update", "a new build replaces it",
                 lambda: install_candidate(vm, app, archive) if archive else rebuild(vm, app), ["install"])
    report.check("authorize-update", WORKS + " after the update", app.new_build, ["update"])
    report.check("restart", "restart of macOS and login", lambda: restart(vm, app), ["update"])
    report.check("authorize-restart", WORKS + " after the restart", app.confirm, ["restart", "authorize-update"])
    report.check("uninstall", "uninstall with Homebrew", lambda: uninstall(vm, app), ["install"])
    report.check("again", "the tested version is installed again",
                 lambda: vm.put_back(vm) if vm.put_back else shared.failed("no version was tested"), ground())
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
  archive, facts = take(args, work)
  with shared.session(args.wait, output, facts, window=True, hold=True) as (vm, report):
    app = App(vm)
    keep(report, vm, archive)
    there = first_start(report, vm, app, None if App.asks_after_update else archive)
    if App.asks_after_update:
      report.check("authorize", WORKS, app.authorize, [there])
      there = "authorize"
      if archive:
        there = "update"
        report.check(there, "a new build replaces it", lambda: install_candidate(vm, app, archive), ["authorize"])
    report.check("login", "Launch at Login", lambda: login_for_person(vm, app), [there])
    report.check("question", "the question of macOS", app.for_person, [there])
    # System Settings has one window. for_person() is skipped only when a question is open, and one about a permission is there.
    asked = App.PERMISSIONS and report.result("question") != "passed"
    if report.result("login") == "skipped" and report.result(there) == "passed" and not asked:
      report.check("page", "the place to approve Launch at Login", lambda: login_page(vm))
  return finish(report, output)


def first_start(report, vm, app, archive):
  """Returns the check that has to pass before the app can be used."""
  previous(report, vm, app)
  install(report, vm, app, archive)
  if archive:
    return "install"
  report.check("open", "first open through Finder", lambda: open_past_gatekeeper(vm, app), ["install"])
  return "open"


def approve_login(vm, app):
  """When macOS wants a person to approve Launch at Login, the page for it is open until they do."""
  try:
    start_at_login(vm, app)
    return "macOS asks nothing"
  except Skipped:
    login_page(vm)
  print(f"The window of the VM {vm.name} shows Login Items. Switch {App.name} on there. Waiting {shared.PERSON // 60} minutes.", flush=True)

  def approved():
    app.quit()
    try:
      return start_at_login(vm, app) or True
    except Skipped:
      time.sleep(15)

  try:
    vm.wait_for("the approval", approved, shared.PERSON)
  except Failed:
    raise Skipped("nobody approved Launch at Login")
  return "approved by a person"


def prepare(args, output, work):
  archive, facts = take(args, work)
  # A person has an hour for each question, the job itself as long as any other.
  limit = shared.LIMIT + (len(App.PERMISSIONS) + 1) * shared.PERSON
  with shared.session(args.wait, output, facts, window=True, seconds=limit) as (vm, report):
    app = App(vm)
    keep(report, vm, archive)
    there = first_start(report, vm, app, archive)
    report.check("authorize", WORKS, app.ask_person if App.PERMISSIONS else app.authorize, [there])
    report.check("login", "Launch at Login", lambda: approve_login(vm, app), [there])
    report.check("restart", "restart of macOS and login", lambda: restart(vm, app), ["login"])
    report.check("authorize-restart", WORKS + " after the restart", app.confirm, ["authorize", "restart"])
  return finish(report, output)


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
    vm = VM(image, template, ROOT)
    try:
      vm.clone()
      vm.keep(template)
    except Failed as reason:
      raise Refused(str(reason))
    finally:
      # Nothing to do after keep().
      vm.tidy()
  print(shared.make(template))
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
    check_mac(shared.NAME)
    return f"{shared.NAME} can start, {free_disk() / GIB:.0f} GiB of disk free, {MIN_FREE_DISK / GIB:.0f} needed"

  look("Tart", tart_path)
  look("compiler", compiler)
  look("test account", lambda: username() and f"the name ({USERNAME} or {OLDER}) and {PASSWORD} are set, Git ignores the file")
  look("host", host)
  return 2 if problems else 0


def main():
  parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
  commands = parser.add_subparsers(dest="command", required=True)
  for name in ("setup", "doctor", "status", "run", "functional", "open", "prepare"):
    command = commands.add_parser(name)
    if name == "setup":
      command.add_argument("--download", action="store_true", help="get the image of macOS, about 30 GB")
      command.add_argument("--template", default=App.template, metavar="NAME", help="the clean VM, only ever cloned")
    if name in ("run", "functional", "open", "prepare"):
      command.add_argument("--wait", type=float, default=0, metavar="MINUTES", help="wait for the turn, and while another VM runs")
      command.add_argument("--candidate", metavar="WHAT", help="an .app or its ZIP" + (
        "; also a commit, and without it the last one" if name == "functional" else ""))
  args = parser.parse_args()
  signal.signal(signal.SIGTERM, lambda *_: sys.exit(143))
  try:
    if args.command == "status":
      return shared.status()
    if args.command in ("setup", "doctor"):
      return {"setup": setup, "doctor": doctor}[args.command](args)
    if args.command == "functional":
      return functional(App, ROOT, args.candidate, args.wait)
  except Refused as reason:
    print(f"Not started: {reason}", file=sys.stderr)
    return 2
  return job({"run": run, "open": open_for_person, "prepare": prepare}[args.command], args)


def job(command, args, kind=None):
  """Runs a command that needs the VM, with a folder for its report. What it unpacked and compiled goes away."""
  output = ROOT / "build/vm" / f"{time.strftime('%Y%m%d-%H%M%S')}-{kind or args.command}"
  output.mkdir(parents=True)
  work = Path(tempfile.mkdtemp(prefix="vmtest."))
  try:
    return command(args, output, work)
  except Refused as reason:
    print(f"Not started: {reason}", file=sys.stderr)
    return 2
  finally:
    shutil.rmtree(work, ignore_errors=True)
    shutil.rmtree(output / ".tools", ignore_errors=True)
    if not any(output.iterdir()):
      output.rmdir()


if __name__ == "__main__":
  sys.exit(main())
