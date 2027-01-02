"""Checks that need no VM: python3 scripts/vm/test_vmtest.py"""
import contextlib
import json
import io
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
  def test_a_second_vm_is_refused(self):
    known = {"base": {"State": "stopped"}, "a": {"State": "running"}}
    with mock.patch.object(tartvm, "machines", return_value=known), self.assertRaises(tartvm.Busy) as caught:
      tartvm.check_mac("base")
    self.assertIn("a runs", str(caught.exception))

  def test_waiting_ends_without_touching_a_vm(self):
    with mock.patch.object(tartvm, "running", return_value=["a"]), mock.patch.object(tartvm.time, "sleep"), \
         mock.patch.object(tartvm, "tart") as tart, self.assertRaises(tartvm.Refused):
      tartvm.wait_for_slot(0.0001)
    tart.assert_not_called()

  def test_waiting_ends_when_no_vm_runs(self):
    with mock.patch.object(tartvm, "running", side_effect=[["a", "b"], ["a"], []]), \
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

  def broken(self, error=None, left=True, stuck=False):
    """Starts a VM whose clone does not work. Returns the object, what Tart still has and what was printed."""
    known = {"vmtest-x": {}}

    def tart(command, *names, **_):
      if command == "clone":
        self.assertRegex(names[-1], "^vmtest-x-[0-9a-f]{16}$")
        known.update({names[-1]: {}} if left else {})
        if error:
          raise error
        return mock.Mock(returncode=1, stderr=b"no")
      if command == "delete" and not stuck:
        del known[names[0]]
      return mock.Mock(returncode=int(stuck), stderr=b"busy")

    vm = tartvm.VM("base", "vmtest-x", "/tmp")
    with mock.patch.object(tartvm, "machines", side_effect=lambda: dict(known)), mock.patch.object(tartvm, "tart", side_effect=tart), \
         contextlib.redirect_stderr(io.StringIO()) as errors, \
         self.assertRaises((KeyboardInterrupt, subprocess.TimeoutExpired, tartvm.Refused)):
      vm.start()
    return vm, known, errors.getvalue()

  def test_a_clone_that_did_not_work_goes_again(self):
    """A VM of somebody else with the name this one was asked for stays."""
    for error, left in ((KeyboardInterrupt, True), (subprocess.TimeoutExpired("tart", 600), True), (None, False)):
      vm, known, _ = self.broken(error, left)
      self.assertEqual((known, vm.created), ({"vmtest-x": {}}, False))

  def test_a_clone_that_cannot_be_deleted_is_named_and_tried_again(self):
    vm, known, errors = self.broken(KeyboardInterrupt, stuck=True)
    self.assertIn(f"{vm.name} may be left", errors)
    # So no report says that it is gone.
    self.assertTrue(vm.created)
    self.assertIn(("delete", vm.name), self.destroy(vm))
    self.assertFalse(vm.created)

  def test_an_answer_of_tart_that_is_no_list_is_refused(self):
    for answer in (b"", b"[", b"{}", b'""', b"null", b'[{"State": "running"}]', b"[1]"):
      with mock.patch.object(tartvm, "tart", return_value=mock.Mock(returncode=0, stdout=answer)), self.assertRaises(tartvm.Refused):
        tartvm.machines()

  def test_two_objects_never_share_a_vm(self):
    self.assertNotEqual(*(tartvm.VM("base", "vmtest-x", "/tmp").name for _ in range(2)))

  def setup(self, clone=0, rename=0):
    """Runs setup on a Mac without the image. Returns the commands of Tart, what Tart has and whether setup gave up."""
    calls, known, gave_up = [], {}, False

    def tart(command, *names, **_):
      calls.append(command)
      if command == "clone":
        known[names[-1]] = {}
        return mock.Mock(returncode=clone, stderr=b"no")
      if command == "rename":
        known[names[1]] = known.pop(names[0]) if not rename else {"of": "somebody else"}
        return mock.Mock(returncode=rename, stderr=b"exists")
      if command == "delete":
        del known[names[0]]
      return mock.Mock(returncode=0)

    machines = mock.Mock(side_effect=lambda *_: dict(known))
    with mock.patch.multiple(vmtest, machines=machines, tart=tart, doctor=mock.DEFAULT, shared=mock.DEFAULT,
                             free_disk=mock.Mock(return_value=vmtest.DOWNLOAD_DISK)), \
         mock.patch.multiple(tartvm, machines=machines, tart=tart), contextlib.redirect_stdout(io.StringIO()):
      try:
        vmtest.setup(mock.Mock(template="base", download=True))
      except tartvm.Refused:
        gave_up = True
    return calls, known, gave_up

  def test_setup_gives_the_name_to_a_whole_clone(self):
    self.assertEqual(self.setup(), (["pull", "clone", "rename"], {"base": {}}, False))

  def test_setup_leaves_no_half_made_vm(self):
    self.assertEqual(self.setup(clone=1), (["pull", "clone", "stop", "delete"], {}, True))

  def test_a_vm_that_somebody_makes_with_the_name_meanwhile_stays(self):
    self.assertEqual(self.setup(rename=1), (["pull", "clone", "rename", "stop", "delete"], {"base": {"of": "somebody else"}}, True))

  def test_a_vm_that_is_kept_is_not_deleted(self):
    vm = tartvm.VM("base", "vmtest-x", "/tmp")
    vm.created = True
    with mock.patch.object(tartvm, "tart", return_value=mock.Mock(returncode=0)):
      vm.keep("base")
    self.assertEqual((vm.name, self.destroy(vm)), ("base", []))

  def test_a_stop_that_hangs_ends_the_process_and_deletes(self):
    vm = tartvm.VM("base", "vmtest-x", "/tmp")
    vm.created, vm.process = True, mock.Mock()
    vm.process.wait.side_effect = [subprocess.TimeoutExpired("tart", 30), 0]
    self.assertIn(("delete", vm.name), self.destroy(vm, subprocess.TimeoutExpired("tart", 90)))
    vm.process.kill.assert_called_once()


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
    for answer in ("yes", "", "connection lost"):
      vm.run.return_value.text = answer
      with self.assertRaises(tartvm.Failed):
        vmtest.uninstall(vm, app)
    vm.run.return_value.text = "no"
    self.assertEqual(vmtest.uninstall(vm, app), "removed")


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


