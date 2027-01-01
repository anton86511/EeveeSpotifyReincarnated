import Combine
import CoreML
import EeveeSpotifyC
import SwiftUI
import UniformTypeIdentifiers

@available(iOS 16.0, *)
struct LiveInstrumentalSettingsView: View {
    @ObservedObject private var player = LiveInstrumentalSettings.shared
    @State private var choosingModel = false

    var body: some View {
        List {
            Section(footer: Text(player.mode.help.localized)) {
                Picker("instrumental_mode".localized, selection: $player.mode) {
                    ForEach(InstrumentalMode.supportedCases, id: \.self) { mode in
                        Text(mode.title.localized).tag(mode)
                    }
                }
                .disabled(player.enabled || player.busy)
                Toggle("instrumental_title".localized, isOn: Binding(
                    get: { player.enabled },
                    set: player.setEnabled
                ))
                .disabled(!player.canToggle)
                TimelineView(.periodic(from: .now, by: 0.5)) { _ in
                    Text(player.status.localized)
                        .foregroundColor(.secondary)
                }
            }
            if player.mode != .immediate {
                Section(footer: Text(player.computeMode.help.localized)) {
                    Picker("instrumental_compute_mode".localized, selection: $player.computeMode) {
                        ForEach(InstrumentalComputeMode.allCases, id: \.self) { mode in
                            Text(mode.title.localized).tag(mode)
                        }
                    }
                    .disabled(player.enabled || player.busy)
                }
            }
            if player.mode != .immediate && !player.hasBundledModel {
                Button("instrumental_import".localized) { choosingModel = true }
                    .disabled(player.enabled || player.busy)
            }
        }
        .eeveeSettingsStyle()
        .fileImporter(isPresented: $choosingModel, allowedContentTypes: [
            UTType(importedAs: "com.apple.coreml.mlpackage", conformingTo: .package), .package, .folder
        ]) { result in
            if case let .success(url) = result { player.importModel(url) }
        }
    }
}

enum InstrumentalMode: String, CaseIterable {
    case immediate, hq4, melBand

    static var supportedCases: [Self] {
        if #available(iOS 18.0, *), Bundle.main.url(forResource: "MelBandRoFormer2s", withExtension: "mlmodelc") != nil { return allCases }
        return [.immediate, .hq4]
    }

    var modelName: String? {
        switch self {
        case .immediate: return nil
        case .hq4: return "InstHQ4"
        case .melBand: return "MelBandRoFormer2s"
        }
    }

    var missingModelMessage: String {
        self == .melBand ? "instrumental_melBand_needs_model" : "instrumental_needs_model"
    }

    var modelErrorMessage: String {
        self == .melBand ? "instrumental_melBand_model_error" : "instrumental_model_error"
    }

    var title: String { "instrumental_mode_\(rawValue)" }
    var help: String {
        switch self {
        case .immediate: return "instrumental_immediate_help"
        case .hq4: return "instrumental_buffer_help"
        case .melBand: return "instrumental_melBand_help"
        }
    }
}

enum InstrumentalComputeMode: String, CaseIterable {
    case cpuOnly, gpuPreferred, cpuAndGPU

    var title: String { "instrumental_compute_\(rawValue)" }
    var help: String { "\(title)_help" }
}

@available(iOS 16.0, *)
func restoreLiveInstrumentalAtLaunch() {
    LiveInstrumentalSettings.shared.restore()
}

@available(iOS 16.0, *)
final class LiveInstrumentalSettings: ObservableObject {
    // Keep the playback effect active when the user closes settings.
    static let shared = LiveInstrumentalSettings()
    private let worker = LiveInstrumentalWorker()
    private let defaults = UserDefaults.standard
    private static let modeKey = "eevee.liveInstrumental.mode"
    private static let computeModeKey = "eevee.liveInstrumental.computeMode"
    private let enabledKey = "eevee.liveInstrumental.enabled"
    @Published var mode: InstrumentalMode {
        didSet {
            message = nil
            defaults.set(mode.rawValue, forKey: Self.modeKey)
        }
    }
    @Published var computeMode: InstrumentalComputeMode {
        didSet {
            message = nil
            defaults.set(computeMode.rawValue, forKey: Self.computeModeKey)
        }
    }
    @Published private(set) var enabled = false
    @Published private(set) var busy = false
    @Published private var message: String?

