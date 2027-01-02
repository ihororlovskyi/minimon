"""Checks of the queue of the shared VM. They need no VM: python3 scripts/vm/test_shared.py"""
import contextlib
import fcntl
import io
import json
import os
from pathlib import Path
import plistlib
import shutil
import signal
import subprocess
import sys
import tempfile
import time
import unittest
from unittest import mock

sys.dont_write_bytecode = True
HERE = Path(__file__).resolve().parent
sys.path.insert(0, str(HERE))
import shared  # noqa: E402
import tartvm  # noqa: E402

# A job in a process of its own: takes the turn, writes a line, works, writes another line.
JOB = """import sys, time
from pathlib import Path
sys.dont_write_bytecode = True
sys.path.insert(0, sys.argv[1])
import shared
shared.FOLDER = Path(sys.argv[2])
with shared.turn(1):
  with open(sys.argv[3], "a") as log:
    log.write(sys.argv[4] + " begins\\n")
    log.flush()
    time.sleep(float(sys.argv[5]))
    log.write(sys.argv[4] + " ends\\n")
"""
MEMBERS = {"One": {"bundle": "one", "process": "one", "path": "/Applications/One.app", "own": []},
           "Two": {"bundle": "two", "process": "two", "path": "/Applications/Two.app", "own": []}}
# What the program of the guest calls. Each can be told to fail.
BLOCK = " #1:\\n  Disposition: [%s, allowed, notified] (11)\\n  Bundle Identifier: %s\\n"
SUDO = "case $2 in sfltool) printf '" + BLOCK + "';; *) echo row;; esac"
TOOLS = {"sudo": SUDO % ("enabled", "one"), "codesign": 'echo "CDHash=abc" >&2', "defaults": 'echo "<plist version=\\"1.0\\"><dict/></plist>"', "pgrep": "echo 7"}


class QueueTest(unittest.TestCase):
  def setUp(self):
    self.folder = Path(self.enterContext(tempfile.TemporaryDirectory()) if hasattr(self, "enterContext") else self.temporary())
    patch = mock.patch.object(shared, "FOLDER", self.folder / "queue")
    patch.start()
    self.addCleanup(patch.stop)
    (shared.FOLDER / "tickets").mkdir(parents=True)
    shared.write("contract.json", shared.CONTRACT)
    self.log = self.folder / "log"
    self.printed = io.StringIO()
    redirect = contextlib.redirect_stdout(self.printed)
    redirect.__enter__()
    self.addCleanup(redirect.__exit__, None, None, None)

  def temporary(self):
    folder = tempfile.TemporaryDirectory()
    self.addCleanup(folder.cleanup)
    return folder.name

  def job(self, name, seconds):
    child = subprocess.Popen([sys.executable, "-c", JOB, str(HERE), str(shared.FOLDER), str(self.log), name, str(seconds)])
    self.addCleanup(lambda: child.poll() is None and (child.kill(), child.wait()))
    return child

  def wait_for(self, text):
    deadline = time.monotonic() + 20
    while not (self.log.exists() and text in self.log.read_text()):
      self.assertLess(time.monotonic(), deadline, f"no {text}")
      time.sleep(0.05)


