import Foundation
import Parser
import Testing

@Suite("Parser & ZshEscaper Tests")
struct ParserAndEscaperTests {

    @Test("Empty and whitespace-only buffers never trigger completion")
    func emptyBuffer() {
        let p1 = CommandParser.parse(buffer: "", cursor: 0)
        #expect(p1.isBufferEmpty)
        #expect(p1.isActiveSegmentEmpty)
        #expect(p1.command == nil)

        let p2 = CommandParser.parse(buffer: "   \t  ", cursor: 3)
        #expect(p2.isBufferEmpty)
        #expect(p2.isActiveSegmentEmpty)
    }

    @Test("Parses git push origin trailing space correctly")
    func gitPushOriginTrailingSpace() {
        let buf = "git push origin "
        let parsed = CommandParser.parse(buffer: buf, cursor: buf.unicodeScalars.count)
        #expect(!parsed.isBufferEmpty)
        #expect(!parsed.isCompletingCommandName)
        #expect(parsed.command == "git")
        #expect(parsed.tokensBeforeCursor == ["git", "push", "origin"])
        #expect(parsed.currentWord == "")
        #expect(parsed.replacementRange == 16..<16)
    }

    @Test("Parses pipeline and chained commands using active segment at cursor")
    func pipelineAndChains() {
        let buf = "ls -la | grep foo && git check"
        let parsed = CommandParser.parse(buffer: buf, cursor: buf.unicodeScalars.count)
        #expect(parsed.command == "git")
        #expect(parsed.tokensBeforeCursor == ["git"])
        #expect(parsed.currentWord == "check")
        #expect(parsed.replacementRange == 25..<30)

        // Cursor in the first pipeline segment
        let firstSeg = CommandParser.parse(buffer: buf, cursor: 6)
        #expect(firstSeg.command == "ls")
        #expect(firstSeg.tokensBeforeCursor == ["ls"])
        #expect(firstSeg.currentWord == "-la")
    }

    @Test("Parses subshell command substitution $(...)")
    func commandSubstitution() {
        let buf = "echo $(git br)"
        let parsed = CommandParser.parse(buffer: buf, cursor: 13)
        #expect(parsed.command == "git")
        #expect(parsed.tokensBeforeCursor == ["git"])
        #expect(parsed.currentWord == "br")
    }

    @Test("Handles single and double quotes including unclosed quotes")
    func quotesHandling() {
        let buf = "cd \"My Folder/Sub"
        let parsed = CommandParser.parse(buffer: buf, cursor: buf.unicodeScalars.count)
        #expect(parsed.command == "cd")
        #expect(parsed.currentWord == "My Folder/Sub")
        #expect(parsed.currentQuoteStyle == .double)
        #expect(!parsed.isCurrentQuoteClosed)
        #expect(parsed.replacementRange == 3..<17)

        let singleBuf = "ls 'dir with spaces"
        let singleParsed = CommandParser.parse(buffer: singleBuf, cursor: singleBuf.unicodeScalars.count)
        #expect(singleParsed.currentWord == "dir with spaces")
        #expect(singleParsed.currentQuoteStyle == .single)
    }

    @Test("Skips leading env assignments and command wrappers")
    func envAndWrappers() {
        let buf = "GIT_TRACE=1 sudo git stat"
        let parsed = CommandParser.parse(buffer: buf, cursor: buf.unicodeScalars.count)
        #expect(parsed.command == "git")
        #expect(parsed.tokensBeforeCursor == ["git"])
        #expect(parsed.currentWord == "stat")
    }

    @Test("Detects --option=value inline values and -- separator")
    func optionEqualsAndDoubleDash() {
        let eqBuf = "git push --recurse-submodules=on"
        let eqParsed = CommandParser.parse(buffer: eqBuf, cursor: eqBuf.unicodeScalars.count)
        #expect(eqParsed.activeOptionValue?.option == "--recurse-submodules")
        #expect(eqParsed.activeOptionValue?.valuePrefix == "on")
        #expect(eqParsed.activeOptionValue?.valueStart == 30)

        let ddBuf = "git checkout -- -weird"
        let ddParsed = CommandParser.parse(buffer: ddBuf, cursor: ddBuf.unicodeScalars.count)
        #expect(ddParsed.hasDoubleDashSeparator)
        #expect(ddParsed.currentWord == "-weird")
    }

