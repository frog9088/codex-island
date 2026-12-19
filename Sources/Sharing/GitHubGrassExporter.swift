import Foundation

enum GitHubGrassCommitMode: String, CaseIterable, Identifiable, Codable {
    case dailySingle
    case volumeShaded

    var id: String { rawValue }

    var label: String {
        switch self {
        case .dailySingle: return "1 / day"
        case .volumeShaded: return "1–4 shaded"
        }
    }

    var subtitle: String {
        switch self {
        case .dailySingle:
            return "One clean commit per active day when usage updates."
        case .volumeShaded:
            return "1 to 4 commits per day scaled to token volume so GitHub green shade mirrors usage."
        }
    }
}

struct GitHubGrassDailyRecord: Codable, Equatable {
    let date: String
    let totalTokens: Int
    let billableTokens: Int
    let estimatedUSD: Double?
    let providers: [String: Int]
    var commitsRecorded: Int

    enum CodingKeys: String, CodingKey {
        case date, totalTokens, billableTokens, estimatedUSD, providers, commitsRecorded
    }

    init(
        date: String,
        totalTokens: Int,
        billableTokens: Int,
        estimatedUSD: Double?,
        providers: [String: Int],
        commitsRecorded: Int = 1
    ) {
        self.date = date
        self.totalTokens = totalTokens
        self.billableTokens = billableTokens
        self.estimatedUSD = estimatedUSD
        self.providers = providers
        self.commitsRecorded = commitsRecorded
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        date = try container.decode(String.self, forKey: .date)
        totalTokens = try container.decode(Int.self, forKey: .totalTokens)
        billableTokens = try container.decodeIfPresent(Int.self, forKey: .billableTokens) ?? 0
        estimatedUSD = try container.decodeIfPresent(Double.self, forKey: .estimatedUSD)
        providers = try container.decodeIfPresent([String: Int].self, forKey: .providers) ?? [:]
        commitsRecorded = try container.decodeIfPresent(Int.self, forKey: .commitsRecorded) ?? 1
    }
}

struct GitHubGrassSummary: Codable, Equatable {
    let year: Int
    let totalTokens: Int
    let billableTokens: Int
    let estimatedUSD: Double?
    let activeDays: Int
    let currentStreak: Int
    let longestStreak: Int
    let providers: [String: Int]
    let updatedAt: String
}