class TurnTest(QueueTest):
  def test_jobs_never_overlap(self):
    for child in [self.job(name, 0.3) for name in "abc"]:
      self.assertEqual(child.wait(timeout=30), 0)
    lines = self.log.read_text().split()[::2]
    self.assertEqual(lines[::2], lines[1::2])
    self.assertEqual(sorted(set(lines)), ["a", "b", "c"])
    self.assertEqual(shared.tickets(), [])

  def test_a_killed_job_blocks_nobody(self):
    child = self.job("a", 60)
    self.wait_for("a begins")
    child.kill()
    child.wait()
    self.assertEqual(self.job("b", 0).wait(timeout=30), 0)
    self.assertEqual(shared.tickets(), [])

  def test_without_waiting_it_names_who_is_first(self):
    self.job("a", 60)
    self.wait_for("a begins")
    with self.assertRaisesRegex(shared.Busy, shared.App.name):
      with shared.turn(0):
        self.fail("two jobs at once")
    self.assertEqual(len(shared.tickets()), 1)

  def test_the_ticket_of_a_number_that_another_process_has_now_is_dead(self):
    shared.write("tickets/1-1.json", {"app": "Old", "folder": "", "pid": os.getpid(), "born": "long ago"})
    with shared.turn(0):
      self.assertEqual(len(shared.tickets()), 1)

  def test_another_form_of_the_queue_is_not_touched(self):
    shared.write("contract.json", shared.CONTRACT + 1)
    with self.assertRaises(shared.Refused):
      with shared.turn(0):
        self.fail("unknown form")

  def test_the_first_form_is_taken_over(self):
    """Runners of the first form put an old copy in place of the VM. They refuse the new number."""
    shared.write("contract.json", 1)
    with shared.turn(0):
      self.assertEqual(shared.read("contract.json"), 2)

  def test_a_runner_of_the_first_form_finds_no_vm_of_its_own(self):
    """One that waits read the old number already. It looks for its VM in owner.json when its turn comes."""
    shared.write("owner.json", {"one": ["mark"]})
    self.assertEqual(shared.owner(), {"one": ["mark"]})
    with shared.turn(0):
      self.assertIsNone(shared.read("owner.json"))
      self.assertEqual(shared.owner(), {"one": ["mark"]})


class Machines(QueueTest):
  """Tart with made-up VMs, each with a folder of its own."""

  def setUp(self):
    super().setUp()
    self.known, self.commands, self.vm_process, self.dies = {}, [], None, None
    for target in (shared, tartvm):
      for name, value in (("machines", lambda *_: {key: dict(item) for key, item in self.known.items()}), ("tart", self.tart),
                          ("disk_image", lambda name: self.folder / "vms" / name / "disk.img")):
        patch = mock.patch.object(target, name, value)
        patch.start()
        self.addCleanup(patch.stop)

  def make(self, name, state="stopped"):
    folder = self.folder / "vms" / name
    folder.mkdir(parents=True)
    (folder / "disk.img").write_text("")
    (folder / "config.json").write_text(json.dumps({"macAddress": f"mac {name} {time.time_ns()}"}))
    self.known[name] = {"State": state}

  def tart(self, command, *arguments, **_):
    if self.dies == command:
      raise KeyboardInterrupt
    # A clone is made under a name nobody can guess: the tests only want to know for whom.
    if command == "rename":
      self.commands[-1] = (*self.commands[-1][:2], arguments[1])
    else:
      self.commands.append((command, *arguments[:2]) if command != "stop" else (command, arguments[0]))
    if command == "clone":
      self.make(arguments[1])
    elif command == "delete":
      del self.known[arguments[0]]
      for path in sorted((self.folder / "vms" / arguments[0]).iterdir()):
        path.unlink()
      (self.folder / "vms" / arguments[0]).rmdir()
    elif command == "rename":
      os.rename(self.folder / "vms" / arguments[0], self.folder / "vms" / arguments[1])
      self.known[arguments[1]] = self.known.pop(arguments[0])
    elif command == "stop":
      self.vm_process.kill()
      self.vm_process.wait()
      self.known[arguments[0]]["State"] = "stopped"
    return mock.Mock(returncode=0)

  def kept(self, state="stopped"):
    self.make(shared.NAME)
    shared.write("vm-owner.json", {shared.NAME: shared.mark(shared.NAME)})
    self.known[shared.NAME]["State"] = state
    shared.write("members.json", MEMBERS)

  def running(self, name=None):
    """A process that looks like Tart with this VM."""
    self.vm_process = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(60)", "run", name or shared.NAME])
    self.addCleanup(lambda: self.vm_process.poll() is None and (self.vm_process.kill(), self.vm_process.wait()))
    return shared.process(self.vm_process.pid)


