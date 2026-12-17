import Foundation
import Parser
import SpecEngine
import Testing

@Suite("SpecEngine & JavaScriptCore Tests")
struct SpecEngineTests {

    private func makeTempDir(prefix: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("\(prefix)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func runShell(_ executable: String, _ args: [String], cwd: URL) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: executable)
        p.arguments = args
        p.currentDirectoryURL = cwd
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else {
            throw NSError(domain: "TestShell", code: Int(p.terminationStatus))
        }
    }

    @Test("Bundles and loads real withfig/autocomplete JS specs for git, npm, cd, and ls")
    func specsAvailableInJSC() {
        let runtime = JSSpecRuntime()
        let names = runtime.availableSpecNames()
        #expect(names.contains("git"))
        #expect(names.contains("npm"))
        #expect(names.contains("cd"))
        #expect(names.contains("ls"))
    }

    @Test("Phase 1 acceptance: `git push origin ` lists local branches with branch icon in under 100ms")
    func gitPushOriginLocalBranchesUnder100ms() throws {
        let repo = try makeTempDir(prefix: "caron-git-repo")
        defer { try? FileManager.default.removeItem(at: repo) }

        try runShell("/usr/bin/git", ["init", "-b", "main"], cwd: repo)
        try runShell("/usr/bin/git", ["config", "user.email", "test@caron.local"], cwd: repo)
        try runShell("/usr/bin/git", ["config", "user.name", "Caron Test"], cwd: repo)
        try "hello\n".write(to: repo.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        try runShell("/usr/bin/git", ["add", "."], cwd: repo)
        try runShell("/usr/bin/git", ["commit", "-m", "initial"], cwd: repo)
        try runShell("/usr/bin/git", ["branch", "feature/visual-popup"], cwd: repo)
        try runShell("/usr/bin/git", ["branch", "fix/issue#42(wip)"], cwd: repo)
        try runShell("/usr/bin/git", ["branch", "feat/café-v1"], cwd: repo)
        try runShell("/usr/bin/git", ["remote", "add", "origin", "https://example.local/repo.git"], cwd: repo)

        let engine = CompletionEngine(frecency: FrecencyStore(fileURL: nil))
        engine.warmUp(specs: ["git"])

        // Cold generator hit (first git branch execution)
        let buffer = "git push origin "
        let first = engine.complete(buffer: buffer, cursor: buffer.unicodeScalars.count, cwd: repo.path)
        let names = first.suggestions.map(\.displayName)
        #expect(names.contains("main"))
        #expect(names.contains("feature/visual-popup"))
        #expect(names.contains("fix/issue#42(wip)"))
        #expect(names.contains("feat/café-v1"))
        #expect(first.suggestions.first?.displayName == "main")
        #expect(first.suggestions.first?.kind == .branch)
        #expect(first.elapsedMs < 100.0, "Expected < 100ms, got \(first.elapsedMs)ms")

        // Cached hit should be well under 20ms
        let cached = engine.complete(buffer: buffer, cursor: buffer.unicodeScalars.count, cwd: repo.path)
        #expect(cached.elapsedMs < 50.0, "Expected cached < 50ms, got \(cached.elapsedMs)ms")

        // Verify special Zsh metacharacters (#, (, )) in branch name get safely escaped on insertion
        let specialBranch = try #require(first.suggestions.first(where: { $0.displayName == "fix/issue#42(wip)" }))
        let patch = engine.makeInsertionPatch(for: specialBranch, parsed: first.parsed)
        #expect(patch.insertText == ##"fix/issue\#42\(wip\) "##)

        // Verify Unicode branch is preserved intact
        let unicodeBranch = try #require(first.suggestions.first(where: { $0.displayName == "feat/café-v1" }))
        let unicodePatch = engine.makeInsertionPatch(for: unicodeBranch, parsed: first.parsed)
        #expect(unicodePatch.insertText == "feat/café-v1 ")

        // Verify `git push ` suggests configured remote `origin`
        let remoteBuf = "git push "
        let remoteRes = engine.complete(buffer: remoteBuf, cursor: remoteBuf.unicodeScalars.count, cwd: repo.path)
        #expect(remoteRes.suggestions.contains(where: { $0.displayName == "origin" }))

        // Verify async custom generator in git.ts (`git branch -d ` uses `localOrRemoteBranches.custom`)
        let delBuf = "git branch -d "
        let delRes = engine.complete(buffer: delBuf, cursor: delBuf.unicodeScalars.count, cwd: repo.path)
        #expect(delRes.suggestions.contains(where: { $0.displayName == "feature/visual-popup" }))
    }

    @Test("git subcommands show expected arguments in secondary column")
    func gitSubcommandsExpectedArgs() {
        let engine = CompletionEngine(frecency: FrecencyStore(fileURL: nil))
        let res = engine.complete(buffer: "git pu", cursor: 6, cwd: "/tmp")
        let push = res.suggestions.first(where: { $0.displayName == "push" })
        #expect(push != nil)
        #expect(push?.kind == .subcommand)
        #expect(push?.expectedArgs == "[remote] [branch]")
        #expect(push?.description?.isEmpty == false)
    }

    @Test("npm run lists local package.json scripts using real npm.js spec")
    func npmRunScripts() throws {
        let dir = try makeTempDir(prefix: "caron-npm-proj")
        defer { try? FileManager.default.removeItem(at: dir) }

        let pkg = """
        {
          "name": "demo-app",
          "scripts": {
            "dev": "vite",
            "build": "tsc && vite build",
            "test": "vitest run"
          }
        }
        """
        try pkg.write(to: dir.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)

        let engine = CompletionEngine(frecency: FrecencyStore(fileURL: nil))
        let buf = "npm run "
        let res = engine.complete(buffer: buf, cursor: buf.unicodeScalars.count, cwd: dir.path)
        let names = res.suggestions.map(\.displayName)
        #expect(names.contains("dev"))
        #expect(names.contains("build"))
        #expect(names.contains("test"))
        let buildScript = res.suggestions.first(where: { $0.displayName == "build" })
        #expect(buildScript?.kind == .script)
        #expect(buildScript?.description == "tsc && vite build")
    }

    @Test("cd suggests folders only and keeps menu open; ls suggests files, folders, and flags")
    func cdAndLsSpecs() throws {
        let dir = try makeTempDir(prefix: "caron-fs-test")
        defer { try? FileManager.default.removeItem(at: dir) }

        try FileManager.default.createDirectory(at: dir.appendingPathComponent("My Folder"), withIntermediateDirectories: true)
        try "abc".write(to: dir.appendingPathComponent("notes~1.txt"), atomically: true, encoding: .utf8)

        let engine = CompletionEngine(frecency: FrecencyStore(fileURL: nil))

        let cdRes = engine.complete(buffer: "cd ", cursor: 3, cwd: dir.path)
        #expect(cdRes.suggestions.contains(where: { $0.displayName == "My Folder/" && $0.kind == .folder }))
        #expect(!cdRes.suggestions.contains(where: { $0.displayName == "notes~1.txt" }))
        let folder = try #require(cdRes.suggestions.first(where: { $0.displayName == "My Folder/" }))
        #expect(folder.keepMenuOpenAfterInsert)
        #expect(!folder.appendSpace)
        let folderPatch = engine.makeInsertionPatch(for: folder, parsed: cdRes.parsed)
        #expect(folderPatch.insertText == #"My\ Folder/"#)

        let lsRes = engine.complete(buffer: "ls ", cursor: 3, cwd: dir.path)
        #expect(lsRes.suggestions.contains(where: { $0.displayName == "My Folder/" }))
        #expect(lsRes.suggestions.contains(where: { $0.displayName == "notes~1.txt" }))
        let tildeFile = try #require(lsRes.suggestions.first(where: { $0.displayName == "notes~1.txt" }))
        let tildePatch = engine.makeInsertionPatch(for: tildeFile, parsed: lsRes.parsed)
        #expect(tildePatch.insertText == #"notes\~1.txt "#)

        let lsFlags = engine.complete(buffer: "ls -", cursor: 4, cwd: dir.path)
        #expect(lsFlags.suggestions.contains(where: { $0.displayName == "-a" && $0.kind == .option }))
        #expect(lsFlags.suggestions.contains(where: { $0.displayName == "-l" && $0.kind == .option }))
    }

    @Test("Command names match by prefix only; `cd ` in home lists real folders; `git ` lists subcommands")
    func commandNamesPrefixOnlyAndRealContexts() {
        let engine = CompletionEngine(frecency: FrecencyStore(fileURL: nil))

        let cdName = engine.complete(buffer: "cd", cursor: 2, cwd: "/tmp")
        #expect(cdName.suggestions.first?.displayName == "cd")
        #expect(cdName.suggestions.allSatisfy { $0.displayName.lowercased().hasPrefix("cd") })

        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let cdHome = engine.complete(buffer: "cd ", cursor: 3, cwd: home)
        #expect(!cdHome.suggestions.isEmpty)
        #expect(cdHome.suggestions.allSatisfy { $0.kind == .folder })
        #expect(cdHome.suggestions.contains { $0.displayName.hasPrefix("Documents") })

        let git = engine.complete(buffer: "git ", cursor: 4, cwd: "/tmp")
        let names = git.suggestions.map(\.displayName)
        #expect(names.contains("commit") && names.contains("push") && names.contains("status"))
        #expect(git.suggestions.allSatisfy { $0.kind != .command })
    }

    @Test("Enter completes a partially typed word, otherwise runs the line as typed")
    func enterCompletionRule() {
        let documents = Suggestion(displayName: "Documents/", insertValue: "Documents/", kind: .folder)
        #expect(CompletionEngine.enterShouldComplete(word: "doc", with: documents))
        #expect(CompletionEngine.enterShouldComplete(word: "Docu", with: documents))
        #expect(!CompletionEngine.enterShouldComplete(word: "", with: documents))
        #expect(!CompletionEngine.enterShouldComplete(word: "Documents", with: documents))
        #expect(!CompletionEngine.enterShouldComplete(word: "Documents/", with: documents))
        #expect(!CompletionEngine.enterShouldComplete(word: "xyz", with: documents))

        // Path already ends in `/`: Enter runs `cd Documents/Projects/` instead of picking a child folder.
        let child = Suggestion(displayName: "build/", insertValue: "Documents/Projects/build/", kind: .folder)
        #expect(!CompletionEngine.enterShouldComplete(word: "Documents/Projects/", with: child))
        #expect(CompletionEngine.enterShouldComplete(word: "Documents/Projects/bu", with: child))

        let status = Suggestion(displayName: "status", insertValue: "status", kind: .subcommand)
        #expect(!CompletionEngine.enterShouldComplete(word: "status", with: status))
        #expect(CompletionEngine.enterShouldComplete(word: "sta", with: status))
    }

    @Test("Empty buffer returns no suggestions")
    func emptyBufferReturnsEmpty() {
        let engine = CompletionEngine(frecency: FrecencyStore(fileURL: nil))
        #expect(engine.complete(buffer: "", cursor: 0, cwd: "/tmp").suggestions.isEmpty)
        #expect(engine.complete(buffer: "   ", cursor: 2, cwd: "/tmp").suggestions.isEmpty)
    }

    @Test("GeneratorRunner blocks network commands to guarantee offline-only privacy")
    func generatorBlocksNetworkCommands() {
        let runner = GeneratorRunner()
        let res = runner.run(command: "curl", args: ["-s", "https://registry.npmjs.org/react"], cwd: "/tmp")
        #expect(res.status != 0)
        #expect(res.stdout.isEmpty)
        #expect(res.stderr.contains("blocked"))

        let shellRes = runner.run(command: "bash", args: ["-c", "curl https://example.com"], cwd: "/tmp")
        #expect(shellRes.status != 0)
        #expect(shellRes.stdout.isEmpty)
    }

    @Test("Ranking prefers exact > prefix > fuzzy match and respects local frecency")
    func rankingOrder() {
        let frecency = FrecencyStore(fileURL: nil)
        let items = [
            Suggestion(displayName: "checkout", kind: .subcommand),
            Suggestion(displayName: "cherry-pick", kind: .subcommand),
            Suggestion(displayName: "branch-check", kind: .subcommand),
        ]

        let ranked = SuggestionRanker.rank(suggestions: items, query: "ch", command: "git", frecency: frecency)
        #expect(ranked.count == 3)
        // Prefix matches beat substring/fuzzy match
        #expect(ranked[2].displayName == "branch-check")

        // Record frequent usage of cherry-pick -> rises to the top
        for _ in 0..<5 {
            frecency.record(command: "git", suggestion: items[1])
        }
        let boosted = SuggestionRanker.rank(suggestions: items, query: "ch", command: "git", frecency: frecency)
        #expect(boosted.first?.displayName == "cherry-pick")
    }
}
