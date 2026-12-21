# Bromo menu bar app

macOS mounts NTFS read only through its own driver. This app adds writing, from the menu bar.

## The interface

A SwiftUI panel behind a menu bar item, not a list of menu items: one card per volume with its
capacity, an animated fill for how much is used, a state badge, and details that expand in place. The
menu bar icon itself changes when something is mounted for writing, so the state is visible without
opening anything.

## Ejecting

Unmounting is the whole of it. A volume the extension mounted is one of the system's own, so it is
taken away the way the system takes away any volume, with no password.

After an eject, macOS may mount the volume again with its own driver, read only. That is the
expected end state and not the eject having failed.

## What "writable" means in the panel

That the mount table shows the volume mounted as NTFS without `read-only`. The system's own driver
cannot write, so a writable NTFS mount is the extension's. A volume the extension opened for reading
because it was unplugged without being ejected is shown as read only, with Repair beside it.

## Checking it without clicking anything

```sh
apps/Bromo/build/Bromo.app/Contents/MacOS/Bromo --render-test
```

A menu bar panel cannot be opened from a terminal, so the panel is drawn into an off screen window
instead, with the same body, the same appearance work and the same background read landing afterwards.
It exits non zero if SwiftUI aborts.

What it cannot do is size the window the way `MenuBarExtra` does, so a subview with no height of its
own can collapse there and still look right here. That is a known blind spot rather than a solved
problem.

That test earned its place immediately. The panel crashed on the first click, and the cause was
`isMountedByUs` asking the mount table whether a volume was ours: that reads a subprocess, and it was
being called from inside the view body, once per card per draw. Launching a process inside SwiftUI's
own update blocks the main thread mid draw and the graph aborts. The answer is now decided once, when
the list is read, and carried on the volume.

## What it costs while it sits there

Nothing measurable. **0.0% CPU and a 15 MB memory footprint while idle**, and no subprocesses at all
between actions.

That is a design decision rather than luck. The first version read the disks on a four second timer,
which meant launching `diskutil` twice, `mount` and `ps` every four seconds for as long as the app was
open, and still knowing nothing in between. It now reads them when the system says a volume arrived,
left or was renamed, and when the panel is about to be looked at. Reading happens off the main thread,
so the interface never waits on a subprocess.

## What it does

- Lists every NTFS volume attached, whether the system has mounted it or not.
- Mounts one for reading and writing, in one step, and opens it in the Finder.
- Shows what the drive is: media name, capacity, free space, connection, removable, and the
  S.M.A.R.T. status the system reports for it.
- Checks the structure of a volume with the same validator the tests use.
- Optionally mounts a volume for writing as soon as it appears.

## How it mounts

Through the file system extension the app carries, and no other way. macOS opens the device and
hands it to the module, so there is no password and no Full Disk Access. Mounting is a request to
disk arbitration and not a privileged command, and the module wins the probe against the system's
own read only NTFS driver because it declares a lower probe order.

It needs macOS 15.4 or later with the extension switched on. Where it is not, pressing Mount says
why and offers the switch. An earlier loopback NFS server was the fallback and has been removed.

## Switching the extension on from inside the app

macOS lists a third-party file system module in System Settings only once it is already enabled. One
that is not enabled is not shown as off — it is absent, and there is no row there to press. Installing
a new copy of the app switches its own extension off, because the switch is tied to the exact copy it
was pressed for, so an update can leave somebody with no way back in.

Settings therefore carries the system's own switch, presented through ExtensionKit from the
enablement extension that the file system extension point declares. It is the same switch rather than
an imitation of it, and the sheet says in words where else to go and what may be missing when it
shows nothing.

```sh
apps/Bromo/build/Bromo.app/Contents/MacOS/Bromo --screenshot /tmp/x.png --screen extensions
```

## Building it

```sh
cargo build --release -p ntfs-cli     # the tool the app drives
apps/Bromo/build.sh                # the app itself
open apps/Bromo/build/Bromo.app
```

The command line tool is copied inside the bundle, so the app carries everything it needs. Nothing is
installed into the system and nothing is loaded into the kernel.

To see what the app can see, without opening a menu:

