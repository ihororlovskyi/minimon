"""Checks of the queue of the shared VM. They need no VM: python3 scripts/vm/test_shared.py"""
import contextlib
import io
import json
import os
from pathlib import Path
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

  def both(self, state="stopped"):
    for name in (shared.CLEAN, shared.NAME):
      self.make(name)
      shared.write("owner.json", {**(shared.read("owner.json") or {}), name: shared.mark(name)})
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
    for command in (lambda: shared.delete(shared.NAME), lambda: shared.remove(mock.Mock(wait=0))):
      with self.assertRaises(shared.Refused):
        command()
    self.assertEqual(self.commands, [])

  def test_the_same_name_made_again_is_a_vm_of_somebody_else(self):
    self.both()
    self.tart("delete", shared.CLEAN)
    self.make(shared.CLEAN)
    self.commands.clear()
    with self.assertRaises(shared.Refused):
      shared.remove(mock.Mock(wait=0))
    self.assertEqual(self.commands, [])

  def test_a_running_vm_without_a_state_is_not_touched(self):
    self.both("running")
    self.refused()

  def test_a_running_vm_of_a_living_job_is_not_touched(self):
    self.both("running")
    left(shared.process(os.getpid()), self.running())
    self.refused()

  def test_a_running_vm_of_another_process_is_not_touched(self):
    self.both("running")
    left(DEAD, DEAD)
    self.refused()
    left(DEAD, self.running("another-vm"))
    self.refused()
    left(DEAD, None)
    self.refused()

  def test_what_a_dead_job_left_is_stopped_and_made_again(self):
    self.both("running")
    left(DEAD, self.running())
    shared.recover()
    self.assertEqual(self.commands, [("stop", shared.NAME), ("delete", shared.NAME), ("clone", shared.CLEAN, shared.NAME)])
    self.assertIsNone(shared.read("state.json"))
    self.assertTrue(shared.own(shared.NAME, self.known))
    self.commands.clear()
    shared.recover()
    self.assertEqual(self.commands, [])

  def test_a_first_join_that_died_leaves_nothing(self):
    self.both()
    shared.forget("members.json")
    left(DEAD, DEAD)
    shared.recover()
    self.assertEqual(self.commands, [("delete", shared.NAME)])

  def test_a_join_that_died_while_it_saved_is_finished(self):
    """After every step of the saving the next job ends with both VMs and the new app in the list."""
    for step in range(4):
      with self.subTest(step=step):
        for name in list(self.known):
          self.tart("delete", name)
        self.both()
        shared.write("members.json", {"Two": MEMBERS["Two"]})
        count = 0

        def dies(*arguments):
          nonlocal count
          count += 1
          if count > step:
            raise KeyboardInterrupt
          return real(*arguments)

        real = shared.write
        with mock.patch.object(shared, "write", dies), self.assertRaises(KeyboardInterrupt):
          # The first write of all says what is being saved.
          real("state.json", {"app": "One", "job": DEAD, "saving": MEMBERS})
          shared.save(MEMBERS)
        shared.recover()
        self.assertEqual(shared.read("members.json"), MEMBERS)
        self.assertIsNone(shared.read("state.json"))
        self.assertTrue(shared.own(shared.NAME, self.known) and shared.own(shared.CLEAN, self.known))

  def test_a_job_that_died_between_clone_and_name_leaves_nothing(self):
    self.both()
    self.tart("delete", shared.CLEAN)
    self.dies = "rename"
    with self.assertRaises(KeyboardInterrupt):
      shared.copy(shared.NAME, shared.CLEAN)
    self.dies = None
    self.assertEqual(len(self.known), 2)
    shared.recover()
    self.assertEqual(set(self.known), {shared.NAME})
    # The name of a clone that got its own is forgotten: a later VM with it is not of this queue.
    shared.copy(shared.NAME, shared.CLEAN)
    self.assertNotIn("making", shared.read("owner.json"))

  def test_a_vm_that_somebody_makes_with_the_name_meanwhile_is_theirs(self):
    self.both()
    self.tart("delete", shared.CLEAN)
    self.dies = "rename"
    with self.assertRaises(KeyboardInterrupt):
      shared.copy(shared.NAME, shared.CLEAN)
    self.dies = None
    self.make(shared.CLEAN)
    shared.clear()
    self.assertNotIn("making", shared.read("owner.json"))
    with self.assertRaises(shared.Refused):
      shared.delete(shared.CLEAN)
    self.assertIn(shared.CLEAN, self.known)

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
    self.both()
    self.make("apps-shared-clean-1234")
    shared.write("owner.json", {**shared.read("owner.json"), "making": "apps-shared-clean-1234"})
    failing = lambda *_, **__: mock.Mock(returncode=1, stderr=b"no")
    for command in (shared.recover, lambda: shared.remove(mock.Mock(wait=0))):
      with mock.patch.object(shared, "tart", failing), self.assertRaises(shared.Refused):
        command()
      self.assertEqual(shared.read("owner.json")["making"], "apps-shared-clean-1234")
    shared.remove(mock.Mock(wait=0))
    self.assertEqual(self.known, {})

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

  def test_without_the_copy_nothing_is_deleted(self):
    self.both()
    self.tart("delete", shared.CLEAN)
    self.commands.clear()
    left(DEAD, DEAD)
    self.refused()


