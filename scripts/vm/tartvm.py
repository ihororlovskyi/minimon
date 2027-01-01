"""Disposable macOS guests in Tart for tests of a menu bar app. Nothing here knows an app or a password.

The template is only ever cloned. A test runs in a clone with a name of its own, and only that clone is
deleted. Nothing of the host is shared with the guest: no folders, no clipboard, no sound.
"""
import json
import os
from pathlib import Path
import secrets
import shutil
import signal
import subprocess
import sys
import tempfile
import time

from account import Refused, username

HERE = Path(__file__).resolve().parent
GUEST_DIR = "/Users/Shared/vm-test"
GIB = 1024 ** 3
MIN_FREE_DISK = 10 * GIB
STOP_FREE_DISK = 5 * GIB
SPARE_MEMORY = 4 * GIB


class Failed(Exception):
  """The app or the guest did not do what the check expects."""


class Skipped(Exception):
  """The check could not run here. It is never counted as passed."""


class NotApplicable(Skipped):
  """This version of the app does not have what the check looks at. Nothing is left untested."""


class Busy(Refused):
  """Everything is ready, but two VMs run."""


def tart_path():
  for path in (os.environ.get("TART"), shutil.which("tart"),
               str(Path.home() / "Applications/tart.app/Contents/MacOS/tart"),
               "/Applications/tart.app/Contents/MacOS/tart"):
    if path and os.access(path, os.X_OK):
      return path
  raise Refused("Tart not found. Install it from https://tart.run or set TART to its executable.")


# Open files that tart() and the process of a VM get, so that a lock among them lasts until that ends, even without this process.
handed = ()


def tart(*arguments, **options):
  # Without this variable a clone may delete the downloaded images to make room.
  environment = dict(os.environ, TART_NO_AUTO_PRUNE="1")
  return subprocess.run([tart_path(), *arguments], env=environment, capture_output=True, pass_fds=handed, **options)


def machines(source="local"):
  result = tart("list", "--source", source, "--format", "json", timeout=60)
  if result.returncode:
    raise Refused("tart list: " + result.stderr.decode())
  try:
    found = json.loads(result.stdout)
    if not isinstance(found, list):
      raise TypeError("another kind of JSON")
    return {item["Name"]: item for item in found}
  except (ValueError, KeyError, TypeError) as error:
    raise Refused(f"tart list gave no list of VMs: {error}")


def disk_image(name):
  return Path(os.environ.get("TART_HOME", Path.home() / ".tart")) / "vms" / name / "disk.img"


def fingerprint(name):
  """Changes when anything has written to the disk of the machine."""
  info = disk_image(name).stat()
  return [info.st_size, info.st_mtime_ns]


def free_disk():
  """The least free of the volumes a run writes to: the VMs, the temporary files and the reports."""
  places = [disk_image("").parent, Path(tempfile.gettempdir()), HERE]
  # A Mac without a VM has no folder for them yet.
  return min(shutil.disk_usage(next(folder for folder in (place, *place.parents) if folder.exists())).free for place in places)


def running():
  return [name for name, item in machines().items() if item["State"] == "running"]


def wait_for_slot(minutes):
  """macOS runs two VMs at most. Waits until the owner of one ends it, and never stops one itself."""
  deadline, shown = time.monotonic() + minutes * 60, None
  while len(names := running()) >= 2:
    if time.monotonic() > deadline:
      raise Refused(f"no free place for a VM after {minutes:g} min: {' and '.join(names)} run. Ask their owner: a test never stops them.")
    if names != shown:
      print(f"Waiting up to {minutes:g} min for a place: {' and '.join(names)} run", flush=True)
      shown = names
    time.sleep(10)


def check_host(template):
  """Stops before anything starts when the test account is not set up or the Mac is not ready."""
  username()
  return check_mac(template)