```sh
apps/Bromo/build/Bromo.app/Contents/MacOS/Bromo --dump
```

That prints every volume it would list, the details it would show, and for an unmounted one the exact
privileged command it would run. A command that asks for a password should be one you can read first.

## Reaching a privileged shell

The system's authentication prompt takes a shell command rather than an argument list, so a shell is
unavoidable. Everything that reaches it goes through `Shell.quote`, and a device path is checked
against what a device path can look like before it is used at all. The volume label is written by
whoever wrote the disk, so it is treated as hostile: it is filtered down to letters, numbers, dashes
and underscores before it can name a mount point.

```sh
apps/Bromo/build/Bromo.app/Contents/MacOS/Bromo --self-test
```

That runs the quoting and the path check against metacharacters, command substitutions, globs, path
traversal and newlines, and asks a real shell what each quoted value turns into. Removing the quoting
makes it fail 18 checks, one of which is a `*` expanding to the contents of the working directory.

## Full Disk Access

Mounting needs none. macOS hands the drive to the file system extension itself, so an NTFS drive
mounts for writing on a Mac where Bromo has been given no permission at all.

Checking, repairing, renaming and erasing are different: they read and write the raw device, and
macOS refuses a raw disk to a program whose application has not been given Full Disk Access. It
refuses it **even to root**, with `Operation not permitted` rather than `Permission denied`, which
makes it look like a missing password when it is not.

There is no way for an app to ask for it. macOS grants Full Disk Access only through System Settings
and offers no prompt an app can raise, unlike the camera or the microphone. What an app can do is
notice it is missing and say so, which this one does on launch, with a button that opens the right
pane. Grant it once in System Settings, Privacy and Security, Full Disk Access, adding `Bromo.app`.
An organisation can grant it to every Mac at once with the profile in `deploy/`; see
`docs/deployment.md`.

This is a permission, not a security downgrade: nothing is disabled, no kernel extension is loaded,
and the setting is one the user grants and can revoke.

## Why it never asks for a password

The work that needs root is done by a small helper, `BromoHelper`, which macOS runs as a launch
daemon registered through `SMAppService`. The first time it is needed macOS lists it under Login
Items, where it is allowed once, and after that checking, repairing, renaming and erasing ask for
nothing. The helper starts when the app calls it and exits when it has answered.

It takes a short, fixed list of requests, checks every device path it is handed, and refuses a
caller that is not this app signed by this developer. It is not a way to run a command as root.

A second item, the watcher, runs for the login session as the user and not as root. It looks for one
thing: a mount whose extension has stopped, which macOS leaves in place and will not unmount on its
own. The watcher forces that mount off and mounts the drive again, so a drive is usable without a
restart and without the app being open.

## Updates

Bromo asks `https://bromo.budhilaw.com/updates/stable.json` once a day whether a newer release exists, and
Settings has a button that asks now. The feed names a version, a disk image and its SHA-256, and
nothing in it is trusted to say what the download is. Before the new copy replaces the old one, the
app inside the image has to be signed with this developer's Developer ID certificate, notarised by
Apple, and carry a higher version than the copy that is running. A feed somebody else controls can
therefore offer nothing but a genuine, newer Bromo.

An update is refused while an NTFS volume is mounted for writing, because replacing the app stops
its extension. macOS also switches the extension off for every new copy of an app. Bromo notices
that the extension was on before and is off now, and opens the sheet that turns it back on.

`release.sh` writes the feed file beside the disk image it builds.

## Diagnostic report

Settings, Support, Export writes one text file: versions, whether the extension, the helper and the
watcher are on, the drives and the mount table, any crash reports of Bromo's own processes, and the
last twelve hours of what Bromo, `fskitd` and `diskarbitrationd` logged. It names drives and
volumes and no files or folders. `Bromo --diagnose [path]` writes the same file from a terminal.

## What S.M.A.R.T. reports

Whatever the system reports, which for a USB drive is almost always `Not Supported`. USB bridges
rarely pass the underlying drive's health data through, so there is nothing for macOS or this app to
read. An internal drive reports `Verified`. Nothing here can add a capability the bridge does not
have.