class SmokeTest(Machines):
  """Whole jobs with a made-up app and guest."""

  def setUp(self):
    super().setUp()
    self.both()
    self.vm, self.app, self.closed = mock.Mock(), mock.Mock(), []
    self.vm.start.side_effect = lambda: left(DEAD, DEAD)
    self.vm.wait_for.side_effect = lambda _, body, *__: body()
    self.vm.run.return_value.returncode = 0
    self.vm.close.side_effect = lambda: self.closed.append(True)
    self.restart = mock.Mock(return_value="restarted")
    self.app.confirm.return_value = self.app.new_build.return_value = self.app.smoke.return_value = "fine"
    self.look = mock.Mock(side_effect=lambda *_: {"Two": {"code": ["1"], "process": ["7"]}})

  def smoke(self, candidate=None):
    app = mock.Mock(apart=(), own_settings=(), PERMISSIONS=())
    app.name = "One"
    begin = lambda args, output, window=False: (self.vm, self.app, tartvm.Report(output, {"app": "One"}))
    (self.folder / "output").mkdir(exist_ok=True)
    with mock.patch.multiple(shared, App=app, begin=begin, look=self.look), \
         mock.patch.multiple(shared.vmtest, unpack=mock.Mock(return_value=("zip", {})), identity=mock.Mock(return_value=("v1", "abc")),
                             install_candidate=mock.DEFAULT, note_version=mock.Mock(return_value="v1"), restart=self.restart):
      code = shared.smoke(mock.Mock(wait=0, candidate=candidate), self.folder / "output", self.folder)
    self.assertEqual(self.closed, [True])
    return code, json.loads((self.folder / "output/smoke.json").read_text())["verdict"]

  def test_a_good_job_leaves_the_vm_for_the_next(self):
    self.assertEqual(self.smoke(), (0, "PASS"))
    self.assertIsNone(shared.read("state.json"))
    self.assertNotIn("Two", str(self.app.mock_calls))
    self.restart.assert_not_called()

  def test_a_change_of_another_app_fails_and_the_vm_is_made_again(self):
    self.look.side_effect = [{"Two": {"code": ["1"], "process": ["7"]}}, {"Two": {"code": ["2"], "process": ["7"]}}]
    self.assertEqual(self.smoke(), (1, "FAIL"))
    self.assertIn("changed: Two: code", self.printed.getvalue())
    self.commands.clear()
    shared.recover()
    self.assertEqual(self.commands, [("delete", shared.NAME), ("clone", shared.CLEAN, shared.NAME)])

  def test_a_candidate_never_stays(self):
    self.assertEqual(self.smoke("One.app"), (0, "PASS"))
    self.assertIsNotNone(shared.read("state.json"))

  def test_a_candidate_has_to_start_at_login(self):
    """The VM started with the version before it, so that start says nothing about the candidate."""
    self.restart.side_effect = tartvm.Failed("the app did not start")
    self.assertEqual(self.smoke("One.app"), (1, "FAIL"))

  def test_a_candidate_without_a_permission_starts_at_login_all_the_same(self):
    self.app.new_build.side_effect = tartvm.Skipped("macOS wants a person")
    self.assertEqual(self.smoke("One.app"), (3, "INCOMPLETE"))
    self.restart.assert_called_once()

  def test_a_restart_does_not_hide_an_app_that_ended(self):
    """The candidate ends another app, and macOS starts it again."""
    self.look.side_effect = [{"Two": {"code": ["1"], "process": [number]}} for number in ("7", "8", "9")]
    self.assertEqual(self.smoke("One.app"), (1, "FAIL"))
    self.assertIn("changed: Two: process", self.printed.getvalue())

  def test_an_app_alone_shows_nothing_about_the_others(self):
    shared.write("members.json", {"One": MEMBERS["One"]})
    self.assertEqual(self.smoke(), (3, "INCOMPLETE"))

  def test_a_missing_permission_is_no_pass(self):
    self.app.new_build.side_effect = tartvm.Skipped("macOS wants a person")
    self.assertEqual(self.smoke("One.app"), (3, "INCOMPLETE"))

  def test_a_job_over_its_time_ends(self):
    self.app.smoke.side_effect = lambda: time.sleep(30)
    started = time.monotonic()
    with mock.patch.object(shared, "LIMIT", 1):
      self.assertEqual(self.smoke(), (1, "FAIL"))
    self.assertLess(time.monotonic() - started, 10)
    self.assertIsNotNone(shared.read("state.json"))
    self.assertEqual(signal.alarm(0), 0)

  def test_an_app_that_did_not_join_starts_nothing(self):
    shared.write("members.json", {"Two": MEMBERS["Two"]})
    with self.assertRaises(shared.Refused):
      self.smoke()
    self.vm.start.assert_not_called()


