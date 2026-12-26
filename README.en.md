# MakeRunner

[Русский](README.md)

A native macOS app that opens a Makefile, lists its targets with descriptions, and runs them with live
output, answers to prompts, and parameters.

## Features

Browse:
- open a Makefile with ⌘O, by dragging a file or folder onto the window, or with "Open With" in Finder;
- press ⌘N or choose "File → New Window" to open the welcome screen with recent Makefiles in a new window.
  The first file is selected. Use ↑/↓ to change the selection and Enter to open the selected file.
- to open a recent Makefile in a new window, click the arrow next to the folder in the toolbar
  or choose "File → Open Recent in New Window". If the file is already open, MakeRunner brings its window to the front.
- double-click a Makefile in Finder: on first launch MakeRunner offers to open all Makefile, GNUmakefile
  and `*.mk` files (usually Xcode does). The same is in Settings (⌘,), "Double-Click in Finder";
- targets with descriptions from `target: ## description` or the comment above the target, grouped by `##@ Section`;
- target details: prerequisites, variables used, recipe, and a dry run with `make -n` using the same variables and flags as the run;
- "Open File" opens the Makefile (or included file) at the target's line in your editor
  (set the command in Settings, for example `code -g {file}:{line}`);
- the file reloads by itself when you save it in an editor.

Included files and trust:
- targets from `include`d files are known only to make itself (`make -prq :`). Reading a Makefile makes
  make run `$(shell ...)` and possibly rebuild included files, that is, run their recipes;
- so this has to be allowed per Makefile with "Trust and Load". Without it, only targets from the file's own
  text are shown. If the list is empty, the overview also offers this option for computed target names.
  Trust is tied to the path. If the file changes later (git pull, another branch), make reads
  the new version. Trusted files are listed in Settings, where trust can be revoked;
- targets in a conditional branch that is not taken right now (`ifdef CI`) are grayed out for a trusted file;
- "Show commands" (`make -n`) asks for trust first on an untrusted file, and running a target always reads the
  whole Makefile: run targets only in files you trust.

Run:
- "Run" on the target card, ⌘↩, double-click or right-click in the list (Enter in the list asks first);
  the Run menu has Run (⌘↩), Run Again (⇧⌘R) and Stop (⌘.);
- targets like `deploy` and `release` ask for confirmation before running; this can be turned on or off
  for any target in its run parameters;
- live colored output in the bottom panel with status, duration and exit code;
- make runs in its own pseudo-terminal, so commands can ask questions: type the answer in the field under
  the output (it hides input when a password is requested), or click the output and type there as in Terminal.
  Stop works like Ctrl+C and then force-quits the command if it does not stop;
- if make has exited but background processes it started are still running, the panel offers to stop them;
- quitting the app or closing a file with commands running asks first; on quit the commands get SIGTERM,
  and whatever is still running after 3 seconds is killed;
- find in output (⌘F), copy the whole output with one button, save it to a file, or clear it; past runs are in the panel's menu;
- a notification when a long run (10 s or more) finishes while you are in another app, and the number of
  running commands on the Dock icon;
- windows, open Makefiles and the output panel height are restored on the next launch.
  When a window contains several files, ⌘W closes the current file. If you close a window while a command
  is running, its project stays available in the Makefile picker of another open window;
- make runs with your shell's environment (PATH, nvm, pyenv…). Settings show where it came from and can
  reload it after you edit `.zshrc`.

Parameters, history and favorites:
- variable values (`make PORT=9000 serve`), custom variables, `-B`, `-k` and `-j N` per target, with a preview
  of the final command. Parameters are remembered per target and apply to every run;
- the last 50 runs of each Makefile in its overview, with result, time, duration and "Repeat". Parameters
  and history are stored in the app's settings as plain text, but values of variables like `TOKEN`,
  `PASSWORD`, `SECRET` and `KEY` (including `authToken`, `DBPASSWORD`) are not saved in the history
  and are masked in notifications and saved logs. Check logs before sharing, since programs can print
  other secrets. Explicitly copying commands or console text puts the original text on the clipboard;
- favorite targets at the top of the list.


Custom commands and terminal:
- the "+" button above the target list adds a custom shell command, for example
  `/bin/zsh -f -c 'make test 2>&1 | tail -50; exit $pipestatus[1]'`. This preserves make's exit code
  even when tail succeeds. A Makefile's commands are listed under
  "Custom Commands" at the top of the list and run like targets: double-click, ⌘↩, ⌘K, output in the panel,
  history, Stop and Run Again. They run in the Makefile's folder with your shell (zsh/bash), as in Terminal.
  Right-click a target → "Create Custom Command from Target" fills in `make target` with its parameters;
