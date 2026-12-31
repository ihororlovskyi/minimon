"""What the tests have to know about MiniMon: its names, its VM, and how it shows that it works. It needs no permission."""
from tartvm import VM


class App:
  name, bundle, process, cask = "MiniMon", "com.ihororlovskyi.minimon", "minimon", "minimon"
  # The clean VM and the image it is made from.
  template = "sonoma-base"
  image = "ghcr.io/cirruslabs/macos-sonoma-base@sha256:e2ebdfc4d354b336fe00d729c11a8136a019b8046f41cc183a2fe51b85d18f49"
  # The VM that `open` shows to a person.
  window_vm = VM
  # Addresses that must lead nowhere in the VM. The app calls only GitHub, for the update check.
  hosts = ()
  # What a user needs from the app, and the checks of scripts/test-vm.py that prove it.
  functions = {
    "CPU in the menu bar and the menu follows the load": ("cpu",),
    "RAM and memory pressure agree with macOS": ("ram",),
    "Swap and Uptime agree with macOS": ("swap", "uptime"),
    "GPU load": ("gpu",),
    "a missing GPU counter shows Unavailable": ("gpu-missing",),
    "Value, Chart and Off for each metric": ("modes",),
    "the modes in the menu of a metric": ("submenu",),
    "Chart Period": ("period",),
    "Interval": ("interval",),
    "Show in Dock with each metric": ("dock",),
    "Enabled switch": ("enabled",),
    "Check for Updates": ("updates",),
    "choices after a restart": ("restart",),
  }
  # What no VM can show. A person checks it on a Mac, and no result here speaks about it.
  apart = ("the load of the graphics card of a Mac", "the look of the charts on a real display", "readings during a long sleep of a Mac")
  PERMISSIONS = ()
  # Settings that the app writes by itself: another app of the shared VM may not count that as a change.
  own_settings = ()

  def __init__(self, vm):
    self.vm = vm
    self.path = f"/Applications/{self.name}.app"

  def running(self):
    return self.vm.run(f"pgrep -x '{self.process}'", check=False).returncode == 0

  def open(self):
    if not self.running():
      self.vm.run(f"open '{self.path}'")
    self.vm.wait_for("the menu bar icon", lambda: self.vm.element(self.bundle, "AXMenuBarItem", ""), 30)

  def quit(self):
    if self.running():
      # Not through Apple Events: macOS would ask whether the guest agent may send them.
      self.vm.run(f"pkill -x '{self.process}'", check=False)
      self.vm.wait_for("the app quits", lambda: not self.running())

  def menu(self, item):
    self.vm.press(self.bundle, "AXMenuBarItem", "")
    self.vm.press(self.bundle, "AXMenuItem", item)

  def status(self):
    """What the menu bar icon tells VoiceOver: every visible metric with its reading."""
    item = self.vm.element(self.bundle, "AXMenuBarItem", "")
    return item.get("label", "") if item else ""

  def authorize(self):
    """The app needs no permission: it works as soon as it shows a reading."""
    self.open()
    return "needs no permission, the icon says " + self.vm.wait_for("a reading of the CPU", lambda: (
      self.status() if "CPU" in self.status() and "%" in self.status() else None))

  # Nothing to give again: neither after an update nor after a restart.
  new_build = for_person = confirm = authorize

  def equip(self):
    """What the shared VM needs once, before the app can work there."""
    return "nothing"

  def smoke(self):
    reading = self.authorize()
    self.vm.press(self.bundle, "AXMenuBarItem", "")
    self.vm.wait_element(self.bundle, "AXMenuItem", "Quit MiniMon", 10)
    self.vm.ui("key", 53)
    return reading + ", the menu opens"

  def settings(self):
    self.open()
    if not self.vm.element(self.bundle, "AXCheckBox", "Launch at Login"):
      self.menu("Settings…")
    self.vm.wait_element(self.bundle, "AXCheckBox", "Launch at Login")

  def switch(self, name, on):
    """A checkbox of the Settings window."""
    self.settings()
    value = "1" if on else "0"
    if self.vm.wait_element(self.bundle, "AXCheckBox", name)["value"] != value:
      self.vm.press(self.bundle, "AXCheckBox", name)
    self.vm.wait_for(f"{name} is {value}", lambda: self.vm.element(self.bundle, "AXCheckBox", name)["value"] == value)

  def start_at_login(self):
    self.switch("Launch at Login", True)
