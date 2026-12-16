import Darwin
import Foundation

struct FileRoot: Equatable {
    let id: String
    let url: URL
}

struct PendingFileEdit {
    let root: FileRoot
    let relativePath: String
    let previousContent: String?
    let newContent: String
    fileprivate let original: FileSnapshot?
    fileprivate let parent: FileIdentity
}

fileprivate struct FileIdentity: Equatable {
    let device: dev_t
    let inode: ino_t

    init(_ info: stat) {
        device = info.st_dev
        inode = info.st_ino
    }
}

fileprivate struct FileSnapshot {
    let data: Data
    let info: stat

    func matches(_ other: FileSnapshot) -> Bool {
        data == other.data && Self.sameVersion(info, other.info)
    }

    static func sameVersion(_ first: stat, _ second: stat) -> Bool {
        FileIdentity(first) == FileIdentity(second)
            && first.st_size == second.st_size
            && first.st_mtimespec.tv_sec == second.st_mtimespec.tv_sec
            && first.st_mtimespec.tv_nsec == second.st_mtimespec.tv_nsec
            && first.st_ctimespec.tv_sec == second.st_ctimespec.tv_sec
            && first.st_ctimespec.tv_nsec == second.st_ctimespec.tv_nsec
    }
}

enum LocalFiles {
    static let maxFileBytes = 96 * 1024

    private static let directoryFlags = O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC
    private static let maxListEntries = 100
    private static let maxScannedEntries = 2_000

    struct FileError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    static func approveRoot(id: String, url: URL) throws -> FileRoot {
        guard url.isFileURL else { throw FileError(message: "Choose a folder on this laptop first.") }
        guard let path = realpath(url.path, nil) else { throw systemError("Couldn’t access the selected folder") }
        defer { free(path) }
        let directory = URL(fileURLWithPath: String(cString: path), isDirectory: true)
        let root = FileRoot(id: id, url: directory)
        return try withDirectory(root: root, components: []) { _, _ in root }
    }

