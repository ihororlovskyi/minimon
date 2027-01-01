#!/usr/bin/env python3
"""One VM shared by several apps: a quick look at each, and at what shows only when they live together.

  status                    who is in the VM, who waits and who works; starts nothing
  join                      installs the released app of this repository into the VM, which keeps it. When macOS asks for an
                            administrator, a person answers in the window of the VM, once
  smoke [--candidate PATH]  the app of this repository next to the others, which must stay as they were
  remove                    deletes both VMs, after a proof that this queue made them

--wait MINUTES waits for the turn and for one of the two places of macOS.

`apps-shared` runs only during a job. `apps-shared-clean` is a stopped copy from the last `join`, and the way back. A job
never touches another app, and no job runs beside another one. What passes here is old state of many jobs: it proves nothing about
a clean installation. That is what scripts/vm-test.sh run is for.

Call it through scripts/vm-test.sh shared. Exit code: 0 passed, 1 a check failed, 2 nothing was started, 3 nothing failed, but
something could not be tested.
"""
import argparse
from contextlib import contextmanager
import fcntl
import json
import os
from pathlib import Path
import secrets
import shlex
import shutil
import signal
import subprocess
import sys
import tempfile
import time

sys.dont_write_bytecode = True
from app import App  # noqa: E402
from functional import CODES, save_verdict  # noqa: E402
from tartvm import Busy, Failed, Refused, Report, Skipped, VM, check_host, disk_image, machines, tart, wait_for_slot  # noqa: E402
import tartvm  # noqa: E402
import vmtest  # noqa: E402

NAME, CLEAN = "apps-shared", "apps-shared-clean"
# Every repository with an app in the VM uses this folder, so the names and the form of its files are a contract.
FOLDER = Path.home() / "Library/Application Support/Tart VM Queue" / NAME
CONTRACT = 1
LIMIT = 15 * 60
# How long `join` waits for each answer of a person.
PERSON = 60 * 60
# What an app is to macOS. Runs in the guest, only reads, and gives hashes in place of values.
LOOK = '''import hashlib, json, os, plistlib, re, subprocess, sys
home, result = os.path.expanduser("~/Library"), {}


def run(*command, codes=(0,)):
  """Two empty answers look the same, so a command that did not work may give none."""
  done = subprocess.run(command, capture_output=True, timeout=30)
  if done.returncode not in codes:
    sys.exit(f"{command[0]} ended with {done.returncode}: {done.stderr.decode()[-300:]}")
  return done.stdout + (done.stderr if command[0] == "codesign" else b"")


def digest(data):
  return hashlib.sha256(data).hexdigest()


for name, app in json.loads(sys.argv[1]).items():
  code = re.findall("^CDHash=(.*)$", run("codesign", "-dvvv", app["path"]).decode(), re.M)
  if not code:
    sys.exit(f"{name} has no code hash")
  settings = plistlib.loads(run("defaults", "export", app["bundle"], "-"))
  files = {}

  def refused(reason):
    # The app has no such folder.
    if not isinstance(reason, FileNotFoundError):
      sys.exit(f"nobody can read {reason.filename}")

  for folder in (app["bundle"], name):
    for top, _, names in os.walk(os.path.join(home, "Application Support", folder), onerror=refused):
      for item in names:
        path = os.path.join(top, item)
        files[path] = digest(open(path, "rb").read())
  question = "select service, auth_value, hex(csreq) from access where client = '" + app["bundle"] + "' order by 1"
  allowed = [run("sudo", "-n", "sqlite3", "-readonly", top + "/Application Support/com.apple.TCC/TCC.db", question).decode()
             for top in ("/Library", home)]
  if app["allowed"] and not any(allowed):
    sys.exit(f"no permission of {name} is in the lists of macOS")
  run("codesign", "--verify", "--deep", "--strict", app["path"])
  # What macOS starts at login, in blocks that begin with their number.
  known = run("sudo", "-n", "sfltool", "dumpbtm").decode()
  if "Disposition:" not in known:
    sys.exit("macOS names nothing that starts at login")
  login = [re.findall(r"Disposition: \\[(\\w+), (\\w+)", block) for block in re.split(r"\\n *#\\d+:", known)
           if re.search("Bundle Identifier: " + re.escape(app["bundle"]) + r"\\s", block)]
  if not login:
    sys.exit(f"{name} is in no list of what starts at login")
  result[name] = {
    "code": code,
    "start at login": login,
    # AppKit writes its own keys, such as places of windows and icons.
    "settings": digest(json.dumps({key: repr(value) for key, value in settings.items()
                                   if not key.startswith("NS") and key not in app["own"]}, sort_keys=True).encode()),
    "files": digest(json.dumps(files, sort_keys=True).encode()),
    "permissions": digest("".join(allowed).encode()),
    "process": run("pgrep", "-x", app["process"], codes=(0, 1)).decode().split(),
  }
print(json.dumps(result))
'''


