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
from tartvm import Busy, Failed, Refused, Report, VM, check_host, disk_image, machines, tart, wait_for_slot  # noqa: E402
import vmtest  # noqa: E402

NAME, CLEAN = "apps-shared", "apps-shared-clean"
# Every repository with an app in the VM uses this folder, so the names and the form of its files are a contract.
FOLDER = Path.home() / "Library/Application Support/Tart VM Queue" / NAME
CONTRACT = 1
LIMIT = 15 * 60
# What an app is to macOS. Runs in the guest, only reads, and gives hashes in place of values.
LOOK = '''import hashlib, json, os, plistlib, re, subprocess, sys
home, result = os.path.expanduser("~/Library"), {}


def run(*command):
  return subprocess.run(command, capture_output=True, timeout=30).stdout


def digest(data):
  return hashlib.sha256(data).hexdigest()


for name, app in json.loads(sys.argv[1]).items():
  signature = subprocess.run(["codesign", "-dvvv", app["path"]], capture_output=True).stderr.decode()
  settings = plistlib.loads(run("defaults", "export", app["bundle"], "-"))
  files = {}
  for folder in (app["bundle"], name):
    for top, _, names in os.walk(os.path.join(home, "Application Support", folder)):
      for item in names:
        path = os.path.join(top, item)
        files[path] = digest(open(path, "rb").read())
  question = "select service, auth_value, hex(csreq) from access where client = '" + app["bundle"] + "' order by 1"
  allowed = [run("sudo", "-n", "sqlite3", "-readonly", top + "/Application Support/com.apple.TCC/TCC.db", question).decode()
             for top in ("/Library", home)]
  result[name] = {
    "code": re.findall("^CDHash=(.*)$", signature, re.M),
    # AppKit writes its own keys, such as places of windows and icons.
    "settings": digest(json.dumps({key: repr(value) for key, value in settings.items()
                                   if not key.startswith("NS") and key not in app["own"]}, sort_keys=True).encode()),
    "files": digest(json.dumps(files, sort_keys=True).encode()),
    "permissions": digest("".join(allowed).encode()),
    "process": run("pgrep", "-x", app["process"]).decode().split(),
  }
print(json.dumps(result))
'''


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
  return bool(known and known["born"]) and process(known["pid"])["born"] == known["born"]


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
    forget(mine)


# The two VMs


def mark(name):
  """What tells a VM from another one with the same name."""
  image = disk_image(name)
  info = image.stat()
  return [json.loads((image.parent / "config.json").read_text())["macAddress"], info.st_ino, int(info.st_birthtime)]


def own(name, known):
  """Whether the VM is there. Stops at one that this queue did not make: it belongs to somebody else."""
  if name not in known:
    return False
  if (read("owner.json") or {}).get(name) != mark(name):
    raise Refused(f"the VM {name} was not made by this queue. Nothing was touched. Find its owner, or delete it yourself")
  return True


def copy(source, name):
  VM(source, name, FOLDER).clone()
  write("owner.json", {**(read("owner.json") or {}), name: mark(name)})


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


def recover():
  """The holder of the turn cleans up after a job that died or did damage: state.json is what such a job leaves."""
  state, known = read("state.json"), machines()
  if known.get(NAME, {}).get("State") == "running":
    own(NAME, known)
    vm = (state or {}).get("vm")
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
  if state:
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

  def clone(self):
    if not own(NAME, machines()):
      raise Refused(f"no VM {NAME}")

  def launch(self, options):
    # Written before the start: whoever finds the file knows that the VM may not be as it was.
    state = {"app": App.name, "job": process(os.getpid()), "vm": None}
    write("state.json", state)
    super().launch(options)
    write("state.json", {**state, "vm": process(self.process.pid)})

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
  after = look(vm, apps)
  changed = [f"{name}: {part}" for name in apps for part, value in after[name].items()
             if (not value if restarted and part == "process" else value != before[name][part])]
  if changed:
    raise Failed("changed: " + ", ".join(changed))
  return f"{', '.join(apps)}: the same code, settings, files and permissions, " + ("running" if restarted else "the same process")


# Commands


def about():
  return {"bundle": App.bundle, "process": App.process, "path": f"/Applications/{App.name}.app", "own": list(App.own_settings)}


def begin(args, output, window=False):
  if args.wait:
    wait_for_slot(args.wait)
  facts = {"app": App.name, "started": time.strftime("%Y-%m-%d %H:%M:%S %z"), "host": json.dumps(check_host(NAME))}
  vm = SharedVM(output, window)
  return vm, App(vm), Report(output, facts)


def end(report, output):
  code = vmtest.finish(report, output)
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
    vm, app, report = begin(args, output, window=bool(App.PERMISSIONS))
    before = {}
    try:
      vm.start()
      report.vm = vm
      needs = []
      if members:
        report.check("others-before", "the other apps, before", lambda: all_run(vm, members) and before.update(look(vm, members)))
        needs = ["others-before"]
      report.check("equipment", "what the app needs in the VM", app.equip, needs)
      vmtest.first_install(report, vm, app, authorize=app.ask_person if App.PERMISSIONS else None)
      report.check("restart", "restart of macOS and login", lambda: vmtest.restart(vm, app), ["equipment", "authorize"])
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
      # From here on the VM is good, whatever happens to the copy.
      write("members.json", {**members, App.name: about()})
      forget("state.json")
      delete(CLEAN)
      copy(NAME, CLEAN)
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

    def over(*_):
      raise OverTime

    signal.signal(signal.SIGALRM, over)
    signal.alarm(LIMIT)
    try:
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
    except OverTime:
      report.check("time", "the job ends in time", late)
    finally:
      signal.alarm(0)
      report.vm = None
      vm.close()
    # Otherwise state.json stays, and the next job makes the VM again.
    if not archive and report.counts()["passed"] == len(report.items):
      forget("state.json")
  return end(report, output)


def late():
  raise Failed(f"stopped after {LIMIT // 60} minutes")


def remove(args, *_):
  with turn(args.wait):
    known = machines()
    # Both are looked at before one is deleted.
    for name in (NAME, CLEAN):
      if own(name, known) and known[name]["State"] != "stopped":
        raise Refused(f"{name} is {known[name]['State']}. Nothing was deleted")
    for name in (NAME, CLEAN):
      delete(name)
    for name in ("state.json", "members.json", "owner.json"):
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
