import Darwin
import Foundation
import Parser
import SpecEngine

@main
struct CaronBench {
    struct BenchStats {
        let name: String
        let iterations: Int
        let minMs: Double
        let p50Ms: Double
        let p95Ms: Double
        let p99Ms: Double
        let maxMs: Double
        let targetP95Ms: Double
        let resultCount: Int

        var passed: Bool { p95Ms < targetP95Ms }
    }

    static func main() throws {
        let args = Set(CommandLine.arguments.dropFirst())
        let checkTargets = args.contains("--check")
        let staticIterations = args.contains("--quick") ? 50 : 200
        let genWarmIterations = args.contains("--quick") ? 20 : 50
        let genColdIterations = args.contains("--quick") ? 5 : 15

        print("Caron Performance Benchmark (Phase 3)")
        print("=====================================")
        print("Static target: p95 < 50.0 ms | Generator target: p95 < 100.0 ms\n")

        // 1. Startup & Memory Footprint with 8.2 MB caron-specs.pack
        let rssBefore = currentRSSMB()

        let packStart = CFAbsoluteTimeGetCurrent()
        let packReader = SpecPackReader()
        let packMs = (CFAbsoluteTimeGetCurrent() - packStart) * 1000.0
        let rssAfterPack = currentRSSMB()

        let sharedRunner = GeneratorRunner()
        let runtime = JSSpecRuntime(generatorRunner: sharedRunner, packReader: packReader)
        let engine = CompletionEngine(
            generatorRunner: sharedRunner,
            specRuntime: runtime,
            frecency: FrecencyStore(fileURL: nil)
        )

        let warmStart = CFAbsoluteTimeGetCurrent()
        engine.warmUp(specs: ["git", "npm", "cd", "ls"])
        let warmMs = (CFAbsoluteTimeGetCurrent() - warmStart) * 1000.0
        let rssAfterWarmUp = currentRSSMB()

        let specCount = packReader.manifest?.specCount ?? 0
        let cmdCount = packReader.manifest?.commandCount ?? 0

        print("## 1. Startup & Spec Pack Footprint (\(specCount) specs / \(cmdCount) commands)")
        print(String(format: "  Baseline RSS                  : %6.2f MB", rssBefore))
        print(String(format: "  SpecPackReader init (mmap)    : %6.2f ms (RSS: %.2f MB, +%.2f MB)", packMs, rssAfterPack, max(0, rssAfterPack - rssBefore)))
        print(String(format: "  Core warmUp (git/npm/cd/ls)   : %6.2f ms (RSS: %.2f MB, +%.2f MB)", warmMs, rssAfterWarmUp, max(0, rssAfterWarmUp - rssAfterPack)))

        // Prepare temporary fixture directory with real Git repo, package.json, Makefile, and sample files.
        let fixtureDir = try prepareFixtures()
        defer { try? FileManager.default.removeItem(at: fixtureDir) }

        // 2. Static Suggestions Benchmark (target p95 < 50 ms)
        let staticCases: [(label: String, buffer: String)] = [
            ("git <space>", "git "),
            ("git pu", "git pu"),
            ("git commit -", "git commit -"),
            ("docker <space>", "docker "),
            ("kubectl <space>", "kubectl "),
            ("aws <space>", "aws "),
            ("aws s3 <space>", "aws s3 "),
            ("ls -", "ls -"),
            ("cd (command catalog)", "cd"),
            ("cd <space> (filesystem)", "cd "),
        ]

        // Pre-warm each static case once (steady-state interactive typing).
        for c in staticCases {
            _ = engine.complete(buffer: c.buffer, cursor: c.buffer.unicodeScalars.count, cwd: fixtureDir.path)
        }

        print("\n## 2. Static Suggestions (\(staticIterations) iterations each, target p95 < 50 ms)")
        printTableHeader()
        var allStats: [BenchStats] = []
        for c in staticCases {
            let stats = measure(
                name: c.label,
                iterations: staticIterations,
                targetP95Ms: 50.0
            ) {
                engine.complete(buffer: c.buffer, cursor: c.buffer.unicodeScalars.count, cwd: fixtureDir.path).suggestions.count
            }
            allStats.append(stats)
            printRow(stats)
        }

        // 3. Generator Suggestions Benchmark (target p95 < 100 ms)
        let generatorCases: [(label: String, buffer: String)] = [
            ("git push origin <space>", "git push origin "),
            ("npm run <space>", "npm run "),
            ("make <space>", "make "),
        ]

        print("\n## 3. Generator Suggestions — Cold (cache cleared, \(genColdIterations) runs, target p95 < 100 ms)")
        printTableHeader()
        for c in generatorCases {
            let stats = measure(
                name: "\(c.label) [cold]",
                iterations: genColdIterations,
                targetP95Ms: 100.0
            ) {
                engine.generatorRunner.clearCache()
                return engine.complete(buffer: c.buffer, cursor: c.buffer.unicodeScalars.count, cwd: fixtureDir.path).suggestions.count
            }
            allStats.append(stats)
            printRow(stats)
        }

        print("\n## 4. Generator Suggestions — Warm (cached, \(genWarmIterations) runs, target p95 < 100 ms)")
        printTableHeader()
        for c in generatorCases {
            // Prime cache once.
            _ = engine.complete(buffer: c.buffer, cursor: c.buffer.unicodeScalars.count, cwd: fixtureDir.path)
            let stats = measure(
                name: "\(c.label) [warm]",
                iterations: genWarmIterations,
                targetP95Ms: 100.0
            ) {
                engine.complete(buffer: c.buffer, cursor: c.buffer.unicodeScalars.count, cwd: fixtureDir.path).suggestions.count
            }
            allStats.append(stats)
            printRow(stats)
        }

        // 5. Heavy multi-spec memory test (50 diverse real specs)
        let diverseSpecs = [
            "git", "npm", "cd", "ls", "docker", "kubectl", "aws", "gh", "brew", "cargo",
            "curl", "ssh", "tar", "find", "grep", "make", "yarn", "pnpm", "go", "rustup",
            "python", "python3", "pip", "node", "npx", "bun", "deno", "terraform", "helm", "jq",
            "sed", "awk", "rsync", "scp", "chmod", "chown", "cp", "mv", "rm", "mkdir",
            "cat", "head", "tail", "ps", "kill", "lsof", "open", "xcodebuild", "swift", "sqlite3",
        ]
        let load50Start = CFAbsoluteTimeGetCurrent()
        var loadedCount = 0
        for name in diverseSpecs {
            let res = engine.complete(buffer: "\(name) ", cursor: name.count + 1, cwd: fixtureDir.path)
            if !res.suggestions.isEmpty { loadedCount += 1 }
        }
        let load50Ms = (CFAbsoluteTimeGetCurrent() - load50Start) * 1000.0
        let rssAfter50 = currentRSSMB()

        print("\n## 5. Multi-Spec Scale & Memory (50 diverse commands)")
        print(String(format: "  Evaluate 50 diverse specs     : %6.2f ms total (%.2f ms/spec avg, %d returned items)", load50Ms, load50Ms / Double(diverseSpecs.count), loadedCount))
        print(String(format: "  RSS after 50 loaded specs     : %6.2f MB", rssAfter50))

        let failed = allStats.filter { !$0.passed }
        print("\nSummary: \(allStats.count - failed.count)/\(allStats.count) benchmarks within target.")
        if checkTargets && !failed.isEmpty {
            for f in failed {
                fputs("FAIL: \(f.name) p95=\(String(format: "%.2f", f.p95Ms))ms >= \(f.targetP95Ms)ms\n", stderr)
            }
            exit(1)
        }
    }

