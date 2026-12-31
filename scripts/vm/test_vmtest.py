"""Checks that need no VM: python3 scripts/vm/test_vmtest.py"""
import contextlib
import json
import io
from pathlib import Path
import plistlib
import signal
import subprocess
import sys
import tempfile
import threading
import time
import unittest
from unittest import mock

sys.dont_write_bytecode = True
import account
from app import App
import functional
import tartvm
import vmtest


class AccountTest(unittest.TestCase):
  """The test account comes from a file that Git ignores, and its values are never shown."""
  GOOD = "OTHER=hunter1\nTART_USERNAME=guest\nTART_USER_PASSWORD='hunter2'\n"

  def username(self, text=GOOD, ignored=".env\n", worktree=False):
    with tempfile.TemporaryDirectory() as folder:
      root = Path(folder).resolve() / "main"
      root.mkdir()
      git = ["git", "-C", str(root), "-c", "user.name=t", "-c", "user.email=t@example.com", "-c", "commit.gpgsign=false"]
      (root / ".gitignore").write_text(ignored)
      for command in (["init", "-q"], ["add", ".gitignore"], ["commit", "-q", "--no-verify", "-m", "t"],
                      ["worktree", "add", "-q", "--detach", str(root.parent / "linked")]):
        subprocess.run([*git, *command], check=True, capture_output=True)
      if text is not None:
        (root / ".env").mkdir()
        (root / account.FILE).write_text(text)
      with mock.patch.object(account, "ROOT", root.parent / "linked" if worktree else root):
        return account.username()

  def test_name_from_the_file_of_the_repository(self):
    self.assertEqual(self.username(), "guest")
    self.assertEqual(self.username(worktree=True), "guest")

  def refusal(self, **options):
    with self.assertRaises(tartvm.Refused) as caught:
      self.username(**options)
    self.assertNotIn("hunter", str(caught.exception))
    return str(caught.exception)

  def test_a_missing_file_or_name_is_explained(self):
    self.assertIn("mkdir -p .env", self.refusal(text=None))
    self.assertIn("no TART_USER_PASSWORD", self.refusal(text="TART_USERNAME=guest\nTART_USER_PASSWORD=\n"))
    self.assertIn("no TART_USERNAME, only TART_LOGIN", self.refusal(text="TART_LOGIN=hunter3\nTART_USER_PASSWORD=hunter2\n"))

  def test_the_older_name_works_too(self):
    self.assertEqual(self.username(text="TART_USER_NAME=guest\nTART_USER_PASSWORD=hunter2\n"), "guest")
    self.assertEqual(self.username(text="TART_USER_NAME=guest\nTART_USERNAME=guest\nTART_USER_PASSWORD=hunter2\n"), "guest")

  def test_two_names_that_disagree_stop_everything(self):
    for text in ("TART_USER_NAME=hunter3\nTART_USERNAME=hunter4\n", "TART_USERNAME=hunter4\nTART_USER_NAME=hunter3\n"):
      self.assertIn("different values", self.refusal(text=text + "TART_USER_PASSWORD=hunter2\n"))

  def test_a_file_that_git_would_take_is_refused(self):
    self.assertIn("does not ignore", self.refusal(ignored="build/\n"))

  def test_the_user_of_this_mac_is_refused(self):
    with mock.patch.object(account.getpass, "getuser", return_value="guest"):
      self.assertIn("user of this Mac", self.refusal())

  def test_no_vm_starts_without_the_account(self):
    with mock.patch.object(tartvm, "username", side_effect=tartvm.Refused("no account")), \
         mock.patch.object(tartvm, "tart") as tart, self.assertRaises(tartvm.Refused):
      tartvm.check_host("base")
    tart.assert_not_called()


