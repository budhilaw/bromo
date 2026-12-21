import Foundation

/// Drives the ntfs command line tool that does the actual work.
///
/// Every filesystem operation lives in that tool, which is tested on its own. This app decides when
/// to call it and what to show, and nothing else: a user interface that reimplemented any of it would
/// be a second place for the same bug to live.
enum Driver {
    /// The tool bundled inside this app.
    static var executable: String {
        if let path = Bundle.main.path(forResource: "bromo", ofType: nil) {
            return path
        }
        // Running from a build directory rather than a bundle.
        return FileManager.default.currentDirectoryPath + "/ntfs"
    }

    /// No password: the system opens the device and hands it over. Asking disk arbitration to
    /// mount again runs the probe, which the module is ordered to win while it is enabled.
    static func moduleMountCommand(for volume: Volume) -> String {
        guard Shell.isDevicePath(volume.device) else { return "" }
        let device = quote(volume.device)
        return "/usr/sbin/diskutil unmount \(device) >/dev/null 2>&1 || true ; "
            + "/usr/sbin/diskutil mount \(device) 2>&1 | tail -5"
    }

    /// Mount `volume` read and write, replacing the system's read only mount.
    ///
    /// No prompt: nothing here opens the device, so nothing here needs root.
    static func mountReadWrite(_ volume: Volume) -> Privileged.Outcome {
        let command = moduleMountCommand(for: volume)
        guard !command.isEmpty else {
            return Privileged.Outcome(
                succeeded: false, output: "\(volume.wholeDisk) is not a device path")
        }
        return Shell.run(command)
    }

    /// Check the structure of a volume, which needs root and needs the device to itself.
    ///
    /// A volume this app is serving cannot be checked while it is served: the server holds the device
    /// open for writing, and a second opener is refused by the system. Saying so is more use than
    /// passing on an error number.
    static func validate(_ volume: Volume) -> Privileged.Outcome {
        if !toolIsPresent { return missingTool }
        guard Shell.isDevicePath(volume.wholeDisk) else {
            return Privileged.Outcome(
                succeeded: false, output: "\(volume.wholeDisk) is not a device path")
        }
        if volume.isMountedByUs {
            return Privileged.Outcome(
                succeeded: false,
                output: "Eject the volume first. Bromo is holding it open for writing.")
        }
        let disk = volume.wholeDisk
        return Helper.ask { helper, answer in
            helper.validate(disk: disk, with: answer)
        }
    }

    /// Put right what can be put right on a volume, which needs root and the device to itself.
    ///
    /// Separate from the check rather than folded into it. A check reads, a repair writes, and the
    /// difference should be a thing somebody chooses rather than something that happens because
    /// they wanted to know whether the drive was healthy.
    static func repair(_ volume: Volume) -> Privileged.Outcome {
        if !toolIsPresent { return missingTool }
        guard Shell.isDevicePath(volume.wholeDisk) else {
            return Privileged.Outcome(
                succeeded: false, output: "\(volume.wholeDisk) is not a device path")
        }
        if volume.isMountedByUs {
            return Privileged.Outcome(
                succeeded: false,
                output: "Eject the volume first. Bromo is holding it open for writing.")
        }
        let disk = volume.wholeDisk
        return Helper.ask { helper, answer in
            helper.repair(disk: disk, with: answer)
        }
    }

    /// Whether the command line tool is where it should be.
    ///
    /// It lives inside the application bundle, so it is missing only when the bundle is incomplete
    /// or is being rebuilt underneath a running copy. Saying that is better than letting a shell
    /// report a path nobody can act on.
    static var toolIsPresent: Bool {
        FileManager.default.isExecutableFile(atPath: executable)
    }

    /// The outcome to give when the tool is not there.
    private static var missingTool: Privileged.Outcome {
        Privileged.Outcome(
            succeeded: false,
            output: "Bromo cannot find its own command line tool. The application bundle is "
                + "incomplete; reinstalling it puts the tool back.")
    }

    /// Give the volume a different name.
    static func rename(_ volume: Volume, to name: String) -> Privileged.Outcome {
        if !toolIsPresent { return missingTool }
        guard Shell.isDevicePath(volume.wholeDisk) else {
            return Privileged.Outcome(
                succeeded: false, output: "\(volume.wholeDisk) is not a device path")
        }
        // No check for a mount of this app's own, and only here. `VolumeStore.rename` releases the
        // volume before calling this and mounts it again afterwards, so by the time this runs the
        // drive is already free, and refusing would refuse the sequence that makes renaming work.
        // `validate` and `repair` keep their guards: nothing orchestrates an eject for those.
        let disk = volume.wholeDisk
        return Helper.ask { helper, answer in
            helper.rename(disk: disk, to: name, with: answer)
        }
    }

    /// Erase `volume` and put a new filesystem on it.
    static func format(_ drive: Drive, as filesystem: Erase.Filesystem, label: String)
        -> Privileged.Outcome
    {
        if !toolIsPresent { return missingTool }
        if let refusal = Erase.refusal(for: drive) {
            return Privileged.Outcome(succeeded: false, output: refusal.reason)
        }
        guard Shell.isDevicePath(drive.device) else {
            return Privileged.Outcome(
                succeeded: false, output: "\(drive.device) is not a device path")
        }
        let disk = drive.device
        return Helper.ask { helper, answer in
            helper.format(disk: disk, label: label, with: answer)
        }
    }

    /// Unmount a volume this project mounted, the way the system takes away any of its own.
    static func unmount(_ volume: Volume) -> Privileged.Outcome {
        let gone = Disks.unmountVolume(volume.device)
        return Privileged.Outcome(
            succeeded: gone,
            output: gone ? "" : "\(volume.name) did not eject. Something may still have it open.")
    }

    /// What the tool reports about a volume, for the details panel.
    /// Asked of the helper rather than of `sudo`, which could only ever have worked for somebody
    /// who had already typed a password in a terminal that same session.
    static func inspect(_ volume: Volume) -> String {
        guard Shell.isDevicePath(volume.wholeDisk), Helper.isReady else { return "" }
        let disk = volume.wholeDisk
        let said = Helper.ask(timeout: 60) { helper, answer in
            helper.inspect(disk: disk, with: answer)
        }
        return said.succeeded ? said.output : ""
    }

    /// Quote one argument for the shell.
    private static func quote(_ value: String) -> String {
        Shell.quote(value)
    }
}