    @Test("Handles Unicode and emoji scalar indices accurately")
    func unicodeParsing() {
        let buf = "cd café/🚀"
        let parsed = CommandParser.parse(buffer: buf, cursor: buf.unicodeScalars.count)
        #expect(parsed.command == "cd")
        #expect(parsed.currentWord == "café/🚀")
        #expect(parsed.replacementRange == 3..<buf.unicodeScalars.count)
    }

    // MARK: - ZshEscaper Tests (Adjustment #2)

    @Test("Escapes spaces, quotes, $, backticks, parens, &, ;, *, ?, mid-tilde, and preserves Unicode")
    func zshEscaperUnquotedSpecialCharacters() {
        #expect(ZshEscaper.escape("my file.txt") == #"my\ file.txt"#)
        #expect(ZshEscaper.escape("it's \"quoted\"") == #"it\'s\ \"quoted\""#)
        #expect(ZshEscaper.escape("$HOME/`whoami`") == #"\$HOME/\`whoami\`"#)
        #expect(ZshEscaper.escape("a(b)&c;d*e?f") == #"a\(b\)\&c\;d\*e\?f"#)
        #expect(ZshEscaper.escape("backup~1.txt") == #"backup\~1.txt"#)
        #expect(ZshEscaper.escape("HEAD~2") == #"HEAD\~2"#)
        #expect(ZshEscaper.escape("~literal") == #"\~literal"#)
        #expect(ZshEscaper.escape("~/My Docs/draft~2.md", preserveLeadingTilde: true) == #"~/My\ Docs/draft\~2.md"#)
        #expect(ZshEscaper.escape("relatório final (çãõ).pdf") == #"relatório\ final\ \(çãõ\).pdf"#)
        #expect(ZshEscaper.escape("日本語 ファイル~1.txt") == #"日本語\ ファイル\~1.txt"#)
        #expect(ZshEscaper.escape("🚀 launch & go?.sh") == #"🚀\ launch\ \&\ go\?.sh"#)
    }

    @Test("Escapes appropriately inside double and single quote contexts")
    func zshEscaperQuotedContexts() {
        let dbl = ZshEscaper.formatInsertion(
            value: "my $file \"name\" `1`",
            quoteStyle: .double,
            appendSpace: true
        )
        #expect(dbl == #""my \$file \"name\" \`1\`" "#)

        let sgl = ZshEscaper.formatInsertion(
            value: "it's $HOME (ok)",
            quoteStyle: .single,
            appendSpace: true
        )
        #expect(sgl == #"'it'\''s $HOME (ok)' "#)

        // Open directory inside double quotes keeps quote open for further path completion
        let openDir = ZshEscaper.formatInsertion(
            value: "My Folder/",
            quoteStyle: .double,
            appendSpace: false
        )
        #expect(openDir == #""My Folder/"#)
    }