- the target card has a "Command Line": append anything to `make target` (`2>&1 | tail -30`) and run it without
  saving. An edited command is highlighted in orange (and marked ✎ in the list), "Revert" restores the original,
  "Save as Custom Command" adds it to Custom Commands. In a custom command, text edits are a draft too:
  "Save", "Save as New" or "Revert";
- "Terminal" in the toolbar, File → Open in Terminal (⌥⌘T) or right-click in the list opens a terminal window
  in the Makefile's folder. Choose the terminal (Terminal, iTerm, Ghostty, Warp, kitty, WezTerm) in Settings;
  File → Show in Finder reveals the Makefile itself.

Commands created from a target inherit its confirmation setting. Secret overrides use shell positional
parameters populated from the target's current settings at launch. Manually entered command text is
saved as plain text. History references a specific version of a command. Editing the script or deleting
the command disables replay of that version.

Faster:
- Quick Run with ⌘K: type part of a target name ("dpl" finds `deploy`), pick with ↑ ↓ and press Enter;
  several names separated by spaces (`clean build`) run together;
- `file:line` in the output (compiler, make and test errors) is a link that opens the file at that line;
- for a trusted Makefile, "Evaluate" uses includes, variable expansion and the target's run overrides.
  It runs a helper target, so target-specific variables and values based on `MAKECMDGOALS` may differ.

The interface is in English or Russian, following the system language.

## Install

Download `MakeRunner-<version>.zip` from [Releases](https://github.com/petrtr/Makefile/releases), unzip it
and move `MakeRunner.app` to Applications. The app is universal (Apple Silicon and Intel) and needs macOS 13
or later. You can also build it yourself with `make install`.

### Opening the unsigned app

Builds are not yet signed with a Developer ID or notarized by Apple, so on first launch macOS says it
cannot verify the developer. Confirm it once, in any of these ways:

- **macOS 15 or later:** try to open the app, dismiss the warning, then go to
  **System Settings → Privacy & Security**, click **Open Anyway** next to the MakeRunner message and confirm.
- **macOS 13–14:** in Finder, right-click (or Control-click) `MakeRunner.app` → **Open** → **Open**.
- **Terminal (any version):** remove the quarantine flag from the downloaded app:

  ```sh
  xattr -dr com.apple.quarantine /Applications/MakeRunner.app
  ```

## Build

Requires Xcode or the Command Line Tools (Swift 5.9+) and macOS 13+.

```sh
make app       # build build/MakeRunner.app (with icon and ad-hoc signature)
make run       # build and open with Examples/Makefile
make install   # install to ~/Applications
make test      # run the tests (swift test, with warnings as errors as in CI)
make zip ARCHS="arm64 x86_64" VERSION=1.0.0                        # universal app in build/MakeRunner.zip
make notarize SIGN_ID="Developer ID Application: Name (TEAMID)"    # needs NOTARY_APPLE_ID, NOTARY_TEAM_ID, NOTARY_PASSWORD
```

The code has two modules: `MakeRunnerCore` (Makefile and `make -p` parsing, terminal output parsing,
processes) and `MakeRunner` (the app). `make test` covers the core and the application model, including
real make invocations, file watching, trust revocation, command history and pseudo-terminal output.

Interface strings are written in Russian through `L("…")`; the Russian text is the key and the English
translation lives in `Resources/en.lproj/Localizable.strings`. `LocalizationTests` fails if a Russian string
in the code is not translated.

## Releases

Pushing a `vX.Y.Z` tag runs the **Release** workflow: tests, a universal build with the version from the tag,
and a draft GitHub release with the zip, its SHA-256 and a ready Homebrew cask (`makerunner.rb`).
To supply release notes, add `packaging/release-notes/X.Y.Z.md` before tagging the version.
If the file is absent, GitHub generates the notes.
Signing and notarization turn on automatically once the repository has a Developer ID certificate and Apple
credentials in its secrets (listed at the top of `.github/workflows/release.yml`).

## Known limitations

- Output is shown as a log, not a full-screen terminal: programs like `top`, `vim` or arrow-key menus work
  only partly.
- If the app crashes, make's processes get SIGHUP, as when a Terminal window is closed. Processes that ignore
  it (started with `nohup`) keep running.

## License

[MIT](LICENSE).
