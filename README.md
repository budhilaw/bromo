<p align="center">
  <img src="assets/bromo.png" width="128" height="128" alt="The Bromo icon: a mountain at dawn on a blue folder">
</p>

<h1 align="center">Bromo</h1>

<p align="center">
  Write to NTFS drives from your Mac, in Finder, without a kernel extension.
</p>

<p align="center">
  <a href="https://bromo.budhilaw.com"><strong>Download</strong></a>
  &nbsp;·&nbsp;
  <a href="https://bromo.budhilaw.com/pro">Pro</a>
  &nbsp;·&nbsp;
  <a href="https://budhilaw.com/work/bromo">How it was built</a>
</p>

<p align="center">
  <img src="assets/volume.png" width="860" alt="Bromo showing an NTFS volume as writable, 94% used, with Open in Finder, Eject, Rename, First Aid and Repair">
</p>

macOS opens a Windows drive but will not let you save to it. Bromo mounts the same drive for
writing. It needs macOS 15.4 or later, and the released build is signed and notarised.

This repository is the Mac side of Bromo: the app, the FSKit extension, the root helper and the
Swift wrapper around the engine. The NTFS engine itself is closed source and arrives here as
compiled binaries. The section [What is open and what is not](#what-is-open-and-what-is-not) says
exactly where the line is.

## What it does

- Mounts NTFS volumes for reading and writing, including compressed files, sparse files and hard links.
- Erases a drive to NTFS, renames it, checks it with First Aid, and repairs the damage that has one right answer.
- Turns a USB drive into a Windows installer from an ISO, including images with a file too large for FAT32.
- Mounts the drives you choose as soon as they are plugged in, with no password.
- Carries a `bromo` command for the terminal. The app runs that same tool.

<p align="center">
  <img src="assets/erase.png" width="420" alt="The erase dialog, with NTFS chosen and a field where the drive's name must be typed to confirm">
  <img src="assets/installer.png" width="420" alt="The dialog that turns a drive into a Windows installer, waiting for an ISO">
</p>

## How the pieces fit

```mermaid
flowchart LR
    Finder["Finder and every other app"] --> Kernel["macOS kernel"]
    Kernel --> FSKit["FSKit"]
    FSKit --> Ext["BromoFS<br>FSKit extension"]
    Ext --> Wrap["NTFSVolume<br>Swift wrapper"]
    Wrap --> Engine["Bromo engine<br>Rust, closed source"]
    Engine --> Disk[("NTFS drive")]
    App["Bromo<br>SwiftUI app"] --> Helper["BromoHelper<br>root daemon"]
    Helper --> Tools["bromo, fsck, newfs<br>engine tools"]
    Tools --> Disk
```

Nothing is installed into the kernel and System Integrity Protection stays on. The extension runs
as an ordinary sandboxed process that macOS starts when a drive is mounted. The helper is the only
part that runs as root. It accepts a short, fixed list of requests, and only from a caller signed
by the same team.

## What is open and what is not

| Part | Where | Source |
| --- | --- | --- |
| The app: window, menu bar panel, settings, updater | `apps/Bromo` | Here, MIT |
| The FSKit extension | `apps/BromoFS` | Here, MIT |
| The root helper | `apps/BromoHelper` | Here, MIT |
| The Swift wrapper over the engine's C interface | `apps/NTFSVolume` | Here, MIT |
| The NTFS engine: reading, writing, format, check, repair | `engine/` after a download | Closed. Binaries under [ENGINE-LICENSE](ENGINE-LICENSE) |
| Pro features and the licence server | not here | Closed |

The engine is closed because it is the part that took the work, and one person cannot police what
a company does with it. The parts that run with privileges on your Mac are the parts you can read:
the helper that runs as root, and the extension that sits between the kernel and your drive.

## If you came for FSKit

Apple's documentation for FSKit is thin, and complete examples are rare. These files are a working
one, with the reasons written beside the code.

- [`apps/BromoFS/Sources/FileSystem.swift`](apps/BromoFS/Sources/FileSystem.swift): probing a device and loading it as a volume.
- [`apps/BromoFS/Sources/Volume.swift`](apps/BromoFS/Sources/Volume.swift): the volume operations, from lookup and enumeration to rename and attributes.
- [`apps/BromoFS/Sources/Items.swift`](apps/BromoFS/Sources/Items.swift): how items are kept and handed back to the kernel.
- [`apps/Bromo/Sources/Module.swift`](apps/Bromo/Sources/Module.swift): finding out whether the extension is enabled, and what to tell someone when it is not.
- [`apps/BromoHelper/Sources/Guard.swift`](apps/BromoHelper/Sources/Guard.swift) and [`Protocol.swift`](apps/BromoHelper/Sources/Protocol.swift): what a root helper refuses, and how it decides who is calling.
- [`apps/Bromo/build.sh`](apps/Bromo/build.sh): building and signing an app with an FSKit extension without an Xcode project. Its comments record the signing mistakes that cost the most time.

## Build it

You need a Mac with Xcode 27 or later, because the extension is written against the FSKit in the
macOS 27 SDK. The app it builds runs on macOS 15.4 or later. The released engine is built for Apple
silicon.

```sh
tools/fetch-engine.sh      # downloads the engine binaries and checks them against engine.lock
apps/Bromo/build.sh        # builds apps/Bromo/build/Bromo.app
```

Then run the checks that need no drive and no clicking:

```sh
apps/Bromo/build/Bromo.app/Contents/MacOS/Bromo --self-test
apps/Bromo/build/Bromo.app/Contents/MacOS/BromoHelper --self-test
apps/NTFSVolume/test.sh    # the Swift wrapper against a volume it formats itself
```

### Signing

Without a Developer ID certificate the build is signed ad hoc. That is enough to compile, to run
the checks above and to look at the interface. It is not enough to mount a drive: macOS loads an
FSKit extension only when it is signed by a team and carries a provisioning profile with the FSKit
entitlement.

To mount with your own build, use your own Apple Developer team. Replace the team identifier
`U9972488NN` and the `com.budhilaw.bromo` bundle identifiers in the entitlements files, the two
property lists, `build.sh`, `apps/Bromo/Sources/Module.swift` and
`apps/BromoHelper/Sources/Protocol.swift`, then make Developer ID profiles for both identifiers.

If you only want to use Bromo, [download the released build](https://bromo.budhilaw.com) instead.

## Reporting a problem

In the app, Settings has a Diagnostic report that writes one text file. It names drives and
volumes, and no files or folders. Attach it to an issue here, or send it to
[ericsson@budhilaw.com](mailto:ericsson@budhilaw.com).

A bug in reading or writing a drive is a bug in the engine. Report it here all the same, and it
will be fixed there.

## Contributing

Changes to the app, the extension, the helper and the wrapper are welcome. Open an issue before a
large one, so the work is not wasted if it goes against where the app is heading.

## Licence

The source in this repository is under the [MIT licence](LICENSE). The engine binaries are under
[ENGINE-LICENSE](ENGINE-LICENSE): free to use for building and running Bromo, and not to be put
into another product. The name Bromo and its logo are not covered by either.

Bromo is made by [Ericsson Budhilaw](https://budhilaw.com). It is named after a volcano in East Java.
