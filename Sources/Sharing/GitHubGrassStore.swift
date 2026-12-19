import AppKit
import CryptoKit
import Foundation

@MainActor
final class GitHubGrassStore: ObservableObject {
    static let shared = GitHubGrassStore()

    private enum Keys {
        static let repository = "MacIsland.githubGrass.repository"
        static let commitMode = "MacIsland.githubGrass.commitMode"
        static let autoSync = "MacIsland.githubGrass.autoSync"
        static let includeCost = "MacIsland.githubGrass.includeCost"
        static let lastSyncedAt = "MacIsland.githubGrass.lastSyncedAt"
        static let lastDigest = "MacIsland.githubGrass.lastDigest"
        static let lastStatus = "MacIsland.githubGrass.lastStatus"
    }

    @Published var repository: String {
        didSet { defaults.set(repository, forKey: Keys.repository) }
    }
    @Published var commitMode: GitHubGrassCommitMode {
        didSet { defaults.set(commitMode.rawValue, forKey: Keys.commitMode) }
    }
    @Published var autoSync: Bool {
        didSet { defaults.set(autoSync, forKey: Keys.autoSync) }
    }
    @Published var includeCostEstimate: Bool {
        didSet { defaults.set(includeCostEstimate, forKey: Keys.includeCost) }
    }
    @Published private(set) var isSyncing = false
    @Published private(set) var isCreatingRepo = false
    @Published private(set) var detectedUsername: String?
    @Published private(set) var lastSyncedAt: Date?
    @Published private(set) var lastStatusMessage: String?
    @Published private(set) var lastError: String?

    private let defaults: UserDefaults
    private var lastAutoSyncAttempt: Date?

    private init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.repository = defaults.string(forKey: Keys.repository) ?? ""
        self.commitMode = GitHubGrassCommitMode(rawValue: defaults.string(forKey: Keys.commitMode) ?? "") ?? .dailySingle
        self.autoSync = defaults.bool(forKey: Keys.autoSync)
        self.includeCostEstimate = defaults.bool(forKey: Keys.includeCost)
        if let ts = defaults.object(forKey: Keys.lastSyncedAt) as? Double {
            self.lastSyncedAt = Date(timeIntervalSince1970: ts)
        }
        self.lastStatusMessage = defaults.string(forKey: Keys.lastStatus)
    }

    var normalizedRepository: String {
        GitHubGrassExporter.normalizedSlug(repository)
    }

    var isConfigured: Bool {
        GitHubGrassExporter.isValidRepositorySlug(normalizedRepository)
    }

    var repositoryURL: URL? {
        guard isConfigured else { return nil }
        return URL(string: "https://github.com/\(normalizedRepository)")
    }

    static var localMirrorURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/dev.codexisland.CodexIsland", isDirectory: true)
            .appendingPathComponent("github-grass-repo", isDirectory: true)
    }

    func detectUsername() {
        Task.detached(priority: .utility) {
            guard let gh = GitHubGrassProcess.findBinary("gh") else { return }
            let result = try? GitHubGrassProcess.run(
                executable: gh,
                arguments: ["api", "user", "--jq", ".login"],
                timeout: 10
            )
            let login = result?.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let login, !login.isEmpty else { return }
            await MainActor.run {
                self.detectedUsername = login
                if self.repository.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    self.repository = "\(login)/ai-usage-grass"
                }
            }
        }
    }

    func createRepository(isPrivate: Bool) {
        let slug = normalizedRepository
        guard GitHubGrassExporter.isValidRepositorySlug(slug), !isCreatingRepo else {
            lastError = "Enter a valid owner/repo (e.g. username/ai-usage-grass)."
            return
        }
        isCreatingRepo = true
        lastError = nil
        Task.detached(priority: .userInitiated) {
            do {
                guard let gh = GitHubGrassProcess.findBinary("gh") else {
                    throw GitHubGrassError.missingTool("gh CLI is not installed. Install with: brew install gh")
                }
                let visibility = isPrivate ? "--private" : "--public"
                let res = try GitHubGrassProcess.run(
                    executable: gh,
                    arguments: ["repo", "create", slug, visibility,
                                "--description", "Daily AI token usage grass synced from CodexIsland"],
                    timeout: 25
                )
                guard res.status == 0 else {
                    let msg = res.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                    throw GitHubGrassError.commandFailed(msg.isEmpty ? "Could not create repository \(slug)." : msg)
                }
                await MainActor.run {
                    self.repository = slug
                    self.isCreatingRepo = false
                    self.lastStatusMessage = "Created \(slug)"
                    self.lastError = nil
                }
                await self.syncNow(backfill: false)
            } catch {
                await MainActor.run {
                    self.isCreatingRepo = false
                    self.lastError = error.localizedDescription
                }
            }
        }
    }

    func maybeAutoSync() {
        guard autoSync, isConfigured, !isSyncing, !AppEnvironment.isDemo else { return }
        if let last = lastAutoSyncAttempt, Date().timeIntervalSince(last) < 3600 { return }
        let records = currentRecords()
        guard !records.isEmpty else { return }
        let digest = Self.digest(records: records, mode: commitMode, includeCost: includeCostEstimate)
        if digest == defaults.string(forKey: Keys.lastDigest) { return }
        lastAutoSyncAttempt = Date()
        Task { await syncNow(backfill: false) }
    }

    func syncNow(backfill: Bool = false) async {
        guard !isSyncing else { return }
        guard !AppEnvironment.isDemo else {
            lastError = "GitHub Grass sync is disabled in demo mode."
            return
        }
        let slug = normalizedRepository
        guard GitHubGrassExporter.isValidRepositorySlug(slug) else {
            lastError = "Configure a valid GitHub repo (owner/repo) first."
            return
        }
        let records = currentRecords()
        guard !records.isEmpty else {
            lastError = "No local token usage records found yet."
            return
        }

        isSyncing = true
        lastError = nil
        let mode = commitMode
        let includeCost = includeCostEstimate
        let mirrorURL = Self.localMirrorURL

        do {
            let summary = try await Task.detached(priority: .userInitiated) {
                try GitHubGrassSyncer.sync(
                    repository: slug,
                    mirrorURL: mirrorURL,
                    records: records,
                    mode: mode,
                    includeCost: includeCost,
                    backfill: backfill
                )
            }.value
            let now = Date()
            lastSyncedAt = now
            lastStatusMessage = summary
            lastError = nil
            defaults.set(now.timeIntervalSince1970, forKey: Keys.lastSyncedAt)
            defaults.set(summary, forKey: Keys.lastStatus)
            defaults.set(Self.digest(records: records, mode: mode, includeCost: includeCost), forKey: Keys.lastDigest)
        } catch {
            lastError = error.localizedDescription
        }
        isSyncing = false
    }

    func openRepository() {
        if let url = repositoryURL {
            NSWorkspace.shared.open(url)
        }
    }

    private func currentRecords() -> [GitHubGrassDailyRecord] {
        let costStore = CostStore.shared
        let buckets = Dictionary(uniqueKeysWithValues: IslandProvider.allCases.map {
            ($0, costStore.cost(for: $0).dailyTokens)
        })
        return GitHubGrassExporter.records(from: buckets, includeCost: includeCostEstimate)
    }

    private static func digest(records: [GitHubGrassDailyRecord], mode: GitHubGrassCommitMode, includeCost: Bool) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let payload = (try? encoder.encode(records)) ?? Data()
        var material = Data("\(mode.rawValue)|\(includeCost)|".utf8)
        material.append(payload)
        return SHA256.hash(data: material).map { String(format: "%02x", $0) }.joined()
    }
}