    private init() {
        let defaults = UserDefaults.standard
        let savedMode = InstrumentalMode(rawValue: defaults.string(forKey: Self.modeKey) ?? "")
        mode = InstrumentalMode.supportedCases.first { $0 == savedMode } ?? .immediate
        computeMode = defaults.string(forKey: Self.computeModeKey)
            .flatMap(InstrumentalComputeMode.init(rawValue:)) ?? .cpuAndGPU
    }

    func restore() {
        guard defaults.bool(forKey: enabledKey), EeveeInstrumentalAvailable() else { return }
        setEnabled(true)
    }
    var hasBundledModel: Bool { bundledModel != nil }

    private var bundledModel: URL? {
        guard let name = mode.modelName else { return nil }
        return Bundle.main.url(forResource: name, withExtension: "mlmodelc")
    }

    private var storedModel: URL? {
        guard let name = mode.modelName else { return nil }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("LiveInstrumental", isDirectory: true)
            .appendingPathComponent("\(name).mlmodelc", isDirectory: true)
    }

    var modelURL: URL? {
        if let bundledModel = bundledModel { return bundledModel }
        guard let storedModel = storedModel, FileManager.default.fileExists(atPath: storedModel.path) else { return nil }
        return storedModel
    }

    var canToggle: Bool {
        !busy && (enabled || mode == .immediate || modelURL != nil)
    }

    var status: String {
        if let message = message { return message }
        if busy { return "instrumental_loading" }
        if mode != .immediate && modelURL == nil { return mode.missingModelMessage }
        if !enabled { return "instrumental_off" }
        switch EeveeInstrumentalStatus() {
        case 2: return "instrumental_playing"
        case 3:
            return computeMode == .gpuPreferred ? "instrumental_compute_gpuPreferred_dry" : "instrumental_dry"
        case 4: return "instrumental_unsupported_audio"
        case 5: return "instrumental_immediate_playing"
        default: return mode == .immediate ? "instrumental_immediate_waiting" : "instrumental_waiting"
        }
    }

    func setEnabled(_ enable: Bool) {
        guard canToggle, enable != enabled else { return }
        message = nil
        if !enable {
            worker.stop()
            enabled = false
            defaults.set(false, forKey: enabledKey)
            return
        }
        if mode == .immediate {
            enabled = EeveeInstrumentalEnableImmediate()
            defaults.set(enabled, forKey: enabledKey)
            if !enabled { message = "instrumental_unsupported_audio" }
            return
        }
        guard let modelURL = modelURL else { return }
        busy = true
        let selectedMode = mode
        worker.start(url: modelURL, mode: selectedMode, computeMode: computeMode) { started in
            DispatchQueue.main.async {
                self.busy = false
                self.enabled = started
                self.defaults.set(started, forKey: self.enabledKey)
                if !started { self.message = selectedMode.modelErrorMessage }
            }
        }
    }

    func importModel(_ url: URL) {
        let selectedMode = mode
        guard let destination = storedModel, url.pathExtension.lowercased() == "mlpackage" else {
            message = selectedMode.missingModelMessage
            return
        }
        message = nil
        busy = true
        DispatchQueue.global(qos: .userInitiated).async {
            let access = url.startAccessingSecurityScopedResource()
            defer { if access { url.stopAccessingSecurityScopedResource() } }
            do {
                let compiled = try MLModel.compileModel(at: url)
                let files = FileManager.default
                defer { try? files.removeItem(at: compiled) }
                _ = try InstrumentalModel(url: compiled, mode: selectedMode, computeMode: .cpuOnly)
                try files.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                if files.fileExists(atPath: destination.path) {
                    _ = try files.replaceItemAt(destination, withItemAt: compiled)
                } else {
                    try files.moveItem(at: compiled, to: destination)
                }
                DispatchQueue.main.async { self.busy = false }
            } catch {
                DispatchQueue.main.async {
                    self.busy = false
                    self.message = selectedMode.modelErrorMessage
                }
            }
        }
    }
}
