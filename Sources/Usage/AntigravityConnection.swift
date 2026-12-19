import Foundation

enum AntigravityConnection {
    struct Credential {
        let accessToken: String
    }

    private struct StoredCredential: Decodable {
        let token: Token
        struct Token: Decodable {
            let access_token: String
            let expiry: String
        }
    }

    static func credential(from data: Data, now: Date = Date()) throws -> Credential {
        guard data.count <= 1_048_576 else { throw ProviderConnectionError.invalidResponse }
        var payload = data
        if let raw = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
           raw.hasPrefix("go-keyring-base64:") {
            guard let decoded = Data(base64Encoded: String(raw.dropFirst("go-keyring-base64:".count))) else {
                throw ProviderConnectionError.invalidResponse
            }
            payload = decoded
        }
        let stored = try JSONDecoder().decode(StoredCredential.self, from: payload)
        guard !stored.token.access_token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ProviderConnectionError.signIn
        }
        guard let expiry = ProviderPayload.date(stored.token.expiry) else {
            throw ProviderConnectionError.invalidResponse
        }
        guard expiry > now else { throw ProviderConnectionError.expired }
        return Credential(accessToken: stored.token.access_token)
    }

    static func fetch() async throws -> ConnectedUsage {
        // Prefer the documented `agy usage --json` CLI command (v1.5.22+) so agy
        // handles token refresh and plan formatting natively without touching Keychain.
        if let executable = findCLIBinary(),
           let cliUsage = try? await fetchViaCLI(executable: executable) {
            return cliUsage
        }
        let data = try await Task.detached(priority: .utility) { try readCLICredential() }.value
        try Task.checkCancellation()
        return try await fetch(credentialData: data, send: send)
    }

    static func findCLIBinary() -> String? {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let paths = ["\(home)/.local/bin/agy", "/opt/homebrew/bin/agy", "/usr/local/bin/agy"]
            + (ProcessInfo.processInfo.environment["PATH"] ?? "").split(separator: ":").map { "\($0)/agy" }
        return paths.first { FileManager.default.isExecutableFile(atPath: $0) }
    }

    /// Invokes `agy usage --json` in a bounded subprocess and parses the JSON payload.
    static func fetchViaCLI(executable: String) async throws -> ConnectedUsage {
        let data = try await Task.detached(priority: .utility) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = ["usage", "--json"]
            process.currentDirectoryURL = FileManager.default.temporaryDirectory
            var env = ProcessInfo.processInfo.environment
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            let basePath = env["PATH"] ?? "/usr/bin:/bin"
            env["PATH"] = "\(home)/.local/bin:/opt/homebrew/bin:/usr/local/bin:\(basePath)"
            process.environment = env
            let stdout = Pipe()
            process.standardInput = FileHandle.nullDevice
            process.standardOutput = stdout
            process.standardError = FileHandle.nullDevice
            try process.run()
            let timeout = DispatchWorkItem { if process.isRunning { process.terminate() } }
            DispatchQueue.global().asyncAfter(deadline: .now() + 15, execute: timeout)
            let output = stdout.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            timeout.cancel()
            guard process.terminationStatus == 0, !output.isEmpty else {
                throw ProviderConnectionError.unavailable
            }
            return output
        }.value
        try Task.checkCancellation()
        return try parseCLIUsage(data)
    }

    /// Parses documented `agy usage --json` payloads (`command.data.groups`, `groups`, or flat quota arrays).
    static func parseCLIUsage(_ data: Data) throws -> ConnectedUsage {
        if let parsed = try? parse(data) {
            return parsed
        }
        guard let object = try? JSONSerialization.jsonObject(with: data) else {
            throw ProviderConnectionError.invalidResponse
        }

        var plan: String?
        var account: String?
        var limits: [ConnectedLimit] = []

        if let dict = object as? [String: Any] {
            if let status = (dict["status"] as? String)?.uppercased(), status != "SUCCESS" {
                throw ProviderConnectionError.unavailable
            }
            plan = (dict["plan"] as? String) ?? (dict["tier"] as? String)
                ?? ((dict["plan"] as? [String: Any])?["name"] as? String)
            account = (dict["email"] as? String) ?? (dict["account"] as? String)
                ?? (dict["project"] as? String)

            // agy CLI v1.6+: {"status":"SUCCESS","command":{"name":"usage","data":{"groups":[...]}}}
            let commandData = (dict["command"] as? [String: Any])?["data"] as? [String: Any]
            let nestedData = dict["data"] as? [String: Any]
            if let groups = (commandData?["groups"] as? [[String: Any]])
                ?? (nestedData?["groups"] as? [[String: Any]])
                ?? (dict["groups"] as? [[String: Any]]) {
                for (groupIdx, group) in groups.enumerated() {
                    let groupLabel = (group["name"] as? String)
                        ?? (group["displayName"] as? String)
                        ?? (group["display_name"] as? String)
                    let groupID = (group["groupId"] as? String)
                        ?? (group["group_id"] as? String)
                        ?? (group["id"] as? String)
                        ?? groupLabel
                        ?? "group-\(groupIdx)"
                    for (bucketIdx, bucket) in (group["buckets"] as? [[String: Any]] ?? []).enumerated() {
                        if let disabled = bucket["disabled"] as? Bool, disabled { continue }
                        let rawWindow = (bucket["window"] as? String) ?? ""
                        let rawName = (bucket["name"] as? String)
                            ?? (bucket["displayName"] as? String)
                            ?? (bucket["display_name"] as? String)
                            ?? (rawWindow.isEmpty ? "Usage" : rawWindow)
                        let id = (bucket["id"] as? String)
                            ?? (bucket["bucketId"] as? String)
                            ?? (bucket["bucket_id"] as? String)
                            ?? "\(groupID)-\(bucketIdx)"
                        let usedFraction = extractUsedFraction(from: bucket)
                        let resetRaw = (bucket["reset_time"] as? String)
                            ?? (bucket["resetTime"] as? String)
                            ?? (bucket["reset_at"] as? String)
                            ?? (bucket["resetAt"] as? String)
                        let kind = limitKind(rawWindow.isEmpty ? rawName : rawWindow)
                        limits.append(ConnectedLimit(
                            id: id,
                            label: shortLabel(rawName, kind: kind),
                            usedFraction: usedFraction,
                            resetAt: ProviderPayload.date(resetRaw),
                            groupID: groupID,
                            groupLabel: groupLabel,
                            kind: kind
                        ))
                    }
                }
            }

            if limits.isEmpty {
                let rows = (dict["quotas"] as? [[String: Any]])
                    ?? (dict["limits"] as? [[String: Any]])
                    ?? (dict["rows"] as? [[String: Any]])
                    ?? (dict["items"] as? [[String: Any]])
                    ?? (nestedData?["quotas"] as? [[String: Any]])
                    ?? (nestedData?["limits"] as? [[String: Any]])
                    ?? []
                limits = parseFlatCLIRows(rows)
            }
        } else if let list = object as? [[String: Any]] {
            limits = parseFlatCLIRows(list)
        } else {
            throw ProviderConnectionError.invalidResponse
        }

        var seen: Set<String> = []
        limits = limits.filter { seen.insert("\($0.groupID)|\($0.id)").inserted }
        guard !limits.isEmpty else { throw ProviderConnectionError.invalidResponse }
        return ConnectedUsage(limits: limits, account: account, accountID: account, plan: plan, updatedAt: Date())
    }

    private static func parseFlatCLIRows(_ rows: [[String: Any]]) -> [ConnectedLimit] {
        var limits: [ConnectedLimit] = []
        for (index, row) in rows.enumerated() {
            if let disabled = row["disabled"] as? Bool, disabled { continue }
            let groupLabel = (row["modelGroup"] as? String)
                ?? (row["model_group"] as? String)
                ?? (row["group"] as? String)
                ?? (row["groupLabel"] as? String)
                ?? (row["group_name"] as? String)
            let groupID = (row["groupId"] as? String) ?? (row["group_id"] as? String) ?? groupLabel ?? "default"
            let rawLabel = (row["limit"] as? String)
                ?? (row["window"] as? String)
                ?? (row["displayName"] as? String)
                ?? (row["label"] as? String)
                ?? (row["name"] as? String)
                ?? "Usage"
            let id = (row["bucketId"] as? String) ?? (row["id"] as? String) ?? "\(groupID)-\(rawLabel)-\(index)"
            let resetRaw = (row["resetAt"] as? String)
                ?? (row["reset_at"] as? String)
                ?? (row["resetTime"] as? String)
                ?? (row["reset_time"] as? String)
                ?? (row["resetsAt"] as? String)
            let kind = limitKind(rawLabel)
            limits.append(ConnectedLimit(
                id: id,
                label: shortLabel(rawLabel, kind: kind),
                usedFraction: extractUsedFraction(from: row),
                resetAt: ProviderPayload.date(resetRaw),
                groupID: groupID,
                groupLabel: groupLabel,
                kind: kind
            ))
        }
        return limits
    }

    private static func extractUsedFraction(from dict: [String: Any]) -> Double? {
        if let rem = numericDouble(dict["remaining_fraction"] ?? dict["remainingFraction"]),
           let clamped = ProviderPayload.fraction(rem) {
            return 1 - clamped
        }
        if let remPct = numericDouble(dict["remainingPercent"] ?? dict["remaining_percent"] ?? dict["remainingPct"]),
           remPct.isFinite, (0...100).contains(remPct) {
            return 1 - (remPct / 100.0)
        }
        if let used = numericDouble(dict["used_fraction"] ?? dict["usedFraction"]),
           let clamped = ProviderPayload.fraction(used) {
            return clamped
        }
        if let usedPct = numericDouble(dict["usedPercent"] ?? dict["used_percent"]),
           usedPct.isFinite, (0...100).contains(usedPct) {
            return usedPct / 100.0
        }
        return nil
    }

    private static func numericDouble(_ value: Any?) -> Double? {
        if let d = value as? Double { return d }
        if let i = value as? Int { return Double(i) }
        if let n = value as? NSNumber { return n.doubleValue }
        if let s = value as? String { return Double(s.replacingOccurrences(of: "%", with: "").trimmingCharacters(in: .whitespaces)) }
        return nil
    }

    static func fetch(credentialData: Data,
                      send: (URLRequest) async throws -> Data) async throws -> ConnectedUsage {
        let credential = try credential(from: credentialData)
        let loadRequest = try request("loadCodeAssist", token: credential.accessToken,
                                     body: LoadRequest(metadata: Metadata(ideType: "ANTIGRAVITY")))
        let load = try JSONDecoder().decode(LoadResponse.self, from: await send(loadRequest))
        guard let project = load.cloudaicompanionProject, !project.isEmpty else {
            throw ProviderConnectionError.invalidResponse
        }
        try Task.checkCancellation()
        let quotaRequest = try request("retrieveUserQuotaSummary", token: credential.accessToken,
                                      body: QuotaRequest(project: project))
        var usage = try parse(await send(quotaRequest))
        usage.accountID = project
        usage.plan = load.paidTier?.name ?? load.currentTier?.name
        return usage
    }

    // agy owns token refresh and writes. Match its exact Keychain item, never the desktop app's storage.
    private static func readCLICredential() throws -> Data {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        process.arguments = ["find-generic-password", "-s", "gemini", "-a", "antigravity", "-w"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let timeout = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + 3, execute: timeout)
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        timeout.cancel()
        guard process.terminationStatus == 0, !data.isEmpty else { throw ProviderConnectionError.signIn }
        return data
    }

    private struct Metadata: Encodable { let ideType: String }
    private struct LoadRequest: Encodable { let metadata: Metadata }
    private struct QuotaRequest: Encodable { let project: String }
    private struct LoadResponse: Decodable {
        let cloudaicompanionProject: String?
        let currentTier: Tier?
        let paidTier: Tier?
    }

    private static func request<Body: Encodable>(_ method: String, token: String, body: Body) throws -> URLRequest {
        // Match agy's backend; the production host can return an unrelated, unused quota.
        guard let url = URL(string: "https://daily-cloudcode-pa.googleapis.com/v1internal:\(method)") else {
            throw ProviderConnectionError.invalidResponse
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 12
        request.httpBody = try JSONEncoder().encode(body)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        // The backend gates Gemini and Argon buckets on the versioned CLI client profile.
        request.setValue("antigravity/cli/1.4.2", forHTTPHeaderField: "User-Agent")
        return request
    }

    private static func send(_ request: URLRequest) async throws -> Data {
        let session = URLSession(configuration: .ephemeral, delegate: NoProviderRedirects(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (data, response) = try await session.data(for: request)
        guard let response = response as? HTTPURLResponse else { throw ProviderConnectionError.invalidResponse }
        guard response.statusCode == 200 else { throw ProviderConnectionError.http(response.statusCode) }
        guard data.count <= 2_097_152 else { throw ProviderConnectionError.invalidResponse }
        return data
    }

    static func parse(_ data: Data) throws -> ConnectedUsage {
        let root = try JSONDecoder().decode(Response.self, from: data)
        let groups = root.response?.groups ?? root.summary?.groups ?? root.groups ?? []
        var limits: [ConnectedLimit] = []
        for group in groups {
            let groupID = group.groupId ?? group.displayName ?? "default"
            for bucket in group.buckets ?? [] where bucket.disabled != true {
                let remaining = bucket.remainingFraction ?? bucket.remaining?.fraction
                let used = ProviderPayload.fraction(remaining).map { 1 - $0 }
                let label = bucket.displayName ?? bucket.bucketId ?? "Usage"
                let kind = limitKind(label)
                limits.append(ConnectedLimit(id: bucket.bucketId ?? label, label: shortLabel(label, kind: kind),
                    usedFraction: used, resetAt: ProviderPayload.date(bucket.resetTime),
                    groupID: groupID, groupLabel: group.displayName, kind: kind))
            }
        }
        let status = root.userStatus
        if limits.isEmpty {
            for model in status?.cascadeModelConfigData?.clientModelConfigs ?? [] {
                guard let quota = model.quotaInfo else { continue }
                let identity = model.modelOrAlias?.model ?? model.label ?? "model"
                limits.append(ConnectedLimit(id: identity, label: "Usage",
                    usedFraction: ProviderPayload.fraction(quota.remainingFraction).map { 1 - $0 },
                    resetAt: ProviderPayload.date(quota.resetTime),
                    groupID: identity, groupLabel: model.label ?? identity))
            }
        }
        var seen: Set<String> = []
        limits = limits.filter { seen.insert("\($0.groupID)|\($0.id)").inserted }
        guard !limits.isEmpty else { throw ProviderConnectionError.invalidResponse }
        return ConnectedUsage(limits: limits, account: status?.email, accountID: status?.email,
            plan: status?.userTier?.name ?? status?.planStatus?.planInfo?.planName, updatedAt: Date())
    }

    private static func limitKind(_ label: String) -> ConnectedLimitKind {
        let value = label.lowercased()
        if value.contains("week") || value.contains("7d") { return .weekly }
        if value.contains("five") || value.contains("5h") || value.contains("5 hour") || value.contains("5-hour") { return .session }
        return .other
    }

    private static func shortLabel(_ label: String, kind: ConnectedLimitKind) -> String {
        switch kind {
        case .session: return "5h"
        case .weekly: return "week"
        default: return label
        }
    }

    private struct Response: Decodable {
        let response: Summary?
        let summary: Summary?
        let groups: [Group]?
        let userStatus: Status?
    }
    private struct Summary: Decodable { let groups: [Group]? }
    private struct Group: Decodable { let groupId: String?; let displayName: String?; let buckets: [Bucket]? }
    private struct Bucket: Decodable {
        let bucketId: String?
        let displayName: String?
        let disabled: Bool?
        let remainingFraction: Double?
        let remaining: Remaining?
        let resetTime: String?
    }
    private struct Remaining: Decodable {
        let remainingFraction: Double?
        let `case`: String?
        let value: Double?
        var fraction: Double? { remainingFraction ?? (`case` == "remainingFraction" ? value : nil) }
    }
    private struct Status: Decodable {
        let email: String?
        let userTier: Tier?
        let planStatus: PlanStatus?
        let cascadeModelConfigData: Models?
    }
    private struct Tier: Decodable { let name: String? }
    private struct PlanStatus: Decodable { let planInfo: PlanInfo? }
    private struct PlanInfo: Decodable { let planName: String? }
    private struct Models: Decodable { let clientModelConfigs: [Model]? }
    private struct Model: Decodable { let label: String?; let modelOrAlias: ModelAlias?; let quotaInfo: Quota? }
    private struct ModelAlias: Decodable { let model: String? }
    private struct Quota: Decodable { let remainingFraction: Double?; let resetTime: String? }
}
