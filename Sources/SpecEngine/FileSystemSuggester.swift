import Darwin
import Foundation

public struct FileSystemQueryOptions: Sendable, Equatable {
    public let includeFiles: Bool
    public let includeFolders: Bool
    public let showHiddenByDefault: Bool
    public let extensions: Set<String>?

    public init(
        includeFiles: Bool = true,
        includeFolders: Bool = true,
        showHiddenByDefault: Bool = false,
        extensions: Set<String>? = nil
    ) {
        self.includeFiles = includeFiles
        self.includeFolders = includeFolders
        self.showHiddenByDefault = showHiddenByDefault
        self.extensions = extensions
    }

    public static let foldersOnly = FileSystemQueryOptions(includeFiles: false, includeFolders: true)
    public static let filesAndFolders = FileSystemQueryOptions(includeFiles: true, includeFolders: true)
}

/// Native macOS filesystem suggester backed by `FileManager` and Finder tag metadata.
public enum FileSystemSuggester {
    public static func suggest(
        prefix: String,
        cwd: String,
        options: FileSystemQueryOptions = .filesAndFolders,
        maxEntries: Int = 200
    ) -> [Suggestion] {
        let fm = FileManager.default
        let homeDir = NSHomeDirectory()

        // Split typed prefix into (directoryPart, nameFilterPart) while preserving user prefix style.
        let preserveLeadingTilde = prefix.hasPrefix("~/")
        let dirPrefixDisplay: String
        let namePrefix: String

        if let lastSlash = prefix.lastIndex(of: "/") {
            let afterSlash = prefix.index(after: lastSlash)
            dirPrefixDisplay = String(prefix[..<afterSlash])
            namePrefix = String(prefix[afterSlash...])
        } else {
            dirPrefixDisplay = ""
            namePrefix = prefix
        }

        let searchDirPath: String
        if dirPrefixDisplay.isEmpty {
            searchDirPath = cwd
        } else if dirPrefixDisplay.hasPrefix("~/") {
            let rel = String(dirPrefixDisplay.dropFirst(2))
            searchDirPath = (homeDir as NSString).appendingPathComponent(rel)
        } else if dirPrefixDisplay.hasPrefix("/") {
            searchDirPath = dirPrefixDisplay
        } else {
            searchDirPath = (cwd as NSString).appendingPathComponent(dirPrefixDisplay)
        }

        let searchURL = URL(fileURLWithPath: searchDirPath, isDirectory: true)
        let resourceKeys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey, .isHiddenKey]

        guard let contents = try? fm.contentsOfDirectory(
            at: searchURL,
            includingPropertiesForKeys: resourceKeys,
            options: []
        ) else {
            return []
        }

        let showHidden = options.showHiddenByDefault || namePrefix.hasPrefix(".")
        // Sort entries alphabetically before applying maxEntries so large directories never drop
        // early-alphabet folders due to APFS enumeration order.
        let sortedContents = contents.sorted {
            $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
        }

        var folders: [Suggestion] = []
        var files: [Suggestion] = []
        folders.reserveCapacity(min(sortedContents.count, maxEntries))
        files.reserveCapacity(min(sortedContents.count, maxEntries))

        for entryURL in sortedContents {
            let name = entryURL.lastPathComponent
            if !showHidden && name.hasPrefix(".") {
                continue
            }

            let values = try? entryURL.resourceValues(forKeys: Set(resourceKeys))
            var isDir = values?.isDirectory ?? false
            // Follow symlinks to determine whether target is a directory.
            if values?.isSymbolicLink == true {
                var targetIsDir: ObjCBool = false
                if fm.fileExists(atPath: entryURL.path, isDirectory: &targetIsDir) {
                    isDir = targetIsDir.boolValue
                }
            }

            if isDir && !options.includeFolders { continue }
            if !isDir && !options.includeFiles { continue }

            if !isDir, let allowedExts = options.extensions, !allowedExts.isEmpty {
                let ext = entryURL.pathExtension.lowercased()
                if !allowedExts.contains(ext) { continue }
            }

            let displayName = isDir ? "\(name)/" : name
            let insertValue = dirPrefixDisplay + displayName
            let tags = readFinderTags(at: entryURL)

            let suggestion = Suggestion(
                displayName: displayName,
                insertValue: insertValue,
                expectedArgs: nil,
                description: isDir ? "Folder" : fileDescription(for: entryURL),
                kind: isDir ? .folder : .file,
                fileURL: entryURL,
                finderTags: tags,
                basePriority: isDir ? 58 : 52,
                appendSpace: !isDir,
                keepMenuOpenAfterInsert: isDir,
                isHidden: false,
                preserveLeadingTilde: preserveLeadingTilde
            )

            if isDir {
                folders.append(suggestion)
            } else {
                files.append(suggestion)
            }
        }

        // Folders always come first in alphabetical order, followed by files in alphabetical order.
        var combined = folders
        combined.append(contentsOf: files)
        if combined.count > maxEntries {
            return Array(combined.prefix(maxEntries))
        }
        return combined
    }

    /// Top-level TCC-protected folders in `$HOME` where calling `getxattr` directly from a
    /// background utility can trigger modal macOS permission prompts simply from listing `~/`.
    private static let tccProtectedHomeFolders: Set<String> = [
        "Desktop", "Documents", "Downloads", "Library", "Movies", "Music", "Pictures", ".Trash",
    ]

    /// Reads macOS Finder color tags from the `_kMDItemUserTags` extended attribute.
    public static func readFinderTags(at url: URL) -> [FinderTag] {
        let standardized = url.standardizedFileURL
        let homeURL = URL(fileURLWithPath: NSHomeDirectory()).standardizedFileURL
        if standardized.deletingLastPathComponent().path == homeURL.path,
           tccProtectedHomeFolders.contains(standardized.lastPathComponent)
        {
            return []
        }

        let attrName = "com.apple.metadata:_kMDItemUserTags"
        return url.withUnsafeFileSystemRepresentation { pathPtr -> [FinderTag] in
            guard let pathPtr else { return [] }
            let length = getxattr(pathPtr, attrName, nil, 0, 0, XATTR_NOFOLLOW)
            guard length > 0 && length < 16_384 else { return [] }

            var buffer = [UInt8](repeating: 0, count: length)
            let readLen = getxattr(pathPtr, attrName, &buffer, length, 0, XATTR_NOFOLLOW)
            guard readLen > 0 else { return [] }

            let data = Data(buffer[0..<readLen])
            guard let rawTags = try? PropertyListSerialization.propertyList(
                from: data,
                options: [],
                format: nil
            ) as? [String] else {
                return []
            }

            return rawTags.compactMap { entry in
                let parts = entry.split(separator: "\n", maxSplits: 1)
                guard let first = parts.first else { return nil }
                let colorIdx = parts.count > 1 ? (Int(parts[1]) ?? 0) : 0
                return FinderTag(name: String(first), colorIndex: colorIdx)
            }
        }
    }

    private static func fileDescription(for url: URL) -> String {
        let ext = url.pathExtension
        if ext.isEmpty {
            return "File"
        }
        return "\(ext.uppercased()) file"
    }
}