# Notes its own process and then becomes Tart. Until the note is there it holds the turn too, so when its job dies in this moment
# the next one still waits. Afterwards it lets go: the next job has to be able to stop the VM.
NOTE = '''set -e
printf '{"pid": %s, "born": "%s"}' $$ "$(LC_ALL=C ps -o lstart= -p $$)" > "$1.new"
mv "$1.new" "$1"
eval "exec $2>&-"
shift 2
exec "$@"'''


class OverTime(BaseException):
  """The job took too long. No check may take this for its own failure and go on."""


# Files of the queue. Every change is one rename, so nobody reads half a file.


def read(name):
  try:
    return json.loads((FOLDER / name).read_text())
  except FileNotFoundError:
    return None


def write(name, data):
  temporary = FOLDER / f"{name}.{os.getpid()}"
  temporary.write_text(json.dumps(data))
  os.replace(temporary, FOLDER / name)


def forget(name):
  (FOLDER / name).unlink(missing_ok=True)


def process(pid):
  """A number is used again after a while, so a process is its number and its start."""
  born = subprocess.run(["ps", "-o", "lstart=", "-p", str(pid)], capture_output=True, text=True, env={**os.environ, "LC_ALL": "C"})
  return {"pid": pid, "born": born.stdout.strip()}


def alive(known):
  return bool(known and known["born"]) and process(known["pid"])["born"] == known["born"].strip()


# The turn


def tickets():
  """The names of the waiting jobs, the oldest first. The ticket of a process that ended goes away."""
  names = []
  for path in sorted((FOLDER / "tickets").glob("*.json")):
    name = f"tickets/{path.name}"
    ticket = read(name)
    if alive(ticket):
      names.append(name)
    elif ticket:
      forget(name)
  return names


def describe(name):
  ticket = read(name) or {}
  return f"{ticket.get('app', 'a job that just ended')} (process {ticket.get('pid', '?')}, {ticket.get('folder', '?')})"


@contextmanager
def turn(minutes):
  """One job at a time, in the order they came. The lock ends with its process, so a crash blocks nobody."""
  (FOLDER / "tickets").mkdir(parents=True, exist_ok=True)
  contract = read("contract.json")
  if contract is None:
    write("contract.json", CONTRACT)
  elif contract != CONTRACT:
    raise Refused(f"the queue in {FOLDER} has the form {contract}, this copy of the runner knows {CONTRACT}")
  mine = f"tickets/{time.time_ns()}-{os.getpid()}.json"
  write(mine, {"app": App.name, "folder": str(vmtest.ROOT), **process(os.getpid())})
  deadline, shown = time.monotonic() + minutes * 60, None
  try:
    with open(FOLDER / "lock", "w") as lock:
      while True:
        first = tickets()[0]
        if first == mine:
          try:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            # A clone that outlives its job keeps the turn until it is done.
            tartvm.handed = (lock.fileno(),)
            break
          except BlockingIOError:
            pass
        if time.monotonic() >= deadline:
          raise Busy(f"{NAME} is in use: {describe(first)} is before this job. Wait with --wait MINUTES")
        if first not in (mine, shown):
          print(f"Waiting up to {minutes:g} min for the turn: {describe(first)} is first", flush=True)
          shown = first
        time.sleep(1)
      yield
  finally:
    tartvm.handed = ()
    forget(mine)