class JoinTest(Machines):
  def join(self, window=False, wanted=(), shown=False):
    self.both()
    shared.write("members.json", {"Two": MEMBERS["Two"]})
    self.commands.clear()
    vm, app = mock.Mock(), mock.Mock()
    vm.start.side_effect = lambda: left(DEAD, DEAD)
    vm.run.return_value.returncode = 0
    vm.wait_for.side_effect = lambda _, body, *__: next(filter(None, (body() for _ in range(3))))
    app.equip.return_value = app.confirm.return_value = "fine"
    kind = mock.Mock(own_settings=(), PERMISSIONS=())
    kind.name = "One"
    begin = lambda args, output, window=False: (vm, app, tartvm.Report(output, {}))
    (self.folder / "output").mkdir()
    with mock.patch.multiple(shared, App=kind, begin=begin, look=mock.Mock(return_value={"Two": {"code": ["1"], "process": ["7"]}}),
                             about=lambda: MEMBERS["One"]), mock.patch.object(shared.time, "sleep"), \
         mock.patch.multiple(shared.vmtest, first_install=lambda report, *_, **__: report.check("authorize", "", lambda: ""),
                             restart=mock.Mock(return_value="fine"), start_at_login=mock.Mock(side_effect=wanted or None)):
      code = shared.join(mock.Mock(wait=0, window=window), self.folder / "output", self.folder)
    self.assertEqual(any("LoginItems" in str(call) for call in vm.run.call_args_list), shown)
    return code

  def test_a_good_join_is_saved(self):
    self.assertEqual(self.join(), 0)
    self.assertEqual(set(shared.read("members.json")), {"One", "Two"})
    self.assertEqual(self.commands, [("delete", shared.CLEAN), ("clone", shared.NAME, shared.CLEAN)])

  def test_without_a_window_an_approval_is_no_pass_and_nothing_is_saved(self):
    self.assertEqual(self.join(wanted=[tartvm.Skipped("person")]), 3)
    self.assertIn("join --window", self.printed.getvalue())
    self.assertEqual(set(shared.read("members.json")), {"Two"})
    self.assertEqual(self.commands, [("delete", shared.NAME), ("clone", shared.CLEAN, shared.NAME)])

  def test_in_a_window_it_waits_for_the_approval(self):
    self.assertEqual(self.join(window=True, wanted=[tartvm.Skipped("person"), tartvm.Skipped("person"), None], shown=True), 0)

  def test_a_join_that_hangs_ends(self):
    with mock.patch.multiple(shared, LIMIT=1, approve_login=lambda *_: signal.pause()):
      self.assertEqual(self.join(), 1)
    self.assertEqual(set(shared.read("members.json")), {"Two"})