class HostTest(unittest.TestCase):
  def test_a_third_vm_is_refused(self):
    known = {"base": {"State": "stopped"}, "a": {"State": "running"}, "b": {"State": "running"}}
    with mock.patch.object(tartvm, "machines", return_value=known), self.assertRaises(tartvm.Refused) as caught:
      tartvm.check_mac("base")
    self.assertIn("a and b", str(caught.exception))

  def test_waiting_ends_without_touching_a_vm(self):
    with mock.patch.object(tartvm, "running", return_value=["a", "b"]), mock.patch.object(tartvm.time, "sleep"), \
         mock.patch.object(tartvm, "tart") as tart, self.assertRaises(tartvm.Refused):
      tartvm.wait_for_slot(0.0001)
    tart.assert_not_called()

  def test_waiting_ends_when_a_place_is_free(self):
    with mock.patch.object(tartvm, "running", side_effect=[["a", "b"], ["a", "b"], ["a"]]), \
         mock.patch.object(tartvm.time, "sleep") as sleep:
      tartvm.wait_for_slot(5)
    self.assertEqual(sleep.call_count, 2)


class CloneTest(unittest.TestCase):
  """What a real VM object asks of Tart when something goes wrong."""

  def destroy(self, vm, stop=None):
    calls = []

    def tart(*arguments, **_):
      calls.append(arguments[:2])
      if arguments[0] == "stop" and stop:
        raise stop
      return mock.Mock(returncode=0, stderr=b"")

    with mock.patch.object(tartvm, "tart", side_effect=tart), \
         mock.patch.object(tartvm, "machines", side_effect=lambda: {} if ("delete", vm.name) in calls else {vm.name: {}}):
      vm.destroy()
    return calls

  def test_a_clone_that_did_not_work_is_cleaned_up_under_the_lock(self):
    """Afterwards the name can belong to somebody else, so this object must not act on it any more."""
    for error, left in ((KeyboardInterrupt, True), (subprocess.TimeoutExpired("tart", 600), True), (None, False)):
      known, locked, deleted = {}, [], []

      @contextlib.contextmanager
      def lock():
        locked.append(True)
        yield
        locked.clear()

      def tart(command, *names, **_):
        if command == "clone":
          known.update({names[-1]: {}} if left else {})
          if error:
            raise error
          return mock.Mock(returncode=1, stderr=b"no")
        if command == "delete":
          deleted.append(bool(locked))
          known.clear()
        return mock.Mock(returncode=0, stderr=b"")

      vm = tartvm.VM("base", "vmtest-x", "/tmp")
      with mock.patch.object(tartvm, "machines", side_effect=lambda: dict(known)), mock.patch.object(tartvm, "one_at_a_time", lock), \
           mock.patch.object(tartvm, "tart", side_effect=tart):
        with self.assertRaises((KeyboardInterrupt, subprocess.TimeoutExpired, tartvm.Refused)):
          vm.start()
      self.assertEqual(deleted, [True] if left else [])
      self.assertEqual(self.destroy(vm), [])

  def test_a_clone_that_cannot_be_deleted_is_not_tried_again_without_the_lock(self):
    answers = {"clone": mock.Mock(returncode=1, stderr=b"no"), "stop": mock.Mock(returncode=0),
               "delete": mock.Mock(returncode=1, stderr=b"busy")}
    # The clone cannot be deleted, or Tart does not even list the VMs any more.
    for listed in ({"vmtest-x": {}}, tartvm.Refused("tart list: no")):
      vm = tartvm.VM("base", "vmtest-x", "/tmp")
      with mock.patch.object(tartvm, "machines", side_effect=[{}, listed]), \
           mock.patch.object(tartvm, "one_at_a_time", contextlib.nullcontext), \
           mock.patch.object(tartvm, "tart", side_effect=lambda command, *_, **__: answers[command]), \
           contextlib.redirect_stderr(io.StringIO()) as errors, self.assertRaises(tartvm.Refused):
        vm.start()
      self.assertIn("vmtest-x may be left", errors.getvalue())
      self.assertEqual(self.destroy(vm), [])

  def setup(self, code=0):
    """Runs setup on a Mac without the image. Returns the commands of Tart and whether the lock was held."""
    calls, locked, known = [], [], {}

    @contextlib.contextmanager
    def lock():
      locked.append(True)
      yield
      locked.clear()

    def tart(command, *_, **__):
      calls.append((command, bool(locked)))
      if command == "clone":
        known["base"] = {}
        return mock.Mock(returncode=code, stderr=b"no")
      if command == "delete":
        known.clear()
      return mock.Mock(returncode=0)

    machines = mock.Mock(side_effect=lambda *_: dict(known))
    with mock.patch.multiple(vmtest, machines=machines, tart=tart, doctor=mock.DEFAULT,
                             free_disk=mock.Mock(return_value=vmtest.DOWNLOAD_DISK)), \
         mock.patch.multiple(tartvm, machines=machines, one_at_a_time=lock, tart=tart), contextlib.redirect_stdout(io.StringIO()):
      try:
        vmtest.setup(mock.Mock(template="base", download=True))
      except tartvm.Refused:
        calls.append("refused")
    return calls, known

  def test_setup_makes_its_vm_under_the_lock_and_downloads_without_it(self):
    self.assertEqual(self.setup(), ([("pull", False), ("clone", True)], {"base": {}}))

  def test_setup_leaves_no_half_made_vm(self):
    calls, known = self.setup(1)
    self.assertEqual((calls[-2:], known), ([("delete", True), "refused"], {}))

  def test_a_stop_that_hangs_ends_the_process_and_deletes(self):
    vm = tartvm.VM("base", "vmtest-x", "/tmp")
    vm.created, vm.process = True, mock.Mock()
    vm.process.wait.side_effect = [subprocess.TimeoutExpired("tart", 30), 0]
    self.assertIn(("delete", "vmtest-x"), self.destroy(vm, subprocess.TimeoutExpired("tart", 90)))
    vm.process.kill.assert_called_once()

  def test_two_tests_with_one_name(self):
    """The second one sees the clone of the first one and leaves it alone."""
    known, calls = {}, []

    def tart(command, *names, **_):
      calls.append((command, names[-1]))
      if command == "clone":
        time.sleep(0.2)
        known[names[-1]] = {}
      return mock.Mock(returncode=0, stderr=b"")

    vms = [tartvm.VM("base", "vmtest-x", "/tmp") for _ in range(2)]
    refused = []

    def start(vm):
      try:
        vm.start()
      except tartvm.Refused:
        refused.append(vm)

    with tempfile.TemporaryDirectory() as folder, mock.patch.object(tartvm, "LOCK", Path(folder) / "a/clone.lock"), \
         mock.patch.object(tartvm, "tart", side_effect=tart), mock.patch.object(tartvm, "machines", side_effect=lambda: dict(known)), \
         mock.patch.object(tartvm.VM, "launch"), mock.patch.object(tartvm.VM, "wait_for_desktop"), \
         mock.patch.object(tartvm, "username", return_value="guest"), \
         mock.patch.object(tartvm.VM, "run", return_value=mock.Mock(text="guest")):
      threads = [threading.Thread(target=start, args=(vm,)) for vm in vms]
      for thread in threads:
        thread.start()
      for thread in threads:
        thread.join()
      self.assertEqual(len(refused), 1)
      refused[0].destroy()
    self.assertEqual(calls, [("clone", "vmtest-x")])

  def test_a_name_that_exists_is_not_touched(self):
    vm = tartvm.VM("base", "vmtest-x", "/tmp")
    with mock.patch.object(tartvm, "machines", return_value={"vmtest-x": {}}), self.assertRaises(tartvm.Refused):
      vm.start()
    self.assertEqual(self.destroy(vm), [])