# The two VMs


def mark(name):
  """What tells a VM from another one with the same name. The disk of a clone keeps the time of its template, its folder does not."""
  image = disk_image(name)
  address = json.loads((image.parent / "config.json").read_text())["macAddress"]
  return [address, image.stat().st_ino, int(image.parent.stat().st_birthtime)]


def own(name, known):
  """Whether the VM is there. Stops at one that this queue did not make: it belongs to somebody else."""
  if name not in known:
    return False
  if (read("owner.json") or {}).get(name) != mark(name):
    raise Refused(f"the VM {name} was not made by this queue. Nothing was touched. Find its owner, or delete it yourself")
  return True


def copy(source, name):
  """The clone gets a name that nobody can guess, is noted, and only then gets its own: at no moment is it a VM without an owner."""
  if name in machines():
    raise Refused(f"a VM {name} is there already. Nothing was touched")
  making = f"{name}-{secrets.token_hex(8)}"
  owner = {**(read("owner.json") or {}), "making": making}
  write("owner.json", owner)
  # Whatever a failure leaves here is noted, and the next job deletes it.
  result = tart("clone", source, making, timeout=600)
  if result.returncode:
    raise Refused(f"tart clone {source} {making}: {result.stderr.decode()}")
  owner[name] = mark(making)
  write("owner.json", owner)
  result = tart("rename", making, name, timeout=120)
  if result.returncode or not own(name, machines()):
    raise Refused(f"tart rename {making} {name}: {result.stderr.decode()}")
  del owner["making"]
  write("owner.json", owner)


def clear():
  """Deletes the clone of a job that died before it got its name. The name was noted before the clone and nobody can guess it."""
  owner = read("owner.json") or {}
  making = owner.pop("making", None)
  known = machines()
  if making in known:
    if known[making]["State"] != "stopped":
      raise Refused(f"{making} is {known[making]['State']}. Nothing was deleted")
    result = tart("delete", making, timeout=120)
    if result.returncode:
      # Its name stays noted, and nothing new is made before it is gone.
      raise Refused(f"tart delete {making}: {result.stderr.decode()}")
  if making:
    write("owner.json", owner)


def delete(name):
  known = machines()
  if own(name, known):
    if known[name]["State"] != "stopped":
      raise Refused(f"{name} is {known[name]['State']}. Nothing was deleted")
    result = tart("delete", name, timeout=120)
    if result.returncode:
      raise Refused(f"tart delete {name}: {result.stderr.decode()}")


def remake():
  """The way back."""
  if not own(CLEAN, machines()):
    raise Refused(f"no {CLEAN} to go back to. Start again: scripts/vm-test.sh shared remove, then join in every repository")
  delete(NAME)
  copy(CLEAN, NAME)
  print(f"{NAME} is made again from {CLEAN}", flush=True)


def save(members):
  """After a good `join`: `apps-shared` is right, and its copy follows. A job that dies here is finished by the next one."""
  write("state.json", {"app": App.name, "job": process(os.getpid()), "saving": members})
  delete(CLEAN)
  copy(NAME, CLEAN)
  write("members.json", members)
  forget("state.json")


