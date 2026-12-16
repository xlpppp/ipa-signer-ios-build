import Foundation
#if canImport(Darwin)
import Darwin
#else
import Glibc
#endif

/// LocalDAVAtomicFiles runs behind the server's serial mutation queue.
/// Atomic link(2) publication means PUT/MOVE can never overwrite a destination.
enum LocalDAVAtomicFiles {
    enum Outcome { case created, exists, invalid, failed }

    private static func fileType(_ url: URL) -> mode_t? {
        var attributes = stat()
        guard lstat(url.path, &attributes) == 0 else { return nil }
        return attributes.st_mode & mode_t(S_IFMT)
    }

    private static func directoryValid(_ url: URL) -> Bool { fileType(url) == mode_t(S_IFDIR) }
    private static func regularValid(_ url: URL) -> Bool { fileType(url) == mode_t(S_IFREG) }

    static func publish(temp: URL, target: URL) -> Outcome {
        guard regularValid(temp), directoryValid(target.deletingLastPathComponent()),
              LocalDAVProtocol.safeFileName(target.lastPathComponent),
              temp.deletingLastPathComponent() == target.deletingLastPathComponent() else { return .invalid }
        guard link(temp.path, target.path) == 0 else {
            return errno == EEXIST ? .exists : .failed
        }
        _ = unlink(temp.path)
        return .created
    }

    static func rename(source: URL, target: URL) -> Outcome {
        guard regularValid(source), directoryValid(source.deletingLastPathComponent()),
              directoryValid(target.deletingLastPathComponent()),
              source.deletingLastPathComponent() == target.deletingLastPathComponent(),
              LocalDAVProtocol.safeFileName(source.lastPathComponent),
              LocalDAVProtocol.safeFileName(target.lastPathComponent), source != target else { return .invalid }
        guard link(source.path, target.path) == 0 else {
            return errno == EEXIST ? .exists : .failed
        }
        if unlink(source.path) != 0 {
            _ = unlink(target.path)
            return .failed
        }
        return .created
    }

    static func deleteFile(_ source: URL) -> Outcome {
        guard regularValid(source), directoryValid(source.deletingLastPathComponent()),
              LocalDAVProtocol.safeFileName(source.lastPathComponent) else { return .invalid }
        return unlink(source.path) == 0 ? .created : .failed
    }

    static func mkdirChild(parent: URL, name: String) -> Outcome {
        guard directoryValid(parent), LocalDAVProtocol.safeDirectoryName(name) else { return .invalid }
        let folder = parent.appendingPathComponent(name, isDirectory: true)
        guard mkdir(folder.path, 0o700) == 0 else {
            return errno == EEXIST ? .exists : .failed
        }
        return .created
    }
}
