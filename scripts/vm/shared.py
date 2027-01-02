"""The one VM where all the apps are installed and tested, and the queue in front of it.

`apps-shared` is kept, and no test makes a copy of it. A job takes its turn, starts the VM, removes the earlier version of its own app,
installs and tests the new one and shuts the VM down. The tested version stays until the next job of the same app, also after a failure.
A job never changes another app: the code, settings, files and permissions of the others are compared before and after it.

What this VM cannot show is an installation on a Mac that never had the app. Every verdict names that as APART.
"""
from contextlib import contextmanager
import fcntl
import json
import os
from pathlib import Path
import plistlib
import secrets
import shlex
import signal
import subprocess
import time

from app import App
from tartvm import Busy, Failed, Refused, Report, VM, check_host, disk_image, machines, tart, wait_for_slot
import tartvm

HERE = Path(__file__).resolve().parent
NAME = "apps-shared"
# Every repository with an app in the VM uses this folder, so the names and the form of its files are a contract.
FOLDER = Path.home() / "Library/Application Support/Tart VM Queue" / NAME
CONTRACT = 2
# A job that hangs would hold the turn for ever.
LIMIT = 2 * 60 * 60
# How long a job waits for each answer of a person.
PERSON = 60 * 60
# How long the tested version may take to come back when a job ended without it.
RETURN = 15 * 60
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

  # The app itself too: its code hash stays when somebody changes a resource.
  for folder in (os.path.join(home, "Application Support", app["bundle"]), os.path.join(home, "Application Support", name), app["path"]):
    for top, folders, names in os.walk(folder, onerror=refused):
      for path in [os.path.join(top, item) for item in folders + names]:
        what = os.readlink(path) if os.path.islink(path) else "" if os.path.isdir(path) else digest(open(path, "rb").read())
        files[path] = [os.lstat(path).st_mode, what]
  question = "select service, auth_value, hex(csreq) from access where client = '" + app["bundle"] + "' order by 1"
  allowed = [run("sudo", "-n", "sqlite3", "-readonly", top + "/Application Support/com.apple.TCC/TCC.db", question).decode()
             for top in ("/Library", home)]
  sealed = subprocess.run(["codesign", "--verify", "--deep", "--strict", app["path"]], capture_output=True, timeout=60).returncode == 0
  info = plistlib.load(open(app["path"] + "/Contents/Info.plist", "rb"))
  # What macOS starts at login, in blocks that begin with their number.
  known = run("sudo", "-n", "sfltool", "dumpbtm").decode()
  if "Disposition:" not in known:
    sys.exit("macOS names nothing that starts at login")
  login = [re.findall(r"Disposition: \\[(\\w+), (\\w+)", block) for block in re.split(r"\\n *#\\d+:", known)
           if re.search("Bundle Identifier: " + re.escape(app["bundle"]) + r"\\s", block)]
  result[name] = {
    "version": info["CFBundleShortVersionString"] + ("-" + info["AppPrerelease"] if "AppPrerelease" in info else ""),
    "code": code,
    "seal": sealed,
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


# The same for a VM that macOS starts as an app of its own: this waits for its process. It holds the turn until then too.
FIND = '''for i in $(seq 90); do
  pid=$(pgrep -f "/tart run .*$1\\$")
  case $pid in
    ""|*[!0-9]*) sleep 1 ;;
    *) printf '{"pid": %s, "born": "%s"}' "$pid" "$(LC_ALL=C ps -o lstart= -p "$pid")" > "$2.new"
       mv "$2.new" "$2"
       exit 0 ;;
  esac
done
exit 1'''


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


def owner():
  """Which VMs this queue made."""
  return {**(read("owner.json") or {}), **(read("vm-owner.json") or {})}


def take_over():
  """Runners of the first form would put an old copy in place of the VM and its tested versions. They look into their own file before
  they touch a VM, so without it they refuse, also one that is in the queue already."""
  write("contract.json", CONTRACT)
  if read("owner.json") is not None:
    write("vm-owner.json", owner())
    forget("owner.json")


@contextmanager
def turn(minutes):
  """One job at a time, in the order they came. The lock ends with its process, so a crash blocks nobody."""
  (FOLDER / "tickets").mkdir(parents=True, exist_ok=True)
  contract = read("contract.json")
  if contract not in (None, 1, CONTRACT):
    raise Refused(f"the queue in {FOLDER} has the form {contract}, this copy of the runner knows {CONTRACT}")
  mine = f"tickets/{time.time_ns()}-{os.getpid()}.json"
  write(mine, {"app": App.name, "folder": str(HERE.parent.parent), **process(os.getpid())})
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
      take_over()
      yield
  finally:
    tartvm.handed = ()
    forget(mine)


# The VM


def mark(name):
  """What tells a VM from another one with the same name. The disk of a clone keeps the time of its template, its folder does not."""
  image = disk_image(name)
  address = json.loads((image.parent / "config.json").read_text())["macAddress"]
  return [address, image.stat().st_ino, int(image.parent.stat().st_birthtime)]


def own(known):
  """Whether the VM is there. Stops at one that this queue did not make: it belongs to somebody else."""
  if NAME not in known:
    return False
  if owner().get(NAME) != mark(NAME):
    raise Refused(f"the VM {NAME} was not made by this queue. Nothing was touched. Find its owner")
  return True


def make(template):
  """Once on a Mac. The clone gets a name that nobody can guess, is noted, and only then gets its own: at no moment is it a VM
  without an owner."""
  with turn(0):
    clear()
    if own(machines()):
      return f"Kept the VM {NAME}"
    making = f"{NAME}-{secrets.token_hex(8)}"
    write("vm-owner.json", {"making": making})
    # Whatever a failure leaves here is noted, and the next job deletes it.
    result = tart("clone", template, making, timeout=600)
    if result.returncode:
      raise Refused(f"tart clone {template} {making}: {result.stderr.decode()}")
    write("vm-owner.json", {NAME: mark(making), "making": making})
    result = tart("rename", making, NAME, timeout=120)
    if result.returncode or not own(machines()):
      raise Refused(f"tart rename {making} {NAME}: {result.stderr.decode()}")
    write("vm-owner.json", {NAME: mark(NAME)})
    for name in ("members.json", "state.json", "vm.json"):
      forget(name)
    return f"Made the VM {NAME} from {template}"


def clear():
  """Deletes the clone of a `setup` that died before it got its name. Nobody can guess that name."""
  known_as = owner()
  making = known_as.pop("making", None)
  known = machines()
  if making in known:
    if known[making]["State"] != "stopped":
      raise Refused(f"{making} is {known[making]['State']}. Nothing was deleted")
    result = tart("delete", making, timeout=120)
    if result.returncode:
      # Its name stays noted, and nothing new is made before it is gone.
      raise Refused(f"tart delete {making}: {result.stderr.decode()}")
  if making:
    write("vm-owner.json", known_as)


def recover():
  """The holder of the turn stops the VM of a job that died. Nothing in the VM is put back: the next job of that app replaces it."""
  clear()
  state, known = read("state.json"), machines()
  vm = read("vm.json") if state else None
  if known.get(NAME, {}).get("State") == "running" or alive(vm):
    own(known)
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
    if "saving" in state:
      # A job of the first form died when its app was in the VM already.
      write("members.json", state["saving"])
    forget("state.json")


class SharedVM(VM):
  """`apps-shared` itself. Nothing is cloned, so there is nothing to delete."""

  def __init__(self, output, window=False):
    super().__init__(NAME, NAME, output, window)
    self.name, self.launched = NAME, False
    # The other apps that ran at the start, and those of them that ended since then.
    self.others, self.ended = {}, set()
    # The version that has to be there at the end, as `there` names it, and how it gets there. Without a name any version is good.
    self.tested, self.put_back = None, None

  def clone(self):
    if not own(machines()):
      raise Refused(f"no VM {NAME}")

  def launch(self, options):
    # Written before the start: whoever finds the file knows that a job is at work, or died.
    forget("vm.json")
    write("state.json", {"app": App.name, "job": process(os.getpid())})
    self.starter = ("/bin/sh", "-c", NOTE, "sh", str(FOLDER / "vm.json"), str(tartvm.handed[0]))
    self.launched = True
    if not self.by_macos:
      return super().launch(options)
    finds = subprocess.Popen(["/bin/sh", "-c", FIND, "sh", NAME, str(FOLDER / "vm.json")], stdin=subprocess.DEVNULL,
                             start_new_session=True, pass_fds=tartvm.handed)
    try:
      super().launch(options)
      if finds.wait(timeout=30):
        raise Refused("nobody knows which process runs the VM")
    except subprocess.TimeoutExpired:
      raise Refused("nobody knows which process runs the VM")
    finally:
      finds.kill()
      finds.wait()

  def pids(self):
    return {name: self.run(f"pgrep -x '{app['process']}'", check=False).stdout.decode().split() for name, app in self.others.items()}

  def watch(self, others):
    """The apps that start at login get a minute. One that does not start is as it was before this job."""
    self.others = others
    deadline = time.monotonic() + 60
    while not all(self.pids().values()) and time.monotonic() < deadline:
      time.sleep(2)
    self.before = self.pids()

  def still(self):
    """Notes every other app that ended or started again. A restart of macOS would hide it."""
    now = self.pids()
    self.ended |= {name for name, pids in self.before.items() if pids != now[name]}

  def reboot(self):
    self.still()
    ran = {name for name, pids in self.before.items() if pids}
    super().reboot()
    deadline = time.monotonic() + 60
    while not all(pids for name, pids in self.pids().items() if name in ran) and time.monotonic() < deadline:
      time.sleep(2)
    self.before = self.pids()
    self.ended |= {name for name in ran if not self.before[name]}

  def ends(self, seconds):
    deadline = time.monotonic() + seconds
    while not self.stopped() or machines()[NAME]["State"] == "running":
      if time.monotonic() > deadline:
        raise Failed(f"{NAME} does not stop")
      time.sleep(1)

  def close(self):
    """An orderly shutdown from inside, so that the tested version is on the disk."""
    if not self.launched:
      return
    # A second Control-C must not leave the VM running.
    handlers = {name: signal.signal(name, signal.SIG_IGN) for name in (signal.SIGINT, signal.SIGTERM)}
    try:
      if not self.stopped():
        try:
          self.run("sudo -n shutdown -h now", check=False, timeout=30)
          self.ends(120)
        except (Failed, Refused, subprocess.TimeoutExpired):
          tart("stop", NAME, "--timeout", "20", timeout=90)
          self.ends(60)
      forget("state.json")
    finally:
      for name, handler in handlers.items():
        signal.signal(name, handler)


# A job


def look(vm, apps):
  file = vm.write("look.py", LOOK)
  return json.loads(vm.run(f"python3 {file} {shlex.quote(json.dumps(apps))}", timeout=120).stdout) if apps else {}


def failed(reason):
  raise Failed(reason)


@contextmanager
def limited(report, seconds):
  def over(*_):
    raise OverTime

  previous = signal.signal(signal.SIGALRM, over)
  signal.alarm(seconds)
  try:
    yield
  except OverTime:
    report.check("time", "the job ends in time", lambda: failed(f"stopped after {seconds // 60} minutes"))
  finally:
    signal.alarm(0)
    signal.signal(signal.SIGALRM, previous)


def about():
  return {"bundle": App.bundle, "process": App.process, "path": f"/Applications/{App.name}.app", "own": list(App.own_settings)}


def note_others(report, vm, others, before):
  broken = [name for name, item in others.items() if "unfinished" in item and not yes(vm, f"test -e '{item['path']}'")]
  for name in broken:
    # Its own job was broken off between two installations. There is nothing to compare until its next job.
    del others[name]
  vm.watch(others)
  before.update(look(vm, others))
  names = [f"{name} {item['version']}" for name, item in before.items()] + [f"{name} (not there, its last job was broken off)" for name in broken]
  report.facts["other apps in the VM"] = ", ".join(names) or "none"
  return report.facts["other apps in the VM"]


def yes(vm, question):
  """A lost connection is no answer."""
  answer = vm.run(f"if {question}; then echo yes; else echo no; fi").text
  if answer not in ("yes", "no"):
    raise Failed(f"nobody knows whether {question}: {answer}")
  return answer == "yes"


def unchanged(vm, others, before):
  """A restart of macOS gives the other apps another process, and nothing else."""
  if not others:
    return "no other app is in the VM"
  vm.still()
  after = look(vm, others)
  changed = [f"{name}: {part}" for name in others for part, value in after[name].items()
             if (bool(value) != bool(before[name][part]) if part == "process" else value != before[name][part])]
  changed += [f"{name}: ended" for name in sorted(vm.ended)]
  if changed:
    raise Failed("changed: " + ", ".join(changed))
  return f"{', '.join(others)}: the same code, settings, files, permissions and start at login"


def there(vm):
  """The version, the commit and the code hash of this app in the VM, or nothing when it is not there or not whole. Two signatures of
  one commit are two apps to macOS."""
  if not yes(vm, f"codesign --verify --deep --strict '{about()['path']}' 2>/dev/null"):
    return None
  info = plistlib.loads(vm.run(f"plutil -convert xml1 -o - '{about()['path']}/Contents/Info.plist'").stdout)
  prerelease = "-" + info["AppPrerelease"] if "AppPrerelease" in info else ""
  signed = vm.run(f"codesign -dvvv '{about()['path']}' 2>&1 | sed -n 's/^CDHash=//p'").text
  if not signed:
    raise Failed("macOS names no code hash")
  return f"v{info['CFBundleShortVersionString']}{prerelease}, commit {info.get('AppCommit', 'unknown')}, code {signed}"


def stays(report, vm):
  """Whatever the checks said, the tested version is in the VM for the next job and for a presentation."""
  found, back = there(vm), ""
  if vm.put_back and (not found or vm.tested not in (None, found)):
    vm.put_back(vm)
    found, back = there(vm), ", installed again at the end"
  if not found or vm.tested not in (None, found):
    raise Failed(f"{found or 'nothing'} is in the VM")
  report.facts["stays in the VM"] = found
  write("members.json", {**(read("members.json") or {}), App.name: {**about(), "version": found}})
  return found + back


def start_again(vm, others):
  """After a person worked in the window. Without one the VM starts once more, only to look."""
  try:
    vm.start()
    vm.watch(others)
  except Refused as reason:
    raise Failed(str(reason))


def unfinished():
  """Until this is taken back nobody knows whether the app is whole."""
  write("members.json", {**(read("members.json") or {}), App.name: {**about(), "unfinished": True}})


def until_closed(vm):
  print(f"{NAME} is open. Shut macOS down in its window, or stop this command, when you are done. Other jobs wait until then.", flush=True)
  while not vm.stopped():
    time.sleep(2)


@contextmanager
def session(wait, output, facts, window=False, hold=False, seconds=LIMIT):
  """One turn in the VM. The block gets the VM and the report. With `hold` a person keeps the window after a job without a failure."""
  with turn(wait):
    recover()
    if not own(machines()):
      raise Refused(f"no VM {NAME}. Make it once: scripts/vm-test.sh setup --download")
    if wait:
      wait_for_slot(wait)
    facts["started"] = time.strftime("%Y-%m-%d %H:%M:%S %z")
    facts["host"] = json.dumps(check_host(NAME))
    facts["apart, not tested here"] = "; ".join(App.apart)
    members = read("members.json") or {}
    others, before = {name: item for name, item in members.items() if name != App.name}, {}
    base = App.window_vm if window else VM
    vm = (SharedVM if base is VM else type("SharedVM", (SharedVM, base), {}))(output, window)
    report = Report(output, facts)
    try:
      with limited(report, seconds):
        vm.start()
        report.vm = vm
        unfinished()
        facts["macOS"] = vm.run("sw_vers -productVersion").text
        report.check("others-before", "the other apps, before", lambda: note_others(report, vm, others, before))
        try:
          yield vm, report
        except Exception as error:
          broken = f"{type(error).__name__}: {error}"
          report.check("job", "the job comes to its end", lambda: failed(broken))
      # Also after a job that took too long.
      with limited(report, RETURN):
        report.check("stays", "the tested version stays in the VM", lambda: stays(report, vm), always=True)
        report.check("others", "the other apps stay as they were", lambda: unchanged(vm, others, before), ["others-before"])
      if hold and not report.counts()["failed"] and report.result("stays") == "passed":
        report.vm, put_back = None, vm.put_back
        unfinished()
        until_closed(vm)
        vm.close()
        vm = SharedVM(output)
        vm.tested, vm.put_back = facts["stays in the VM"], put_back
        with limited(report, RETURN):
          report.check("window", "the VM starts once more after the window was closed", lambda: start_again(vm, others),
                       always=True)
          report.check("stays-window", "the tested version is still there", lambda: stays(report, vm), ["window"], always=True)
          report.check("others-window", "the other apps stay as they were while a person worked",
                       lambda: unchanged(vm, others, before), ["window", "others-before"])
    finally:
      report.vm = None
      vm.close()


def status():
  known, state = machines(), read("state.json")
  try:
    print(f"{NAME}: " + (known[NAME]["State"] if own(known) else "not there"))
  except Refused as reason:
    print(f"{NAME}: {reason}")
  apps = [f"{name} {'(its last job did not end)' if 'unfinished' in item else item.get('version', '')}".strip()
          for name, item in (read("members.json") or {}).items()]
  print("apps: " + (", ".join(apps) or "none"))
  if state:
    print(f"state: a job of {state['app']} " + ("works" if alive(state["job"]) else "died, the next job cleans up"))
  for name in tickets():
    print(f"turn: {describe(name)}")
  return 0