def recover():
  """The holder of the turn cleans up after a job that died or did damage: state.json is what such a job leaves."""
  clear()
  state, known = read("state.json"), machines()
  vm = read("vm.json") if state else None
  if known.get(NAME, {}).get("State") == "running" or alive(vm):
    own(NAME, known)
    command = subprocess.run(["ps", "-o", "command=", "-p", str(vm["pid"])], capture_output=True, text=True).stdout.split() if vm else []
    if not alive(vm) or alive(state["job"]) or "run" not in command or command[-1] != NAME:
      raise Refused(f"{NAME} runs, and nothing proves that a dead job left it. Somebody may be at work there. Nothing was touched")
    print(f"Stopping {NAME}, which a job of {state['app']} left when it died", flush=True)
    tart("stop", NAME, "--timeout", "60", timeout=120)
    deadline = time.monotonic() + 60
    while alive(vm) or machines()[NAME]["State"] != "stopped":
      if time.monotonic() > deadline:
        raise Refused(f"{NAME} does not stop")
      time.sleep(1)
  if state and "saving" in state:
    save(state["saving"])
  elif state:
    if read("members.json"):
      remake()
    else:
      # The first `join` did not end, so there is nothing to go back to.
      delete(NAME)
    forget("state.json")


class SharedVM(VM):
  """`apps-shared` itself. Nothing is cloned, so `destroy` has nothing to delete."""

  def __init__(self, output, window=False):
    super().__init__(CLEAN, NAME, output, window)
    self.name = NAME

  def clone(self):
    if not own(NAME, machines()):
      raise Refused(f"no VM {NAME}")

  def launch(self, options):
    # Written before the start: whoever finds the file knows that the VM may not be as it was.
    forget("vm.json")
    write("state.json", {"app": App.name, "job": process(os.getpid())})
    self.starter = ("/bin/sh", "-c", NOTE, "sh", str(FOLDER / "vm.json"), str(tartvm.handed[0]))
    super().launch(options)

  def close(self):
    if not self.process or self.stopped():
      return
    try:
      self.shut_down()
    except (Failed, Refused, subprocess.TimeoutExpired):
      tart("stop", NAME, "--timeout", "20", timeout=90)
      self.process.wait(timeout=60)


# Checks


def look(vm, apps):
  file = vm.write("look.py", LOOK)
  return json.loads(vm.run(f"python3 {file} {shlex.quote(json.dumps(apps))}", timeout=120).stdout) if apps else {}


@contextmanager
def limited(report, seconds):
  """A job that hangs would hold the turn for ever."""
  def over(*_):
    raise OverTime

  def late():
    raise Failed(f"stopped after {seconds // 60} minutes")

  signal.signal(signal.SIGALRM, over)
  signal.alarm(seconds)
  try:
    yield
  except OverTime:
    report.check("time", "the job ends in time", late)
  finally:
    signal.alarm(0)


def approve_login(vm, app, window):
  """When macOS wants a person to approve Launch at Login, the page for it is open until they do."""
  try:
    vmtest.start_at_login(vm, app)
    return "macOS asks nothing"
  except Skipped:
    if not window:
      raise Skipped("macOS wants a person to approve Launch at Login. Again with a window: scripts/vm-test.sh shared join --window")
  vm.run("open 'x-apple.systempreferences:com.apple.LoginItems-Settings.extension'")
  print(f"The window of the VM {vm.name} shows Login Items. Switch {app.name} on there. Waiting {PERSON // 60} minutes.", flush=True)

  def approved():
    app.quit()
    try:
      return vmtest.start_at_login(vm, app) or True
    except Skipped:
      time.sleep(15)

  try:
    vm.wait_for("the approval", approved, PERSON)
  except Failed:
    raise Skipped("nobody approved Launch at Login")
  return "approved by a person"


def all_run(vm, apps):
  for name, app in apps.items():
    vm.wait_for(f"{name} starts at login", lambda: vm.run(f"pgrep -x '{app['process']}'", check=False).returncode == 0, 60)
  return ", ".join(apps) + " started by themselves"


def all_shown(vm, apps):
  for name, app in apps.items():
    vm.wait_for(f"the icon of {name}", lambda: vm.element(app["bundle"], "AXMenuBarItem", ""), 30)
  return "in the menu bar: " + ", ".join(apps)