DEAD = {"pid": 1, "born": "long ago"}


def left(job, vm):
  """What a job with a VM leaves in the folder."""
  shared.write("state.json", {"app": "One", "job": job})
  shared.write("vm.json", vm)


class RecoverTest(Machines):
  def refused(self):
    with self.assertRaises(shared.Refused):
      shared.recover()
    self.assertEqual(self.commands, [])

  def test_a_vm_of_somebody_else_is_never_touched(self):
    self.make(shared.NAME, "running")
    self.refused()
    self.known[shared.NAME]["State"] = "stopped"
    for command in (lambda: shared.make("base"), lambda: shared.SharedVM("/tmp").clone()):
      with self.assertRaises(shared.Refused):
        command()
    self.assertEqual(self.commands, [])

  def test_the_same_name_made_again_is_a_vm_of_somebody_else(self):
    self.kept()
    self.tart("delete", shared.NAME)
    self.make(shared.NAME)
    with self.assertRaises(shared.Refused):
      shared.own(self.known)

  def test_a_running_vm_without_a_state_is_not_touched(self):
    self.kept("running")
    self.refused()

  def test_a_running_vm_of_a_living_job_is_not_touched(self):
    self.kept("running")
    left(shared.process(os.getpid()), self.running())
    self.refused()

  def test_a_running_vm_of_another_process_is_not_touched(self):
    self.kept("running")
    left(DEAD, DEAD)
    self.refused()
    left(DEAD, self.running("another-vm"))
    self.refused()
    left(DEAD, None)
    self.refused()

  def test_what_a_dead_job_left_is_stopped_and_stays(self):
    """No copy takes its place: it would hold older versions of the other apps."""
    self.kept("running")
    left(DEAD, self.running())
    shared.recover()
    self.assertEqual(self.commands, [("stop", shared.NAME)])
    self.assertIsNone(shared.read("state.json"))
    self.assertEqual(shared.read("members.json"), MEMBERS)
    self.commands.clear()
    shared.recover()
    self.assertEqual(self.commands, [])

  def test_an_app_of_its_own_is_noted_while_the_turn_lasts(self):
    """Tart with sound is no child of the job. Its process is noted by a helper that outlives the job and holds the turn."""
    name, note = f"vm-{os.getpid()}", self.folder / "vm.json"
    with open(self.folder / "lock", "w") as lock:
      fcntl.flock(lock, fcntl.LOCK_EX)
      helper = subprocess.Popen(["/bin/sh", "-c", shared.FIND, "sh", name, str(note)], pass_fds=[lock.fileno()])
      self.addCleanup(lambda: helper.poll() is None and (helper.kill(), helper.wait()))
    with open(self.folder / "lock", "w") as lock:
      with self.assertRaises(BlockingIOError):
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
      started = subprocess.Popen([sys.executable, "-c", "import time; time.sleep(60)", "/x/tart", "run", "--option", name])
      self.addCleanup(lambda: (started.kill(), started.wait()))
      self.assertEqual(helper.wait(timeout=20), 0)
      noted = json.loads(note.read_text())
      self.assertEqual((noted["pid"], shared.alive(noted)), (started.pid, True))
      fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)

  def test_the_app_of_a_dead_job_of_the_first_form_is_known(self):
    self.kept()
    both = {**MEMBERS, "Three": {"bundle": "three"}}
    shared.write("state.json", {"app": "Three", "job": DEAD, "saving": both})
    shared.recover()
    self.assertEqual(shared.read("members.json"), both)
    self.assertIsNone(shared.read("state.json"))

  def test_setup_makes_the_vm_once(self):
    self.make("base")
    self.assertIn("Made", shared.make("base"))
    self.assertEqual(self.commands, [("clone", "base", shared.NAME)])
    self.assertNotIn("making", shared.read("vm-owner.json"))
    self.assertIn("Kept", shared.make("base"))
    self.assertEqual(len(self.commands), 1)

  def test_a_setup_that_died_leaves_nothing(self):
    self.make("base")
    self.dies = "rename"
    with self.assertRaises(KeyboardInterrupt):
      shared.make("base")
    self.dies = None
    self.assertEqual(len(self.known), 2)
    shared.recover()
    self.assertEqual(set(self.known), {"base"})

  def test_a_setup_that_died_after_the_name_is_finished(self):
    self.make("base")
    real, count = shared.write, 0

    def dies(name, data):
      nonlocal count
      count += name == "vm-owner.json"
      if count == 3:
        raise KeyboardInterrupt
      real(name, data)

    with mock.patch.object(shared, "write", dies), self.assertRaises(KeyboardInterrupt):
      shared.make("base")
    self.assertIn("Kept", shared.make("base"))
    self.assertEqual(set(self.known), {"base", shared.NAME})

  def test_a_vm_that_somebody_makes_with_the_name_meanwhile_is_theirs(self):
    self.make("base")
    self.dies = "rename"
    with self.assertRaises(KeyboardInterrupt):
      shared.make("base")
    self.dies = None
    self.make(shared.NAME)
    with self.assertRaises(shared.Refused):
      shared.make("base")
    self.assertEqual(set(self.known), {"base", shared.NAME})

  def test_the_turn_is_kept_until_the_note_is_there(self):
    """The job dies right after it started the process of the VM: nobody else gets the turn before the note, and everybody after it."""
    late = shared.NOTE.replace("printf", "sleep 1.5; printf", 1)
    with shared.turn(0):
      number = tartvm.handed[0]
      child = subprocess.Popen(["/bin/sh", "-c", late, "sh", str(shared.FOLDER / "vm.json"), str(number), "/bin/sleep", "60"],
                               pass_fds=[number])
      self.addCleanup(lambda: (child.kill(), child.wait()))
    # Leaving the turn closes the file here, as the death of the job does.
    self.assertIsNone(shared.read("vm.json"))
    with self.assertRaises(shared.Busy):
      with shared.turn(0):
        self.fail("the turn was free before the note")
    with shared.turn(1):
      self.assertTrue(shared.alive(shared.read("vm.json")))

  def test_a_clone_that_outlives_its_job_keeps_the_turn(self):
    fake, done = self.folder / "tart", self.folder / "done"
    fake.write_text(f"#!/bin/sh\necho begins > '{self.log}'\nsleep 2\ntouch '{done}'\n")
    fake.chmod(0o755)
    code = JOB.split("with shared.turn")[0] + "with shared.turn(1):\n  shared.tartvm.tart('clone', 'a', 'b')\n"
    job = subprocess.Popen([sys.executable, "-c", code, str(HERE), str(shared.FOLDER)], env={**os.environ, "TART": str(fake)})
    self.wait_for("begins")
    job.kill()
    job.wait()
    with self.assertRaises(shared.Busy):
      with shared.turn(0):
        self.fail("the turn was free during the clone")
    with shared.turn(1):
      self.assertTrue(done.exists())

  def test_a_clone_that_cannot_be_deleted_stays_noted(self):
    self.make("apps-shared-1234")
    shared.write("vm-owner.json", {"making": "apps-shared-1234"})
    failing = lambda *_, **__: mock.Mock(returncode=1, stderr=b"no")
    for command in (shared.recover, lambda: shared.make("base")):
      with mock.patch.object(shared, "tart", failing), self.assertRaises(shared.Refused):
        command()
      self.assertEqual(shared.read("vm-owner.json")["making"], "apps-shared-1234")

  def test_tart_is_noted_before_it_runs(self):
    """The command that stands for Tart sees its own number in the file already."""
    note = self.folder / "vm.json"
    spare = os.open(os.devnull, os.O_RDONLY)
    self.addCleanup(os.close, spare)
    child = subprocess.run(["/bin/sh", "-c", shared.NOTE, "sh", str(note), str(spare), "/bin/sh", "-c", 'echo $$; cat "$1"', "sh", str(note)],
                           capture_output=True, text=True, check=True, pass_fds=[spare])
    number, line = child.stdout.split("\n", 1)
    self.assertEqual(json.loads(line)["pid"], int(number))
    started = subprocess.Popen(["/bin/sh", "-c", shared.NOTE, "sh", str(note), str(spare), "/bin/sleep", "60"], pass_fds=[spare])
    self.addCleanup(lambda: (started.kill(), started.wait()))
    deadline = time.monotonic() + 10
    while json.loads(note.read_text())["pid"] != started.pid and time.monotonic() < deadline:
      time.sleep(0.05)
    self.assertTrue(shared.alive(json.loads(note.read_text())))


