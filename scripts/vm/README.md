# VM tests of MiniMon

They install MiniMon in the macOS VM `apps-shared`, check it and leave it there. MiniMon needs no permission, so no
person takes part. The Mac you work on is not touched: `run` and `functional` open no window on it, and its clipboard,
folders, Keychain and permissions are not shared with the VM.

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
   scripts/vm-test.sh setup --download  # once: the image of macOS (about 30 GB), a clean VM and apps-shared made from it
   scripts/vm-test.sh doctor            # what is ready, by names and without values; starts nothing
   ```

Nothing starts without the file. The tests read the name from it and compare it with the user of the guest. Of the password they
only check that it is there: nothing they do needs it, and they never type, print or copy it. It is for a person who works in
the window of `open`. The VM itself is described in [app.py](app.py).

## Every day

```sh
scripts/vm-test.sh status                   # which apps are in the VM, who works and who waits; starts nothing
scripts/vm-test.sh run                      # life cycle of the released version
scripts/vm-test.sh run --candidate <path>   # the same with an .app or its ZIP as the update
scripts/vm-test.sh functional               # what the app does, for the last commit
scripts/vm-test.sh functional --candidate <commit, .app or ZIP>
scripts/vm-test.sh open --candidate <path>  # the app in a window, for a person
scripts/vm-test.sh prepare --candidate <path>  # once: a person approves what macOS asks
```

Each of the last six first removes the version of MiniMon that is in the VM, with its settings, and leaves its own
there, also after a failure. The VM is shut down at the end. With `open` it runs until you shut it down in its window:
the app runs in its window.

One job and one VM at a time. A job that has to wait says who is first and stops, or waits with `--wait MINUTES`. It
never stops a VM that somebody else uses, and neither should you.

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

`APART` in the output names what no VM can show: the look of the charts on a real display and the readings during a long sleep, and an installation
on a Mac that never had the app. Check that on a Mac.

## Readings

`functional` compares the menu bar and the menu with `vm_stat`, `sysctl` and `ioreg` of the guest, and puts load on its CPU and
memory. MiniMon needs no permission.

A VM either has a counter of the GPU load or has none, so one of the checks `gpu` and `gpu-missing` is always skipped and the
verdict is at best `INCOMPLETE`. Check the other half on a Mac.

## The shared VM

`apps-shared` is one VM for several apps of this Mac. No test makes a copy of it.

1. A job changes only MiniMon. Before and after it the code, settings, files in Application Support, permissions,
   start at login and process of the other apps are compared, and a difference is a `FAIL`. The report names what
   changed and shows no value. After the window of `open` is closed the VM starts once more without one, and they are
   compared again, and so is the version that stays. Which processes a person ended in the window is not seen: the
   shutdown ends them all.
2. The tested version stays until the next job of MiniMon, which removes it first. A job that failed or took too long
   puts it back. One that you stop leaves what was there at that moment. `status` names the versions in the VM and the
   apps whose last job did not end.
3. Permissions of macOS stay too: they belong to the signature of the app. No test resets them.
4. Jobs work in the order they came. Nobody takes the turn away by force, and the checks of a job end after two hours,
   with one hour more for each answer of a person. The queue is the folder `~/Library/Application Support/Tart VM
   Queue/apps-shared` on this Mac.
5. The next job stops the VM of a job that died. A VM with this name that the queue did not make belongs to somebody
   else: nothing is touched, and the job does not start.
6. An installation on a Mac that never had the app is not tested here. Every verdict lists it as `APART`.
7. An older copy of these scripts put a saved copy in place of the VM. After the first job of this version it refuses
   to start: update that checkout.

## Rules

1. Never put a real account, key or password into the VM or into a test, and never print or commit a value of `.env/.env`.
2. Never run the commands of these scripts that change the guest on a Mac.
3. Change nothing in the VM by hand but this app, and never delete the VM: it holds the tested versions and permissions of the others.
4. When macOS wants a person, do not get around it: the check is `skipped`, and the report names it.
5. What was skipped is not tested, whatever the reason is.

## CI

`python3 scripts/vm/test_vmtest.py` tests the runner itself, its verdicts, its reports and what it leaves behind, and
`python3 scripts/vm/test_shared.py` the queue of the shared VM. They need no VM and no `.env/.env`, run in the CI of
every pull request, and a failure makes the CI red. GitHub's runners cannot start a VM, so
`run` and `functional` are a stage of their own on an Apple Silicon Mac. A green CI is no proof of them.

Later that Mac can be a runner of its own. On a dedicated Apple Silicon Mac the same commands work
without a person: `doctor` ends with 2 while something is missing and with 0 when only the
VM is `BUSY`, `--wait` queues, the exit codes are above, and `build/vm`
is the artifact to keep. The user of that Mac has to be logged in. Run one job at a time, and never one for a pull request of a
stranger: a build runs its code on that Mac before the VM starts.

## Files

1. `vmtest.py` is the command, `tartvm.py` the VM and the report, `ui.swift` looks at windows and presses keys inside the guest.
2. `functional.py` starts `scripts/test-vm.py` and judges its report. The contract of that script is at its top.
3. `app.py` is what is special about MiniMon.
4. `shared.py` is the shared VM and its queue, `account.py` reads `.env/.env`.
5. After a change run `python3 scripts/vm/test_vmtest.py` and `python3 scripts/vm/test_shared.py`, then `run` and `functional`.
