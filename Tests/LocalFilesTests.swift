import Foundation

@main
struct LocalFilesTests {
    struct TestFailure: Error, CustomStringConvertible {
        let description: String
    }

    static func main() throws {
        let manager = FileManager.default
        let temporary = manager.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("companion-files-test-" + UUID().uuidString, isDirectory: true)
        try manager.createDirectory(at: temporary, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: temporary) }

        let folderURL = temporary.appendingPathComponent("Vault", isDirectory: true)
        let outsideURL = temporary.appendingPathComponent("Outside", isDirectory: true)
        let projectsURL = folderURL.appendingPathComponent("Projects", isDirectory: true)
        let hiddenURL = folderURL.appendingPathComponent(".obsidian", isDirectory: true)
        for directory in [folderURL, outsideURL, projectsURL, hiddenURL] {
            try manager.createDirectory(at: directory, withIntermediateDirectories: false)
        }
        let root = try LocalFiles.approveRoot(id: "vault", url: folderURL)
        let note = projectsURL.appendingPathComponent("Today.md")
        let privateFile = outsideURL.appendingPathComponent("Private.md")
        let original = "# Today\n\n- [ ] Pick up the post  \n"
        try write(original, to: note)
        try write("Private data", to: privateFile)
        try write("{\"setting\": true}", to: hiddenURL.appendingPathComponent("app.json"))

        try expect(try LocalFiles.list(root: root, path: ".") == "Projects/", "List visible folders inside the approved root")
        try expect(try LocalFiles.list(root: root, path: "Projects/") == "Today.md", "Accept directory paths printed by listings")
        try expect(try LocalFiles.read(root: root, path: "Projects/Today.md") == original, "Read an Obsidian note exactly")

        try manager.setAttributes([.posixPermissions: 0o640], ofItemAtPath: note.path)
        let edited = "# Today\n\n- [x] Pick up the post  \n\nLine with an emoji 🐈\n"
        let pending = try LocalFiles.prepareWrite(root: root, path: "Projects/Today.md", content: edited)
        try expect(pending.previousContent == original && pending.newContent == edited && pending.relativePath == "Projects/Today.md",
                   "Return the original and replacement to preview")
        try expect(try LocalFiles.read(root: root, path: pending.relativePath) == original, "Preparing a preview leaves the file unchanged")
        try LocalFiles.commit(pending)
        try expect(try LocalFiles.read(root: root, path: pending.relativePath) == edited, "Commit exactly what the preview showed")
        let mode = try manager.attributesOfItem(atPath: note.path)[.posixPermissions] as? NSNumber
        try expect(mode?.intValue == 0o640, "Preserve the file’s POSIX permissions")
        try expectFailure("A preview cannot be committed twice") { try LocalFiles.commit(pending) }

        let stale = try LocalFiles.prepareWrite(root: root, path: "Projects/Today.md", content: "Stale draft")
        try write("Concurrent edit", to: note)
        try expectFailure("Decline an edit prepared before an external change") { try LocalFiles.commit(stale) }
        try expect(try LocalFiles.read(root: root, path: stale.relativePath) == "Concurrent edit", "Keep the external change")

        let newNote = try LocalFiles.prepareWrite(root: root, path: "Projects/New.md", content: "# New\n")
        try expect(newNote.previousContent == nil, "Show that a new file will be created")
        try expect(!manager.fileExists(atPath: projectsURL.appendingPathComponent("New.md").path), "Wait for approval before creating the new note")
        try LocalFiles.commit(newNote)
        try expect(try LocalFiles.read(root: root, path: newNote.relativePath) == "# New\n", "Create a new Obsidian note")

        let colliding = try LocalFiles.prepareWrite(root: root, path: "Projects/Collision.md", content: "Replacement")
        try write("New from outside", to: projectsURL.appendingPathComponent("Collision.md"))
        try expectFailure("A newly created file must never overwrite a file that appeared during preview") { try LocalFiles.commit(colliding) }
        try expect(try LocalFiles.read(root: root, path: colliding.relativePath) == "New from outside", "Keep the colliding file")

        let parentChanged = try LocalFiles.prepareWrite(root: root, path: "Projects/After Move.md", content: "Draft")
        try manager.moveItem(at: projectsURL, to: folderURL.appendingPathComponent("Moved Projects"))
        try manager.createDirectory(at: projectsURL, withIntermediateDirectories: false)
        try expectFailure("Decline an edit prepared before the containing folder changed") { try LocalFiles.commit(parentChanged) }
        try expect(!manager.fileExists(atPath: projectsURL.appendingPathComponent("After Move.md").path), "Keep the substituted directory unchanged")

        let directoryLink = folderURL.appendingPathComponent("Shortcut")
        let fileLink = folderURL.appendingPathComponent("Shortcut.md")
        let hardLink = folderURL.appendingPathComponent("Hard Link.md")
        try manager.createSymbolicLink(at: directoryLink, withDestinationURL: outsideURL)
        try manager.createSymbolicLink(at: fileLink, withDestinationURL: privateFile)
        try manager.linkItem(at: privateFile, to: hardLink)
        for path in ["../Outside/Private.md", privateFile.path, ".obsidian/app.json", "Shortcut/Private.md", "Shortcut.md", "Hard Link.md"] {
            try expectFailure("Refuse to read \(path)") { _ = try LocalFiles.read(root: root, path: path) }
            try expectFailure("Refuse to edit \(path)") { _ = try LocalFiles.prepareWrite(root: root, path: path, content: "New") }
        }
        try expectFailure("Refuse a substituted root that resolves outside the original folder") {
            let canonicalLinkLocation = root.url.appendingPathComponent("Shortcut", isDirectory: true)
            _ = try LocalFiles.list(root: FileRoot(id: "substituted", url: canonicalLinkLocation), path: ".")
        }
        try expect(try String(contentsOf: privateFile, encoding: .utf8) == "Private data", "Keep files outside the approved folder unchanged")
        let listing = try LocalFiles.list(root: root, path: "")
        try expect(!listing.contains("Shortcut") && !listing.contains("Hard Link"), "Hide links in listings")

        try Data([0, 12, 45, 255]).write(to: folderURL.appendingPathComponent("Binary"))
        try expectFailure("Refuse to read a binary file") { _ = try LocalFiles.read(root: root, path: "Binary") }
        try expectFailure("Refuse to replace a binary file") { _ = try LocalFiles.prepareWrite(root: root, path: "Binary", content: "Plain text") }
        let oversized = String(repeating: "x", count: LocalFiles.maxFileBytes + 1)
        try write(oversized, to: folderURL.appendingPathComponent("Long.txt"))
        try expectFailure("Enforce the read size limit") { _ = try LocalFiles.read(root: root, path: "Long.txt") }
        try expectFailure("Enforce the edit size limit") { _ = try LocalFiles.prepareWrite(root: root, path: "Too Long.txt", content: oversized) }
        try expectFailure("Require a preexisting parent folder") { _ = try LocalFiles.prepareWrite(root: root, path: "Missing/Note.md", content: "Text") }

        print("Local file tests passed")
    }

    static func write(_ text: String, to url: URL) throws {
        try Data(text.utf8).write(to: url)
    }

    static func expect(_ condition: @autoclosure () throws -> Bool, _ description: String) throws {
        guard try condition() else { throw TestFailure(description: description) }
    }

    static func expectFailure(_ description: String, _ action: () throws -> Void) throws {
        do {
            try action()
        } catch is LocalFiles.FileError {
            return
        }
        throw TestFailure(description: description)
    }
}