class CheckTest(unittest.TestCase):
  def test_an_element_that_comes_later(self):
    vm = tartvm.VM("base", "vmtest-x", "/tmp")
    with mock.patch.object(vm, "element", side_effect=[None, {"value": "1"}]), mock.patch.object(tartvm.time, "sleep"):
      self.assertTrue(vm.wait_for("a value", lambda: vm.element("app", "AXCheckBox", "x")["value"] == "1"))

  def test_any_error_is_a_failure_of_its_check(self):
    with tempfile.TemporaryDirectory() as folder, contextlib.redirect_stdout(io.StringIO()):
      report = tartvm.Report(folder, {})
      self.assertFalse(report.check("a", "b", lambda: {}["value"]))
      self.assertEqual(report.result("a"), "failed")
      with self.assertRaises(tartvm.Refused):
        report.check("c", "d", mock.Mock(side_effect=tartvm.Refused("no")))

  def test_an_approval_of_macos_is_a_blocker_and_no_failure(self):
    for text, start in (("Launch at Login - Approval Required", tartvm.Failed("no such switch")), ("Launch at Login", None)):
      vm, app = mock.Mock(), mock.Mock()
      app.start_at_login.side_effect = start
      vm.elements.return_value = [{"role": "AXCheckBox", "label": text}]
      if start:
        with self.assertRaises(tartvm.Skipped):
          vmtest.start_at_login(vm, app)
      else:
        vmtest.start_at_login(vm, app)

  def test_the_app_is_gone_only_when_the_guest_says_so(self):
    vm, app = mock.Mock(), mock.Mock(cask="x", path="/Applications/X.app")
    vm.run.side_effect = lambda command, **_: (_ for _ in ()).throw(tartvm.Failed("lost")) if "test" in command else mock.Mock()
    with self.assertRaises(tartvm.Failed):
      vmtest.uninstall(vm, app)