class Jobs(unittest.TestCase):
  """Whole commands with a made-up VM and app."""
  shown, archive, asks_after_update = (), None, False

  def job(self, command, app, vm=None, **changes):
    """Returns the exit code, the report and what was done, in its order. `changes` are functions of vmtest."""
    vm, order, self.options = vm or mock.Mock(), [], None
    vm.elements.return_value = [{"label": text} for text in self.shown]
    vm.put_back.side_effect = lambda _: order.append("put_back")
    with tempfile.TemporaryDirectory() as folder, contextlib.redirect_stdout(io.StringIO()):
      report = tartvm.Report(folder, {})

      @contextlib.contextmanager
      def session(wait, output, facts, **options):
        self.options = options
        report.facts = facts
        report.check("others-before", "", lambda: "")
        yield vm, report
        report.check("stays", "", lambda: "")
        report.check("others", "", lambda: "")

      def step(name):
        reason = changes.get(name)

        def act(*_):
          if name != "keep":
            order.append(name)
          if reason:
            raise reason
          return name
        return act

      steps = ("remove_previous", "block_hosts", "install_release", "install_candidate", "open_past_gatekeeper", "rebuild", "restart",
               "uninstall", "login_page", "keep")
      kind = mock.Mock(return_value=app, hosts=(), PERMISSIONS=app.PERMISSIONS, apart=(),
                       asks_after_update=self.asks_after_update)
      kind.name = "App"
      archive = (self.archive, {"candidate version": "v2"}) if self.archive else (None, {})
      with mock.patch.object(vmtest.shared, "session", session), mock.patch.object(vmtest, "take", return_value=archive), \
           mock.patch.object(vmtest, "App", kind), \
           mock.patch.object(vmtest, "app_info", return_value={"CFBundleShortVersionString": "0.0.1"}), \
           mock.patch.multiple(vmtest, **{name: step(name) for name in steps}):
        code = command(mock.Mock(wait=0), Path(folder), None)
      verdict = Path(folder) / "lifecycle.json"
      return code, json.loads(verdict.read_text()) if verdict.exists() else report, order

  def app(self, *permissions):
    return mock.Mock(PERMISSIONS=permissions)