enum GitHubGrassExporter {
    static func isValidRepositorySlug(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return false }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-")
        return parts.allSatisfy { part in
            !part.isEmpty
                && part != "."
                && part != ".."
                && !part.hasPrefix("-")
                && part.unicodeScalars.allSatisfy { allowed.contains($0) }
        }
    }

    static func normalizedSlug(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "https://github.com/", with: "")
            .replacingOccurrences(of: "http://github.com/", with: "")
            .replacingOccurrences(of: ".git", with: "")
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    static func dateKey(for date: Date, timeZone: TimeZone = .current) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }

    static func date(from key: String, timeZone: TimeZone = .current) -> Date? {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = timeZone
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.date(from: key)
    }

    static func records(
        from buckets: [IslandProvider: [DailyTokenBucket]],
        includeCost: Bool,
        timeZone: TimeZone = .current
    ) -> [GitHubGrassDailyRecord] {
        var totalByDay: [String: Int] = [:]
        var billableByDay: [String: Int] = [:]
        var dollarsByDay: [String: Double] = [:]
        var providersByDay: [String: [String: Int]] = [:]

        for (provider, history) in buckets {
            for bucket in history where bucket.tokens > 0 {
                let key = dateKey(for: bucket.dayStart, timeZone: timeZone)
                totalByDay[key, default: 0] += bucket.tokens
                billableByDay[key, default: 0] += bucket.billableTokens
                if let dollars = bucket.dollars, dollars.isFinite, dollars > 0 {
                    dollarsByDay[key, default: 0] += dollars
                }
                providersByDay[key, default: [:]][provider.rawValue, default: 0] += bucket.tokens
            }
        }

        return totalByDay.keys.sorted().compactMap { key in
            guard let total = totalByDay[key], total > 0 else { return nil }
            let roundedUSD: Double? = includeCost ? dollarsByDay[key].map { ($0 * 100).rounded() / 100 } : nil
            return GitHubGrassDailyRecord(
                date: key,
                totalTokens: total,
                billableTokens: billableByDay[key] ?? 0,
                estimatedUSD: roundedUSD,
                providers: providersByDay[key] ?? [:],
                commitsRecorded: 1
            )
        }
    }

    /// Maps a day's token count to a 1...4 contribution intensity level.
    static func intensityLevel(tokens: Int, allNonZeroTotals: [Int]) -> Int {
        guard tokens > 0 else { return 0 }
        let sorted = allNonZeroTotals.filter { $0 > 0 }.sorted()
        if sorted.count >= 4 {
            let count = sorted.filter { $0 <= tokens }.count
            let rank = Double(count) / Double(sorted.count)
            switch rank {
            case ..<0.25: return 1
            case ..<0.55: return 2
            case ..<0.82: return 3
            default:      return 4
            }
        }
        switch tokens {
        case ..<5_000_000:   return 1
        case ..<25_000_000:  return 2
        case ..<100_000_000: return 3
        default:             return 4
        }
    }

    static func streaks(for records: [GitHubGrassDailyRecord], todayKey: String, timeZone: TimeZone = .current) -> (current: Int, longest: Int) {
        let activeKeys = Set(records.filter { $0.totalTokens > 0 }.map(\.date))
        guard !activeKeys.isEmpty else { return (0, 0) }
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone

        let sortedDates = activeKeys.compactMap { date(from: $0, timeZone: timeZone) }.sorted()
        var longest = 0
        var run = 0
        var prev: Date?
        for d in sortedDates {
            if let p = prev, let next = cal.date(byAdding: .day, value: 1, to: p), cal.isDate(next, inSameDayAs: d) {
                run += 1
            } else {
                run = 1
            }
            longest = max(longest, run)
            prev = d
        }

        guard let today = date(from: todayKey, timeZone: timeZone) else { return (0, longest) }
        var current = 0
        var cursor = today
        if !activeKeys.contains(todayKey), let yesterday = cal.date(byAdding: .day, value: -1, to: today) {
            cursor = yesterday
        }
        while activeKeys.contains(dateKey(for: cursor, timeZone: timeZone)) {
            current += 1
            guard let prevDay = cal.date(byAdding: .day, value: -1, to: cursor) else { break }
            cursor = prevDay
        }
        return (current, longest)
    }

    static func summary(
        records: [GitHubGrassDailyRecord],
        year: Int,
        includeCost: Bool,
        now: Date = Date(),
        timeZone: TimeZone = .current
    ) -> GitHubGrassSummary {
        let yearPrefix = "\(year)-"
        let yearRecords = records.filter { $0.date.hasPrefix(yearPrefix) }
        var providerTotals: [String: Int] = [:]
        var totalTokens = 0
        var billableTokens = 0
        var totalUSD = 0.0
        var hasUSD = false

        for r in yearRecords {
            totalTokens += r.totalTokens
            billableTokens += r.billableTokens
            if let usd = r.estimatedUSD {
                totalUSD += usd
                hasUSD = true
            }
            for (k, v) in r.providers {
                providerTotals[k, default: 0] += v
            }
        }

        let streak = streaks(for: records, todayKey: dateKey(for: now, timeZone: timeZone), timeZone: timeZone)
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]

        return GitHubGrassSummary(
            year: year,
            totalTokens: totalTokens,
            billableTokens: billableTokens,
            estimatedUSD: includeCost && hasUSD ? (totalUSD * 100).rounded() / 100 : nil,
            activeDays: yearRecords.filter { $0.totalTokens > 0 }.count,
            currentStreak: streak.current,
            longestStreak: streak.longest,
            providers: providerTotals,
            updatedAt: iso.string(from: now)
        )
    }

    static func formatCompactTokens(_ n: Int) -> String {
        if n >= 1_000_000_000 { return String(format: "%.2fB", Double(n) / 1_000_000_000) }
        if n >= 1_000_000 { return String(format: "%.1fM", Double(n) / 1_000_000) }
        if n >= 1_000 { return String(format: "%.1fK", Double(n) / 1_000) }
        return "\(n)"
    }

    static func providerHexColor(_ providerKey: String) -> String {
        switch providerKey.lowercased() {
        case "claude":      return "#E07A5F" // Warm terracotta coral
        case "codex":       return "#10B981" // Crisp OpenAI emerald
        case "antigravity": return "#B69CFF" // Antigravity lavender violet
        case "grok":        return "#F59E0B" // Amber gold
        case "muse":        return "#3B82F6" // Azure blue
        default:            return "#39D353"
        }
    }

    static func providerDisplayName(_ providerKey: String) -> String {
        switch providerKey.lowercased() {
        case "claude":      return "Claude"
        case "codex":       return "Codex"
        case "antigravity": return "Antigravity"
        case "grok":        return "Grok"
        case "muse":        return "Muse"
        default:            return providerKey.capitalized
        }
    }

    /// Generates a standalone dark-mode GitHub-style SVG heatmap colored by each day's
    /// dominant AI provider, with fill opacity scaled to token volume and a proportional
    /// bottom split bar on multi-provider days.
    static func renderSVG(
        records: [GitHubGrassDailyRecord],
        year: Int,
        now: Date = Date(),
        timeZone: TimeZone = .current
    ) -> String {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = timeZone
        cal.firstWeekday = 1 // Sunday

        let startComponents = DateComponents(year: year, month: 1, day: 1)
        let start = cal.date(from: startComponents) ?? now
        let nextYear = cal.date(byAdding: .year, value: 1, to: start) ?? start
        let dayCount = cal.dateComponents([.day], from: start, to: nextYear).day ?? 365

        let byDate = Dictionary(uniqueKeysWithValues: records.map { ($0.date, $0) })
        let nonZero = records.filter { $0.date.hasPrefix("\(year)-") && $0.totalTokens > 0 }.map(\.totalTokens)
        let summary = summary(records: records, year: year, includeCost: false, now: now, timeZone: timeZone)

        let cellSize = 11
        let gap = 3
        let step = cellSize + gap
        let leftPad = 18
        let topPad = 56

        let startWeekday = cal.component(.weekday, from: start) - 1 // 0=Sun
        let totalWeeks = (startWeekday + dayCount + 6) / 7
        let width = max(775, leftPad * 2 + totalWeeks * step - gap)
        let height = topPad + 7 * step + 38

        let opacities = [1.0, 0.30, 0.52, 0.76, 0.98]
        let monthNames = ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]

        var monthLabels = ""
        for month in 1...12 {
            if let mDate = cal.date(from: DateComponents(year: year, month: month, day: 1)) {
                let offset = cal.dateComponents([.day], from: start, to: mDate).day ?? 0
                let col = (startWeekday + offset) / 7
                let x = leftPad + col * step
                monthLabels += "<text x=\"\(x)\" y=\"\(topPad - 8)\" fill=\"#8b949e\" font-size=\"10\" font-family=\"-apple-system,BlinkMacSystemFont,Segoe UI,Helvetica,Arial,sans-serif\">\(monthNames[month - 1])</text>\n"
            }
        }

        var defs = "<defs>\n"
        var cells = ""
        for offset in 0..<dayCount {
            guard let day = cal.date(byAdding: .day, value: offset, to: start) else { continue }
            let key = dateKey(for: day, timeZone: timeZone)
            let record = byDate[key]
            let tokens = record?.totalTokens ?? 0
            let level = intensityLevel(tokens: tokens, allNonZeroTotals: nonZero)
            let col = (startWeekday + offset) / 7
            let row = (startWeekday + offset) % 7
            let x = leftPad + col * step
            let y = topPad + row * step

            if let record, tokens > 0 {
                let sortedProviders = record.providers
                    .filter { $0.value > 0 }
                    .sorted { lhs, rhs in
                        lhs.value != rhs.value ? lhs.value > rhs.value : lhs.key < rhs.key
                    }
                let leadingKey = sortedProviders.first?.key ?? "claude"
                let baseHex = providerHexColor(leadingKey)
                let fillOpacity = opacities[min(max(level, 1), 4)]
                let parts = sortedProviders.map {
                    "\(providerDisplayName($0.key)) \(formatCompactTokens($0.value))"
                }.joined(separator: ", ")
                let detail = "\(key): \(formatCompactTokens(tokens)) tokens (\(parts))"

                if sortedProviders.count > 1 {
                    let clipID = "c\(offset)"
                    defs += "  <clipPath id=\"\(clipID)\"><rect x=\"\(x)\" y=\"\(y)\" width=\"\(cellSize)\" height=\"\(cellSize)\" rx=\"2.5\"/></clipPath>\n"
                    cells += "<g><title>\(escapeXML(detail))</title>"
                    cells += "<rect x=\"\(x)\" y=\"\(y)\" width=\"\(cellSize)\" height=\"\(cellSize)\" rx=\"2.5\" fill=\"#161b22\"/>"
                    cells += "<rect x=\"\(x)\" y=\"\(y)\" width=\"\(cellSize)\" height=\"\(cellSize)\" rx=\"2.5\" fill=\"\(baseHex)\" fill-opacity=\"\(String(format: "%.2f", fillOpacity))\"/>"
                    cells += "<g clip-path=\"url(#\(clipID))\">"
                    var segX = Double(x)
                    let stripY = Double(y) + Double(cellSize) - 2.6
                    for (pKey, pTokens) in sortedProviders {
                        let segW = Double(cellSize) * (Double(pTokens) / Double(tokens))
                        let pHex = providerHexColor(pKey)
                        cells += "<rect x=\"\(String(format: "%.2f", segX))\" y=\"\(String(format: "%.2f", stripY))\" width=\"\(String(format: "%.2f", max(segW, 0.8)))\" height=\"2.6\" fill=\"\(pHex)\" fill-opacity=\"0.98\"/>"
                        segX += segW
                    }
                    cells += "</g>"
                    cells += "<rect x=\"\(x)\" y=\"\(y)\" width=\"\(cellSize)\" height=\"\(cellSize)\" rx=\"2.5\" fill=\"none\" stroke=\"#ffffff\" stroke-opacity=\"0.08\" stroke-width=\"0.5\"/>"
                    cells += "</g>\n"
                } else {
                    cells += "<g><title>\(escapeXML(detail))</title>"
                    cells += "<rect x=\"\(x)\" y=\"\(y)\" width=\"\(cellSize)\" height=\"\(cellSize)\" rx=\"2.5\" fill=\"#161b22\"/>"
                    cells += "<rect x=\"\(x)\" y=\"\(y)\" width=\"\(cellSize)\" height=\"\(cellSize)\" rx=\"2.5\" fill=\"\(baseHex)\" fill-opacity=\"\(String(format: "%.2f", fillOpacity))\" stroke=\"#ffffff\" stroke-opacity=\"0.07\" stroke-width=\"0.5\"/>"
                    cells += "</g>\n"
                }
            } else {
                let detail = "\(key): 0 tokens"
                cells += "<rect x=\"\(x)\" y=\"\(y)\" width=\"\(cellSize)\" height=\"\(cellSize)\" rx=\"2.5\" fill=\"#161b22\" stroke=\"#ffffff\" stroke-opacity=\"0.04\" stroke-width=\"0.5\"><title>\(escapeXML(detail))</title></rect>\n"
            }
        }
        defs += "</defs>\n"

        // Bottom legend: color-coded provider dots on the left + intensity scale on the right
        let legendY = topPad + 7 * step + 20
        var legend = ""
        let sortedTotals = summary.providers
            .filter { $0.value > 0 }
            .sorted { lhs, rhs in lhs.value != rhs.value ? lhs.value > rhs.value : lhs.key < rhs.key }
        if sortedTotals.isEmpty {
            legend += "<text x=\"\(leftPad)\" y=\"\(legendY)\" fill=\"#8b949e\" font-size=\"10\" font-family=\"-apple-system,BlinkMacSystemFont,Segoe UI,Helvetica,Arial,sans-serif\">No token activity yet</text>\n"
        } else {
            var lx = leftPad
            for (pKey, pTokens) in sortedTotals {
                let hex = providerHexColor(pKey)
                let label = "\(providerDisplayName(pKey)) \(formatCompactTokens(pTokens))"
                legend += "<circle cx=\"\(lx + 4)\" cy=\"\(String(format: "%.1f", Double(legendY) - 3.5))\" r=\"3.5\" fill=\"\(hex)\"/>"
                legend += "<text x=\"\(lx + 11)\" y=\"\(legendY)\" fill=\"#c9d1d9\" font-size=\"10\" font-family=\"-apple-system,BlinkMacSystemFont,Segoe UI,Helvetica,Arial,sans-serif\">\(escapeXML(label))</text>\n"
                lx += Int(Double(label.count) * 5.8) + 22
            }
        }

        let legendRight = width - leftPad
        let leadingOverallHex = providerHexColor(sortedTotals.first?.key ?? "claude")
        legend += "<text x=\"\(legendRight - 108)\" y=\"\(legendY)\" fill=\"#8b949e\" font-size=\"10\" font-family=\"-apple-system,BlinkMacSystemFont,Segoe UI,Helvetica,Arial,sans-serif\">Less</text>\n"
        for idx in 0..<5 {
            let sx = legendRight - 82 + idx * 12
            if idx == 0 {
                legend += "<rect x=\"\(sx)\" y=\"\(legendY - 8)\" width=\"9\" height=\"9\" rx=\"2\" fill=\"#161b22\" stroke=\"#ffffff\" stroke-opacity=\"0.08\" stroke-width=\"0.5\"/>\n"
            } else {
                legend += "<rect x=\"\(sx)\" y=\"\(legendY - 8)\" width=\"9\" height=\"9\" rx=\"2\" fill=\"#161b22\"/>"
                legend += "<rect x=\"\(sx)\" y=\"\(legendY - 8)\" width=\"9\" height=\"9\" rx=\"2\" fill=\"\(leadingOverallHex)\" fill-opacity=\"\(String(format: "%.2f", opacities[idx]))\"/>\n"
            }
        }
        legend += "<text x=\"\(legendRight - 20)\" y=\"\(legendY)\" fill=\"#8b949e\" font-size=\"10\" font-family=\"-apple-system,BlinkMacSystemFont,Segoe UI,Helvetica,Arial,sans-serif\">More</text>\n"

        let headline = "\(formatCompactTokens(summary.totalTokens)) tokens · \(summary.activeDays) active days · \(summary.currentStreak)d streak"
        return """
        <svg xmlns="http://www.w3.org/2000/svg" width="\(width)" height="\(height)" viewBox="0 0 \(width) \(height)" role="img" aria-label="AI Token Usage \(year)">
          \(defs)
          <rect width="\(width)" height="\(height)" rx="10" fill="#0d1117" stroke="#30363d" stroke-width="1"/>
          <text x="\(leftPad)" y="24" fill="#f0f6fc" font-size="13" font-weight="600" font-family="-apple-system,BlinkMacSystemFont,Segoe UI,Helvetica,Arial,sans-serif">AI Token Grass · \(year)</text>
          <text x="\(width - leftPad)" y="24" text-anchor="end" fill="#e6edf3" font-size="11.5" font-weight="600" font-family="ui-monospace,SFMono-Regular,Menlo,monospace">\(escapeXML(headline))</text>
          \(monthLabels)
          \(cells)
          \(legend)
        </svg>
        """
    }

    static func renderREADME(
        records: [GitHubGrassDailyRecord],
        year: Int,
        includeCost: Bool,
        now: Date = Date(),
        timeZone: TimeZone = .current
    ) -> String {
        let sum = summary(records: records, year: year, includeCost: includeCost, now: now, timeZone: timeZone)
        var lines: [String] = [
            "# AI Token Grass",
            "",
            "Daily aggregate AI token usage synced automatically from [CodexIsland](https://github.com/frog9088/codex-island).",
            "Only aggregate daily token totals are recorded — no prompts, transcripts, or file paths.",
            "",
            "![AI Token Grass](./ai-usage-grass.svg)",
            "",
            "## \(year) Summary",
            "",
            "| Metric | Value |",
            "| --- | --- |",
            "| Total Tokens | **\(formatCompactTokens(sum.totalTokens))** (`\(sum.totalTokens)`) |",
            "| Billable Tokens (Input + Output) | **\(formatCompactTokens(sum.billableTokens))** |",
            "| Active Days | **\(sum.activeDays)** |",
            "| Current Streak | **\(sum.currentStreak) days** |",
            "| Longest Streak | **\(sum.longestStreak) days** |"
        ]
        if let usd = sum.estimatedUSD {
            lines.append("| Est. API-Equivalent Value | **$\(String(format: "%.2f", usd))** |")
        }

        if !sum.providers.isEmpty {
            lines += ["", "## By Provider (\(year))", "", "| Provider | Tokens | Share |", "| --- | ---: | ---: |"]
            for (provider, tokens) in sum.providers.sorted(by: { $0.value > $1.value }) {
                let share = sum.totalTokens > 0 ? Double(tokens) / Double(sum.totalTokens) * 100 : 0
                lines.append("| \(provider.capitalized) | \(formatCompactTokens(tokens)) | \(String(format: "%.1f%%", share)) |")
            }
        }

        let recent = records.suffix(14).reversed()
        if !recent.isEmpty {
            lines += ["", "## Recent Activity", "", "| Date | Total Tokens | Providers |", "| --- | ---: | --- |"]
            for r in recent {
                let breakdown = r.providers.sorted { $0.value > $1.value }.map {
                    "\($0.key.capitalized) \(formatCompactTokens($0.value))"
                }.joined(separator: ", ")
                lines.append("| \(r.date) | \(formatCompactTokens(r.totalTokens)) | \(breakdown) |")
            }
        }

        lines += ["", "_Last synced: \(sum.updatedAt)_", ""]
        return lines.joined(separator: "\n")
    }

    private static func escapeXML(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
    }
}
