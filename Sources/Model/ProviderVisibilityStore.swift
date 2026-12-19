import Foundation

@MainActor
final class ProviderVisibilityStore: ObservableObject {
    static let shared = ProviderVisibilityStore(defaults: .standard, defaultExtras: ProviderVisibilityStore.detectedDefaultExtras())
    static let selectionKey = "MacIsland.selectedProviders"
    static let panelExtrasKey = "MacIsland.panelExtraProviders"

    /// Up to 2 providers displayed on the physical notch wings (left/right).
    @Published private(set) var selected: [IslandProvider]
    /// Additional providers displayed in the expanded hover panel and tracked in background polling.
    @Published private(set) var panelExtras: [IslandProvider]
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard, defaultExtras: [IslandProvider] = []) {
        self.defaults = defaults
        let initialSelected: [IslandProvider]
        if let saved = defaults.stringArray(forKey: Self.selectionKey) {
            initialSelected = Self.normalized(saved.compactMap(IslandProvider.init(rawValue:)))
        } else {
            let legacy: [IslandProvider] = [.claude, .codex].filter {
                defaults.object(forKey: "MacIsland.\($0.rawValue)Visible") as? Bool ?? true
            }
            initialSelected = Self.normalized(legacy)
        }
        self.selected = initialSelected
        if let savedExtras = defaults.stringArray(forKey: Self.panelExtrasKey) {
            self.panelExtras = Self.normalizedExtras(
                savedExtras.compactMap(IslandProvider.init(rawValue:)),
                excluding: initialSelected
            )
        } else {
            self.panelExtras = Self.normalizedExtras(defaultExtras, excluding: initialSelected)
        }
        persist()
    }

    /// Auto-enable Antigravity in the expanded panel on first run if local desktop or CLI history exists.
    static func detectedDefaultExtras(home: URL = FileManager.default.homeDirectoryForCurrentUser) -> [IslandProvider] {
        let fm = FileManager.default
        let agyDirs = [
            home.appendingPathComponent(".gemini/antigravity/conversations", isDirectory: true),
            home.appendingPathComponent(".gemini/antigravity-cli/conversations", isDirectory: true)
        ]
        if agyDirs.contains(where: { fm.fileExists(atPath: $0.path) }) {
            return [.antigravity]
        }
        return []
    }

    var left: IslandProvider { selected.first ?? .claude }
    var right: IslandProvider? { selected.count == 2 ? selected[1] : nil }
    /// Additional providers beyond the 2 notch wings.
    var extraPanelProviders: [IslandProvider] {
        panelExtras.filter { !selected.contains($0) }
    }
    /// Full ordered list of providers shown in the expanded panel and refreshed in background polling.
    var panelProviders: [IslandProvider] {
        selected + extraPanelProviders
    }
    var claudeVisible: Bool { panelProviders.contains(.claude) }
    var codexVisible: Bool { panelProviders.contains(.codex) }

    func isTracked(_ provider: IslandProvider) -> Bool {
        panelProviders.contains(provider)
    }

    func isExtra(_ provider: IslandProvider) -> Bool {
        extraPanelProviders.contains(provider)
    }

    static func normalized(_ providers: [IslandProvider]) -> [IslandProvider] {
        var result: [IslandProvider] = []
        for provider in providers where !result.contains(provider) {
            result.append(provider)
            if result.count == 2 { break }
        }
        return result.isEmpty ? [.claude] : result
    }

    static func normalizedExtras(_ providers: [IslandProvider], excluding notch: [IslandProvider]) -> [IslandProvider] {
        var result: [IslandProvider] = []
        for provider in providers where !notch.contains(provider) && !result.contains(provider) {
            result.append(provider)
        }
        return result
    }

    func set(_ provider: IslandProvider?, at slot: Int) {
        guard (0...1).contains(slot) else { return }
        guard let provider else {
            guard slot == 1 else { return }
            selected = [left]
            panelExtras = Self.normalizedExtras(panelExtras, excluding: selected)
            persist()
            return
        }
        if let current = selected.firstIndex(of: provider) {
            if current != slot, selected.count == 2 { swap() }
            return
        }
        var next = selected
        if slot < next.count { next[slot] = provider } else { next.append(provider) }
        selected = Self.normalized(next)
        panelExtras = Self.normalizedExtras(panelExtras, excluding: selected)
        persist()
    }

    func swap() {
        guard selected.count == 2 else { return }
        selected.swapAt(0, 1)
        persist()
    }

    func setExtra(_ provider: IslandProvider, enabled: Bool) {
        guard !selected.contains(provider) else { return }
        var next = panelExtras
        if enabled {
            if !next.contains(provider) { next.append(provider) }
        } else {
            next.removeAll { $0 == provider }
        }
        panelExtras = Self.normalizedExtras(next, excluding: selected)
        persist()
    }

    func toggleExtra(_ provider: IslandProvider) {
        setExtra(provider, enabled: !isExtra(provider))
    }

    private func persist() {
        defaults.set(selected.map(\.rawValue), forKey: Self.selectionKey)
        defaults.set(panelExtras.map(\.rawValue), forKey: Self.panelExtrasKey)
    }
}