class WindowTest(Jobs):
  """What `open` and `prepare` leave to a person."""

  def test_open_keeps_the_window_and_replaces_the_version(self):
    self.archive = "candidate.zip"
    code, _, order = self.job(vmtest.open_for_person, self.app())
    self.assertEqual((code, self.options), (0, {"window": True, "hold": True}))
    self.assertEqual(order, ["remove_previous", "install_candidate"])

  def test_a_question_about_an_update_needs_the_version_before_it(self):
    self.archive, self.asks_after_update = "candidate.zip", True
    app = self.app()
    code, _, order = self.job(vmtest.open_for_person, app)
    self.assertEqual((code, order), (0, ["remove_previous", "install_release", "open_past_gatekeeper", "install_candidate"]))
    app.authorize.assert_called_once()
    # Without a candidate there is no update, and the app needs its keys all the same.
    self.archive, app = None, self.app()
    code, _, order = self.job(vmtest.open_for_person, app)
    self.assertEqual((code, order), (0, ["remove_previous", "install_release", "open_past_gatekeeper"]))
    app.authorize.assert_called_once()

  def test_open_leaves_the_questions_of_macos_to_the_person(self):
    self.shown, self.archive = ["Approval Required"], "candidate.zip"
    # System Settings has one window: a question about a permission gets it, while there is one.
    asks = tartvm.Skipped("macOS asks")
    for permissions, question, page in (((), asks, True), (("Accessibility",), asks, False), (("Accessibility",), None, True)):
      app = self.app(*permissions)
      app.for_person.side_effect = question
      code, _, order = self.job(vmtest.open_for_person, app)
      self.assertEqual((code, "login_page" in order), (3, page))
      app.ask_person.assert_not_called()

  def test_prepare_waits_for_the_answers(self):
    app = self.app("Accessibility", "Input Monitoring")
    self.assertEqual(self.job(vmtest.prepare, app)[0], 0)
    app.ask_person.assert_called_once()
    app.authorize.assert_not_called()
    self.assertEqual(self.options["seconds"], vmtest.shared.LIMIT + 3 * vmtest.shared.PERSON)
    app.ask_person.side_effect = tartvm.Skipped("nobody answered")
    self.assertEqual(self.job(vmtest.prepare, app)[0], 3)

  def test_an_approval_at_login_is_waited_for(self):
    vm = mock.Mock()
    vm.wait_for.side_effect = lambda _, body, *__: next(filter(None, (body() for _ in range(3))))
    wanted = [tartvm.Skipped("person"), tartvm.Skipped("person"), None]
    with mock.patch.multiple(vmtest, start_at_login=mock.Mock(side_effect=wanted), login_page=mock.DEFAULT) as pages, \
         mock.patch.object(vmtest.time, "sleep"), contextlib.redirect_stdout(io.StringIO()):
      self.assertEqual(vmtest.approve_login(vm, mock.Mock()), "approved by a person")
    pages["login_page"].assert_called_once()