def check_mac(template):
  """The Mac needs room for one more VM, and nobody may use the template."""
  known = machines()
  if template not in known:
    raise Refused(f"No VM {template}. Make it once: scripts/vm-test.sh setup --download")
  if known[template]["State"] != "stopped":
    raise Refused(f"{template} is {known[template]['State']}. Stop it yourself: a test never does.")
  if free_disk() < MIN_FREE_DISK:
    raise Refused(f"{free_disk() / GIB:.1f} GiB free on disk, {MIN_FREE_DISK / GIB:.0f} needed.")
  # Before the memory: what the two VMs hold is free again when one of them ends.
  names = [name for name, item in known.items() if item["State"] == "running"]
  if len(names) >= 2:
    raise Busy(f"{' and '.join(names)} already run, and macOS allows two VMs. Ask their owner, or wait with --wait MINUTES: "
               "a test never stops them.")
  config = json.loads(tart("get", template, "--format", "json", timeout=60).stdout)
  total = int(subprocess.check_output(["sysctl", "-n", "hw.memsize"]))
  percent = int(subprocess.check_output(["memory_pressure", "-Q"]).decode().rsplit(":", 1)[1].strip(" %\n"))
  free, needed = total * percent // 100, config["Memory"] * 1024 ** 2 + SPARE_MEMORY
  if free < needed:
    raise Refused(f"{free / GIB:.1f} GiB of memory available, {needed / GIB:.0f} needed.")
  return {"free_disk_gib": round(free_disk() / GIB, 1), "available_memory_gib": round(free / GIB, 1),
          "vm_memory_gib": config["Memory"] / 1024, "vm_cpu": config["CPU"], "template": template}