    static func list(root: FileRoot, path: String) throws -> String {
        let components = try parse(path, allowRoot: true)
        return try withDirectory(root: root, components: components) { descriptor, _ in
            let directoryDescriptor = dup(descriptor)
            guard directoryDescriptor >= 0 else { throw systemError("Couldn’t list the folder") }
            guard let directory = fdopendir(directoryDescriptor) else {
                let error = systemError("Couldn’t list the folder")
                close(directoryDescriptor)
                throw error
            }
            defer { closedir(directory) }

            var entries: [String] = []
            var scanned = 0
            var reachedEnd = false
            while scanned < maxScannedEntries && entries.count < maxListEntries {
                errno = 0
                guard let entry = readdir(directory) else {
                    guard errno == 0 else { throw systemError("Couldn’t list the folder") }
                    reachedEnd = true
                    break
                }
                scanned += 1
                let entryName = withUnsafeBytes(of: &entry.pointee.d_name) { bytes -> String? in
                    guard let name = bytes.baseAddress?.assumingMemoryBound(to: CChar.self) else { return nil }
                    return String(validatingUTF8: name)
                }
                guard let name = entryName, validComponent(name) else { continue }
                var info = stat()
                guard fstatat(descriptor, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { continue }
                let fileType = info.st_mode & S_IFMT
                if fileType == S_IFDIR {
                    entries.append(name + "/")
                } else if fileType == S_IFREG && info.st_nlink == 1 {
                    entries.append(name)
                }
            }

            if entries.isEmpty && reachedEnd { return "No visible files or folders." }
            let listing = entries.sorted().joined(separator: "\n")
            return reachedEnd ? listing : listing + "\n[Listing limit reached.]"
        }
    }

    static func read(root: FileRoot, path: String) throws -> String {
        let components = try parse(path, allowRoot: false)
        return try withDirectory(root: root, components: Array(components.dropLast())) { descriptor, _ in
            guard let file = try snapshot(in: descriptor, named: components[components.count - 1]) else {
                throw FileError(message: "The file doesn’t exist.")
            }
            return try decode(file.data)
        }
    }

    static func prepareWrite(root: FileRoot, path: String, content: String) throws -> PendingFileEdit {
        let components = try parse(path, allowRoot: false)
        _ = try decode(Data(content.utf8))
        return try withDirectory(root: root, components: Array(components.dropLast())) { descriptor, identity in
            let original = try snapshot(in: descriptor, named: components[components.count - 1], writable: true)
            let previousContent = try original.map { try decode($0.data) }
            return PendingFileEdit(root: root, relativePath: components.joined(separator: "/"),
                                   previousContent: previousContent, newContent: content,
                                   original: original, parent: identity)
        }
    }

    static func commit(_ edit: PendingFileEdit) throws {
        let components = try parse(edit.relativePath, allowRoot: false)
        let fileName = components[components.count - 1]
        try withDirectory(root: edit.root, components: Array(components.dropLast())) { descriptor, identity in
            guard identity == edit.parent else {
                throw FileError(message: "The folder changed after this edit was prepared. Request a new preview.")
            }
            let temporaryName = ".desktop-companion-\(UUID().uuidString).tmp"
            let temporaryDescriptor = openat(descriptor, temporaryName,
                                             O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
            guard temporaryDescriptor >= 0 else { throw systemError("Couldn’t stage the edit") }
            defer {
                close(temporaryDescriptor)
                unlinkat(descriptor, temporaryName, 0)
            }
            let handle = FileHandle(fileDescriptor: temporaryDescriptor, closeOnDealloc: false)
            try handle.write(contentsOf: Data(edit.newContent.utf8))

            if let original = edit.original {
                guard fchmod(temporaryDescriptor, original.info.st_mode & 0o777) == 0 else {
                    throw systemError("Couldn’t preserve the file permissions")
                }
                var destination = stat()
                guard let current = try snapshot(in: descriptor, named: fileName, writable: true), original.matches(current),
                      fstatat(descriptor, fileName, &destination, AT_SYMLINK_NOFOLLOW) == 0,
                      FileSnapshot.sameVersion(destination, current.info) else {
                    throw FileError(message: "The file changed after this edit was prepared. Request a new preview.")
                }
                guard renameat(descriptor, temporaryName, descriptor, fileName) == 0 else {
                    throw systemError("Couldn’t save the edit")
                }
            } else {
                guard renameatx_np(descriptor, temporaryName, descriptor, fileName, UInt32(RENAME_EXCL)) == 0 else {
                    if errno == EEXIST {
                        throw FileError(message: "A file appeared at that path. Request a new preview.")
                    }
                    throw systemError("Couldn’t create the file")
                }
            }
        }
    }

    private static func parse(_ path: String, allowRoot: Bool) throws -> [String] {
        if allowRoot && (path.isEmpty || path == ".") { return [] }
        let relativePath = allowRoot && path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
        let components = relativePath.components(separatedBy: "/")
        guard path.utf8.count < Int(PATH_MAX), components.allSatisfy(validComponent) else {
            throw FileError(message: "Use a relative path with visible file and folder names inside the selected folder.")
        }
        return components
    }

    private static func validComponent(_ component: String) -> Bool {
        !component.isEmpty && !component.hasPrefix(".") && component.utf8.count <= NAME_MAX
            && !component.unicodeScalars.contains { CharacterSet.controlCharacters.contains($0) }
    }

    private static func withDirectory<T>(root: FileRoot, components: [String],
                                         _ action: (Int32, FileIdentity) throws -> T) throws -> T {
        guard root.url.isFileURL, root.url.pathComponents.first == "/" else {
            throw FileError(message: "Choose a folder on this laptop first.")
        }
        var descriptor = open("/", directoryFlags)
        guard descriptor >= 0 else { throw systemError("Couldn’t access the selected folder") }
        defer { close(descriptor) }

        // The picker stores the real path. Walk every component without following links.
        let directoryPath = Array(root.url.pathComponents.dropFirst()) + components
        for component in directoryPath {
            guard component != ".", component != ".." else {
                throw FileError(message: "Choose the folder again in Settings.")
            }
            let next = openat(descriptor, component, directoryFlags)
            guard next >= 0 else { throw systemError("Couldn’t open folder \(component)") }
            close(descriptor)
            descriptor = next
        }

        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw systemError("Couldn’t inspect the folder") }
        return try action(descriptor, FileIdentity(info))
    }

    private static func snapshot(in directory: Int32, named name: String, writable: Bool = false) throws -> FileSnapshot? {
        var listed = stat()
        if fstatat(directory, name, &listed, AT_SYMLINK_NOFOLLOW) != 0 {
            if errno == ENOENT { return nil }
            throw systemError("Couldn’t inspect the file")
        }
        guard listed.st_mode & S_IFMT == S_IFREG, listed.st_nlink == 1 else {
            throw FileError(message: "Choose a regular text file inside the selected folder.")
        }

        let access = writable ? O_RDWR : O_RDONLY
        let descriptor = openat(directory, name, access | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw systemError("Couldn’t open the file") }
        defer { close(descriptor) }
        var beforeRead = stat()
        guard fstat(descriptor, &beforeRead) == 0 else { throw systemError("Couldn’t inspect the open file") }
        guard beforeRead.st_mode & S_IFMT == S_IFREG, beforeRead.st_nlink == 1,
              FileIdentity(beforeRead) == FileIdentity(listed) else {
            throw FileError(message: "The file moved while it was being opened. Try again.")
        }
        guard beforeRead.st_size <= maxFileBytes else { throw sizeError() }

        let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: false)
        let data = try handle.read(upToCount: maxFileBytes + 1) ?? Data()
        guard data.count <= maxFileBytes else { throw sizeError() }
        var afterRead = stat()
        guard fstat(descriptor, &afterRead) == 0 else { throw systemError("Couldn’t inspect the open file") }
        guard FileSnapshot.sameVersion(beforeRead, afterRead), data.count == afterRead.st_size else {
            throw FileError(message: "The file changed while it was being read. Try again.")
        }
        return FileSnapshot(data: data, info: afterRead)
    }

    private static func decode(_ data: Data) throws -> String {
        guard data.count <= maxFileBytes else { throw sizeError() }
        guard let content = String(data: data, encoding: .utf8),
              !data.contains(where: { $0 < 32 && $0 != 9 && $0 != 10 && $0 != 13 }) else {
            throw FileError(message: "Choose a UTF-8 text file.")
        }
        return content
    }

    private static func sizeError() -> FileError {
        FileError(message: "The file limit is \(maxFileBytes / 1024) KB per text file.")
    }

    private static func systemError(_ message: String) -> FileError {
        let code = errno
        return FileError(message: "\(message). \(String(cString: strerror(code))).")
    }
}