class ReleaseTest(unittest.TestCase):
  def test_the_release_that_was_tested_comes_back(self):
    """Not the one that Homebrew has by then."""
    vm = mock.Mock(tested=None, put_back=None)
    vm.run.return_value.stdout = b"archive"
    with tempfile.TemporaryDirectory() as folder, contextlib.redirect_stdout(io.StringIO()), \
         mock.patch.object(vmtest, "install_release", return_value="installed"), mock.patch.object(vmtest, "ground", lambda: ()), \
         mock.patch.object(vmtest, "keep") as keep:
      report = tartvm.Report(folder, {})
      vmtest.install(report, vm, mock.Mock(path="/Applications/X.app"))
      self.assertEqual((report.result("install"), keep.call_args.args[2].read_bytes()), ("passed", b"archive"))
      vm.tested = "the candidate"
      vmtest.install(report, vm, mock.Mock())
      keep.assert_called_once()


class PreviousTest(unittest.TestCase):
  """The version of the job before goes, and nothing else."""

  def remove(self, there=True, brew=True, left=False, version="0.0.1"):
    vm, app, report = mock.Mock(), mock.Mock(path="/Applications/X.app"), mock.Mock(facts={})
    gone, commands = [], []

    def run(command, **_):
      commands.append(command)
      if command.startswith("rm -rf"):
        gone.append(True)
      answer = mock.Mock(returncode=1)
      answer.text = "yes" if (brew if "Caskroom" in command else there and (left or not gone)) else "no"
      return answer

    vm.run.side_effect = run
    vm.wait_for.side_effect = lambda _, body, *__: self.assertTrue(body())
    info = {"CFBundleShortVersionString": version} if version else {}
    with mock.patch.object(vmtest, "app_info", return_value=info):
      vmtest.remove_previous(report, vm, app)
    app.forget.assert_called_once()
    return report.facts["version before"], commands

  def test_the_settings_go_and_the_permissions_stay(self):
    before, commands = self.remove()
    self.assertEqual(before, "v0.0.1, commit unknown")
    self.assertTrue(any("brew uninstall --zap" in command for command in commands))
    self.assertTrue(any(f"defaults delete {App.bundle}" in command for command in commands))
    self.assertFalse(any("tccutil" in command for command in commands))

  def test_a_candidate_is_not_known_to_homebrew(self):
    self.assertFalse(any("brew" in command.split() for command in self.remove(brew=False)[1]))

  def test_an_empty_place_and_a_broken_app(self):
    self.assertEqual(self.remove(there=False, brew=False)[0], "none")
    self.assertEqual(self.remove(version=None)[0], "an app without a readable version")

  def test_a_version_that_stays_is_a_failure(self):
    with self.assertRaises(tartvm.Failed):
      self.remove(left=True)


class GatekeeperTest(unittest.TestCase):
  def test_a_build_that_was_opened_before_has_no_warning(self):
    for warned in (True, False):
      vm, app = mock.Mock(), mock.Mock(path="/Applications/X.app")
      vm.run.return_value.text = "assessments enabled"
      vm.elements.return_value = [{"id": "cmdOpen:", "x": 0, "y": 0, "w": 1, "h": 1}]
      vm.element.return_value = {"role": "AXButton"} if warned else None
      vm.wait_for.side_effect = lambda _, body, *__: body()
      with mock.patch.object(vmtest.time, "sleep"):
        text = vmtest.open_past_gatekeeper(vm, app)
      self.assertEqual((vm.press.called, "warning" in text), (warned, warned))