class LookTest(unittest.TestCase):
  def guest(self, tools, allowed=True):
    """Runs the program of the guest with made-up tools of macOS."""
    with tempfile.TemporaryDirectory() as folder:
      for name, body in tools.items():
        (Path(folder) / name).write_text(f"#!/bin/sh\n{body}\n")
        (Path(folder) / name).chmod(0o755)
      apps = {"One": {**MEMBERS["One"], "allowed": allowed}}
      return subprocess.run([sys.executable, "-c", shared.LOOK, json.dumps(apps)], capture_output=True, text=True,
                            env={"PATH": f"{folder}:/usr/bin:/bin", "HOME": folder})

  def test_the_guest_gives_hashes(self):
    result = json.loads(self.guest(TOOLS).stdout)["One"]
    self.assertEqual((result["code"], result["process"], len(result["permissions"])), (["abc"], ["7"], 64))
    self.assertEqual(result["start at login"], [[["enabled", "allowed"]]])
    other = json.loads(self.guest({**TOOLS, "sudo": SUDO % ("disabled", "one")}).stdout)["One"]
    self.assertEqual([part for part in result if result[part] != other[part]], ["start at login"])

  def test_a_tool_that_does_not_work_is_no_answer(self):
    for name in ("codesign", "defaults", "sudo"):
      with self.subTest(tool=name):
        self.assertNotEqual(self.guest({**TOOLS, name: "exit 1"}).returncode, 0)
    self.assertNotEqual(self.guest({**TOOLS, "codesign": "true"}).returncode, 0)
    silent = TOOLS["sudo"].replace("echo row", "true")
    self.assertNotEqual(self.guest({**TOOLS, "sudo": silent}).returncode, 0)
    self.assertEqual(self.guest({**TOOLS, "sudo": silent}, allowed=False).returncode, 0)
    self.assertNotEqual(self.guest({**TOOLS, "sudo": SUDO % ("enabled", "another")}).returncode, 0)
    broken = 'test "$1" = --verify && exit 1; ' + TOOLS["codesign"]
    self.assertNotEqual(self.guest({**TOOLS, "codesign": broken}).returncode, 0)
    self.assertEqual(self.guest({**TOOLS, "pgrep": "exit 1"}).returncode, 0)

  def test_a_folder_that_nobody_can_read_is_no_answer(self):
    closed = 'one="$HOME/Library/Application Support/One"; test -d "$one" || { mkdir -p "$one"; chmod %s "$one"; }; '
    for mode, good in (("700", True), ("000", False)):
      self.assertEqual(self.guest({**TOOLS, "defaults": closed % mode + TOOLS["defaults"]}).returncode == 0, good)

  def test_a_restart_changes_only_the_process(self):
    before = {"Two": {"code": ["1"], "process": ["7"]}}
    for after, restarted, good in (({"code": ["1"], "process": ["7"]}, False, True), ({"code": ["1"], "process": ["8"]}, False, False),
                                   ({"code": ["1"], "process": ["8"]}, True, True), ({"code": ["1"], "process": []}, True, False),
                                   ({"code": ["2"], "process": ["8"]}, True, False)):
      with mock.patch.object(shared, "look", return_value={"Two": after}):
        if good:
          shared.unchanged(None, {"Two": {}}, before, restarted)
        else:
          with self.assertRaises(tartvm.Failed):
            shared.unchanged(None, {"Two": {}}, before, restarted)

  def test_the_program_of_the_guest_compiles_and_changes_nothing(self):
    compile(shared.LOOK, "look.py", "exec")
    self.assertIn("-readonly", shared.LOOK)


if __name__ == "__main__":
  unittest.main()