class VM:
  """A clone of a template. Nobody can guess its name, so the name alone proves that the VM is of this object."""

  def __init__(self, template, name, output, window=False):
    self.template, self.name, self.output, self.window = template, f"{name}-{secrets.token_hex(8)}", Path(output), window
    self.process = None
    # Whether there may be something to delete.
    self.created = False

  # Life of the clone

  def clone(self):
    # Set before: a clone that was interrupted has to go too.
    self.created = True
    try:
      result = tart("clone", self.template, self.name, timeout=600)
      if result.returncode:
        raise Refused("tart clone: " + result.stderr.decode())
    except BaseException:
      self.tidy()
      raise

  def keep(self, name):
    """The stopped clone is good: it gets the name it is known by, and nobody deletes it any more. Tart never takes a name that exists."""
    result = tart("rename", self.name, name, timeout=120)
    if result.returncode:
      raise Failed(f"tart rename {self.name} {name}: {result.stderr.decode()}")
    self.name, self.created = name, False

  def start(self):
    self.clone()
    options = ["--no-clipboard", "--no-audio"] + ([] if self.window else ["--no-graphics"])
    self.launch(options)
    try:
      self.wait_for_desktop()
    except Failed as reason:
      # For example another session took the last place a moment earlier.
      raise Refused(str(reason))
    if self.run("id -un").text != username():
      raise Refused(f"the guest is logged in as another user than TART_USERNAME of .env/.env, or {self.template} is made from another image")

  # What a subclass puts before the command of Tart.
  starter = ()

  def launch(self, options):
    log = open(self.output / "tart.log", "ab")
    # A session of its own: Control-C reaches this script, which then stops the VM in order.
    self.process = subprocess.Popen([*self.starter, tart_path(), "run", *options, self.name], stdin=subprocess.DEVNULL,
                                    stdout=log, stderr=log, start_new_session=True, pass_fds=handed)

  def stopped(self):
    return self.process.poll() is not None

  def wait_for_desktop(self, seconds=240):
    deadline = time.monotonic() + seconds
    while time.monotonic() < deadline:
      if self.stopped():
        raise Failed("the VM stopped: " + (self.output / "tart.log").read_text(errors="replace").strip()[-300:])
      try:
        if self.run("pgrep -x Dock && pgrep -x Finder", timeout=10, check=False).returncode == 0:
          time.sleep(5)
          self.install_tools()
          return
      except subprocess.TimeoutExpired:
        pass
      time.sleep(3)
    raise Failed(f"No desktop after {seconds} s")

  def install_tools(self):
    """Every Swift file beside this one is a program for the guest."""
    folder = self.output / ".tools"
    folder.mkdir(exist_ok=True)
    for source in sorted(HERE.glob("*.swift")):
      tool = folder / source.stem
      if not tool.exists():
        subprocess.run(["swiftc", "-O", "-target", "arm64-apple-macos14.0", "-o", str(tool), str(source)],
                       check=True, capture_output=True)
      self.run(f"chmod 755 {self.put(tool, tool.name)}")

  def reboot(self):
    before = self.run("sysctl -n kern.boottime").stdout
    self.run("sudo -n shutdown -r now", check=False, timeout=30)
    deadline = time.monotonic() + 180
    while time.monotonic() < deadline:
      time.sleep(3)
      try:
        now = self.run("sysctl -n kern.boottime", check=False, timeout=10)
        if now.returncode == 0 and now.stdout != before:
          return self.wait_for_desktop()
      except subprocess.TimeoutExpired:
        pass
    raise Failed("The guest did not come back after a restart")

  def shut_down(self):
    """An orderly shutdown from inside, for a VM that is kept."""
    self.run("sudo -n shutdown -h now", check=False, timeout=30)
    self.process.wait(timeout=120)

  def destroy(self):
    """Deletes the clone made by this object and nothing else."""
    if not self.created:
      return
    # A second Control-C must not leave the clone behind.
    handlers = {name: signal.signal(name, signal.SIG_IGN) for name in (signal.SIGINT, signal.SIGTERM)}
    try:
      try:
        tart("stop", self.name, "--timeout", "20", timeout=90)
      except subprocess.TimeoutExpired:
        # The process of this clone is ended below.
        pass
      if self.process:
        try:
          self.process.wait(timeout=30)
        except subprocess.TimeoutExpired:
          self.process.kill()
          self.process.wait()
      if self.name in machines():
        result = tart("delete", self.name, timeout=120)
        if result.returncode:
          raise Failed(f"Could not delete {self.name}: {result.stderr.decode()}")
      self.created = False
    finally:
      for name, handler in handlers.items():
        signal.signal(name, handler)

  def tidy(self):
    """destroy() for a place where an error must not hide another one or the report. What may be left is named."""
    try:
      self.destroy()
    except (Failed, Refused, subprocess.TimeoutExpired, OSError) as reason:
      print(f"The clone {self.name} may be left: {reason}", file=sys.stderr)

  # Work inside the guest

  def run(self, command, timeout=60, check=True, stdin=None):
    interactive = ["-i"] if stdin is not None else []
    result = subprocess.run([tart_path(), "exec", *interactive, self.name, "/bin/zsh", "-lc", command],
                            input=stdin, stdin=None if stdin is not None else subprocess.DEVNULL,
                            capture_output=True, timeout=timeout)
    result.text = (result.stdout + result.stderr).decode(errors="replace").strip()
    if check and result.returncode:
      raise Failed(f"{command.splitlines()[0][:120]}: exit {result.returncode}\n{result.text[-1500:]}")
    return result

  def background(self, command):
    return subprocess.Popen([tart_path(), "exec", self.name, "/bin/zsh", "-lc", command], stdin=subprocess.DEVNULL,
                            stdout=subprocess.PIPE, stderr=subprocess.STDOUT)

  def put(self, source, name):
    """Copies one named file into the guest. There is no other way in."""
    self.run(f"mkdir -p {GUEST_DIR} && cat > '{GUEST_DIR}/{name}'", stdin=Path(source).read_bytes(), timeout=300)
    return f"{GUEST_DIR}/{name}"

  def write(self, name, text):
    self.run(f"mkdir -p {GUEST_DIR} && cat > '{GUEST_DIR}/{name}'", stdin=text.encode())
    return f"{GUEST_DIR}/{name}"

  def screenshot(self, name):
    self.run(f"screencapture -x -t jpg {GUEST_DIR}/shot.jpg", timeout=30)
    data = self.run(f"cat {GUEST_DIR}/shot.jpg", timeout=30).stdout
    (self.output / "screenshots").mkdir(exist_ok=True)
    (self.output / "screenshots" / f"{name}.jpg").write_bytes(data)

  # User interface

  def ui(self, *arguments, check=True):
    quoted = " ".join("'" + str(item).replace("'", "'\\''") + "'" for item in arguments)
    result = self.run(f"{GUEST_DIR}/ui {quoted}", timeout=60, check=False)
    if check and result.returncode:
      raise Failed("ui " + " ".join(map(str, arguments)) + ": " + result.text)
    return result.stdout.decode()

  def elements(self, app):
    try:
      lines = self.ui("dump", app).splitlines()
    except Failed as reason:
      if "not running: " in str(reason):
        return []
      # A stuck channel to the guest must not look like a missing control.
      raise
    return [json.loads(line) for line in lines if line.startswith("{")]

  def element(self, app, role, name):
    """The first element with the name, or None. An empty name takes any."""
    for item in self.elements(app):
      if item["role"] == role and (not name or name in (item.get(key) for key in ("title", "label", "value", "id"))):
        return item
    return None

  def wait_for(self, what, probe, seconds=20):
    deadline = time.monotonic() + seconds
    while True:
      value, trouble = None, ""
      try:
        value = probe()
      except (Failed, AttributeError, TypeError) as reason:
        # An element that is not there yet has no value either.
        trouble = f" (last error: {reason})"
      if value:
        return value
      if time.monotonic() > deadline:
        raise Failed(f"Not seen within {seconds} s: {what}{trouble}")
      time.sleep(0.4)

  def wait_element(self, app, role, name, seconds=20):
    return self.wait_for(f"{role} \"{name}\" of {app}", lambda: self.element(app, role, name), seconds)

  def press(self, app, role, name, seconds=20):
    deadline = time.monotonic() + seconds
    while True:
      try:
        return self.ui("press", app, role, name)
      except Failed:
        if time.monotonic() > deadline:
          raise
      time.sleep(0.3)


