import SwiftUI
import Metal
import IOKit

struct MacProfile {
  let identifier: String
  let chip: String
  let memory: Int
  let gpu: String
  let cores: Int?
  let budget: UInt64
  var displayName = "This Mac"

  private static func productName() -> String {
    let product = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceNameMatching("product"))
    guard product != 0 else { return "This Mac" }
    defer { IOObjectRelease(product) }
    guard let data = IORegistryEntryCreateCFProperty(product, "product-name" as CFString, nil, 0)?
      .takeRetainedValue() as? Data else { return "This Mac" }
    let name = String(decoding: data.prefix { $0 != 0 }, as: UTF8.self)
      .components(separatedBy: " (").first ?? ""
    return name.isEmpty ? "This Mac" : name
  }

  static func detect() -> Self {
    func read(_ key: String) -> String {
      var size = 0
      guard sysctlbyname(key, nil, &size, nil, 0) == 0, size > 0 else { return "Unknown" }
      var data = [CChar](repeating: 0, count: size)
      guard sysctlbyname(key, &data, &size, nil, 0) == 0 else { return "Unknown" }
      return String(cString: data)
    }
    let metal = MTLCreateSystemDefaultDevice()
    var cores: Int?
    let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AGXAccelerator"))
    if service != 0 {
      defer { IOObjectRelease(service) }
      cores = (IORegistryEntryCreateCFProperty(service, "gpu-core-count" as CFString, nil, 0)?
        .takeRetainedValue() as? NSNumber)?.intValue
    }
    return Self(identifier: read("hw.model"), chip: read("machdep.cpu.brand_string"),
                memory: Int(ProcessInfo.processInfo.physicalMemory >> 30),
                gpu: metal?.name ?? "No Metal GPU", cores: cores,
                budget: metal?.recommendedMaxWorkingSetSize ?? 0, displayName: productName())
  }

  var summary: String {
    [chip, "\(memory) GB", cores.map { "\($0)-core GPU" } ?? gpu].joined(separator: "  ·  ")
  }
  // Reserve memory for macOS, vision features, KV cache and the shared speech engine.
  var recommendation: LiveModel? {
    guard chip.hasPrefix("Apple M"), memory >= 8, budget >= 5_000_000_000 else { return nil }
    if memory >= 32, budget >= 20_000_000_000, (cores ?? 10) >= 10 { return .moe }
    if memory >= 16, budget >= 9_000_000_000 { return .medium }
    return .small
  }
}

enum LiveModel: String, CaseIterable {
  case moe, medium, small
  var title: String {
    switch self {
    case .moe: "Gemma 4 26B (MoE)"
    case .medium: "Gemma 4 E4B"
    case .small: "Gemma 4 E2B"
    }
  }
  var files: ModelDownload {
    switch self {
    case .moe: .gemma26B
    case .medium: .gemmaE4B
    case .small: .gemmaE2B
    }
  }
  var description: String {
    switch self {
    case .moe: "For complex screen tasks. Uses Sidekick’s local speech engine for your voice. Choose E4B to include app audio."
    case .medium: "Balances memory and visual detail. Understands screen images and optional app audio together."
    case .small: "The smallest download. Understands screen images and optional app audio. Close heavy apps on 8 GB Macs."
    }
  }
}

@MainActor final class LocalModelManager: ObservableObject {
  let mac = MacProfile.detect()
  @Published private(set) var selection: LiveModel
  @Published private(set) var isReady = false
  @Published private(set) var busy = false
  @Published private(set) var progress: Double = 0
  @Published private(set) var message: String?
  private var task: Task<Void, Never>?
  private var token = UUID()
  var changed: (() -> Void)?
  @Published var specializePlans = UserDefaults.standard.bool(forKey: "liveSpecializePlans") {
    didSet { UserDefaults.standard.set(specializePlans, forKey: "liveSpecializePlans") }
  }
  var directory: URL { location(selection) }
  func location(_ model: LiveModel) -> URL {
    URL.applicationSupportDirectory.appending(path: "Sidekick/Models")
      .appending(path: model.files.repo).appending(path: model.files.revision)
  }
  var available: [LiveModel] {
    guard let best = mac.recommendation else { return [] }
    return Array(LiveModel.allCases.drop(while: { $0 != best }))
  }
  init() {
    let saved = LiveModel(rawValue: UserDefaults.standard.string(forKey: "liveMLX") ?? "")
    selection = mac.recommendation ?? .small
    if let saved, available.contains(saved) { selection = saved }
    refresh()
  }
  // Look for larger verified local models only on an explicitly opted-in
  // planning turn. Screen answers and direct commands never scan the disk.
  func planningModel() -> LiveModel {
    guard specializePlans else { return selection }
    for model in available.prefix(while: { $0 != selection }) {
      if model.files.isInstalled(at: location(model)) { return model }
    }
    return selection
  }
  /// Cheap enough to repeat before each use: the snapshot can be deleted while Sidekick runs.
  func refresh() {
    let ready = mac.recommendation != nil && selection.files.isInstalled(at: directory)
    if isReady != ready { isReady = ready }
  }
  func choose(_ value: LiveModel) {
    guard !busy, value != selection, available.contains(value) else { return }
    selection = value
    UserDefaults.standard.set(value.rawValue, forKey: "liveMLX")
    message = nil
    progress = 0
    refresh()
    changed?()
  }
  func pause() { task?.cancel() }
  func download() {
    guard !busy, !isReady, mac.recommendation != nil else { return }
    let id = UUID(), destination = directory, files = selection.files
    let log = Diagnostics.shared
    let trace = log.begin("Model download")
    log.event("Model", selection.title, id: trace)
    token = id
    progress = 0
    message = nil
    busy = true
    task = Task { [self] in
      defer { busy = false; task = nil; refresh() }
      do {
        try await files.install(to: destination) { [weak self] received, total in
          Task { @MainActor [weak self] in
            guard let self, self.busy, self.token == id else { return }
            self.progress = min(1, Double(received) / Double(max(1, total)))
          }
        }
        log.finish(trace, "Installed")
      } catch {
        let paused = Task.isCancelled
        let failure = error as NSError
        log.event("Download", "\(Int(progress * 100))% · \(failure.domain) \(failure.code)", id: trace, suspected: !paused)
        log.finish(trace, paused ? "Paused" : "Failed")
        message = Task.isCancelled ? "Paused. Resume whenever you’re ready." : error.localizedDescription
      }
    }
  }
}

