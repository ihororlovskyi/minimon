#!/usr/bin/env python3
"""Run the curl | sh entry point on macOS with disposable signed app fixtures."""
import hashlib
import json
import plistlib
from pathlib import Path
import shutil
import stat
import subprocess
import tempfile
import unittest
import zipfile

SOURCE = (Path(__file__).resolve().parents[1] / "install.sh").read_text()
BUNDLE = "com.ihororlovskyi.minimon"


class Installer(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.build = tempfile.TemporaryDirectory()
        cls.binary = Path(cls.build.name) / "fixture"
        subprocess.run(["clang", "-x", "c", "-", "-o", cls.binary],
                       input=b"int main(void) {return 0;}", check=True)

    @classmethod
    def tearDownClass(cls):
        cls.build.cleanup()

    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        self.apps = self.root / "Test Applications"
        self.apps.mkdir()
        self.app = self.apps / "MiniMon.app"
        self.room = self.root / "Caskroom"
        self.env = dict(PATH="/usr/bin:/bin:/usr/sbin:/sbin", HOME=str(self.root),
                        TMPDIR=str(self.root), HOMEBREW_PREFIX=str(self.root))
        self.script = SOURCE
        # Change only the sandbox paths and transport. No test flags in production.
        for old, new in [
            ("ROOT = '/Applications'", "ROOT = " + repr(str(self.apps))),
            ("%w[/opt/homebrew/Caskroom /usr/local/Caskroom]", "[]"),
            ("'/usr/bin/curl'", repr(str(self.root / "curl"))),
        ]:
            self.assertEqual(self.script.count(old), 1)
            self.script = self.script.replace(old, new)
        self.assertNotIn("/Applications", self.script)
        self.tool("curl", """for arg do previous=$last; last=$arg; done
case "$last" in
  https://api.github.com/repos/ihororlovskyi/minimon/releases/*) cp release.json "$previous";;
  https://github.com/ihororlovskyi/minimon/releases/download/*) cp release.zip "$previous";;
  *) exit 2;;
esac""")
        self.zip = self.root / "release.zip"
        self.metadata = self.root / "release.json"
        self.pref = self.root / "Library/Preferences" / (BUNDLE + ".plist")
        self.pref.parent.mkdir(parents=True)
        self.pref.write_text("preserve")
        self.fixture("0.0.8")

    def tool(self, name, body):
        path = self.root / name
        path.write_text("#!/bin/sh\n" + body + "\n")
        path.chmod(0o755)

    def fixture(self, version, identifier=BUNDLE, name="MiniMon.app", **extra):
        app = self.root / name
        if app.exists():
            shutil.rmtree(app)  # Also removes the other spelling on a case-insensitive disk.
        contents = app / "Contents"
        (contents / "MacOS").mkdir(parents=True)
        (contents / "Resources").mkdir()
        (contents / "Resources/AppIcon.icns").write_bytes(b"icon")
        (contents / "PkgInfo").write_bytes(b"APPL????")
        (contents / "Info.plist").write_bytes(plistlib.dumps(dict(
            CFBundleIdentifier=identifier, CFBundleExecutable="minimon",
            CFBundleShortVersionString=version, CFBundlePackageType="APPL", **extra)))
        binary = contents / "MacOS/minimon"
        shutil.copy(self.binary, binary)
        subprocess.run(["codesign", "-f", "-s", "-", app], check=True, capture_output=True)
        with zipfile.ZipFile(self.zip, "w") as archive:
            for entry in [app, *app.rglob("*")]:
                archive.write(entry, entry.relative_to(self.root))
        self.publish(version)

    def publish(self, version):
        name = f"minimon-{version}.zip"
        url = f"https://github.com/ihororlovskyi/minimon/releases/download/v{version}/{name}"
        digest = "sha256:" + hashlib.sha256(self.zip.read_bytes()).hexdigest()
        self.metadata.write_text(json.dumps(dict(tag_name="v" + version, draft=False,
            prerelease=False, assets=[dict(name=name, browser_download_url=url, digest=digest)])))

    def invoke(self, *args, error=None):
        result = subprocess.run(["/bin/sh", "-s", "--", *args], input=self.script,
            cwd=self.root, env=self.env, text=True, capture_output=True)
        self.assertEqual(result.returncode == 0, error is None, result.stderr + result.stdout)
        if error:
            self.assertIn(error, result.stderr)
        self.assertEqual(self.pref.read_text(), "preserve")
        self.assertFalse(list(self.apps.glob(".minimon-*")))
        return result.stdout

    def test_lifecycle(self):
        self.invoke("install", "v0.0.8")
        self.fixture("0.0.10")
        self.assertIn("0.0.10", self.invoke("update"))
        inode = self.app.stat().st_ino
        self.assertIn("up to date", self.invoke("update"))
        self.fixture("0.0.9")
        self.assertIn("up to date", self.invoke("update"))
        self.assertEqual(inode, self.app.stat().st_ino)
        self.invoke("install", "0.0.9")
        self.invoke("uninstall")
        self.assertFalse(self.app.exists())
        self.invoke("uninstall")
        self.invoke("update")
        self.assertTrue(self.app.is_dir())

    def test_update_replaces_a_candidate_of_the_same_number(self):
        self.fixture("0.0.11", AppPrerelease="rc1")
        shutil.copytree(self.root / "MiniMon.app", self.app)
        self.fixture("0.0.11")
        self.assertIn("Installed MiniMon 0.0.11", self.invoke("update"))
        self.assertNotIn(b"AppPrerelease", (self.app / "Contents/Info.plist").read_bytes())
        self.assertIn("up to date", self.invoke("update"))

    def names(self):
        return [path.name for path in self.apps.iterdir()]

    def test_old_bundle_name(self):
        self.fixture("0.0.9", name="minimon.app")
        self.invoke()
        self.assertEqual(self.names(), ["MiniMon.app"])
        shutil.rmtree(self.app)
        for command in ("update", "uninstall"):
            self.fixture("0.0.9", name="minimon.app")
            shutil.copytree(self.root / "minimon.app", self.apps / "minimon.app")
            self.assertEqual(self.names(), ["minimon.app"])
            self.fixture("0.0.10")
            self.invoke(command)
            self.assertEqual(self.names(), ["MiniMon.app"] if command == "update" else [])
            if self.app.exists():
                self.assertIn("0.0.10", (self.app / "Contents/Info.plist").read_text())
                shutil.rmtree(self.app)

    def test_two_copies_are_refused(self):
        self.invoke()
        # A case-insensitive disk cannot hold both names, so fake the directory listing.
        self.assertEqual(self.script.count("Dir.children(ROOT)"), 1)
        self.script = self.script.replace("Dir.children(ROOT)", "%w[minimon.app MiniMon.app]")
        for command in ("install", "update", "uninstall"):
            self.invoke(command, error="Found MiniMon.app and minimon.app")
        self.assertTrue(self.app.is_dir())

    def test_copy_that_appears_during_download_is_kept(self):
        line = "    check_destination(original)\n    stat = File.lstat(staged)"
        self.assertEqual(self.script.count(line), 1)
        self.script = self.script.replace(line, "    Dir.mkdir(File.join(ROOT, 'minimon.app'))\n" + line)
        # Hide the new folder from the path check, as a case-sensitive disk would.
        self.script = self.script.replace("unless installation == original &&", "unless")
        self.invoke(error="Installation changed")
        self.assertEqual(self.names(), ["minimon.app"])

    def test_update_finishes_a_failed_rename(self):
        shutil.copytree(self.root / "MiniMon.app", self.apps / "minimon.app")
        self.assertIn("up to date", self.invoke("update"))
        self.assertEqual(self.names(), ["MiniMon.app"])

    def test_replacement_before_the_rename_keeps_its_name(self):
        shutil.copytree(self.root / "MiniMon.app", self.apps / "minimon.app")
        other = self.root / "other.app"
        other.mkdir()
        (other / "marker").write_text("other")
        line = "  commit(APP, target)\n"
        self.assertEqual(self.script.count(line), 1)
        self.script = self.script.replace(line, f"  File.rename(APP, {str(self.root / 'old.app')!r}); "
                                                f"File.rename({str(other)!r}, APP)\n{line}")
        self.invoke("update", error="Installation changed")
        self.assertEqual(self.names(), ["minimon.app"])
        self.assertEqual((self.app / "marker").read_text(), "other")

        # When it cannot be moved back, say where it is instead of reporting success.
        self.script = self.script.replace("    commit(target, APP)", "    raise Errno::EEXIST")
        (self.root / "old.app").rename(self.root / "installed.app")
        shutil.rmtree(self.app)
        shutil.copytree(self.root / "installed.app", self.apps / "minimon.app")
        other.mkdir()
        self.invoke("update", error=f"kept as {self.apps / 'MiniMon.app'}")

    def test_downgrade_to_the_old_bundle_name(self):
        self.fixture("0.0.10")
        self.invoke()
        self.fixture("0.0.9", name="minimon.app")
        self.assertIn("Installed MiniMon 0.0.9", self.invoke("install", "0.0.9"))
        self.assertEqual(self.names(), ["MiniMon.app"])

    def test_arguments(self):
        self.assertIn("Usage", self.invoke("--help"))
        for args in [["install", "../1"], ["install", "v"], ["update", "1"], ["uninstall", "x"], ["bad"]]:
            self.invoke(*args, error="Usage")
        self.assertFalse(self.app.exists())

    def test_brew_and_old_names(self):
        self.invoke()
        for name in ("minimon", "chipbar", "sysbar"):
            path = self.room / name
            path.mkdir(parents=True)
            for cmd in ("uninstall", "install", "update"):
                self.invoke(cmd, error="Homebrew manages")
            path.rmdir()
        self.assertTrue(self.app.is_dir())

    def test_bad_release_preserves_app(self):
        self.invoke()
        inode = self.app.stat().st_ino
        self.fixture("0.0.9")
        data = json.loads(self.metadata.read_text())
        for field, value, reason in [("digest", None, "SHA-256"), ("digest", "sha256:" + "a"*64, "mismatch"),
                                     ("browser_download_url", "https://example.org/", "SHA-256")]:
            copy = json.loads(json.dumps(data))
            copy["assets"][0][field] = value
            self.metadata.write_text(json.dumps(copy))
            self.invoke("update", error=reason)
        self.publish("0.0.10")
        self.invoke("update", error="Bundle version mismatch")
        self.invoke("install", "0.0.9", error="Unexpected release")
        self.fixture("0.0.9", "org.example.other")
        self.invoke("update", error="Not a MiniMon")
        self.fixture("0.0.9")
        self.zip.write_bytes(self.zip.read_bytes().replace(b"icon", b"oops", 1))
        self.publish("0.0.9")
        self.invoke("update", error="Cannot extract")
        self.assertEqual(inode, self.app.stat().st_ino)

    def test_archive_escape(self):
        with zipfile.ZipFile(self.zip, "a") as archive:
            archive.writestr("../escaped", "no")
        self.publish("0.0.8")
        self.invoke(error="Unexpected ZIP contents")
        self.assertFalse((self.apps / "escaped").exists())
        self.fixture("0.0.8")
        with zipfile.ZipFile(self.zip, "a") as archive:
            info = archive.getinfo("MiniMon.app/Contents/PkgInfo")
            info.external_attr = (stat.S_IFLNK | 0o777) << 16
            archive.comment = b"link"
        self.publish("0.0.8")
        self.invoke(error="Unexpected ZIP file type")
        self.assertFalse(self.app.exists())

    def test_wrong_target(self):
        self.app.symlink_to(self.root / "MiniMon.app")
        self.invoke("uninstall", error="symlink")
        self.assertTrue(self.app.is_symlink())
        self.app.unlink()
        self.fixture("0.0.8", "org.example.other")
        (self.root / "MiniMon.app").rename(self.app)
        self.invoke("uninstall", error="Not a MiniMon")
        self.assertTrue(self.app.exists())

    def test_truncated_pipe(self):
        self.script = self.script.rsplit(' "$@"', 1)[0]
        self.invoke("--help", error="")
        self.assertFalse(self.app.exists())

    def test_same_version_replacement(self):
        self.invoke()
        self.fixture("0.0.9")
        curl = self.root / "curl"
        curl.write_text(curl.read_text().replace("cp release.zip", """
            mv 'Test Applications/MiniMon.app' old.app
            ditto old.app 'Test Applications/MiniMon.app'
            cp release.zip"""))
        self.invoke("update", error="Installation changed")
        self.assertEqual((self.app / "Contents/Info.plist").read_bytes(),
                         (self.root / "old.app/Contents/Info.plist").read_bytes())

    def test_replacement_after_the_last_check_is_kept(self):
        original = self.script
        other = self.root / "other.app"
        for command, line in (("update", "    original ? displace(staged"), ("uninstall", "      displace(APP, previous")):
            self.script = original
            self.fixture("0.0.8")
            self.invoke()
            self.fixture("0.0.9")
            other.mkdir()
            (other / "marker").write_text("other")
            self.assertEqual(original.count(line), 1)
            self.script = original.replace(line, f"File.rename(APP, {str(self.root / command)!r}); "
                                                 f"File.rename({str(other)!r}, APP)\n{line}")
            self.invoke(command, error="Installation changed")
            kept, = self.apps.glob("minimon-recovered-*.app")
            self.assertEqual((kept / "marker").read_text(), "other")
            shutil.rmtree(kept)
            self.assertEqual(self.app.exists(), command == "update")
            if self.app.exists():
                shutil.rmtree(self.app)

    def test_unknown_bundle_stays_when_it_cannot_be_renamed(self):
        self.invoke()
        line = "      displace(APP, previous"
        self.script = self.script.replace(line, "      original = [nil, 0, 0]\n" + line).replace(
            "    commit(moved, kept)", "    raise Errno::EEXIST")
        result = subprocess.run(["/bin/sh", "-s", "--", "uninstall"], input=self.script, cwd=self.root,
                                env=self.env, text=True, capture_output=True)
        self.assertEqual(result.returncode, 1)
        kept, = self.apps.glob(".minimon-*/previous.app")
        self.assertIn(str(kept), result.stderr)

    def test_interrupted_right_after_the_move(self):
        original = self.script
        line = "  stat = File.lstat(moved)"
        self.assertEqual(original.count(line), 1)
        for command, name in (("update", "MiniMon.app"), ("uninstall", "previous.app")):
            self.script = original
            self.fixture("0.0.8")
            self.invoke()
            self.fixture("0.0.9")
            self.script = original.replace(line, "  raise Interrupt\n" + line)
            result = subprocess.run(["/bin/sh", "-s", "--", command], input=self.script, cwd=self.root,
                                    env=self.env, text=True, capture_output=True)
            self.assertNotEqual(result.returncode, 0)
            kept, = self.apps.glob(".minimon-*/" + name)
            self.assertIn("0.0.8", (kept / "Contents/Info.plist").read_text())
            shutil.rmtree(kept.parent)
            if self.app.exists():
                shutil.rmtree(self.app)

    def test_failed_cleanup_is_reported(self):
        self.script = self.script.replace("  FileUtils.remove_entry(dir)", "  raise Errno::EACCES, dir")
        result = subprocess.run(["/bin/sh", "-s"], input=self.script, cwd=self.root, env=self.env,
                                text=True, capture_output=True)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("Installed MiniMon 0.0.8", result.stdout)
        self.assertIn("Delete it by hand", result.stderr)

    def test_relative_brew_ignored(self):
        self.tool("brew", "touch wrong-brew; exit 1")
        tools = self.root / "bin"
        tools.mkdir()
        brew = tools / "brew"
        brew.write_text('#!/bin/sh\necho "$PWD/custom-room"\n')
        brew.chmod(0o755)
        (self.root / "custom-room/sysbar").mkdir(parents=True)
        self.env["PATH"] = f".:{tools}:" + self.env["PATH"]
        self.invoke(error="Homebrew manages sysbar")
        self.assertFalse((self.root / "wrong-brew").exists())

    def test_unsupported_host(self):
        self.tool("sysctl", "echo 0")
        self.script = self.script.replace("'/usr/sbin/sysctl'", repr(str(self.root / "sysctl")))
        self.invoke(error="Requires macOS")
        self.assertFalse(self.app.exists())

    def test_running_app(self):
        self.invoke()
        self.tool("ps", 'echo "' + str(self.app / "Contents/MacOS/minimon") + '"')
        self.script = self.script.replace("'/bin/ps'", repr(str(self.root / "ps")))
        self.invoke("uninstall", error="Quit MiniMon")
        self.assertTrue(self.app.exists())

    def test_invalid_signature(self):
        icon = self.root / "MiniMon.app/Contents/Resources/AppIcon.icns"
        icon.write_bytes(b"changed after signing")
        with zipfile.ZipFile(self.zip, "w") as archive:
            app = self.root / "MiniMon.app"
            for entry in [app, *app.rglob("*")]:
                archive.write(entry, entry.relative_to(self.root))
        self.publish("0.0.8")
        self.invoke(error="codesign failed")
        self.assertFalse(self.app.exists())

    def test_commit_failure(self):
        self.invoke()
        inode = self.app.stat().st_ino
        self.fixture("0.0.9")
        self.script = self.script.replace("swap ? 0x02 : 0x04", "0x04")
        self.invoke("update", error="Cannot move MiniMon")
        self.assertEqual(inode, self.app.stat().st_ino)


if __name__ == "__main__":
    unittest.main()
