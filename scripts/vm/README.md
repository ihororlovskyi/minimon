# VM tests of MiniMon

They install MiniMon in a disposable macOS VM, start it, check it and delete the VM.
No person and no password take part. The Mac you work on is not touched: `run` and `functional` open no window on it, and its
clipboard, folders, Keychain and permissions are not shared with the VM.

Everything the tests need is in this repository.

## On a new Mac

1. An Apple Silicon Mac, Xcode, and [Tart](https://tart.run). Tart is found in `PATH`,
   `/Applications` and `~/Applications`, or through the variable `TART`.
2. The test account of the VM in the file `.env/.env`, which Git ignores. In the root of the main checkout:

   ```sh
   mkdir -p .env && (umask 077; printf 'TART_USERNAME=\nTART_USER_PASSWORD=\n' >> .env/.env)
   ```

   Then write the two values into the file with an editor. They belong to the account inside the VM, which the
   [documentation of the image](https://github.com/cirruslabs/macos-image-templates) names. Never use an account of your Mac.
3. From the root of the repository:

   ```sh
   scripts/vm-test.sh setup --download  # once: the image of macOS (about 30 GB) and the clean VM made from it
   scripts/vm-test.sh doctor            # what is ready, by names and without values; starts nothing
   ```

Nothing starts without the file. The tests read the name from it and compare it with the user of the guest. Of the password they
only check that it is there: nothing they do needs it, and they never type, print or copy it. It is for a person who works in
the window of `open`. The VM itself is described in [app.py](app.py).

## Every day

```sh
scripts/vm-test.sh run                      # life cycle of the released version
scripts/vm-test.sh run --candidate <path>   # the same with an .app or its ZIP as the update
scripts/vm-test.sh functional               # what the app does, for the last commit
scripts/vm-test.sh functional --candidate <commit, .app or ZIP>
scripts/vm-test.sh open --candidate <path>  # the same installation in a window, for a person
scripts/vm-test.sh prepare                  # once: keeps a VM with the released app ready to use
scripts/vm-test.sh run --profile ready      # starts from that VM instead of the clean one
```

`open` leaves the VM running and prints the command that stops and deletes it. `prepare` keeps a stopped VM. Every other command
deletes its VM, also after a failure or Control-C.

`--profile ready` tests an update, a restart and an uninstall sooner. When that VM was made from a candidate, Homebrew installed
nothing there, and the uninstall is skipped too. Its result is at best `INCOMPLETE`, because the installation
and the first open are not in it.

macOS allows two running VMs. When both places are taken the command names them and stops, or waits with `--wait MINUTES`. It
never stops a VM it did not start, and neither should you.

## Results

There are two verdicts, and one never stands for the other:

1. **Lifecycle** (`run`): installation, first start, first reading, update, restart of macOS, uninstall.
2. **Functional** (`functional`): what a user does with the app. The functions and the checks that prove them are in `app.py`.

| Verdict | Exit code | Meaning |
| --- | --- | --- |
| `PASS` | 0 | every check was made and passed |
| `FAIL` | 1 | a check failed, or there is no report to judge |
| `NOT RUN` | 2 | nothing was started |
| `INCOMPLETE` | 3 | nothing failed, but something was not tested. This is no pass |

`build/vm/<time>` holds `report.md` and `report.json` with every check, screenshots, and `lifecycle.json` or `functional.json`:
the same fields in both, `contract`, `app`, `kind`, `verdict`, `exit code`, `version`, `commit`, `functions` and `apart`.

`APART` in the output names what no VM can show: the look of the charts on a real display and the readings during a long sleep. Check that on a Mac.

## Readings

`functional` compares the menu bar and the menu with `vm_stat`, `sysctl` and `ioreg` of the guest, and puts load on its CPU and
memory. MiniMon needs no permission.

A VM either has a counter of the GPU load or has none, so one of the checks `gpu` and `gpu-missing` is always skipped and the
verdict is at best `INCOMPLETE`. Check the other half on a Mac.

## The shared VM

A second way to test, for speed and for what shows only when several apps live together. It is a pilot.

```sh
scripts/vm-test.sh shared status            # who is in the VM, who waits, who works; starts nothing
scripts/vm-test.sh shared join              # once: installs the released app into the VM, which keeps it
scripts/vm-test.sh shared smoke             # a quick look at the app next to the others
scripts/vm-test.sh shared smoke --candidate <path>
scripts/vm-test.sh shared remove            # deletes both VMs of this queue
```

1. The VM `apps-shared` runs only during a job. `apps-shared-clean` is its stopped copy from the last `join`. After a candidate, a
   failure or a job that died the next job makes the first one again from the copy.
2. One job works at a time, in the order they came. `--wait MINUTES` waits for the turn and for a place. Nobody takes the turn away
   by force, and the checks of a job end after 15 minutes, `join` has one hour more for each question to a person. Making and
   deleting a VM comes on top. The queue is the folder
   `~/Library/Application Support/Tart VM Queue/apps-shared` on this Mac.
3. A job changes only the app of this repository. Before and after it the code, settings, files, permissions, start at login and process of
   the others are compared, and a difference is a `FAIL`. The report names what changed and shows no value.
4. Permissions are given by a person, once, in the window of `join`. MiniMon needs none, so no window opens for it. When
   macOS wants a person to approve Launch at Login, `join` says so: `join --window` shows the page and waits. With a candidate
   macOS restarts once more, because the first start was the one of the version before it. Without another app in the VM the
   verdict is `INCOMPLETE`.
5. Until a clone is whole it has a name that nobody can guess, so what a failed job leaves is no VM of somebody else. A VM with one of the two names that this queue did not make belongs to somebody else: nothing is touched, and the job does not start.
6. The report is of the kind `Smoke`, in `smoke.json`, with the verdicts above. It is never a proof of a clean installation, and none of `Lifecycle` or `Functional`: a
   release is accepted with `run` and `functional`, each in a clean clone of its own.

## Rules

1. Never put a real account, key or password into the VM or into a test, and never print or commit a value of `.env/.env`.
2. Never run the commands of these scripts that change the guest on a Mac.
3. The clean VM is only cloned. The tests refuse to start when it is running.
4. When macOS wants a person, do not get around it: the check is `skipped`, and the report names it.
5. What was skipped is not tested, whatever the reason is.

## CI

`python3 scripts/vm/test_vmtest.py` tests the runner itself, its verdicts, its reports and what it leaves behind, and
`python3 scripts/vm/test_shared.py` the queue of the shared VM. They need no VM and no `.env/.env`, run in the CI of
every pull request, and a failure makes the CI red. GitHub's runners cannot start a VM, so
`run` and `functional` are a stage of their own on an Apple Silicon Mac. A green CI is no proof of them.

Later that Mac can be a runner of its own. On a dedicated Apple Silicon Mac the same commands work
without a person: `doctor` ends with 2 while something is missing and with 0 when only both
places are `BUSY`, `--wait` queues, the exit codes are above, and `build/vm`
is the artifact to keep. The user of that Mac has to be logged in. Run one job at a time, and never one for a pull request of a
stranger: a build runs its code on that Mac before the VM starts.

## Files

1. `vmtest.py` is the command, `tartvm.py` the VM and the report, `ui.swift` looks at windows and presses keys inside the guest.
2. `functional.py` starts `scripts/test-vm.py` and judges its report. The contract of that script is at its top.
3. `app.py` is what is special about MiniMon.
4. `account.py` reads `.env/.env`.
5. After a change run `python3 scripts/vm/test_vmtest.py` and `python3 scripts/vm/test_shared.py`, then `run` and `functional`.