struct MacSummary: View {
  @InterfaceColors private var scheme
  let mac: MacProfile

  var body: some View {
    HStack(spacing: 12) {
      Image(systemName: "cpu")
        .font(.system(size: 17, weight: .medium))
        .foregroundStyle(scheme.highlight)
        .frame(width: 36, height: 36)
        .background(scheme.wash, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .accessibilityHidden(true)
      VStack(alignment: .leading, spacing: 2) {
        Text(mac.displayName).font(.system(size: 14, weight: .semibold))
        Text(mac.summary).font(.system(size: 13)).foregroundStyle(scheme.detail)
      }.fixedSize(horizontal: false, vertical: true)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
    .accessibilityElement(children: .combine)
    .help(mac.identifier)
  }
}

struct LocalModelView: View {
  @InterfaceColors private var scheme
  @ObservedObject var manager: LocalModelManager
  private var model: LiveModel { manager.selection }
  private var size: String { String(format: "%.1f GB", Double(model.files.totalBytes) / 1e9) }

  var body: some View {
    Panel {
      VStack(alignment: .leading, spacing: 12) {
        MacSummary(mac: manager.mac)
        if let best = manager.mac.recommendation {
          VStack(spacing: 6) {
            ForEach(manager.available, id: \.self) { choice($0, best: $0 == best) }
          }
          .disabled(manager.busy)
          .accessibilityElement(children: .contain).accessibilityLabel("Local Live model")
          if model != best && manager.isReady {
            Toggle("Use a larger installed model for complex objective plans", isOn: $manager.specializePlans)
              .toggleStyle(SwitchStyle()).font(.system(size: 13))
              .help("Switching models can add startup time. No extra downloads.")
          }
          if manager.isReady {
            Label("Installed · Ready offline", systemImage: "checkmark.circle.fill")
              .font(.system(size: 13, weight: .semibold)).foregroundStyle(scheme.good)
          } else if manager.busy {
            ProgressView(value: manager.progress).tint(scheme.accent)
            HStack {
              Text(manager.progress >= 1 ? "Verifying files…" : "\(Int(manager.progress * 100))% of \(size)")
                .font(.system(size: 13)).monospacedDigit().foregroundStyle(scheme.detail)
              Spacer()
              Button("Pause") { manager.pause() }.buttonStyle(QuietButton())
            }
          } else {
            if let message = manager.message {
              Text(message).font(.system(size: 13)).foregroundStyle(scheme.detail)
            }
            HStack {
              Button { manager.download() } label: {
                Label(manager.message == nil ? "Download · \(size)" : "Resume download", systemImage: "arrow.down")
              }.buttonStyle(PrimaryButton())
              Spacer()
              Link("Gemma terms", destination: URL(string: "https://ai.google.dev/gemma/terms")!)
                .font(.system(size: 12, weight: .medium)).foregroundStyle(scheme.highlight)
            }
          }
        } else {
          Text("Local Live needs Apple silicon and enough Metal memory. You can still set up dictation.")
            .font(.system(size: 13)).foregroundStyle(scheme.detail)
        }
      }
    }.fixedSize(horizontal: false, vertical: true)
      .onAppear { manager.refresh() }
  }

  private func choice(_ option: LiveModel, best: Bool) -> some View {
    let selected = option == model
    return Button { if !selected { manager.choose(option) } } label: {
      HStack(alignment: .top, spacing: 10) {
        Image(systemName: selected ? "largecircle.fill.circle" : "circle")
          .font(.system(size: 15)).foregroundStyle(selected ? scheme.highlight : scheme.detail.opacity(0.6))
          .accessibilityHidden(true)
        VStack(alignment: .leading, spacing: 3) {
          HStack(spacing: 8) {
            Text(option.title).font(.system(size: 14, weight: .semibold))
            if best {
              Text("Recommended").font(.system(size: 11, weight: .semibold))
                .foregroundStyle(scheme.highlight)
            }
            Spacer(minLength: 4)
            Text(String(format: "%.1f GB", Double(option.files.totalBytes) / 1e9))
              .font(.system(size: 12, weight: .medium)).monospacedDigit().foregroundStyle(scheme.detail)
          }
          if selected {
            Text(option.description).font(.system(size: 13)).foregroundStyle(scheme.detail)
              .multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
          }
        }
      }
      .padding(.horizontal, 11).padding(.vertical, 9)
      .background(selected ? scheme.wash : .clear, in: RoundedRectangle(cornerRadius: 11, style: .continuous))
      .contentShape(Rectangle())
    }.buttonStyle(Pressable()).accessibilityAddTraits(selected ? .isSelected : [])
  }
}