class SessionTest(Machines):
  """One whole turn with a made-up guest."""

  def setUp(self):
    super().setUp()
    self.kept()
    self.seen = {"Two": {"version": "1", "code": ["1"], "process": ["7"]}}
    self.look = mock.Mock(side_effect=lambda _, apps: {name: dict(self.seen[name]) for name in apps})
    self.ended, self.calls, self.whole = set(), [], "yes"

  def session(self, body=lambda vm, report: None, start=None, closes=None, **options):
    """Returns the report after one turn of the app One."""
    test = self

    class Guest(shared.SharedVM):
      def start(self):
        test.calls.append("start")
        left(shared.process(os.getpid()), DEAD)
        if start:
          raise start

      def watch(self, others):
        self.before = {name: ["7"] for name in others}

      def still(self):
        self.ended |= test.ended

      def run(self, command, **_):
        answer = mock.Mock(stdout=plistlib.dumps({"CFBundleShortVersionString": "0.0.9", "AppCommit": "abc"}), returncode=0)
        answer.text = test.whole if "then echo yes" in command else "c0de" if "codesign" in command else "14.8"
        return answer

      def screenshot(self, name):
        pass

      def close(self):
        test.calls.append("close")
        shared.forget("state.json")

      def stopped(self):
        test.calls.append("waits")
        return True

    app = mock.Mock(bundle="one", process="one", own_settings=(), window_vm=tartvm.VM)
    app.name, app.apart = "One", ("a", "b")
    output = self.folder / "output"
    output.mkdir(exist_ok=True)
    with mock.patch.multiple(shared, App=app, SharedVM=Guest, look=self.look, check_host=mock.Mock(return_value={})):
      with shared.session(0, output, {}, **options) as (vm, report):
        body(vm, report)
    return report

  def test_the_tested_version_stays(self):
    during = []
    report = self.session(lambda *_: during.append(shared.read("members.json")))
    self.assertTrue(during[0]["One"]["unfinished"])
    self.assertEqual(during[0]["Two"], MEMBERS["Two"])
    one = shared.read("members.json")["One"]
    self.assertEqual((one["version"], "unfinished" in one), ("v0.0.9, commit abc, code c0de", False))
    self.assertEqual(report.facts["stays in the VM"], "v0.0.9, commit abc, code c0de")
    self.assertEqual(report.facts["apart, not tested here"], "a; b")
    self.assertEqual(report.facts["other apps in the VM"], "Two 1")
    self.assertEqual(report.counts(), {"passed": 3, "failed": 0, "skipped": 0})
    self.assertEqual((self.commands, self.calls), ([], ["start", "close"]))

  def test_it_stays_after_a_failure_too(self):
    def fails(_, report):
      report.check("x", "", mock.Mock(side_effect=tartvm.Failed("no")))
    report = self.session(fails)
    self.assertEqual((report.counts()["failed"], report.result("stays")), (1, "passed"))
    self.assertIn("One", shared.read("members.json"))
    self.assertEqual(self.commands, [])

  def test_it_comes_back_when_the_job_ended_without_it(self):
    for seconds in (shared.LIMIT, 1):
      found = iter(["v0.0.8, commit old", "v0.0.9, commit abc, code c0de"])

      def body(vm, _):
        vm.tested, vm.put_back = "v0.0.9, commit abc, code c0de", mock.Mock()
        self.vm = vm
        if seconds == 1:
          time.sleep(30)
      with mock.patch.object(shared, "there", lambda _: next(found)):
        report = self.session(body, seconds=seconds)
      self.vm.put_back.assert_called_once()
      self.assertEqual(report.result("stays"), "passed")
      self.assertNotIn("unfinished", shared.read("members.json")["One"])

  def test_another_version_at_the_end_is_a_failure(self):
    def body(vm, _):
      vm.tested, vm.put_back = "v1, commit x", mock.Mock()
    self.assertEqual(self.session(body).result("stays"), "failed")
    self.assertTrue(shared.read("members.json")["One"]["unfinished"])

  def test_an_app_whose_job_was_broken_off_is_compared_when_it_is_whole(self):
    shared.write("members.json", {"Two": {**MEMBERS["Two"], "unfinished": True}})
    self.assertEqual(self.session().facts["other apps in the VM"], "Two 1")
    # It is there, so nobody may leave it out because something cannot be read.
    self.look.side_effect = tartvm.Failed("no settings")
    shared.write("members.json", {"Two": {**MEMBERS["Two"], "unfinished": True}})
    self.assertEqual(self.session().result("others-before"), "failed")
    self.look.side_effect, self.whole = lambda *_: {}, "no"
    shared.write("members.json", {"Two": {**MEMBERS["Two"], "unfinished": True}})
    with mock.patch.object(shared, "there", lambda _: "v1, commit x"):
      report = self.session()
    self.assertIn("Two (not there, its last job was broken off)", report.facts["other apps in the VM"])
    self.assertEqual(report.result("others"), "passed")
    self.assertTrue(shared.read("members.json")["Two"]["unfinished"])

  def test_a_change_of_another_app_is_a_failure(self):
    report = self.session(lambda *_: self.seen["Two"].update(code=["2"]))
    self.assertEqual(report.result("others"), "failed")
    self.assertIn("changed: Two: code", report.items[-1]["detail"])

  def test_another_app_that_ended_is_a_failure_also_when_it_came_back(self):
    report = self.session(lambda *_: self.ended.add("Two"))
    self.assertIn("Two: ended", report.items[-1]["detail"])

  def test_an_app_alone_changes_nobody(self):
    shared.write("members.json", {"One": MEMBERS["One"]})
    self.assertEqual(self.session().counts()["passed"], 3)

  def test_a_vm_that_does_not_start_changes_no_list(self):
    with self.assertRaises(shared.Refused):
      self.session(start=shared.Refused("no desktop"))
    self.assertEqual(set(shared.read("members.json")), {"One", "Two"})
    self.assertEqual(self.calls, ["start", "close"])

  def test_a_job_over_its_time_ends(self):
    started = time.monotonic()
    report = self.session(lambda *_: time.sleep(30), seconds=1)
    self.assertLess(time.monotonic() - started, 10)
    self.assertEqual(report.result("time"), "failed")
    self.assertEqual(self.calls, ["start", "close"])
    self.assertEqual(signal.alarm(0), 0)

  def test_an_error_between_the_checks_is_a_failure_and_the_version_comes_back(self):
    def body(vm, _):
      vm.tested, vm.put_back = "v0.0.9, commit abc, code c0de", mock.Mock()
      self.vm = vm
      raise ValueError("no such setting")
    found = iter([None, "v0.0.9, commit abc, code c0de"])
    with mock.patch.object(shared, "there", lambda _: next(found)):
      report = self.session(body)
    self.vm.put_back.assert_called_once()
    self.assertEqual((report.result("job"), report.result("stays")), ("failed", "passed"))

  def test_a_full_disk_does_not_keep_the_version_away(self):
    def body(vm, _):
      vm.tested, vm.put_back = "v0.0.9, commit abc, code c0de", mock.Mock()
      self.vm = vm
    found = iter([None, "v0.0.9, commit abc, code c0de"])
    with mock.patch.object(shared, "there", lambda _: next(found)), mock.patch.object(tartvm, "free_disk", lambda: 0):
      report = self.session(body)
    self.vm.put_back.assert_called_once()
    self.assertEqual((report.result("stays"), report.result("others")), ("passed", "skipped"))

  def test_a_job_that_is_stopped_shuts_the_vm_down(self):
    with self.assertRaises(SystemExit):
      self.session(lambda *_: sys.exit(143))
    self.assertEqual(self.calls, ["start", "close"])
    # The next jobs of the others still know that the app is there.
    self.assertTrue(shared.read("members.json")["One"]["unfinished"])

  def test_a_person_keeps_the_window_only_after_a_good_job(self):
    report = self.session(window=True, hold=True)
    self.assertEqual(self.calls, ["start", "waits", "close", "start", "close"])
    self.assertEqual([report.result(name) for name in ("window", "stays-window", "others-window")], ["passed"] * 3)
    self.assertNotIn("unfinished", shared.read("members.json")["One"])
    # A person can remove the app there. Then it comes back, or the job fails.
    def body(vm, _):
      vm.tested, vm.put_back = "v1", self.back
    self.back = mock.Mock()
    for at_last, result in (("v1", "passed"), (None, "failed")):
      found = iter(["v1", None, at_last])
      with mock.patch.object(shared, "there", lambda _: next(found)):
        report = self.session(body, window=True, hold=True)
      self.assertEqual(report.result("stays-window"), result)
    self.assertEqual(self.back.call_count, 2)
    self.assertEqual(report.result("stays-window"), "failed")
    self.assertTrue(shared.read("members.json")["One"]["unfinished"])
    self.calls.clear()
    self.session(lambda _, report: report.check("x", "", mock.Mock(side_effect=tartvm.Failed("no"))), window=True, hold=True)
    self.assertEqual(self.calls, ["start", "close"])

  def test_without_the_vm_nothing_starts(self):
    self.tart("delete", shared.NAME)
    with self.assertRaisesRegex(shared.Refused, "setup"):
      self.session()
    self.assertEqual(self.calls, [])


