import Foundation

public struct SpecCommandEntry: Codable, Sendable, Equatable, Identifiable {
    public var id: String { name }
    public let name: String
    public let description: String
    public let aliases: [String]

    public init(name: String, description: String, aliases: [String] = []) {
        self.name = name
        self.description = description
        self.aliases = aliases
    }
}

public struct SpecManifest: Codable, Sendable {
    public let version: Int
    public let source: String
    public let license: String
    public let specCount: Int
    public let commandCount: Int
    public let commands: [SpecCommandEntry]
    public let aliases: [String: String]
    /// Maps normalized spec id (e.g. `"git"`, `"aws/s3"`, `"dotnet/dotnet-new"`) -> `[offset, compressedLength, rawLength]`.
    public let entries: [String: [Int]]
}

/// Memory-mapped, O(1) reader for Caron's compressed `caron-specs.pack` archive + user loose `.js` overrides.
public final class SpecPackReader: @unchecked Sendable {
    private let looseDirectories: [URL]
    private let packData: Data?
    public let manifest: SpecManifest?

    public init(
        extraSpecDirectories: [URL] = [],
        bundleSpecsDirectory: URL? = nil,
        userSpecsDirectory: URL? = SpecPackReader.defaultUserSpecsDirectory()
    ) {
        let resolvedBundleDir = bundleSpecsDirectory ?? Bundle.module.url(forResource: "Specs", withExtension: nil)
        var dirs: [URL] = []
        if let userSpecsDirectory {
            dirs.append(userSpecsDirectory)
        }
        dirs.append(contentsOf: extraSpecDirectories)
        if let resolvedBundleDir {
            dirs.append(resolvedBundleDir)
        }
        self.looseDirectories = dirs

        // Locate manifest.json + caron-specs.pack from extra dirs first, then bundled Specs directory.
        let searchDirs = extraSpecDirectories + (resolvedBundleDir.map { [$0] } ?? [])
        var loadedManifest: SpecManifest?
        var loadedPack: Data?

        for dir in searchDirs {
            let manifestURL = dir.appendingPathComponent("manifest.json")
            let packURL = dir.appendingPathComponent("caron-specs.pack")
            if let mData = try? Data(contentsOf: manifestURL),
               let decoded = Self.decodeManifestFast(from: mData)
            {
                loadedManifest = decoded
                if FileManager.default.fileExists(atPath: packURL.path) {
                    loadedPack = try? Data(contentsOf: packURL, options: .mappedIfSafe)
                }
                break
            }
        }

        self.manifest = loadedManifest
        self.packData = loadedPack
    }

    public static func defaultUserSpecsDirectory() -> URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Caron/Specs", isDirectory: true)
    }

    /// All known top-level commands (combining manifest + any user/extra loose `.js` specs).
    public func allCommandEntries() -> [SpecCommandEntry] {
        var byName: [String: SpecCommandEntry] = [:]
        if let manifest {
            for cmd in manifest.commands {
                byName[cmd.name] = cmd
            }
        }

        let fm = FileManager.default
        for dir in looseDirectories {
            guard let urls = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else {
                continue
            }
            for url in urls where url.pathExtension == "js" {
                let name = url.deletingPathExtension().lastPathComponent
                if byName[name] == nil {
                    byName[name] = SpecCommandEntry(name: name, description: "Custom spec", aliases: [])
                }
            }
        }

        return byName.values.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    public func availableSpecNames() -> Set<String> {
        var names = Set(allCommandEntries().map(\.name))
        if let aliases = manifest?.aliases.keys {
            names.formUnion(aliases)
        }
        return names
    }

    /// Resolves a spec identifier (command name, alias, or relative sub-spec path like `"aws/s3"`)
    /// to its JavaScript source text and logical file name.
    public func loadSource(for rawSpecID: String) -> (source: String, filename: String)? {
        let normalized = normalizeSpecID(rawSpecID)
        guard !normalized.isEmpty else { return nil }

        let resolvedID = manifest?.aliases[normalized] ?? normalized
        let candidates = resolvedID == normalized ? [normalized] : [normalized, resolvedID]

        // 1. Check loose `.js` files first (user overrides & test fixtures).
        for candidate in candidates {
            for dir in looseDirectories {
                let fileURL = dir.appendingPathComponent("\(candidate).js")
                if FileManager.default.fileExists(atPath: fileURL.path),
                   let source = try? String(contentsOf: fileURL, encoding: .utf8)
                {
                    return (source, "\(candidate).js")
                }
            }
        }

        // 2. O(1) slice & raw-deflate decompression from memory-mapped caron-specs.pack.
        guard let manifest, let packData else { return nil }
        for candidate in candidates {
            guard let tuple = manifest.entries[candidate], tuple.count >= 2 else { continue }
            let offset = tuple[0]
            let compLen = tuple[1]
            guard offset >= 0, compLen > 0, offset + compLen <= packData.count else { continue }

            let source: String? = autoreleasepool {
                let slice = packData.subdata(in: offset..<(offset + compLen))
                guard let decompressed = try? (slice as NSData).decompressed(using: .zlib) as Data else {
                    return nil
                }
                return String(data: decompressed, encoding: .utf8)
            }
            if let source {
                return (source, "\(candidate).js")
            }
        }

        return nil
    }

    private static func decodeManifestFast(from data: Data) -> SpecManifest? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        let version = (root["version"] as? NSNumber)?.intValue ?? 1
        let source = (root["source"] as? String) ?? ""
        let license = (root["license"] as? String) ?? ""
        let specCount = (root["specCount"] as? NSNumber)?.intValue ?? 0
        let commandCount = (root["commandCount"] as? NSNumber)?.intValue ?? 0
        let aliases = (root["aliases"] as? [String: String]) ?? [:]

        var commands: [SpecCommandEntry] = []
        if let rawCommands = root["commands"] as? [[String: Any]] {
            commands.reserveCapacity(rawCommands.count)
            for item in rawCommands {
                guard let name = item["name"] as? String else { continue }
                let desc = (item["description"] as? String) ?? ""
                let al = (item["aliases"] as? [String]) ?? []
                commands.append(SpecCommandEntry(name: name, description: desc, aliases: al))
            }
        }

        var entries: [String: [Int]] = [:]
        if let rawEntries = root["entries"] as? [String: [NSNumber]] {
            entries.reserveCapacity(rawEntries.count)
            for (k, nums) in rawEntries {
                entries[k] = nums.map(\.intValue)
            }
        }

        return SpecManifest(
            version: version,
            source: source,
            license: license,
            specCount: specCount,
            commandCount: commandCount,
            commands: commands,
            aliases: aliases,
            entries: entries
        )
    }

    private func normalizeSpecID(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasPrefix("./") { s.removeFirst(2) }
        while s.hasPrefix("/") { s.removeFirst() }
        if s.hasSuffix(".js") { s.removeLast(3) }
        if s.hasSuffix(".ts") { s.removeLast(3) }
        if s.hasSuffix("/index") { s.removeLast(6) }
        // Prevent path traversal outside Specs.
        if s.contains("..") { return "" }
        return s
    }
}
