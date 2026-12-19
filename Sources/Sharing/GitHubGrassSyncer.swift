import Foundation

enum GitHubGrassError: LocalizedError {
    case missingTool(String)
    case commandFailed(String)

    var errorDescription: String? {
        switch self {
        case .missingTool(let msg), .commandFailed(let msg):
            return msg
        }
    }
}

enum GitHubGrassProcess {
    struct Output {
        let status: Int32
        let stdout: String
        let stderr: String
    }

    static func findBinary(_ command: String) -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let candidates = [
            "/opt/homebrew/bin/\(command)",
            "/usr/local/bin/\(command)",
            "/usr/bin/\(command)",
            "\(home)/.local/bin/\(command)"
        ] + (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map { "\($0)/\(command)" }
        return candidates.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    static func run(
        executable: String,
        arguments: [String],
        cwd: URL? = nil,
        extraEnv: [String: String] = [:],
        timeout: TimeInterval = 30
    ) throws -> Output {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.currentDirectoryURL = cwd ?? FileManager.default.temporaryDirectory

        var env = ProcessInfo.processInfo.environment
        let basePath = env["PATH"] ?? "/usr/bin:/bin"
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:\(basePath)"
        env["GIT_TERMINAL_PROMPT"] = "0"
        for (k, v) in extraEnv { env[k] = v }
        process.environment = env

        let stdoutPipe = Pipe()
        let stderrPipe = Pipe()
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = stdoutPipe
        process.standardError = stderrPipe

        try process.run()
        let timeoutWork = DispatchWorkItem {
            if process.isRunning { process.terminate() }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: timeoutWork)
        let outData = stdoutPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        timeoutWork.cancel()

        return Output(
            status: process.terminationStatus,
            stdout: String(data: outData, encoding: .utf8) ?? "",
            stderr: String(data: errData, encoding: .utf8) ?? ""
        )
    }
}

enum GitHubGrassSyncer {
    static func sync(
        repository: String,
        mirrorURL: URL,
        records: [GitHubGrassDailyRecord],
        mode: GitHubGrassCommitMode,
        includeCost: Bool,
        backfill: Bool,
        now: Date = Date(),
        timeZone: TimeZone = .current,
        remoteURLOverride: String? = nil
    ) throws -> String {
        guard let git = GitHubGrassProcess.findBinary("git") else {
            throw GitHubGrassError.missingTool("git is not available.")
        }
        let gh = remoteURLOverride == nil ? GitHubGrassProcess.findBinary("gh") : nil
        let remoteURL = remoteURLOverride ?? "https://github.com/\(repository).git"

        func gitAuthArgs(_ args: [String]) -> [String] {
            if let gh {
                let escaped = gh.replacingOccurrences(of: "'", with: "'\\''")
                return ["-c", "credential.helper=", "-c", "credential.helper=!\'\(escaped)\' auth git-credential"] + args
            }
            return args
        }

        func runGit(_ args: [String], cwd: URL = mirrorURL, extraEnv: [String: String] = [:], allowFailure: Bool = false) throws -> GitHubGrassProcess.Output {
            let res = try GitHubGrassProcess.run(executable: git, arguments: gitAuthArgs(args), cwd: cwd, extraEnv: extraEnv, timeout: 40)
            if !allowFailure && res.status != 0 {
                let err = res.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                throw GitHubGrassError.commandFailed(err.isEmpty ? "git \(args.first ?? "") failed (exit \(res.status))." : err)
            }
            return res
        }

        let fm = FileManager.default
        let gitDir = mirrorURL.appendingPathComponent(".git", isDirectory: true)
        var needsClone = !fm.fileExists(atPath: gitDir.path)
        if !needsClone {
            let existingRemote = (try? runGit(["remote", "get-url", "origin"], allowFailure: true).stdout.trimmingCharacters(in: .whitespacesAndNewlines)) ?? ""
            if existingRemote != remoteURL {
                try? fm.removeItem(at: mirrorURL)
                needsClone = true
            }
        }

        if needsClone {
            try? fm.removeItem(at: mirrorURL)
            try fm.createDirectory(at: mirrorURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let cloneRes = try runGit(["clone", remoteURL, mirrorURL.path], cwd: mirrorURL.deletingLastPathComponent(), allowFailure: true)
            if cloneRes.status != 0 {
                let err = cloneRes.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                throw GitHubGrassError.commandFailed(
                    err.isEmpty ? "Could not clone \(repository). Check that it exists and gh is signed in." : err
                )
            }
        } else {
            _ = try runGit(["fetch", "origin"], allowFailure: true)
            let hasOriginMain = (try? runGit(["rev-parse", "--verify", "origin/main"], allowFailure: true).status) == 0
            if hasOriginMain {
                _ = try runGit(["checkout", "-B", "main", "origin/main"], allowFailure: true)
            }
        }

        let hasHead = (try? runGit(["rev-parse", "--verify", "HEAD"], allowFailure: true).status) == 0
        if !hasHead {
            _ = try runGit(["checkout", "-B", "main"], allowFailure: true)
        }

        let userEmail = (try? runGit(["config", "user.email"], allowFailure: true).stdout.trimmingCharacters(in: .whitespacesAndNewlines)) ?? ""
        if userEmail.isEmpty {
            let owner = String(repository.split(separator: "/").first ?? "codexisland")
            _ = try runGit(["config", "user.name", owner], allowFailure: true)
            _ = try runGit(["config", "user.email", "\(owner)@users.noreply.github.com"], allowFailure: true)
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let decoder = JSONDecoder()

        let year = Calendar(identifier: .gregorian).component(.year, from: now)
        let nonZeroTotals = records.filter { $0.totalTokens > 0 }.map(\.totalTokens)
        var commitsMade = 0

        func fileURL(for dateKey: String) -> URL {
            let y = String(dateKey.prefix(4))
            return mirrorURL
                .appendingPathComponent("data/daily/\(y)", isDirectory: true)
                .appendingPathComponent("\(dateKey).json")
        }

        func readExisting(_ dateKey: String) -> GitHubGrassDailyRecord? {
            guard let data = try? Data(contentsOf: fileURL(for: dateKey)) else { return nil }
            return try? decoder.decode(GitHubGrassDailyRecord.self, from: data)
        }

        func writeRecord(_ record: GitHubGrassDailyRecord) throws {
            let target = fileURL(for: record.date)
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            let data = try encoder.encode(record)
            try data.write(to: target, options: .atomic)
        }

        func commitDateEnv(for dateKey: String, offsetMinutes: Int = 0) -> [String: String] {
            let tzSeconds = timeZone.secondsFromGMT(for: now)
            let sign = tzSeconds >= 0 ? "+" : "-"
            let absSec = abs(tzSeconds)
            let tzStr = String(format: "%@%02d%02d", sign, absSec / 3600, (absSec % 3600) / 60)
            let hour = 12 + (offsetMinutes / 60)
            let minute = offsetMinutes % 60
            let stamp = String(format: "%@T%02d:%02d:00%@", dateKey, hour, minute, tzStr)
            return ["GIT_AUTHOR_DATE": stamp, "GIT_COMMITTER_DATE": stamp]
        }

        if backfill {
            for record in records {
                let existing = readExisting(record.date)
                let targetCommits = mode == .volumeShaded
                    ? GitHubGrassExporter.intensityLevel(tokens: record.totalTokens, allNonZeroTotals: nonZeroTotals)
                    : 1
                let already = existing?.commitsRecorded ?? 0
                let changed = existing == nil
                    || existing?.totalTokens != record.totalTokens
                    || existing?.providers != record.providers
                    || existing?.estimatedUSD != record.estimatedUSD

                if !changed && already >= targetCommits { continue }

                let startStep = max(1, already + (changed ? 0 : 1))
                let endStep = max(targetCommits, changed ? max(already, 1) : targetCommits)
                if startStep <= endStep {
                    for step in startStep...endStep {
                        var toWrite = record
                        toWrite.commitsRecorded = step
                        try writeRecord(toWrite)
                        _ = try runGit(["add", "data/daily"])
                        let status = try runGit(["status", "--porcelain"]).stdout.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !status.isEmpty {
                            let msg = "ai-usage: \(record.date) (\(GitHubGrassExporter.formatCompactTokens(record.totalTokens)) tokens)"
                            _ = try runGit(["commit", "-m", msg], extraEnv: commitDateEnv(for: record.date, offsetMinutes: step * 15))
                            commitsMade += 1
                        }
                    }
                }
            }
        } else {
            let todayKey = GitHubGrassExporter.dateKey(for: now, timeZone: timeZone)
            for record in records where record.date != todayKey {
                let existing = readExisting(record.date)
                if existing?.totalTokens != record.totalTokens || existing?.providers != record.providers || existing?.estimatedUSD != record.estimatedUSD {
                    var toWrite = record
                    toWrite.commitsRecorded = existing?.commitsRecorded ?? 1
                    try writeRecord(toWrite)
                }
            }
            if let todayRecord = records.first(where: { $0.date == todayKey }) {
                let existing = readExisting(todayKey)
                let targetCommits = mode == .volumeShaded
                    ? GitHubGrassExporter.intensityLevel(tokens: todayRecord.totalTokens, allNonZeroTotals: nonZeroTotals)
                    : 1
                let already = existing?.commitsRecorded ?? 0
                let extraSteps = max(0, targetCommits - max(already, 1))
                var baseRecord = todayRecord
                baseRecord.commitsRecorded = max(already, 1)
                try writeRecord(baseRecord)

                if extraSteps > 0 {
                    for step in 1...extraSteps {
                        var stepped = todayRecord
                        stepped.commitsRecorded = max(already, 1) + step
                        try writeRecord(stepped)
                        _ = try runGit(["add", "data/daily"])
                        let status = try runGit(["status", "--porcelain"]).stdout.trimmingCharacters(in: .whitespacesAndNewlines)
                        if !status.isEmpty {
                            let msg = "ai-usage: \(todayKey) milestone \(stepped.commitsRecorded)/\(targetCommits) (\(GitHubGrassExporter.formatCompactTokens(todayRecord.totalTokens)) tokens)"
                            _ = try runGit(["commit", "-m", msg])
                            commitsMade += 1
                        }
                    }
                }
            }
        }

        let summaryObj = GitHubGrassExporter.summary(records: records, year: year, includeCost: includeCost, now: now, timeZone: timeZone)
        let dataDir = mirrorURL.appendingPathComponent("data", isDirectory: true)
        try fm.createDirectory(at: dataDir, withIntermediateDirectories: true)
        try encoder.encode(summaryObj).write(to: dataDir.appendingPathComponent("summary.json"), options: .atomic)

        let svg = GitHubGrassExporter.renderSVG(records: records, year: year, now: now, timeZone: timeZone)
        try Data(svg.utf8).write(to: mirrorURL.appendingPathComponent("ai-usage-grass.svg"), options: .atomic)

        let readme = GitHubGrassExporter.renderREADME(records: records, year: year, includeCost: includeCost, now: now, timeZone: timeZone)
        try Data(readme.utf8).write(to: mirrorURL.appendingPathComponent("README.md"), options: .atomic)

        _ = try runGit(["add", "data", "ai-usage-grass.svg", "README.md"])
        let finalStatus = try runGit(["status", "--porcelain"]).stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        if !finalStatus.isEmpty {
            let todayKey = GitHubGrassExporter.dateKey(for: now, timeZone: timeZone)
            let msg = backfill
                ? "ai-usage: update \(year) grass summary (\(GitHubGrassExporter.formatCompactTokens(summaryObj.totalTokens)) tokens)"
                : "ai-usage: sync \(todayKey) (\(GitHubGrassExporter.formatCompactTokens(summaryObj.totalTokens)) tokens YTD)"
            _ = try runGit(["commit", "-m", msg])
            commitsMade += 1
        }

        if commitsMade == 0 {
            return "Up to date"
        }

        _ = try runGit(["push", "-u", "origin", "main"])
        return backfill
            ? "Backfilled \(commitsMade) commits to \(repository)"
            : "Synced \(commitsMade) commit\(commitsMade == 1 ? "" : "s") to \(repository)"
    }
}