class ElementsTest(unittest.TestCase):
  def test_only_a_missing_app_is_an_empty_window(self):
    vm = tartvm.VM("base", "vmtest-x", "/tmp")
    with mock.patch.object(vm, "ui", side_effect=tartvm.Failed("ui dump x: not running: x")):
      self.assertEqual(vm.elements("x"), [])
    with mock.patch.object(vm, "ui", side_effect=tartvm.Failed("ui dump x: connection lost")), self.assertRaises(tartvm.Failed):
      vm.elements("x")


class RulesTest(unittest.TestCase):
  def test_no_script_changes_how_macos_asks(self):
    """A question of macOS for an administrator is for a person, also in a VM that is deleted afterwards."""
    here = Path(__file__).resolve()
    for path in [here.parent.parent / "test-vm.py", *here.parent.glob("*")]:
      if path.is_file() and path != here:
        for sign in (b"authorizationdb", b"--master-disable", b"--global-disable", b"INSERT INTO access"):
          self.assertFalse(sign in path.read_bytes(), f"{path.name} has {sign.decode()}")


class KeepTest(unittest.TestCase):
  """Which VMs stay after `open` and `prepare`."""
  shown, archive = [], None

  def clone(self, command, app, vm, profile="clean"):
    with tempfile.TemporaryDirectory() as folder, contextlib.redirect_stdout(io.StringIO()):
      report = tartvm.Report(folder, {})
      vm.elements.return_value = [{"label": text} for text in self.shown]
      with mock.patch.object(vmtest, "start", return_value=(vm, app, report, self.archive, "base")), \
           mock.patch.object(vmtest, "machines", return_value={}), mock.patch.object(vmtest, "install_candidate") as candidate, \
           mock.patch.object(vmtest, "install_release"), mock.patch.object(vmtest, "open_past_gatekeeper"):
        self.order = []
        for name, step in (("install_candidate", candidate), ("start_at_login", app.start_at_login), ("for_person", app.for_person)):
          reason = step.side_effect
          step.side_effect = lambda *_, name=name, reason=reason: self.act(name, reason)
        return command(mock.Mock(profile=profile), folder, None)

  def act(self, name, reason):
    self.order.append(name)
    if reason:
      raise reason

  def test_open_stays_when_a_person_has_to_allow_the_app(self):
    vm, app = mock.Mock(), mock.Mock(hosts=())
    app.authorize.side_effect = tartvm.Skipped("macOS asks for a password")
    self.assertEqual(self.clone(vmtest.open_for_person, app, vm), 3)
    vm.destroy.assert_not_called()

  def test_open_leaves_the_questions_of_macos_to_the_person(self):
    self.shown, self.archive = ["Approval Required"], "candidate.zip"
    # System Settings has one window: a question about a permission keeps it, but only one that is really there.
    asks = tartvm.Skipped("macOS asks")
    for reason, question in ((asks, True), (asks, False), (None, False)):
      vm, app = mock.Mock(), mock.Mock(hosts=())
      vm.element.side_effect = lambda bundle, role, name, question=question: question and name == "Modify Settings"
      app.for_person.side_effect = reason
      self.assertEqual(self.clone(vmtest.open_for_person, app, vm), 3)
      self.assertEqual(any("LoginItems" in str(call) for call in vm.run.call_args_list), not question)
      self.assertEqual(self.order, ["install_candidate", "start_at_login", "for_person"])
      app.new_build.assert_not_called()
      vm.destroy.assert_not_called()

  def test_open_reports_a_window_that_cannot_be_read(self):
    self.shown, self.archive = ["Approval Required"], "candidate.zip"
    vm, app = mock.Mock(), mock.Mock(hosts=())
    vm.element.side_effect = tartvm.Failed("the connection is lost")
    self.assertEqual(self.clone(vmtest.open_for_person, app, vm), 1)
    vm.destroy.assert_called_once()

  def test_open_of_the_ready_vm_stays(self):
    vm, app = mock.Mock(), mock.Mock(hosts=())
    with mock.patch.object(vmtest, "installed", return_value="0.0.1"):
      self.assertEqual(self.clone(vmtest.open_for_person, app, vm, "ready"), 0)
    vm.destroy.assert_not_called()

  def test_open_goes_after_a_failure(self):
    vm, app = mock.Mock(), mock.Mock(hosts=())
    app.authorize.side_effect = tartvm.Failed("no")
    self.assertEqual(self.clone(vmtest.open_for_person, app, vm), 1)
    vm.destroy.assert_called_once()

  def test_prepare_keeps_only_a_vm_that_was_shut_down(self):
    vm, app = mock.Mock(), mock.Mock(hosts=())
    self.assertEqual(self.clone(vmtest.prepare, app, vm), 0)
    vm.destroy.assert_not_called()
    vm.shut_down.side_effect = subprocess.TimeoutExpired("tart", 120)
    self.assertEqual(self.clone(vmtest.prepare, app, vm), 1)
    vm.destroy.assert_called_once()


