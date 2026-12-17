// This Source Code Form is subject to the terms of the Mozilla Public
// License, v. 2.0. If a copy of the MPL was not distributed with this
// file, You can obtain one at https://mozilla.org/MPL/2.0/.

import Foundation

/// Keep the Files permission separate from the VM inventory. A damaged or
/// revoked bookmark must never prevent MachineStore from decoding the VM.
struct SharedFolder: Codable {
    let name: String
    private let bookmark: Data

    static func key(for id: UUID) -> String { "files-folder.\(id.uuidString)" }

    static func saved(for id: UUID) throws -> SharedFolder? {
        guard let data = UserDefaults.standard.data(forKey: key(for: id)) else { return nil }
        return try PropertyListDecoder().decode(Self.self, from: data)
    }

    static func select(_ url: URL, for id: UUID) throws {
        guard url.startAccessingSecurityScopedResource() else { throw CocoaError(.fileReadNoPermission) }
        defer { url.stopAccessingSecurityScopedResource() }
        let values = try url.resourceValues(forKeys: [.isDirectoryKey, .nameKey])
        guard values.isDirectory == true else { throw CocoaError(.fileReadUnsupportedScheme) }
        try save(url, name: values.name ?? url.lastPathComponent, for: id)
    }

    static func remove(for id: UUID) {
        UserDefaults.standard.removeObject(forKey: key(for: id))
    }

    private static func save(_ url: URL, name: String, for id: UUID) throws {
        let data = try url.bookmarkData(options: .minimalBookmark, includingResourceValuesForKeys: nil, relativeTo: nil)
        let selection = Self(name: name, bookmark: data)
        UserDefaults.standard.set(try PropertyListEncoder().encode(selection), forKey: key(for: id))
    }

    func open(for id: UUID) throws -> FolderShareSession {
        var stale = false
        let url = try URL(resolvingBookmarkData: bookmark, options: [.withoutUI],
                          relativeTo: nil, bookmarkDataIsStale: &stale)
        guard url.startAccessingSecurityScopedResource() else { throw CocoaError(.fileReadNoPermission) }
        do {
            if stale { try Self.save(url, name: url.lastPathComponent, for: id) }
            return try FolderShareSession(directory: url)
        } catch {
            url.stopAccessingSecurityScopedResource()
            throw error
        }
    }
}

/// Owns one listener and the Files permission for the lifetime of one boot.
final class FolderShareSession {
    let kernelArgument: String
    private let handle: Int32
    private let directory: URL

    fileprivate init(directory: URL) throws {
        var endpoint = [CChar](repeating: 0, count: 160)
        let capacity = endpoint.count
        let handle = directory.withUnsafeFileSystemRepresentation { path in
            crate_share_start(path, &endpoint, capacity)
        }
        guard handle > 0 else { throw CocoaError(.fileReadUnknown) }
        guard let url = URL(string: String(cString: endpoint)),
              let argument = GuestFolderMount.kernelArgument(endpoint: url) else {
            crate_share_stop(handle)
            throw CocoaError(.fileReadCorruptFile)
        }
        self.handle = handle
        self.directory = directory
        self.kernelArgument = argument
    }

    /// Publish iPad clipboard text for this boot's guest clipboard helper.
    @discardableResult
    func setClipboard(_ text: String) -> Bool {
        guard text.utf8.count <= 4 << 20 else { return false }
        return text.withCString { crate_share_set_clipboard(handle, $0, text.utf8.count) != 0 }
    }

    deinit {
        let handle = handle, directory = directory
        DispatchQueue.global(qos: .utility).async {
            crate_share_stop(handle)
            directory.stopAccessingSecurityScopedResource()
        }
    }
}
