import Foundation

@main
struct GitHubGrassTests {
    static var failures = 0

    static func expect(_ condition: Bool, _ label: String) {
        if condition {
            print("PASS \(label)")
        } else {
            failures += 1
            print("FAIL \(label)")
        }
    }

    @MainActor
    static func main() throws {
        // 1. Multi-provider ProviderVisibilityStore tests
        let suite = "CodexIsland.MultiProviderTests.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else { fatalError("Cannot create test defaults") }
        defer { defaults.removePersistentDomain(forName: suite) }

        var store = ProviderVisibilityStore(defaults: defaults, defaultExtras: [.antigravity])
        expect(store.selected == [.claude, .codex], "notch stays 2-slot by default")
        expect(store.extraPanelProviders == [.antigravity], "default extra provider attaches to expanded panel")
        expect(store.panelProviders == [.claude, .codex, .antigravity], "panelProviders exposes all 3 providers")
        store.toggleExtra(.grok)
        expect(store.panelProviders == [.claude, .codex, .antigravity, .grok], "can enable 4 providers in expanded panel")
        store.set(.antigravity, at: 1)
        expect(store.selected == [.claude, .antigravity], "moving extra into notch updates notch slot")
        expect(!store.extraPanelProviders.contains(.antigravity), "notch provider is deduplicated from extras")
        store = ProviderVisibilityStore(defaults: defaults)
        expect(store.selected == [.claude, .antigravity] && store.extraPanelProviders == [.grok],
               "multi-provider notch + extra selection survives relaunch")

        // 2. Antigravity official `agy usage --json` parser tests
        let flatCLI = Data(#"""
        {
          "plan": "Google AI Pro",
          "email": "researcher@example.test",
          "quotas": [
            {"modelGroup": "Gemini Models", "limit": "5-hour", "remainingPercent": 72, "resetAt": "2099-01-01T05:00:00Z"},
            {"modelGroup": "Gemini Models", "limit": "Weekly", "remainingPercent": 40, "resetAt": "2099-01-07T00:00:00Z"},
            {"modelGroup": "Claude and GPT models", "limit": "5-hour", "remainingFraction": 0.9, "resetTime": "2099-01-01T05:00:00Z"}
          ]
        }
        """#.utf8)
        let cliUsage = try AntigravityConnection.parseCLIUsage(flatCLI)
        expect(cliUsage.plan == "Google AI Pro" && cliUsage.account == "researcher@example.test",
               "agy usage --json parses plan and account")
        expect(cliUsage.limits.count == 3, "agy usage --json preserves all quota rows")
        expect(abs((cliUsage.limits[0].usedFraction ?? 0) - 0.28) < 0.0001 && cliUsage.limits[0].kind == .session,
               "agy usage --json converts remainingPercent to usedFraction")
        expect(abs((cliUsage.limits[1].usedFraction ?? 0) - 0.60) < 0.0001 && cliUsage.limits[1].kind == .weekly,
               "agy usage --json detects weekly limit")

        // Real agy CLI v1.6.1 `command.data.groups` schema
        let agy16Payload = Data(#"""
        {
          "conversation_id": "",
          "status": "SUCCESS",
          "command": {
            "name": "usage",
            "data": {
              "groups": [
                {
                  "name": "Gemini Models",
                  "buckets": [
                    {"id": "gemini-weekly", "name": "Weekly Limit Remaining", "window": "weekly", "remaining_fraction": 0.89, "reset_time": "2099-01-07T00:00:00Z"},
                    {"id": "gemini-5h", "name": "Five Hour Limit Remaining", "window": "5h", "remaining_fraction": 0.84, "reset_time": "2099-01-01T05:00:00Z"}
                  ]
                },
                {
                  "name": "Claude and GPT models",
                  "buckets": [
                    {"id": "3p-weekly", "name": "Weekly Limit Remaining", "window": "weekly", "remaining_fraction": 1},
                    {"id": "3p-5h", "name": "Five Hour Limit Remaining", "window": "5h", "remaining_fraction": 1}
                  ]
                }
              ]
            }
          }
        }
        """#.utf8)
        let agy16 = try AntigravityConnection.parseCLIUsage(agy16Payload)
        expect(agy16.limits.count == 4, "agy v1.6 command.data.groups parses all 4 buckets")
        expect(agy16.limits[0].id == "gemini-weekly" && agy16.limits[0].kind == .weekly && abs((agy16.limits[0].usedFraction ?? 0) - 0.11) < 0.0001,
               "agy v1.6 weekly bucket converts remaining_fraction")
        expect(agy16.limits[1].id == "gemini-5h" && agy16.limits[1].kind == .session && abs((agy16.limits[1].usedFraction ?? 0) - 0.16) < 0.0001 && agy16.limits[1].resetAt != nil,
               "agy v1.6 5h bucket maps window=5h to .session with reset_time")

        // 3. Antigravity desktop conversation root discovery
        let fakeHome = FileManager.default.temporaryDirectory.appendingPathComponent("agy-home-\(UUID().uuidString)")
        let roots = AntigravityLogReader.defaultRoots(home: fakeHome)
        expect(roots.contains { $0.path.hasSuffix("/.gemini/antigravity/conversations") },
               "AntigravityLogReader includes Desktop App conversations directory")
        expect(roots.contains { $0.path.hasSuffix("/.gemini/antigravity-cli/conversations") },
               "AntigravityLogReader includes CLI conversations directory")

        // 4. GitHubGrassExporter validation, records, streaks, SVG & README
        expect(GitHubGrassExporter.isValidRepositorySlug("frog9088/ai-usage-grass"), "valid repo slug accepted")
        expect(!GitHubGrassExporter.isValidRepositorySlug("frog9088/ai-usage-grass;rm -rf /"), "shell metacharacters rejected")
        expect(!GitHubGrassExporter.isValidRepositorySlug("-bad/repo"), "leading dash owner rejected")
        expect(GitHubGrassExporter.normalizedSlug("https://github.com/frog9088/ai-usage-grass.git") == "frog9088/ai-usage-grass",
               "GitHub URL normalized to owner/repo")

        let tz = TimeZone(secondsFromGMT: 9 * 3600) ?? .current
        let d1 = GitHubGrassExporter.date(from: "2026-12-18", timeZone: tz)!
        let d2 = GitHubGrassExporter.date(from: "2026-12-19", timeZone: tz)!
        let d3 = GitHubGrassExporter.date(from: "2026-12-20", timeZone: tz)!
        let buckets: [IslandProvider: [DailyTokenBucket]] = [
            .claude: [
                DailyTokenBucket(dayStart: d1, tokens: 12_000_000, billableTokens: 1_200_000, dollars: 8.5, unpricedTokens: 0),
                DailyTokenBucket(dayStart: d3, tokens: 40_000_000, billableTokens: 4_000_000, dollars: 28.0, unpricedTokens: 0)
            ],
            .codex: [
                DailyTokenBucket(dayStart: d2, tokens: 18_000_000, billableTokens: 3_000_000, dollars: 12.0, unpricedTokens: 0),
                DailyTokenBucket(dayStart: d3, tokens: 20_000_000, billableTokens: 3_500_000, dollars: 14.0, unpricedTokens: 0)
            ],
            .antigravity: [
                DailyTokenBucket(dayStart: d3, tokens: 15_000_000, billableTokens: 2_500_000, dollars: 4.5, unpricedTokens: 0)
            ]
        ]

        let recordsNoCost = GitHubGrassExporter.records(from: buckets, includeCost: false, timeZone: tz)
        expect(recordsNoCost.count == 3, "aggregates 3 distinct active days across 3 providers")
        expect(recordsNoCost[2].totalTokens == 75_000_000 && recordsNoCost[2].providers.count == 3,
               "joins Claude + Codex + Antigravity tokens on the same day")
        expect(recordsNoCost.allSatisfy { $0.estimatedUSD == nil }, "omits USD estimates when includeCost is false")

        let streak = GitHubGrassExporter.streaks(for: recordsNoCost, todayKey: "2026-12-20", timeZone: tz)
        expect(streak.current == 3 && streak.longest == 3, "computes 3-day active streak")

        let svg = GitHubGrassExporter.renderSVG(records: recordsNoCost, year: 2026, now: d3, timeZone: tz)
        expect(svg.contains("<svg") && svg.contains("AI Token Grass · 2026") && svg.contains("Antigravity"),
               "renders valid SVG heatmap with provider breakdown")
        expect(svg.contains("#E07A5F") && svg.contains("#10B981") && svg.contains("#B69CFF"),
               "uses distinct brand colors for Claude, Codex, and Antigravity cells and split strips")

        let readme = GitHubGrassExporter.renderREADME(records: recordsNoCost, year: 2026, includeCost: false, now: d3, timeZone: tz)
        expect(readme.contains("![AI Token Grass](./ai-usage-grass.svg)") && !readme.contains("Est. API-Equivalent Value"),
               "renders README with SVG embed and respects includeCost=false")

        // 5. End-to-end GitHubGrassSyncer test against an isolated local bare git repo
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("grass-sync-\(UUID().uuidString)")
        let bare = tmp.appendingPathComponent("remote.git")
        let mirror = tmp.appendingPathComponent("mirror")
        try FileManager.default.createDirectory(at: bare, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let git = GitHubGrassProcess.findBinary("git")!
        let initRes = try GitHubGrassProcess.run(executable: git, arguments: ["init", "--bare", bare.path])
        expect(initRes.status == 0, "initialized isolated bare git remote")

        let backfillResult = try GitHubGrassSyncer.sync(
            repository: "fixture/ai-usage-grass",
            mirrorURL: mirror,
            records: recordsNoCost,
            mode: .dailySingle,
            includeCost: false,
            backfill: true,
            now: d3,
            timeZone: tz,
            remoteURLOverride: bare.path
        )
        expect(backfillResult.contains("Backfilled 4 commits"), "backfills 3 dated day commits + 1 summary commit (\(backfillResult))")

        let repeatResult = try GitHubGrassSyncer.sync(
            repository: "fixture/ai-usage-grass",
            mirrorURL: mirror,
            records: recordsNoCost,
            mode: .dailySingle,
            includeCost: false,
            backfill: false,
            now: d3,
            timeZone: tz,
            remoteURLOverride: bare.path
        )
        expect(repeatResult == "Up to date", "idempotent second sync produces zero duplicate commits")

        // Shaded volume mode should add milestone commits up to target intensity level for today without over-committing
        let shadedResult = try GitHubGrassSyncer.sync(
            repository: "fixture/ai-usage-grass",
            mirrorURL: mirror,
            records: recordsNoCost,
            mode: .volumeShaded,
            includeCost: false,
            backfill: false,
            now: d3,
            timeZone: tz,
            remoteURLOverride: bare.path
        )
        expect(shadedResult.contains("Synced"), "volumeShaded mode records milestone commits (\(shadedResult))")
        let shadedRepeat = try GitHubGrassSyncer.sync(
            repository: "fixture/ai-usage-grass",
            mirrorURL: mirror,
            records: recordsNoCost,
            mode: .volumeShaded,
            includeCost: false,
            backfill: false,
            now: d3,
            timeZone: tz,
            remoteURLOverride: bare.path
        )
        expect(shadedRepeat == "Up to date", "volumeShaded mode stays idempotent on repeat sync")

        let logCount = try GitHubGrassProcess.run(executable: git, arguments: ["rev-list", "--count", "HEAD"], cwd: bare)
        let totalCommits = Int(logCount.stdout.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        expect(totalCommits >= 5, "remote bare repo received pushed commits (\(totalCommits))")

        if failures > 0 { exit(1) }
    }
}