def unchanged(vm, apps, before, restarted=False):
  """The others are as they were. A restart of macOS gives them another process, and nothing else."""
  if not apps:
    raise Skipped("no other app is in the VM, so nothing shows that they live together")
  after = look(vm, apps)
  changed = [f"{name}: {part}" for name in apps for part, value in after[name].items()
             if (not value if restarted and part == "process" else value != before[name][part])]
  if changed:
    raise Failed("changed: " + ", ".join(changed))
  return f"{', '.join(apps)}: the same code, settings, files, permissions and start at login, " + ("running" if restarted else "the same process")


# Commands


def about():
  return {"bundle": App.bundle, "process": App.process, "path": f"/Applications/{App.name}.app", "own": list(App.own_settings),
          "allowed": bool(App.PERMISSIONS)}


def begin(args, output, window=False):
  if args.wait:
    wait_for_slot(args.wait)
  facts = {"app": App.name, "started": time.strftime("%Y-%m-%d %H:%M:%S %z"), "host": json.dumps(check_host(NAME))}
  vm = SharedVM(output, window)
  return vm, App(vm), Report(output, facts)


def end(report, output, candidate):
  steps = ("login", "others-before", "update", "authorize", "icons", "smoke", "others")
  code = vmtest.finish(report, output, (*steps, "restart", "others-restart") if candidate else steps)
  result = next(word for word, number in CODES.items() if number == code)
  rows = [{"function": item["title"], "result": item["result"], "checks": [item["id"]]} for item in report.items]
  print(save_verdict(output, "Smoke", App, result, code, rows, report.facts))
  print(f"Smoke {result}: no proof of a clean installation, and none of Lifecycle or Functional")
  return code


def join(args, output, work):
  with turn(args.wait):
    recover()
    members, known = read("members.json") or {}, machines()
    if App.name in members:
      raise Refused(f"{App.name} is in {NAME} already")
    if not members:
      # A first `join` that ended before it began can leave a VM without an app.
      delete(NAME)
      delete(CLEAN)
      if args.wait:
        wait_for_slot(args.wait)
      check_host(App.template)
      copy(App.template, NAME)
    elif not own(NAME, known):
      remake()
    window = args.window or bool(App.PERMISSIONS)
    vm, app, report = begin(args, output, window)
    before = {}
    # A person has an hour for each question, the job itself as long as any other.
    questions = len(App.PERMISSIONS) + window
    try:
      with limited(report, LIMIT + questions * PERSON):
        vm.start()
        report.vm = vm
        needs = []
        if members:
          report.check("others-before", "the other apps, before", lambda: all_run(vm, members) and before.update(look(vm, members)))
          needs = ["others-before"]
        report.check("equipment", "what the app needs in the VM", app.equip, needs)
        vmtest.first_install(report, vm, app, authorize=app.ask_person if App.PERMISSIONS else None)
        report.check("login", "Launch at Login", lambda: approve_login(vm, app, window), ["equipment", "authorize"])
        report.check("restart", "restart of macOS and login", lambda: vmtest.restart(vm, app), ["login"])
        report.check("authorize-restart", vmtest.WORKS + " after the restart", app.confirm, ["restart"])
        if members:
          report.check("others", "the other apps stay as they were",
                       lambda: all_run(vm, members) and unchanged(vm, members, before, True), ["others-before", "restart"])
        app.quit()
    finally:
      report.vm = None
      vm.close()
    joined = report.counts()["passed"] == len(report.items)
    if joined:
      save({**members, App.name: about()})
    else:
      recover()
  return vmtest.finish(report, output)