class Report:
  def __init__(self, output, facts):
    self.output, self.facts, self.items = Path(output), facts, []
    self.vm = None
    self.on_failure = None

  def result(self, name):
    return next((item["result"] for item in self.items if item["id"] == name), None)

  def check(self, name, title, body, needs=()):
    """Runs one check. A check whose ground did not pass is skipped, never passed."""
    started = time.monotonic()
    item = {"id": name, "title": title, "result": "passed", "detail": ""}
    missing = [need for need in needs if self.result(need) != "passed"]
    try:
      if missing:
        raise Skipped("not checked: " + ", ".join(missing) + " did not pass")
      if free_disk() < STOP_FREE_DISK:
        raise Skipped("not checked: less than 5 GiB left on the disk of the host")
      item["detail"] = str(body() or "")
      if self.vm:
        self.vm.screenshot(name)
    except Skipped as reason:
      item.update(result="skipped", detail=str(reason), untested=not isinstance(reason, NotApplicable))
    except Refused:
      raise
    except Exception as error:  # Whatever went wrong in a check is a failure of this check, and the report goes on.
      item.update(result="failed", detail=f"{type(error).__name__}: {error}")
      if self.vm:
        try:
          self.vm.screenshot("FAILED-" + name)
          if self.on_failure:
            (self.output / f"FAILED-{name}.log").write_text(self.on_failure())
        except (Failed, subprocess.TimeoutExpired, OSError) as second:
          item["detail"] += f" (no evidence: {second})"
    item["seconds"] = round(time.monotonic() - started, 1)
    self.items.append(item)
    self.save()
    print(f"{item['result'].upper():8}{name}: {title}" + (f" - {item['detail'].splitlines()[0]}" if item["detail"] else ""), flush=True)
    return item["result"] == "passed"

  def untested(self):
    return [item["id"] for item in self.items if item.get("untested")]

  def counts(self):
    return {result: sum(item["result"] == result for item in self.items) for result in ("passed", "failed", "skipped")}

  def save(self):
    data = {"facts": self.facts, "counts": self.counts(), "checks": self.items}
    (self.output / "report.json").write_text(json.dumps(data, ensure_ascii=False, indent=2) + "\n")
    lines = ["# VM test report", ""]
    lines += [f"- {key}: {value}" for key, value in self.facts.items()]
    lines += ["", ", ".join(f"{count} {result}" for result, count in self.counts().items()), "",
              "| Result | Check | Detail |", "| --- | --- | --- |"]
    for item in self.items:
      detail = " ".join(item["detail"].split()).replace("|", "\\|")[:400]
      lines.append(f"| {item['result']} | {item['title']} | {detail} |")
    (self.output / "report.md").write_text("\n".join(lines) + "\n")
