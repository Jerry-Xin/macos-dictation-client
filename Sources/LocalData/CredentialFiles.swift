import Darwin
import DictationContracts
import Foundation

// Only ciphertext reaches this layer. Work relative to an open directory
// descriptor, never following a symlink for the directory or a record.
struct CredentialFiles {
    let directory: URL?
    private let maxBytes = 16 * 1024

    /// `<identifier>.vdc`. For providers the identifier is `ProviderID.rawValue`, so the three existing
    /// files (`google.vdc`, `openai.vdc`, `qwen.vdc`) keep exactly the same names.
    private func name(_ id: String) -> String { id + ".vdc" }

    private func openDirectory(create: Bool = false) throws -> Int32? {
        guard let directory else { throw CredentialError.storage }
        if create {
            do {
                try FileManager.default.createDirectory(
                    at: directory, withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
            } catch { throw CredentialError.storage }
        }
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0 {
            if !create && errno == ENOENT { return nil }
            throw CredentialError.storage
        }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o077 == 0 else {
            close(fd)
            throw CredentialError.storage
        }
        return fd
    }

    private func metadata(_ provider: String, in fd: Int32) throws -> stat? {
        var info = stat()
        if fstatat(fd, name(provider), &info, AT_SYMLINK_NOFOLLOW) != 0 {
            if errno == ENOENT { return nil }
            throw CredentialError.storage
        }
        guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
              info.st_nlink == 1, info.st_mode & 0o077 == 0 else { throw CredentialError.storage }
        return info
    }

    func contains(_ provider: String) throws -> Bool {
        guard let dir = try openDirectory() else { return false }
        defer { close(dir) }
        return try metadata(provider, in: dir) != nil
    }

    func read(_ provider: String) throws -> Data? {
        guard let dir = try openDirectory() else { return nil }
        defer { close(dir) }
        guard let info = try metadata(provider, in: dir) else { return nil }
        guard info.st_size > 0, info.st_size <= maxBytes else { throw CredentialError.damaged }
        let fd = openat(dir, name(provider), O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { throw CredentialError.storage }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        var opened = stat()
        guard fstat(fd, &opened) == 0, opened.st_ino == info.st_ino, opened.st_dev == info.st_dev,
              let data = try? handle.read(upToCount: maxBytes + 1), data.count == info.st_size
        else { throw CredentialError.storage }
        return data
    }

    func replace(_ data: Data, for provider: String) throws {
        guard !data.isEmpty, data.count <= maxBytes, let dir = try openDirectory(create: true)
        else { throw CredentialError.storage }
        defer { close(dir) }
        _ = try metadata(provider, in: dir)
        let temp = "." + UUID().uuidString
        let fd = openat(dir, temp, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw CredentialError.storage }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            try handle.write(contentsOf: data)
            try handle.synchronize()
            try handle.close()
            guard renameat(dir, temp, dir, name(provider)) == 0 else { throw CredentialError.storage }
        } catch {
            try? handle.close()
            unlinkat(dir, temp, 0)
            throw CredentialError.storage
        }
    }

    func remove(_ provider: String) throws {
        guard let dir = try openDirectory() else { return }
        defer { close(dir) }
        guard try metadata(provider, in: dir) != nil else { return }
        if unlinkat(dir, name(provider), 0) != 0 && errno != ENOENT { throw CredentialError.storage }
    }
}