class SharedVMTest(Machines):
  def guest(self, *answers):
    """`answers` are the processes of the app Two, one look after another."""
    vm = shared.SharedVM(self.folder)
    vm.others = {"Two": MEMBERS["Two"]}
    vm.pids = mock.Mock(side_effect=[{"Two": list(pids)} for pids in answers])
    return vm

  def reboot(self, *answers):
    vm = self.guest(*answers)
    vm.before = {"Two": ["7"]}
    with mock.patch.object(tartvm.VM, "reboot"), mock.patch.object(shared.time, "sleep"), \
         mock.patch.object(shared.time, "monotonic", side_effect=range(0, 1000, 40)):
      vm.reboot()
    return vm.ended

  def test_a_restart_does_not_hide_an_app_that_ended(self):
    self.assertEqual(self.reboot("7", "8", "8"), set())
    self.assertEqual(self.reboot("", "8", "8"), {"Two"})
    self.assertEqual(self.reboot("9", "8", "8"), {"Two"})
    self.assertEqual(self.reboot("7", "", "", "", ""), {"Two"})

  def test_it_is_shut_down_from_inside(self):
    self.kept("running")
    shared.write("state.json", {"app": "One", "job": DEAD})
    vm = shared.SharedVM(self.folder)
    vm.close()
    self.assertIsNotNone(shared.read("state.json"))
    vm.launched, over = True, []
    vm.stopped = lambda: bool(over)

    def run(command, **_):
      over.append(command)
      self.known[shared.NAME]["State"] = "stopped"
    vm.run = run
    vm.close()
    self.assertEqual(over, ["sudo -n shutdown -h now"])
    self.assertEqual(self.commands, [])
    self.assertIsNone(shared.read("state.json"))


