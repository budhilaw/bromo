import Foundation

/// What the helper refuses, checked without a drive and without root.
///
/// This is the boundary the app used to carry and no longer does: the app hands the helper a device
/// path and a name, and everything that stops those being something else is in `Guard`. Run with
/// `BromoHelper --self-test`, which the build runs before the helper is signed.
enum SelfTest {
    static func run() -> Bool {
        var failures: [String] = []
        func expect(_ condition: Bool, _ what: String) {
            if !condition { failures.append(what) }
        }

        // What a device path is, and the many things it is not. Every one of these used to be a
        // string handed to a shell running as root.
        for good in ["/dev/disk0", "/dev/disk4", "/dev/disk4s1", "/dev/rdisk10", "/dev/rdisk10s3",
                     "/dev/disk999", "/dev/disk4s999"] {
            expect(Guard.device(good) != nil, "\(good) should be a device")
        }
        for bad in [
            "/dev/disk7; rm -rf /", "/dev/disk7 && reboot", "/dev/disk7|sh", "/dev/../etc/passwd",
            "/etc/passwd", "/dev/disk", "/dev/disks1", "/dev/disk4s", "/dev/disk4s1s1",
            "/dev/disk4 ", " /dev/disk4", "/dev/disk4\n", "/dev/disk4\u{0}", "/dev/rrdisk4",
            "/dev/disk1234", "/dev/disk4s1234", "disk4", "", "/dev/diskx", "$(id)",
            "/dev/disk4/../../etc/passwd",
        ] {
            expect(Guard.device(bad) == nil, "\(bad.debugDescription) should not be a device")
        }

        // A mount point is somewhere under /Volumes and nowhere else, so nothing can ask for a
        // mount over a home directory or over the system.
        for good in ["/Volumes/USB", "/Volumes/MY DRIVE", "/Volumes/W11 x64"] {
            expect(Guard.mountPoint(good) != nil, "\(good) should be a mount point")
        }
        for bad in [
            "/Volumes", "/Volumes/", "/Volumes/../etc", "/Volumes/a/b", "/etc", "/",
            "/System/Volumes/Data", "/Users/somebody", "/Volumes/a/../../etc", "",
        ] {
            expect(Guard.mountPoint(bad) == nil, "\(bad.debugDescription) should not be a mount point")
        }

        // A name is written onto a volume. It never reaches a shell now, but a name carrying a
        // newline or a slash is still not a name.
        for good in ["BROMO", "My Drive", "Ërsson", "A", String(repeating: "x", count: 32)] {
            expect(Guard.name(good) != nil, "\(good) should be a name")
        }
        for bad in [
            "", String(repeating: "x", count: 33), "a/b", "a\\b", "a\nb", "a\u{0}b", "a;b",
            "a`b", "a$b", "a|b", "a\"b", "a'b", "a<b", "a>b", "a&b", "a:b",
        ] {
            expect(Guard.name(bad) == nil, "\(bad.debugDescription) should not be a name")
        }

        // The whole disk a slice belongs to. Getting this wrong points a refusal at the wrong
        // device, which would be a check that passes for something nobody asked about.
        expect(Guard.whole(of: "/dev/disk4s1") == "/dev/disk4", "a slice should reduce to its disk")
        expect(Guard.whole(of: "/dev/disk4") == "/dev/disk4", "a whole disk should stay itself")
        expect(
            Guard.whole(of: "/dev/rdisk10s3") == "/dev/rdisk10", "a raw slice should reduce too")
        expect(Guard.whole(of: "/dev/disk10s12") == "/dev/disk10", "two digit slices reduce")

        // A file to read from is a regular file. A device named as an install image would have the
        // helper copy one drive over another.
        expect(Guard.readableFile("/dev/disk0") == nil, "a device is not an image")
        expect(Guard.readableFile("/etc") == nil, "a directory is not an image")
        expect(Guard.readableFile("/etc/hosts") != nil, "a regular file is an image")
        expect(Guard.readableFile("/etc/../etc/hosts") == nil, "no traversal in an image path")
        expect(Guard.readableFile("relative/path") == nil, "an image path must be absolute")

        // The requirement that decides who may call. A helper that accepted an empty or malformed
        // one would be a root daemon answering anybody.
        expect(
            helperClientRequirement.contains("identifier \"com.budhilaw.bromo\""),
            "the requirement must name this app")
        expect(
            helperClientRequirement.contains("certificate leaf[subject.OU] = \"U9972488NN\""),
            "the requirement must name the team")
        expect(
            helperClientRequirement.contains("anchor apple generic"),
            "the requirement must be anchored to Apple's root")

        // Only a process with this drive open is stopped, and a longer disk number is another drive.
        let open = "p41\nn/dev/null\nn/dev/rdisk8s1\np52\nn/dev/rdisk80s1\np63\nn/dev/disk8"
        expect(
            Service.holders(of: "/dev/disk8", in: open) == [41, 63],
            "the extension holding a slice of the drive is found, and its neighbour is not")
        expect(
            Service.holders(of: "/dev/disk9", in: open).isEmpty,
            "nothing is stopped for a drive nobody holds")

        for failure in failures { print("FAILED: \(failure)") }
        print(failures.isEmpty ? "helper self test passed" : "\(failures.count) failed")
        return failures.isEmpty
    }
}
