import SwiftUI
import UIKit

/// Guided one-time setup sheet supporting both:
/// 1. Zero-popup system triggers (Control Center / Back Tap / Action Button via `RefreshLocationServicesIntent` + `Open URL`)
/// 2. In-app 1-tap button bridge (`shortcuts://x-callback-url/run-shortcut` -> `Reloc Location Services`)
struct LocationShortcutSetupSheet: View {
    private enum SetupMode: String, CaseIterable, Identifiable {
        case silentGesture
        case inAppButton

        var id: String { rawValue }
    }

    @ObservedObject var viewModel: RelocViewModel
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var selectedMode: SetupMode = .silentGesture
    @State private var copiedURL = false
    @State private var copiedName = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker(L10n.tr("shortcut_bridge.mode.label"), selection: $selectedMode) {
                        Text(L10n.tr("shortcut_bridge.mode.silent")).tag(SetupMode.silentGesture)
                        Text(L10n.tr("shortcut_bridge.mode.in_app")).tag(SetupMode.inAppButton)
                    }
                    .pickerStyle(.segmented)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                }

                if selectedMode == .silentGesture {
                    silentGestureSections
                } else {
                    inAppButtonSections
                }

                if viewModel.locationShortcutMissingTriggered {
                    Section {
                        Button {
                            RelocTheme.hapticLight()
                            viewModel.startManualFallbackLocationRefresh()
                        } label: {
                            HStack {
                                Label {
                                    Text(L10n.tr("shortcut_bridge.manual_fallback.button"))
                                        .foregroundStyle(.primary)
                                } icon: {
                                    SettingsIconBadge(systemName: "gearshape.fill", color: .gray)
                                }
                                Spacer()
                                Image(systemName: "arrow.up.forward")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.tertiary)
                            }
                        }
                    } footer: {
                        Text(L10n.tr("shortcut_bridge.manual_fallback.footer"))
                    }
                }
            }
            .navigationTitle(L10n.tr("shortcut_bridge.nav_title"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(L10n.tr("common.close")) {
                        viewModel.locationShortcutMissingTriggered = false
                        dismiss()
                    }
                }
            }
            .onAppear {
                selectedMode = viewModel.locationShortcutMissingTriggered ? .inAppButton : .silentGesture
            }
        }
    }

    @ViewBuilder
    private var silentGestureSections: some View {
        Section {
            HStack(alignment: .top, spacing: 10) {
                SettingsIconBadge(systemName: "bolt.shield.fill", color: RelocTheme.emerald)
                VStack(alignment: .leading, spacing: 4) {
                    Text(L10n.tr("shortcut_bridge.silent.intro.title"))
                        .font(.subheadline.weight(.semibold))
                    Text(L10n.tr("shortcut_bridge.silent.intro.body"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 2)

            if !viewModel.canOpenShortcutsApp {
                reinstallShortcutsRow
            }
        }

        Section {
            Button {
                UIPasteboard.general.string = LocationServicesShortcutBridge.systemPrefsURLString
                RelocTheme.hapticLight()
                openCreateShortcut()
            } label: {
                HStack {
                    Label {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(L10n.tr("shortcut_bridge.silent.step1.title"))
                                .foregroundStyle(.primary)
                            Text(L10n.tr("shortcut_bridge.silent.step1.subtitle"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } icon: {
                        SettingsIconBadge(systemName: "1.circle.fill", color: .indigo)
                    }
                    Spacer()
                    Image(systemName: "arrow.up.forward")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
            }
            .disabled(!viewModel.canOpenShortcutsApp)

            HStack(alignment: .top, spacing: 10) {
                SettingsIconBadge(systemName: "2.circle.fill", color: RelocTheme.accent)
                VStack(alignment: .leading, spacing: 4) {
                    Text(L10n.tr("shortcut_bridge.silent.step2.title"))
                        .font(.subheadline.weight(.semibold))
                    Text(L10n.tr("shortcut_bridge.silent.step2.subtitle"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 2)

            HStack(alignment: .top, spacing: 10) {
                SettingsIconBadge(systemName: "3.circle.fill", color: .purple)
                VStack(alignment: .leading, spacing: 4) {
                    Text(L10n.tr("shortcut_bridge.silent.step3.title"))
                        .font(.subheadline.weight(.semibold))
                    Text(L10n.tr("shortcut_bridge.silent.step3.subtitle"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 2)

            Button {
                UIPasteboard.general.string = LocationServicesShortcutBridge.systemPrefsURLString
                RelocTheme.hapticSuccess()
                copiedURL = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
                    copiedURL = false
                }
            } label: {
                HStack {
                    Label {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(L10n.tr("settings.shortcuts.copy_prefs_title"))
                                .foregroundStyle(.primary)
                            Text(LocationServicesShortcutBridge.systemPrefsURLString)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                                .environment(\.layoutDirection, .leftToRight)
                        }
                    } icon: {
                        SettingsIconBadge(
                            systemName: copiedURL ? "checkmark" : "link",
                            color: copiedURL ? RelocTheme.emerald : .gray
                        )
                    }
                    Spacer()
                    if copiedURL {
                        Text(L10n.tr("settings.shortcuts.copied"))
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(RelocTheme.emerald)
                    } else {
                        Image(systemName: "doc.on.doc")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                }
            }
        } header: {
            Text(L10n.tr("shortcut_bridge.silent.steps.header"))
        } footer: {
            Text(L10n.tr("shortcut_bridge.silent.steps.footer"))
        }
    }

    @ViewBuilder
    private var inAppButtonSections: some View {
        Section {
            HStack(alignment: .top, spacing: 10) {
                SettingsIconBadge(
                    systemName: viewModel.locationShortcutMissingTriggered
                        ? "exclamationmark.triangle.fill"
                        : "arrow.up.forward.app.fill",
                    color: viewModel.locationShortcutMissingTriggered ? RelocTheme.amber : RelocTheme.accent
                )
                VStack(alignment: .leading, spacing: 4) {
                    Text(
                        viewModel.locationShortcutMissingTriggered
                            ? L10n.format("shortcut_bridge.missing.title", viewModel.effectiveLocationShortcutName)
                            : L10n.tr("shortcut_bridge.intro.title")
                    )
                    .font(.subheadline.weight(.semibold))
                    Text(
                        viewModel.locationShortcutMissingTriggered
                            ? L10n.tr("shortcut_bridge.missing.body")
                            : L10n.tr("shortcut_bridge.intro.body")
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 2)

            if !viewModel.canOpenShortcutsApp {
                reinstallShortcutsRow
            }
        }

        Section {
            Button {
                UIPasteboard.general.string = LocationServicesShortcutBridge.systemPrefsURLString
                RelocTheme.hapticSuccess()
                copiedURL = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
                    copiedURL = false
                }
            } label: {
                HStack {
                    Label {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(L10n.tr("shortcut_bridge.step1.title"))
                                .foregroundStyle(.primary)
                            Text(LocationServicesShortcutBridge.systemPrefsURLString)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                                .environment(\.layoutDirection, .leftToRight)
                        }
                    } icon: {
                        SettingsIconBadge(
                            systemName: copiedURL ? "checkmark" : "1.circle.fill",
                            color: copiedURL ? RelocTheme.emerald : RelocTheme.accent
                        )
                    }
                    Spacer()
                    if copiedURL || viewModel.locationShortcutMissingTriggered {
                        Text(L10n.tr("settings.shortcuts.copied"))
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(RelocTheme.emerald)
                    } else {
                        Image(systemName: "doc.on.doc")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                }
            }

            Button {
                UIPasteboard.general.string = viewModel.effectiveLocationShortcutName
                RelocTheme.hapticSuccess()
                copiedName = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.8) {
                    copiedName = false
                }
            } label: {
                HStack {
                    Label {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(L10n.tr("shortcut_bridge.step2.title"))
                                .foregroundStyle(.primary)
                            Text(viewModel.effectiveLocationShortcutName)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                                .environment(\.layoutDirection, .leftToRight)
                        }
                    } icon: {
                        SettingsIconBadge(
                            systemName: copiedName ? "checkmark" : "2.circle.fill",
                            color: copiedName ? RelocTheme.emerald : .orange
                        )
                    }
                    Spacer()
                    if copiedName {
                        Text(L10n.tr("settings.shortcuts.copied"))
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(RelocTheme.emerald)
                    } else {
                        Image(systemName: "doc.on.doc")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                }
            }

            HStack(spacing: 8) {
                Text(L10n.tr("shortcut_bridge.name.label"))
                TextField(
                    LocationServicesShortcutBridge.defaultShortcutName,
                    text: $viewModel.locationServicesShortcutName
                )
                .multilineTextAlignment(.trailing)
                .autocorrectionDisabled()
                .textInputAutocapitalization(.never)
                .environment(\.layoutDirection, .leftToRight)

                if viewModel.effectiveLocationShortcutName != LocationServicesShortcutBridge.defaultShortcutName {
                    Button {
                        RelocTheme.hapticLight()
                        viewModel.locationServicesShortcutName = LocationServicesShortcutBridge.defaultShortcutName
                    } label: {
                        Image(systemName: "arrow.counterclockwise.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.borderless)
                }
            }

            Button {
                UIPasteboard.general.string = LocationServicesShortcutBridge.systemPrefsURLString
                RelocTheme.hapticLight()
                openCreateShortcut()
            } label: {
                HStack {
                    Label {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(L10n.tr("shortcut_bridge.open_create"))
                                .foregroundStyle(.primary)
                            Text(L10n.tr("shortcut_bridge.open_create.subtitle"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    } icon: {
                        SettingsIconBadge(systemName: "3.circle.fill", color: .indigo)
                    }
                    Spacer()
                    Image(systemName: "arrow.up.forward")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
            }
            .disabled(!viewModel.canOpenShortcutsApp)

            Button {
                RelocTheme.hapticLight()
                viewModel.showLocationShortcutSetupSheet = false
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
                    viewModel.openLocationServicesSettings()
                }
            } label: {
                HStack {
                    Label {
                        Text(L10n.tr("shortcut_bridge.test_jump"))
                            .foregroundStyle(RelocTheme.emerald)
                            .fontWeight(.semibold)
                    } icon: {
                        SettingsIconBadge(systemName: "play.fill", color: RelocTheme.emerald)
                    }
                    Spacer()
                    Image(systemName: "chevron.forward")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
            }
            .disabled(!viewModel.canOpenShortcutsApp)
        } header: {
            Text(L10n.tr("shortcut_bridge.steps.header"))
        } footer: {
            Text(L10n.tr("shortcut_bridge.steps.footer"))
        }

        Section(L10n.tr("shortcut_bridge.pro_tip.header")) {
            Text(L10n.tr("shortcut_bridge.pro_tip.body"))
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.vertical, 2)
        }
    }

    private var reinstallShortcutsRow: some View {
        Button {
            RelocTheme.hapticLight()
            openURL(LocationServicesShortcutBridge.shortcutsAppStoreURL)
        } label: {
            HStack {
                Label {
                    Text(L10n.tr("shortcut_bridge.install_shortcuts"))
                        .foregroundStyle(.primary)
                } icon: {
                    SettingsIconBadge(systemName: "arrow.down.app.fill", color: .indigo)
                }
                Spacer()
                Image(systemName: "arrow.up.forward")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
        }
    }

    private func openCreateShortcut() {
        UIApplication.shared.open(LocationServicesShortcutBridge.createShortcutURL, options: [:]) { success in
            if !success {
                Task { @MainActor in
                    UIApplication.shared.open(LocationServicesShortcutBridge.shortcutsAppProbeURL)
                }
            }
        }
    }
}