    private static func measure(
        name: String,
        iterations: Int,
        targetP95Ms: Double,
        block: () -> Int
    ) -> BenchStats {
        var samples: [Double] = []
        samples.reserveCapacity(iterations)
        var lastCount = 0
        for _ in 0..<iterations {
            let t0 = CFAbsoluteTimeGetCurrent()
            lastCount = block()
            let ms = (CFAbsoluteTimeGetCurrent() - t0) * 1000.0
            samples.append(ms)
        }
        samples.sort()
        func pct(_ p: Double) -> Double {
            guard !samples.isEmpty else { return 0 }
            let idx = min(samples.count - 1, max(0, Int(ceil(p * Double(samples.count))) - 1))
            return samples[idx]
        }
        return BenchStats(
            name: name,
            iterations: iterations,
            minMs: samples.first ?? 0,
            p50Ms: pct(0.50),
            p95Ms: pct(0.95),
            p99Ms: pct(0.99),
            maxMs: samples.last ?? 0,
            targetP95Ms: targetP95Ms,
            resultCount: lastCount
        )
    }

    private static func printTableHeader() {
        print("  Scenario                          | Items |    min |    p50 |    p95 |    p99 |    max | Status")
        print("  ----------------------------------+-------+--------+--------+--------+--------+--------+-------")
    }

