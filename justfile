# justfile for mur — build, install, and run the daemon locally.
# Run `just` (or `just --list`) to see available recipes.

set shell := ["bash", "-uc"]

# Built debug artifacts (see build-debug.sh); `just install` bundles them.
cli    := justfile_directory() / ".debug/mur"

# Where `just install` puts things. The app goes to /Applications so it
# is launchable from Finder / Spotlight; the CLI is symlinked onto PATH
# from *inside* the installed bundle, so it keeps working if the source
# tree moves away.
install_dir      := "/Applications"
installed_app    := install_dir / "Mur.app"
installed_binary := installed_app / "Contents/MacOS/MurApp"
installed_cli    := installed_app / "Contents/MacOS/mur"

prefix := "/usr/local"
# The daemon writes its own log (DaemonLog.swift): owner-only, appended,
# rotated past 5MB. Not /tmp: it holds window titles and cwds.
log    := env_var("HOME") / "Library/Logs/mur.log"

# Show available recipes.
default:
    @just --list

# We deliberately do NOT pin a toolchain here. Two things fight over the
# shared `.build` directory otherwise: SwiftPM refuses to import modules
# compiled by a different compiler, so mixing a pinned toolchain with the
# ambient Xcode one (used by `xcrun swift build`, IDEs, SourceKit) breaks
# the build with "module compiled with Swift X cannot be imported by the
# Swift Y compiler". Using the ambient Xcode toolchain everywhere keeps
# `.build` self-consistent. We still drop ~/.swiftly from PATH and clear
# TOOLCHAINS so `build-debug.sh` falls back to plain `swift` (swiftly
# 1.1.1's `run` aborts on this machine, and `.swift-version` may pin a
# toolchain that isn't installed).
#
# Build the debug bundle with the active Xcode Swift toolchain.
build *args:
    export PATH="$(echo "$PATH" | tr ':' '\n' | grep -v '/.swiftly/' | paste -sd: -)"; unset TOOLCHAINS; bash build-debug.sh {{args}}

# Build, install the app into /Applications, put the `mur` CLI on PATH,
# and (re)start the daemon. Stop first: you can't overwrite the
# executable of a running bundle.
install: build stop
    bash install-app.sh
    install -d "{{prefix}}/bin"
    ln -sf "{{installed_cli}}" "{{prefix}}/bin/mur"
    @just start
    @echo "✅ Installed {{installed_app}} + {{prefix}}/bin/mur (logs: {{log}})"
    @echo "   Signed like the depot cask (script/sign-app.sh): it keeps the Accessibility grant."

# Remove the installed app and the CLI symlink, and stop the daemon.
uninstall: stop
    -rm -f "{{prefix}}/bin/mur"
    bash install-app.sh --uninstall
    @echo "🗑  Removed {{prefix}}/bin/mur"

# Launch the daemon fully detached so global hotkeys register (see AGENTS.md):
# nohup alone only ignores SIGHUP and leaves the process on the shell's tty
# and session, which breaks hotkey registration. macOS has no `setsid`, so
# perl starts a new session (no controlling tty) before exec'ing the app.
# Runs the installed app: the only bundle, so the only one with a grant.
# stdout/stderr are /dev/null: mur then opens {{log}} itself (0600).
start:
    #!/usr/bin/env bash
    set -uo pipefail
    bin="{{installed_binary}}"
    test -x "$bin" || { echo "error: $bin is not installed: run 'just install'" >&2; exit 1; }
    (nohup perl -MPOSIX -e 'POSIX::setsid(); exec @ARGV' -- "$bin" </dev/null >/dev/null 2>&1 &) ; disown 2>/dev/null || true
    echo "▶  Started $bin — logs at {{log}}"

# Restart the daemon.
restart: stop start

# Stop the running daemon (the installed app, a run-debug.sh binary, or an
# old `.debug/MurApp.app`).
stop:
    -pkill -f "(Mur(App)?\.app/Contents/MacOS|\.debug)/MurApp"
    @sleep 1

# Issue or renew `mur-dev`, the homelab-CA identity local installs are signed
# with, so they share the cask's Accessibility grant (script/issue-dev-cert.sh).
cert *args:
    bash script/issue-dev-cert.sh {{args}}

# Follow the daemon log.
logs:
    tail -f "{{log}}"