    @Test("Escaped strings round-trip identically through real /bin/zsh")
    func zshEscaperRealShellRoundTrip() throws {
        let trickyInputs = [
            "simple.txt",
            "folder with spaces/sub file.txt",
            "it's \"both\" quotes",
            "price$100`id`(sub)&bg;cmd*glob?one",
            "backup~1~file.txt",
            "feat/fix~2#issue[0]",
            "relatório café çãõ.md",
            "日本語_🚀_(v1).txt",
        ]

        for original in trickyInputs {
            let escaped = ZshEscaper.escape(original, quoteStyle: .none)
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: "/bin/zsh")
            proc.arguments = ["-f", "-c", "print -rn -- \(escaped)"]
            let pipe = Pipe()
            proc.standardOutput = pipe
            proc.standardError = FileHandle.nullDevice
            try proc.run()
            proc.waitUntilExit()

            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            let evaluated = String(data: data, encoding: .utf8)
            #expect(proc.terminationStatus == 0, "zsh failed for input: \(original)")
            #expect(evaluated == original, "Round-trip mismatch for '\(original)' -> '\(escaped)' -> '\(evaluated ?? "nil")'")
        }
    }

    @Test("Fish escaping follows Fish single-quote, double-quote, and unquoted rules")
    func fishEscaperRules() {
        // Unquoted: Fish metacharacters (including %, ,, ^) and native \n / \t
        #expect(ShellEscaper.escape("my file.txt", shell: .fish) == #"my\ file.txt"#)
        #expect(ShellEscaper.escape("a%1,b^2~3", shell: .fish) == #"a\%1\,b\^2\~3"#)
        #expect(ShellEscaper.escape("~/My Docs/a~1", shell: .fish, preserveLeadingTilde: true) == #"~/My\ Docs/a\~1"#)
        #expect(ShellEscaper.escape("line1\nline2\tend", shell: .fish) == #"line1\nline2\tend"#)

        // Single quotes: Fish uses \' and \\ inside single quotes (NOT POSIX '\''!)
        let sgl = ShellEscaper.formatInsertion(
            value: #"it's a \path $HOME"#,
            shell: .fish,
            quoteStyle: .single,
            appendSpace: true
        )
        #expect(sgl == #"'it\'s a \\path $HOME' "#)

        // Double quotes: Fish only escapes ", \, $ (backticks and ! stay literal)
        let dbl = ShellEscaper.formatInsertion(
            value: #"say "hi" $USER \ `cmd` !"#,
            shell: .fish,
            quoteStyle: .double,
            appendSpace: true
        )
        #expect(dbl == #""say \"hi\" \$USER \\ `cmd` !" "#)
    }

    @Test("Escaped strings round-trip identically through real Bash 5 and Fish shells")
    func bashAndFishRealShellRoundTrip() throws {
        let trickyInputs = [
            "simple.txt",
            "folder with spaces/sub file.txt",
            "it's \"both\" quotes",
            "price$100`id`(sub)&bg;cmd*glob?one",
            "backup~1~file.txt",
            "feat/fix~2#issue[0]%job,brace{a,b}^caret",
            "relatório café çãõ.md",
            "日本語_🚀_(v1).txt",
            "back\\slash\\path",
        ]

        // Real Bash 5 round-trip (unquoted, double-quoted, single-quoted)
        let bashPath = FileManager.default.fileExists(atPath: "/opt/homebrew/bin/bash")
            ? "/opt/homebrew/bin/bash"
            : "/bin/bash"
        for original in trickyInputs {
            for style in [QuoteStyle.none, .double, .single] {
                let inserted = ShellEscaper.formatInsertion(
                    value: original,
                    shell: .bash,
                    quoteStyle: style,
                    appendSpace: true
                ).trimmingCharacters(in: .whitespaces)
                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: bashPath)
                proc.arguments = ["--noprofile", "--norc", "-c", "printf '%s' \(inserted)"]
                let pipe = Pipe()
                proc.standardOutput = pipe
                proc.standardError = FileHandle.nullDevice
                try proc.run()
                proc.waitUntilExit()
                let evaluated = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)
                #expect(proc.terminationStatus == 0, "bash failed for '\(original)' style=\(style)")
                #expect(evaluated == original, "bash mismatch (\(style)): '\(original)' -> '\(inserted)' -> '\(evaluated ?? "nil")'")
            }
        }

        // Real Fish round-trip (unquoted, double-quoted, single-quoted)
        let fishPath = "/opt/homebrew/bin/fish"
        if FileManager.default.fileExists(atPath: fishPath) {
            let fakeHome = FileManager.default.temporaryDirectory
                .appendingPathComponent("caron-fish-esc-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: fakeHome, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: fakeHome) }

            for original in trickyInputs {
                for style in [QuoteStyle.none, .double, .single] {
                    let inserted = ShellEscaper.formatInsertion(
                        value: original,
                        shell: .fish,
                        quoteStyle: style,
                        appendSpace: true
                    ).trimmingCharacters(in: .whitespaces)
                    let proc = Process()
                    proc.executableURL = URL(fileURLWithPath: fishPath)
                    proc.arguments = ["--no-config", "-c", "printf '%s' \(inserted)"]
                    proc.environment = ["HOME": fakeHome.path, "PATH": "/usr/bin:/bin"]
                    let pipe = Pipe()
                    proc.standardOutput = pipe
                    proc.standardError = FileHandle.nullDevice
                    try proc.run()
                    proc.waitUntilExit()
                    let evaluated = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)
                    #expect(proc.terminationStatus == 0, "fish failed for '\(original)' style=\(style)")
                    #expect(evaluated == original, "fish mismatch (\(style)): '\(original)' -> '\(inserted)' -> '\(evaluated ?? "nil")'")
                }
            }
        }
    }
}