class RunTest(unittest.TestCase):
  """The verdict of `run` and what it leaves behind."""

  def run_with(self, fail=None, known=(), changed=False, profile="clean", left=None):
    vm, app = mock.Mock(), mock.Mock(hosts=())
    vm.name = "vmtest-x"
    vm.run.return_value.text = "14.8"
    vm.destroy.side_effect = left
    if fail:
      app.authorize.side_effect = fail
    with tempfile.TemporaryDirectory() as folder, contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
      report = tartvm.Report(folder, {})
      with mock.patch.object(vmtest, "start", return_value=(vm, app, report, None, "base")), \
           mock.patch.object(vmtest, "machines", return_value=dict.fromkeys(known)), \
           mock.patch.object(vmtest, "fingerprint", side_effect=["a", "b" if changed else "a"]), \
           mock.patch.object(vmtest, "app_info", return_value={"CFBundleShortVersionString": "0.0.1"}), \
           mock.patch.multiple(vmtest, install_release=mock.DEFAULT, open_past_gatekeeper=mock.DEFAULT, rebuild=mock.DEFAULT,
                               restart=mock.DEFAULT, uninstall=mock.DEFAULT):
        code = vmtest.run(mock.Mock(profile=profile), Path(folder), None)
      vm.destroy.assert_called_once()
      return code, json.loads((Path(folder) / "lifecycle.json").read_text())

  def test_verdicts(self):
    for fail, code, result in ((None, 0, "PASS"), (tartvm.Skipped("a password"), 3, "INCOMPLETE"), (tartvm.Failed("no"), 1, "FAIL")):
      got, data = self.run_with(fail)
      self.assertEqual((got, data["verdict"], data["exit code"]), (code, result, code))
      self.assertEqual(data["kind"], "Lifecycle")

  def test_an_app_that_waits_for_a_person_is_still_updated_started_and_removed(self):
    _, data = self.run_with(tartvm.Skipped("a password"))
    results = {row["checks"][0]: row["result"] for row in data["functions"]}
    self.assertEqual({name for name, result in results.items() if result == "skipped"}, {"authorize"})

  def test_a_clone_left_behind_or_a_changed_template_is_a_failure(self):
    self.assertEqual(self.run_with(known=["vmtest-x"])[0], 1)
    self.assertEqual(self.run_with(changed=True)[0], 1)
    code, data = self.run_with(known=["vmtest-x"], left=subprocess.TimeoutExpired("tart", 120))
    self.assertEqual((code, data["verdict"]), (1, "FAIL"))

  def test_the_ready_profile_is_no_full_life_cycle(self):
    code, data = self.run_with(profile="ready")
    self.assertEqual((code, data["verdict"]), (3, "INCOMPLETE"))
    skipped = [row["checks"] for row in data["functions"] if row["result"] == "skipped"]
    self.assertEqual(skipped, [["install"], ["open"]])

  def test_a_pass_has_every_step(self):
    _, data = self.run_with()
    self.assertEqual([row["checks"][0] for row in data["functions"]],
                     ["install", "open", "authorize", "version", "update", "authorize-update", "restart", "authorize-restart",
                      "uninstall"])

  def test_a_step_that_never_ran_is_no_pass(self):
    with mock.patch.object(vmtest, "update"):
      code, data = self.run_with()
    self.assertEqual((code, data["verdict"]), (3, "INCOMPLETE"))
    self.assertIn("missing", {row["result"] for row in data["functions"] if row["checks"] == ["update"]})
    with tempfile.TemporaryDirectory() as folder, contextlib.redirect_stdout(io.StringIO()):
      self.assertEqual(vmtest.finish(tartvm.Report(folder, {}), folder), 3)

  def test_a_candidate_is_one_app_and_nothing_else(self):
    app = vmtest.App.name + ".app"
    with tempfile.TemporaryDirectory() as folder:
      for number, names in enumerate(([app], [app, "Another.app"])):
        work, source = Path(folder, f"work{number}"), Path(folder, f"source{number}")
        work.mkdir()
        for name in names:
          (source / name / "Contents").mkdir(parents=True)
          (source / name / "Contents/Info.plist").write_bytes(plistlib.dumps({"CFBundleIdentifier": vmtest.App.bundle}))
        archive = Path(folder, f"{number}.zip")
        subprocess.run(["ditto", "-c", "-k", str(source), str(archive)], check=True)
        if len(names) == 1:
          self.assertEqual(vmtest.unpack(archive, work)[1]["CFBundleIdentifier"], vmtest.App.bundle)
        else:
          with self.assertRaisesRegex(tartvm.Refused, "Another.app"):
            vmtest.unpack(archive, work)

  def test_only_the_ready_vm_may_leave_the_uninstall_out(self):
    vm, app = mock.Mock(), mock.Mock(cask="x")
    for code in (0, 255):
      vm.run.return_value.returncode = code
      self.assertIsNone(vmtest.needs_brew(vm, app))
    vm.run.return_value.returncode = 1
    with self.assertRaises(tartvm.Skipped):
      vmtest.needs_brew(vm, app)
    with mock.patch.object(vmtest, "needs_brew", side_effect=tartvm.Skipped("no")):
      for profile, result in (("ready", "skipped"), ("clean", "passed")):
        rows = {row["checks"][0]: row["result"] for row in self.run_with(profile=profile)[1]["functions"]}
        self.assertEqual(rows["uninstall"], result)

  def test_both_reports_have_one_form(self):
    app = mock.Mock(functions={"reads": ("a",)}, apart=())
    app.name = "App"
    with tempfile.TemporaryDirectory() as folder:
      path = functional.save_verdict(Path(folder), "Functional", app, "PASS", 0, [], {})
      self.assertEqual(set(json.loads(path.read_text())), set(self.run_with()[1]))


