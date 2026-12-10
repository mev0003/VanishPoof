import SwiftUI
import UniformTypeIdentifiers

struct SettingsView: View {
    @Environment(SpoofingState.self) private var state
    @Environment(PairingManager.self) private var pairing

    @State private var showPairingImporter = false
    @State private var importErrorMessage: String?
    @State private var logEntries: [DiagEntry] = []
    @State private var copiedLogs = false

    private let logRefreshTimer = Timer.publish(every: 2.0, on: .main, in: .common).autoconnect()

    var body: some View {
        NavigationStack {
            Form {
                pairingSection
                tunnelSection
                safetySection
                diagnosticsSection
            }
            .navigationTitle("Settings")
            .onAppear {
                pairing.refreshStatus()
                reloadLogs()
            }
            .onReceive(logRefreshTimer) { _ in
                reloadLogs()
            }
            .fileImporter(
                isPresented: $showPairingImporter,
                allowedContentTypes: [.propertyList, .xml, .data],
                allowsMultipleSelection: false
            ) { result in
                handleImportResult(result)
            }
            .alert("Pairing Import Error", isPresented: Binding(
                get: { importErrorMessage != nil },
                set: { if !$0 { importErrorMessage = nil } }
            )) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(importErrorMessage ?? "")
            }
        }
    }

    // MARK: - Pairing Section

    private var pairingSection: some View {
        Section {
            HStack(spacing: 12) {
                Image(systemName: pairingIcon)
                    .font(.title2)
                    .foregroundStyle(pairingColor)

                VStack(alignment: .leading, spacing: 3) {
                    Text(pairingTitle)
                        .font(.subheadline.weight(.semibold))
                    Text(pairingSubtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.vertical, 4)

            Button {
                showPairingImporter = true
            } label: {
                Label("Import pair_record.plist", systemImage: "doc.badge.plus")
            }

            if pairing.isReady {
                Button(role: .destructive) {
                    pairing.removePairingFile()
                } label: {
                    Label("Remove Pairing File", systemImage: "trash")
                }
            }
        } header: {
            Text("Device Pairing (iOS 17.4+ RSD)")
        } footer: {
            Text("Import your device's pair_record.plist and ensure LocalDevVPN (or another local loopback tunnel) is active before starting simulation.")
        }
    }

    private var pairingIcon: String {
        switch pairing.status {
        case .missing: return "key.slash"
        case .valid: return "checkmark.seal.fill"
        case .invalid: return "exclamationmark.triangle.fill"
        }
    }

    private var pairingColor: Color {
        switch pairing.status {
        case .missing: return .orange
        case .valid: return .green
        case .invalid: return .red
        }
    }

    private var pairingTitle: String {
        switch pairing.status {
        case .missing: return "Pairing File Not Imported"
        case .valid: return "Pairing Record Valid"
        case .invalid: return "Invalid Pairing File"
        }
    }

    private var pairingSubtitle: String {
        switch pairing.status {
        case .missing:
            return "Required for untethered DVT LocationSimulation."
        case .valid(let summary):
            return "UDID: \(summary.udid) • \(summary.fileSizeBytes) bytes"
        case .invalid(let reason):
            return reason
        }
    }

    // MARK: - Loopback Tunnel Section

    private var tunnelSection: some View {
        Section {
            HStack {
                Text("Loopback Device IP")
                Spacer()
                TextField(
                    DVTLocationService.defaultLoopbackAddress,
                    text: Binding(
                        get: { state.loopbackDeviceIP },
                        set: { state.updateLoopbackDeviceIP($0) }
                    )
                )
                .multilineTextAlignment(.trailing)
                .keyboardType(.numbersAndPunctuation)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .monospacedDigit()
            }

            if state.loopbackDeviceIP.trimmingCharacters(in: .whitespacesAndNewlines) != DVTLocationService.defaultLoopbackAddress {
                Button("Reset to Default (\(DVTLocationService.defaultLoopbackAddress))") {
                    state.updateLoopbackDeviceIP(DVTLocationService.defaultLoopbackAddress)
                }
                .font(.caption)
            }
        } header: {
            Text("Loopback Tunnel")
        } footer: {
            Text("IP address exposed by LocalDevVPN or StosVPN (defaults to \(DVTLocationService.defaultLoopbackAddress)). Leave blank to use the default.")
        }
    }

    // MARK: - Killswitch & Reset Section

    private var safetySection: some View {
        Section {
            Picker("Auto-Stop Killswitch", selection: Binding(
                get: { state.killswitchDuration },
                set: { state.updateKillswitch($0) }
            )) {
                ForEach(KillswitchDuration.allCases) { duration in
                    Text(duration.displayName).tag(duration)
                }
            }

            if let expiresAt = state.killswitchExpiresAt, state.status.isActive {
                HStack {
                    Text("Auto-stop at")
                    Spacer()
                    Text(expiresAt, style: .time)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }

            Button(role: .destructive) {
                Task { await state.resetToRealGPS() }
            } label: {
                Label("Reset to Real GPS", systemImage: "location.slash.fill")
                    .frame(maxWidth: .infinity, alignment: .center)
            }
        } header: {
            Text("Safety & Recovery")
        } footer: {
            Text("Calls stopLocationSimulation and disconnects the DVT session so iOS reverts to real hardware GPS.")
        }
    }

    // MARK: - Diagnostics Section

    private var diagnosticsSection: some View {
        Section {
            HStack {
                Button {
                    reloadLogs()
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button {
                    UIPasteboard.general.string = DiagLog.shared.exportText()
                    copiedLogs = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                        copiedLogs = false
                    }
                } label: {
                    Label(copiedLogs ? "Copied" : "Copy", systemImage: "doc.on.doc")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Spacer()

                Button(role: .destructive) {
                    DiagLog.shared.clear()
                    reloadLogs()
                } label: {
                    Label("Clear", systemImage: "trash")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            if logEntries.isEmpty {
                Text("No diagnostic entries recorded yet.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(logEntries.reversed()) { entry in
                            Text(entry.formattedLine)
                                .font(.system(.caption2, design: .monospaced))
                                .foregroundStyle(color(for: entry.level))
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                .frame(minHeight: 160, maxHeight: 280)
            }
        } header: {
            Text("Live Diagnostic Log (\(logEntries.count))")
        }
    }

    private func color(for level: DiagEntry.Level) -> Color {
        switch level {
        case .debug: return .secondary
        case .info: return .primary
        case .warning: return .orange
        case .error: return .red
        }
    }

    private func reloadLogs() {
        logEntries = DiagLog.shared.readAll()
    }

    private func handleImportResult(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard let url = urls.first else { return }
            do {
                try pairing.importPairingFile(from: url)
                reloadLogs()
            } catch {
                importErrorMessage = error.localizedDescription
            }
        case .failure(let error):
            importErrorMessage = error.localizedDescription
        }
    }
}
