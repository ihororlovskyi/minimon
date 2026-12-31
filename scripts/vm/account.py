"""The test account of the guest, from the file .env/.env of this repository, which stays out of Git.

The names are TART_USERNAME and TART_USER_PASSWORD. No other line is looked at, and no value is ever printed. The password
is only checked to be there: nothing the tests do needs it. It is for a person who works in the window of a VM. A file with the
older name TART_USER_NAME works too, so nobody has to write it again.
"""
import getpass
from pathlib import Path
import re
import subprocess

ROOT = Path(__file__).resolve().parent.parent.parent
FILE = ".env/.env"
USERNAME, PASSWORD = "TART_USERNAME", "TART_USER_PASSWORD"
OLDER = "TART_USER_NAME"
HOW = f"""Make it once, in the root of the main checkout, and fill in the account of the guest (never one of this Mac):
  mkdir -p .env && (umask 077; printf '{USERNAME}=\\n{PASSWORD}=\\n' >> {FILE})
The image of the VM documents its account. An agent never asks for the values and never prints them."""


class Refused(Exception):
  """The host is not ready. Nothing was started."""


def git(folder, *arguments):
  return subprocess.run(["git", "-C", str(folder), *arguments], capture_output=True, text=True)


def checkout():
  """The checkout with the file: this one, or for a linked worktree without a file the main one of this repository."""
  common = git(ROOT, "rev-parse", "--path-format=absolute", "--git-common-dir").stdout.strip()
  places = [ROOT, *([Path(common).parent] if common else [])]
  return next((place for place in places if (place / FILE).is_file()), None)


def username():
  """The name of the guest account. Stops when the file is missing, incomplete or could get into Git."""
  place = checkout()
  if not place:
    raise Refused(f"no {FILE} with the test account of the VM. {HOW}")
  if git(place, "check-ignore", "-q", FILE).returncode:
    raise Refused(f"Git does not ignore {FILE} in {place}. Add .env to its .gitignore first, and never commit the file")
  values = {}
  for line in (place / FILE).read_text(errors="replace").splitlines():
    name, found, value = line.strip().removeprefix("export ").partition("=")
    if found and re.fullmatch(r"TART_\w+", name.strip()):
      values[name.strip()] = value.strip().strip("'\"")
  older = values.pop(OLDER, "")
  if older and values.get(USERNAME) and older != values[USERNAME]:
    raise Refused(f"{place / FILE} has {USERNAME} and the older {OLDER} with different values. Keep the right one, best as {USERNAME}")
  values[USERNAME] = values.get(USERNAME) or older
  missing = [name for name in (USERNAME, PASSWORD) if not values.get(name)]
  if missing:
    others = sorted(set(values) - {USERNAME, PASSWORD})
    raise Refused(f"{place / FILE} has no {' and no '.join(missing)}" + (f", only {', '.join(others)}" if others else "") + f". {HOW}")
  if values[USERNAME] == getpass.getuser():
    raise Refused(f"{USERNAME} is the user of this Mac. The VM has an account of its own")
  return values[USERNAME]