class LookTest(unittest.TestCase):
  def setUp(self):
    self.folder = Path(tempfile.mkdtemp())
    self.addCleanup(shutil.rmtree, self.folder)

  def guest(self, tools, resource="a", link="Resources"):
    """Runs the program of the guest with made-up tools of macOS."""
    folder = self.folder / "home"
    folder.mkdir()
    try:
      for name, body in tools.items():
        (Path(folder) / name).write_text(f"#!/bin/sh\n{body}\n")
        (Path(folder) / name).chmod(0o755)
      contents = Path(folder) / "One.app/Contents"
      contents.mkdir(parents=True)
      (contents / "Info.plist").write_bytes(plistlib.dumps({"CFBundleShortVersionString": "0.0.9", "AppPrerelease": "rc1"}))
      (contents / "Resources").mkdir()
      (contents / "Resources/a").write_text(resource)
      (contents / "Resources/link").symlink_to("nowhere")
      (contents / "Current").symlink_to(link)
      apps = {"One": {**MEMBERS["One"], "path": str(contents.parent)}}
      return subprocess.run([sys.executable, "-c", shared.LOOK, json.dumps(apps)], capture_output=True, text=True,
                            env={"PATH": f"{folder}:/usr/bin:/bin", "HOME": str(folder)})
    finally:
      subprocess.run(["chmod", "-R", "u+rwx", folder], check=True)
      shutil.rmtree(folder)

  def test_the_guest_gives_hashes(self):
    result = json.loads(self.guest(TOOLS).stdout)["One"]
    self.assertEqual((result["code"], result["process"], len(result["permissions"])), (["abc"], ["7"], 64))
    self.assertEqual((result["version"], result["seal"]), ("0.0.9-rc1", True))
    self.assertEqual(result["start at login"], [[["enabled", "allowed"]]])
    other = json.loads(self.guest({**TOOLS, "sudo": SUDO % ("disabled", "one")}).stdout)["One"]
    self.assertEqual([part for part in result if result[part] != other[part]], ["start at login"])
    # The code hash does not know of it, and a seal that was broken before stays broken.
    for change in ({"resource": "b"}, {"link": "."}):
      other = json.loads(self.guest(TOOLS, **change).stdout)["One"]
      self.assertEqual([part for part in result if result[part] != other[part]], ["files"])

  def test_a_tool_that_does_not_work_is_no_answer(self):
    for name in ("codesign", "defaults", "sudo"):
      with self.subTest(tool=name):
        self.assertNotEqual(self.guest({**TOOLS, name: "exit 1"}).returncode, 0)
    self.assertNotEqual(self.guest({**TOOLS, "codesign": "true"}).returncode, 0)

  def test_the_state_of_another_app_is_noted_and_not_judged(self):
    """A version whose test failed stays too. It must not stop the jobs of the others."""
    for tools, part, value in (({"sudo": SUDO % ("enabled", "another")}, "start at login", []),
                               ({"codesign": 'test "$1" = --verify && exit 1; ' + TOOLS["codesign"]}, "seal", False)):
      self.assertEqual(json.loads(self.guest({**TOOLS, **tools}).stdout)["One"][part], value)
    self.assertEqual(self.guest({**TOOLS, "pgrep": "exit 1"}).returncode, 0)

  def test_a_folder_that_nobody_can_read_is_no_answer(self):
    closed = 'one="$HOME/Library/Application Support/One"; test -d "$one" || { mkdir -p "$one"; chmod %s "$one"; }; '
    for mode, good in (("700", True), ("000", False)):
      self.assertEqual(self.guest({**TOOLS, "defaults": closed % mode + TOOLS["defaults"]}).returncode == 0, good)

  def test_the_program_of_the_guest_compiles_and_changes_nothing(self):
    compile(shared.LOOK, "look.py", "exec")
    self.assertIn("-readonly", shared.LOOK)


if __name__ == "__main__":
  unittest.main()
