"""Starts scripts/test-vm.py and judges its report by the functions named in app.py.

The contract of that script:
1. It takes `--candidate` (a commit, an .app or a ZIP) and `--wait` (minutes), works in one `session` of shared.py, removes the
   earlier version of the app and leaves the tested one in the VM.
2. It ends with 0 passed, 1 a check failed, 2 nothing was started, 3 something could not be tested. After SIGTERM it
   shuts the VM down first.
3. It leaves build/vm/<time>/report.json and prints the path of report.md beside it, absolute or from the root of the
   repository, as a line of its own. The JSON has `facts`, and `checks` with `id` and `result`, which is passed, failed or skipped.
4. No account, key or device of a person goes into the VM.
"""
import json
import os
from pathlib import Path
import signal
import subprocess
import sys

SCRIPT = "scripts/test-vm.py"
CODES = {"PASS": 0, "FAIL": 1, "INCOMPLETE": 3}


def judge(functions, checks):
  """A function passes only when every check it names is in the report and passed."""
  found = {}
  for item in checks:
    found.setdefault(item["id"], set()).add(item["result"])
  rows = []
  for title, names in functions.items():
    results = set().union(*(found.get(name, {"missing"}) for name in names)) or {"missing"}
    # The worst one counts, and a word the contract does not know is a failure.
    unknown = results - {"passed", "skipped", "missing"}
    result = "failed" if unknown else next((word for word in ("missing", "skipped") if word in results), "passed")
    rows.append({"function": title, "result": result, "checks": list(names)})
  return rows


def verdict(rows, code):
  if code not in (0, 3) or any(row["result"] == "failed" for row in rows):
    return "FAIL"
  return "PASS" if code == 0 and rows and all(row["result"] == "passed" for row in rows) else "INCOMPLETE"


def show(app, rows, result):
  for row in rows:
    print(f"{row['result'].upper():8}{row['function']}" + (f" - {', '.join(row['checks'])}" if row["checks"] else " - no check exists"))
  for title in app.apart:
    print(f"APART   {title}")
  print(f"Functional {result}: {sum(row['result'] == 'passed' for row in rows)} of {len(rows)} functions passed", flush=True)


def save_verdict(folder, kind, app, result, code, rows, facts):
  """lifecycle.json and functional.json have one form, so a script can read either. Returns the path."""
  data = {"contract": 1, "app": app.name, "kind": kind, "verdict": result, "exit code": code, "version": facts.get("candidate version"),
          "commit": facts.get("candidate commit"), "functions": rows, "apart": list(app.apart)}
  target = folder / f"{kind.lower()}.json"
  target.write_text(json.dumps(data, ensure_ascii=False, indent=2) + "\n")
  return target


def execute(command):
  """Runs the script and returns its exit code and the report it names. Stopped by a signal, it shuts the VM down first."""
  child, asked, stopped, report = None, False, False, None

  def stop(*_):
    # The script gets one signal: a second one would break into its cleanup.
    nonlocal asked, stopped
    asked = True
    if child and not stopped:
      stopped = True
      child.terminate()

  handlers = {number: signal.signal(number, stop) for number in (signal.SIGINT, signal.SIGTERM)}
  try:
    # In a session of its own Control-C of the terminal reaches only this process, which passes one signal on.
    child = subprocess.Popen(command, stdout=subprocess.PIPE, encoding="utf-8", errors="replace", start_new_session=True,
                             env={**os.environ, "PYTHONUNBUFFERED": "1"})
    if asked:
      stop()
    for line in child.stdout:
      print(line, end="", flush=True)
      if line.strip().endswith("/report.md"):
        report = Path(line.strip()).with_suffix(".json")
    return child.wait(), report
  finally:
    if child:
      # Also when this process cannot print any more: the script must not go on alone with its VM.
      if child.poll() is None:
        stop()
      # Reads the rest, because a script whose output is closed fails at its next print, in the middle of its cleanup.
      child.communicate()
    for number, handler in handlers.items():
      signal.signal(number, handler)


def functional(app, repo, candidate=None, wait=0):
  script = repo / SCRIPT
  if not script.is_file():
    print(f"{app.name} has no {SCRIPT}, so none of its functions is tested in a VM.")
    show(app, judge(app.functions, []), "INCOMPLETE")
    return CODES["INCOMPLETE"]
  before = set((repo / "build/vm").glob("*/report.json"))
  code, path = execute([sys.executable, str(script), "--wait", f"{wait:g}", *(["--candidate", candidate] if candidate else [])])
  if code == 2:
    print("Functional NOT RUN: the script of the app started nothing")
    return 2
  try:
    path = path and (repo / path).resolve()
    if not path or path in {old.resolve() for old in before} or path.parent.parent != (repo / "build/vm").resolve():
      raise ValueError(f"it named {path or 'no report'}")
    report = json.loads(path.read_text())
    rows = judge(app.functions, report["checks"])
  except (OSError, ValueError, KeyError, TypeError) as reason:
    print(f"Functional FAIL: {SCRIPT} ended with {code} and left no report to judge: {reason}")
    return CODES["FAIL"]
  result = verdict(rows, code)
  show(app, rows, result)
  print(save_verdict(path.parent, "Functional", app, result, CODES[result], rows, report.get("facts", {})))
  return CODES[result]