    private static func printRow(_ s: BenchStats) {
        let label = s.name.padding(toLength: 33, withPad: " ", startingAt: 0)
        let status = s.passed ? "PASS" : "FAIL"
        print(String(
            format: "  %@ | %5d | %6.2f | %6.2f | %6.2f | %6.2f | %6.2f | %@",
            label, s.resultCount, s.minMs, s.p50Ms, s.p95Ms, s.p99Ms, s.maxMs, status
        ))
    }

    private static func currentRSSMB() -> Double {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), intPtr, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return 0 }
        return Double(info.resident_size) / (1024.0 * 1024.0)
    }

    private static func prepareFixtures() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("caron-bench-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        for folder in ["Alpha", "Beta", "Docs", "Scripts", "Sources", "Tests"] {
            try FileManager.default.createDirectory(
                at: dir.appendingPathComponent(folder, isDirectory: true),
                withIntermediateDirectories: true
            )
        }

        let packageJSON = """
        {
          "name": "caron-bench-fixture",
          "scripts": {
            "dev": "vite",
            "build": "tsc && vite build",
            "test": "vitest run",
            "lint": "eslint .",
            "format": "prettier --write .",
            "typecheck": "tsc --noEmit",
            "preview": "vite preview",
            "clean": "rm -rf dist"
          }
        }
        """
        try packageJSON.write(to: dir.appendingPathComponent("package.json"), atomically: true, encoding: .utf8)

        let makefile = """
        .PHONY: build test clean lint format bench install release
        build:
        \techo build
        test:
        \techo test
        clean:
        \techo clean
        lint:
        \techo lint
        format:
        \techo format
        bench:
        \techo bench
        install:
        \techo install
        release:
        \techo release
        """
        try makefile.write(to: dir.appendingPathComponent("Makefile"), atomically: true, encoding: .utf8)

        // Initialize a real local Git repository with branches + origin remote.
        func runGit(_ args: [String]) {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            p.arguments = args
            p.currentDirectoryURL = dir
            p.environment = [
                "GIT_AUTHOR_NAME": "Bench",
                "GIT_AUTHOR_EMAIL": "bench@example.com",
                "GIT_COMMITTER_NAME": "Bench",
                "GIT_COMMITTER_EMAIL": "bench@example.com",
                "HOME": dir.path,
            ]
            p.standardOutput = FileHandle.nullDevice
            p.standardError = FileHandle.nullDevice
            try? p.run()
            p.waitUntilExit()
        }

        runGit(["init", "-b", "main"])
        runGit(["add", "package.json", "Makefile"])
        runGit(["commit", "-m", "initial commit"])
        runGit(["remote", "add", "origin", "https://example.com/bench.git"])
        for branch in ["develop", "feat/bash-support", "feat/fish-support", "fix/dsr-typeahead", "release/0.3.0"] {
            runGit(["branch", branch])
        }

        return dir
    }
}