class FunctionalTest(unittest.TestCase):
  FUNCTIONS = {"reads": ("a", "b"), "stops": ("c",)}

  def verdict(self, code=0, functions=FUNCTIONS, **results):
    rows = functional.judge(functions, [{"id": name, "result": result} for name, result in results.items()])
    return functional.verdict(rows, code)

  def test_pass_needs_every_check_of_every_function(self):
    self.assertEqual(self.verdict(a="passed", b="passed", c="passed"), "PASS")
    self.assertEqual(self.verdict(a="passed", b="passed", c="skipped"), "INCOMPLETE")
    self.assertEqual(self.verdict(a="passed", c="passed"), "INCOMPLETE")
    self.assertEqual(self.verdict(a="passed", b="failed", c="passed"), "FAIL")
    self.assertEqual(self.verdict(a="passed", b="fine", c="passed"), "FAIL")

  def test_a_function_without_a_check_is_no_pass(self):
    self.assertEqual(self.verdict(functions={"reads": ("a",), "new": ()}, a="passed"), "INCOMPLETE")
    self.assertEqual(self.verdict(functions={}), "INCOMPLETE")

  def test_the_exit_code_of_the_script_counts(self):
    for code, expected in ((1, "FAIL"), (3, "INCOMPLETE"), (143, "FAIL"), (-9, "FAIL")):
      self.assertEqual(self.verdict(code, a="passed", b="passed", c="passed"), expected)

  def test_two_results_with_one_name_do_not_hide_a_failure(self):
    checks = [{"id": "a", "result": "failed"}, {"id": "a", "result": "passed"}]
    self.assertEqual(functional.judge({"reads": ("a",)}, checks)[0]["result"], "failed")

  def script(self, body):
    """Runs a made-up scripts/test-vm.py in a repository of its own."""
    app = mock.Mock(functions={"reads": ("a",)}, apart=("a real device",))
    app.name = "App"
    with tempfile.TemporaryDirectory() as folder, contextlib.redirect_stdout(io.StringIO()) as output:
      repo = Path(folder).resolve()
      (repo / "build/vm/old").mkdir(parents=True)
      (repo / "build/vm/old/report.json").write_text('{"checks": [{"id": "a", "result": "passed"}]}')
      if body is not None:
        (repo / "scripts").mkdir()
        (repo / functional.SCRIPT).write_text(
          "import json, pathlib, sys\nroot = pathlib.Path(__file__).parent.parent / 'build/vm/new'\n"
          "def report(result):\n  root.mkdir()\n"
          "  (root / 'report.json').write_text(json.dumps({'checks': [{'id': 'a', 'result': result}]}))\n"
          "  print(root / 'report.md')\n" + body)
      return functional.functional(app, repo, "base"), output.getvalue()

  def test_run_of_a_script(self):
    self.assertEqual(self.script("report('passed')")[0], 0)
    self.assertEqual(self.script("report('skipped')\nsys.exit(3)")[0], 3)
    self.assertEqual(self.script("report('failed')\nsys.exit(1)")[0], 1)
    self.assertEqual(self.script("sys.exit(2)")[0], 2)

  def test_an_old_report_is_not_taken_for_a_new_one(self):
    self.assertEqual(self.script("pass")[0], 1)
    self.assertEqual(self.script("print(root.parent / 'old/report.md')")[0], 1)

  def test_a_report_of_a_parallel_run_is_not_judged(self):
    other = "other = root.parent / 'other'\nother.mkdir()\n(other / 'report.json').write_text('{\"checks\": []}')\n"
    self.assertEqual(self.script(other + "report('passed')")[0], 0)
    self.assertEqual(self.script("report('passed')\n" + other + "print('/tmp/elsewhere/report.md')")[0], 1)

  def test_a_path_from_the_root_of_the_repository(self):
    self.assertEqual(self.script("root.mkdir()\n(root / 'report.json').write_text('{\"checks\": [{\"id\": \"a\", \"result\": "
                                 "\"passed\"}]}')\nprint('build/vm/new/report.md')")[0], 0)

  def test_a_build_folder_that_is_a_link(self):
    self.assertEqual(self.script("build = root.parent.parent\nbuild.rename(build.with_name('elsewhere'))\n"
                                 "build.symlink_to('elsewhere')\nreport('passed')")[0], 0)

  @contextlib.contextmanager
  def long_script(self, line):
    """A script that would run for 20 s. While it cleans up it prints more than a pipe holds and a second signal arrives."""
    with tempfile.TemporaryDirectory() as folder:
      done, script = Path(folder) / "done", Path(folder) / "script.py"
      script.write_text("import os, signal, sys, time\nsignal.signal(signal.SIGTERM, lambda *_: sys.exit(143))\ntry:\n"
                        f"  {line}\n  time.sleep(20)\nfinally:\n  os.kill(os.getppid(), signal.SIGTERM)\n  time.sleep(0.5)\n"
                        f"  print('x' * 200000, flush=True)\n  open({str(done)!r}, 'w')\n")
      started = time.monotonic()
      with contextlib.redirect_stdout(io.StringIO()):
        yield [sys.executable, str(script)]
      self.assertTrue(done.exists())
      self.assertLess(time.monotonic() - started, 15)

  def test_a_signal_lets_the_script_clean_up(self):
    for number in (signal.SIGINT, signal.SIGTERM):
      with self.long_script(f"os.kill(os.getppid(), {int(number)})") as command:
        self.assertEqual(functional.execute(command)[0], 143)

  def test_the_script_does_not_go_on_when_its_output_is_lost(self):
    with self.long_script("print('PASSED', flush=True)") as command, \
         mock.patch("builtins.print", side_effect=BrokenPipeError), self.assertRaises(BrokenPipeError):
      functional.execute(command)

  def test_an_app_without_a_script_is_not_tested(self):
    code, output = self.script(None)
    self.assertEqual(code, 3)
    self.assertIn("Functional INCOMPLETE: 0 of 1", output)
    self.assertIn("APART   a real device", output)

  def test_every_function_names_checks_of_the_script(self):
    script = (vmtest.ROOT / functional.SCRIPT).read_text()
    self.assertTrue(App.functions and App.apart)
    for title, checks in App.functions.items():
      for name in checks:
        # Some scripts put "stable-" or "candidate-" in front of the name of a check.
        self.assertTrue(any(f'"{word}"' in script for word in (name, name.partition("-")[2])), (title, name))


class LauncherTest(unittest.TestCase):
  def test_unknown_command_starts_nothing(self):
    result = subprocess.run([str(vmtest.ROOT / "scripts/vm-test.sh"), "erase"], capture_output=True)
    self.assertEqual(result.returncode, 2)


if __name__ == "__main__":
  unittest.main()