class RunTest(Jobs):
  """The verdict of `run` and what it leaves behind."""

  def run_with(self, fail=None, **changes):
    app = self.app()
    app.authorize.side_effect = fail
    code, data, self.order = self.job(vmtest.run, app, **changes)
    return code, data

  def test_verdicts(self):
    for fail, code, result in ((None, 0, "PASS"), (tartvm.Skipped("a password"), 3, "INCOMPLETE"), (tartvm.Failed("no"), 1, "FAIL")):
      got, data = self.run_with(fail)
      self.assertEqual((got, data["verdict"], data["exit code"]), (code, result, code))
      self.assertEqual(data["kind"], "Lifecycle")

  def test_an_app_that_waits_for_a_person_is_still_updated_started_and_removed(self):
    _, data = self.run_with(tartvm.Skipped("a password"))
    results = {row["checks"][0]: row["result"] for row in data["functions"]}
    self.assertEqual({name for name, result in results.items() if result == "skipped"}, {"authorize"})

  def test_the_earlier_version_goes_first_and_the_tested_one_comes_back(self):
    self.run_with()
    self.assertEqual(self.order, ["remove_previous", "install_release", "open_past_gatekeeper", "rebuild", "restart", "uninstall",
                                  "put_back"])
    self.archive = "candidate.zip"
    self.run_with()
    self.assertEqual(self.order, ["remove_previous", "install_release", "open_past_gatekeeper", "install_candidate", "restart",
                                  "uninstall", "put_back"])

  def test_it_comes_back_also_after_a_failed_uninstall(self):
    code, _ = self.run_with(uninstall=tartvm.Failed("brew"))
    self.assertEqual((code, self.order[-2:]), (1, ["uninstall", "put_back"]))

  def test_the_version_that_has_to_stay_is_the_one_of_the_archive(self):
    with tempfile.TemporaryDirectory() as folder:
      archive, vm = Path(folder) / "x.zip", mock.Mock(tested=None)
      contents = Path(folder) / f"{App.name}.app/Contents"
      (contents / "MacOS").mkdir(parents=True)
      shutil.copy("/usr/bin/true", contents / "MacOS/x")
      info = {"CFBundleShortVersionString": "0.0.9", "AppPrerelease": "rc1", "AppCommit": "abc", "CFBundleExecutable": "x",
              "CFBundleIdentifier": App.bundle}
      (contents / "Info.plist").write_bytes(plistlib.dumps(info))
      subprocess.run(["codesign", "--force", "--sign", "-", contents.parent], check=True, capture_output=True)
      subprocess.run(["ditto", "-c", "-k", "--keepParent", contents.parent, archive], check=True)
      report = tartvm.Report(folder, {})
      with mock.patch.object(vmtest, "put_back") as back, mock.patch.object(vmtest, "App", mock.Mock(hosts=(), bundle=App.bundle)) as kind, \
           contextlib.redirect_stdout(io.StringIO()):
        kind.name = App.name
        vmtest.keep(report, vm, archive)
        with self.assertRaisesRegex(tartvm.Failed, "previous"):
          vm.put_back(vm)
        back.assert_not_called()
        report.check("previous", "", lambda: "")
        vm.put_back(vm)
        back.assert_called_once()
    self.assertRegex(vm.tested, "^v0.0.9-rc1, commit abc, code [0-9a-f]{40}$")

  def test_nothing_is_installed_over_a_version_that_did_not_go(self):
    code, _ = self.run_with(remove_previous=tartvm.Failed("still there"))
    self.assertEqual((code, self.order), (1, ["remove_previous"]))

  def test_a_pass_has_every_step(self):
    _, data = self.run_with()
    self.assertEqual([row["checks"][0] for row in data["functions"]],
                     ["others-before", "previous", "install", "open", "authorize", "version", "update", "authorize-update", "restart",
                      "authorize-restart", "uninstall", "again", "stays", "others"])

  def test_a_step_that_never_ran_is_no_pass(self):
    with mock.patch.object(vmtest, "STEPS", (*vmtest.STEPS, "one-more")):
      code, data = self.run_with()
    self.assertEqual((code, data["verdict"]), (3, "INCOMPLETE"))
    self.assertIn("missing", {row["result"] for row in data["functions"] if row["checks"] == ["one-more"]})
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
      return functional.functional(app, repo), output.getvalue()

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
