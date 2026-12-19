import SwiftUI

struct GitHubGrassSettingsView: View {
    @ObservedObject private var grass = GitHubGrassStore.shared
    @State private var newRepoPrivate = true

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 6) {
                Text(L10n.tr("GitHub Token Grass"))
                    .font(.system(size: 15, weight: .semibold))
                Text(L10n.tr("Sync daily aggregate AI token usage to a GitHub repository to light up your contribution graph and render a shareable SVG heatmap. Only numeric totals are uploaded — never prompts or file paths."))
                    .font(.system(size: 12))
                    .foregroundStyle(.white.opacity(0.66))
                    .fixedSize(horizontal: false, vertical: true)
            }

            VStack(alignment: .leading, spacing: 8) {
                Text(L10n.tr("Target repository (owner/repo)"))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.white.opacity(0.65))

                HStack(spacing: 8) {
                    TextField("username/ai-usage-grass", text: $grass.repository)
                        .textFieldStyle(.plain)
                        .font(.system(size: 13, design: .monospaced))
                        .foregroundStyle(.white.opacity(0.92))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .background(
                            RoundedRectangle(cornerRadius: 7)
                                .fill(.white.opacity(0.06))
                                .overlay {
                                    RoundedRectangle(cornerRadius: 7)
                                        .strokeBorder(
                                            grass.repository.isEmpty || grass.isConfigured
                                                ? .white.opacity(0.10)
                                                : IslandColor.alertRed.opacity(0.6),
                                            lineWidth: 0.7
                                        )
                                }
                        )

                    if grass.repositoryURL != nil {
                        PillButton(label: "Open") {
                            grass.openRepository()
                        }
                    }
                }

                HStack(spacing: 8) {
                    Picker("", selection: $newRepoPrivate) {
                        Text(L10n.tr("Private repo")).tag(true)
                        Text(L10n.tr("Public repo")).tag(false)
                    }
                    .labelsHidden()
                    .pickerStyle(.menu)
                    .fixedSize()

                    PillButton(
                        label: grass.isCreatingRepo ? "Creating…" : "Create repo via gh",
                        isLoading: grass.isCreatingRepo
                    ) {
                        grass.createRepository(isPrivate: newRepoPrivate)
                    }
                    .disabled(!grass.isConfigured || grass.isCreatingRepo || grass.isSyncing)

                    Spacer(minLength: 0)
                }
            }

            Divider().overlay(.white.opacity(0.08))

            VStack(alignment: .leading, spacing: 0) {
                SettingsRow(
                    title: "Commit style",
                    subtitle: grass.commitMode.subtitle
                ) {
                    SegmentedControl(
                        items: GitHubGrassCommitMode.allCases,
                        selected: $grass.commitMode,
                        label: \.label,
                        accessibilityPrefix: "GitHub grass commit style"
                    )
                }

                SettingsRow(
                    title: "Auto-sync hourly",
                    subtitle: "Automatically commit and push when today's token total grows."
                ) {
                    SettingsToggle(isOn: grass.autoSync) {
                        grass.autoSync.toggle()
                    }
                }

                SettingsRow(
                    title: "Include cost estimate",
                    subtitle: "Include estimated API-equivalent USD alongside token counts."
                ) {
                    SettingsToggle(isOn: grass.includeCostEstimate) {
                        grass.includeCostEstimate.toggle()
                    }
                }
            }

            Divider().overlay(.white.opacity(0.08))

            HStack(spacing: 10) {
                PillButton(
                    label: grass.isSyncing ? "Syncing…" : "Sync today",
                    isLoading: grass.isSyncing
                ) {
                    Task { await grass.syncNow(backfill: false) }
                }
                .disabled(!grass.isConfigured || grass.isSyncing)

                PillButton(
                    label: "Backfill history",
                    isLoading: grass.isSyncing
                ) {
                    Task { await grass.syncNow(backfill: true) }
                }
                .disabled(!grass.isConfigured || grass.isSyncing)
                .help("Creates dated commits for past active days in your usage ledger.")

                Spacer(minLength: 0)
            }

            statusLine
        }
        .padding(24)
        .task {
            grass.detectUsername()
        }
    }

    @ViewBuilder
    private var statusLine: some View {
        if let error = grass.lastError {
            Label(error, systemImage: "exclamationmark.triangle.fill")
                .font(.system(size: 11.5))
                .foregroundStyle(IslandColor.alertAmber)
                .fixedSize(horizontal: false, vertical: true)
        } else if let status = grass.lastStatusMessage {
            HStack(spacing: 6) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(Color(red: 0.22, green: 0.83, blue: 0.33))
                Text(status)
                    .foregroundStyle(.white.opacity(0.75))
                if let synced = grass.lastSyncedAt {
                    Text("·")
                        .foregroundStyle(.white.opacity(0.35))
                    Text(synced, style: .relative)
                        .foregroundStyle(.white.opacity(0.45))
                }
            }
            .font(.system(size: 11.5))
        } else {
            Text(L10n.tr("Tip: Enable \"Private contributions\" in your GitHub profile settings if using a private repo."))
                .font(.system(size: 11.5))
                .foregroundStyle(.white.opacity(0.45))
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

/// Compact button rendered in the Overview footer next to Share Usage.
struct GitHubGrassButton: View {
    @ObservedObject private var grass = GitHubGrassStore.shared

    var body: some View {
        Button {
            if grass.isConfigured {
                Task { await grass.syncNow(backfill: false) }
            } else {
                UserDefaults.standard.set("github", forKey: "Settings.activeTab")
                SettingsWindowController.shared.show()
            }
        } label: {
            HStack(spacing: 4) {
                if grass.isSyncing {
                    ProgressView()
                        .controlSize(.mini)
                        .scaleEffect(0.7)
                        .frame(width: 11, height: 11)
                } else {
                    Image(systemName: "square.grid.3x3.fill")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(
                            grass.lastError != nil
                                ? IslandColor.alertAmber
                                : grass.isConfigured
                                    ? Color(red: 0.22, green: 0.83, blue: 0.33)
                                    : .white.opacity(0.65)
                        )
                }
                Text(grass.isSyncing ? L10n.tr("Syncing…") : L10n.tr("GitHub Grass"))
                    .font(Typography.button)
                    .foregroundStyle(.white.opacity(0.72))
            }
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(grass.isSyncing)
        .help(grass.isConfigured
            ? "Sync daily token usage to \(grass.normalizedRepository)"
            : "Set up GitHub Token Grass sync in Settings → GitHub")
    }
}