def smoke(args, output, work):
  archive, info = vmtest.unpack(args.candidate, work) if args.candidate else (None, None)
  with turn(args.wait):
    recover()
    members = read("members.json") or {}
    if App.name not in members:
      raise Refused(f"{App.name} is not in {NAME}. Once: scripts/vm-test.sh shared join")
    if not own(NAME, machines()):
      remake()
    vm, app, report = begin(args, output)
    if archive:
      report.facts["candidate version"], report.facts["candidate commit"] = vmtest.identity(info)
    others, before = {name: app for name, app in members.items() if name != App.name}, {}
    try:
      with limited(report, LIMIT):
        vm.start()
        report.vm = vm
        report.check("login", "every app starts at login", lambda: all_run(vm, members))
        report.check("others-before", "the other apps, before", lambda: before.update(look(vm, others)), ["login"])
        if archive:
          report.check("update", "the candidate replaces it", lambda: vmtest.install_candidate(vm, app, archive), ["others-before"])
        else:
          report.check("update", "version and commit of the app", lambda: vmtest.note_version(report, vm, app), ["others-before"])
        report.check("authorize", vmtest.WORKS, app.new_build if archive else app.confirm, ["update"])
        report.check("icons", "every icon is in the menu bar", lambda: all_shown(vm, members), ["login"])
        report.check("smoke", "the app does its work beside the others", app.smoke, ["authorize"])
        report.check("others", "the other apps stay as they were", lambda: unchanged(vm, others, before), ["others-before"])
        if archive:
          # The first start of macOS was the one of the version before it.
          report.check("restart", "the candidate starts at login", lambda: vmtest.restart(vm, app) and all_run(vm, members), ["update"])
          report.check("others-restart", "the other apps stay as they were after the restart",
                       lambda: unchanged(vm, others, before, True), ["others-before", "restart"])
    finally:
      report.vm = None
      vm.close()
    # Otherwise state.json stays, and the next job makes the VM again.
    if not archive and report.counts()["passed"] == len(report.items):
      forget("state.json")
  return end(report, output, archive)


def remove(args, *_):
  with turn(args.wait):
    clear()
    known = machines()
    # Both are looked at before one is deleted.
    for name in (NAME, CLEAN):
      if own(name, known) and known[name]["State"] != "stopped":
        raise Refused(f"{name} is {known[name]['State']}. Nothing was deleted")
    for name in (NAME, CLEAN):
      delete(name)
    for name in ("state.json", "vm.json", "members.json", "owner.json"):
      forget(name)
  print(f"{NAME} and {CLEAN} are gone")
  return 0


def status(*_):
  known, state = machines(), read("state.json")
  for name in (NAME, CLEAN):
    try:
      print(f"{name}: " + (known[name]["State"] if own(name, known) else "not there"))
    except Refused as reason:
      print(f"{name}: {reason}")
  print("apps: " + (", ".join(read("members.json") or {}) or "none"))
  if state:
    print(f"state: a job of {state['app']} " + ("works" if alive(state["job"]) else "left the VM, the next job makes it again"))
  for name in tickets():
    print(f"turn: {describe(name)}")
  return 0


def main():
  parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
  commands = parser.add_subparsers(dest="command", required=True)
  for name in ("status", "join", "smoke", "remove"):
    command = commands.add_parser(name)
    command.set_defaults(candidate=None)
    if name != "status":
      command.add_argument("--wait", type=float, default=0, metavar="MINUTES", help="wait for the turn and for a place")
    if name == "join":
      command.add_argument("--window", action="store_true", help="show the VM, when macOS wants a person for an app without permissions")
    if name == "smoke":
      command.add_argument("--candidate", metavar="PATH", help="an .app or its ZIP")
  args = parser.parse_args()
  signal.signal(signal.SIGTERM, lambda *_: sys.exit(143))
  output = None
  work = Path(tempfile.mkdtemp(prefix="vmtest."))
  try:
    if args.command in ("join", "smoke"):
      output = vmtest.ROOT / "build/vm" / f"{time.strftime('%Y%m%d-%H%M%S')}-{args.command}"
      output.mkdir(parents=True)
    return {"status": status, "join": join, "smoke": smoke, "remove": remove}[args.command](args, output, work)
  except Refused as reason:
    print(f"Not started: {reason}", file=sys.stderr)
    if output and not any(output.iterdir()):
      output.rmdir()
    return 2
  finally:
    shutil.rmtree(work, ignore_errors=True)
    if output:
      shutil.rmtree(output / ".tools", ignore_errors=True)


if __name__ == "__main__":
  sys.exit(main())
