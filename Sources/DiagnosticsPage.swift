import SwiftUI
import UniformTypeIdentifiers

struct DiagnosticsPage: View {
  @InterfaceColors private var scheme
  @ObservedObject private var log = Diagnostics.shared
  @State private var filter = Filter.all
  @State private var confirmingClear = false
  @State private var exporting = false
  @State private var exportError: String?

  private enum Filter: String, CaseIterable {
    case all = "All", suspected = "Suspected", flagged = "Flagged"

    func matches(_ record: DiagnosticRecord) -> Bool {
      switch self {
      case .all: true
      case .suspected: record.suspected && !record.flagged
      case .flagged: record.flagged
      }
    }
  }

  var body: some View {
    let visible = log.records.filter(filter.matches)
    VStack(alignment: .leading, spacing: 0) {
      HStack {
        heading("Diagnostics")
        Spacer()
        Button(action: export) {
          Label(exporting ? "Saving…" : "Export All…", systemImage: "square.and.arrow.up")
        }
        .buttonStyle(QuietButton()).disabled(log.records.isEmpty || exporting)
      }.padding(.top, 34).padding(.bottom, 16)
      Panel(padding: 0) {
        VStack(alignment: .leading, spacing: 0) {
          Toggle(isOn: $log.enabled) { Text("Keep a rolling 24-hour log").font(.system(size: 14, weight: .medium)) }
            .toggleStyle(SwitchStyle(symbol: "clock")).frame(minHeight: 42)
          RowDivider(inset: 32)
          Toggle(isOn: $log.includeText) {
            Text("Include dictation and Live request text").font(.system(size: 14, weight: .medium))
          }
          .toggleStyle(SwitchStyle(symbol: "text.quote")).frame(minHeight: 42).disabled(!log.enabled)
        }.padding(.horizontal, 16).padding(.vertical, 3)
      }
      VStack(alignment: .leading, spacing: 6) {
        Text("Logs stay on this Mac. Flagged tasks stay until deleted. Saved text may be sensitive. Turning off logging keeps existing reports.")
        Text("Double-click Orb or Pip to flag the last task, or press ⇧⌘F12 if available.")
      }
      .font(.system(size: 13)).foregroundStyle(scheme.detail).lineSpacing(1)
      .fixedSize(horizontal: false, vertical: true).padding(.horizontal, 4).padding(.top, 10)
      if let message = log.lastError {
        Text(message).foregroundStyle(scheme.critical).lineLimit(2).help(message).padding(.top, 8)
      }
      Segments(options: Filter.allCases, selected: filter, choose: { filter = $0 }) {
        Text($0.rawValue)
      }.padding(.top, 18).padding(.bottom, 8)
      if visible.isEmpty {
        VStack(spacing: 8) {
          Image(systemName: filter == .flagged ? "flag" : "waveform.path.ecg")
            .font(.system(size: 24, weight: .medium)).foregroundStyle(scheme.highlight).accessibilityHidden(true)
          Text(filter == .all ? "No activity recorded yet" : "No \(filter.rawValue.lowercased()) tasks")
            .font(.system(size: 14, weight: .medium)).foregroundStyle(scheme.detail)
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
      } else {
        ScrollView {
          LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(visible) { record in
              DiagnosticRow(record: record) {
                log.flag(record.id)
                if filter == .suspected { filter = .flagged }
              }.padding(.vertical, 10).padding(.horizontal, 4)
              if record.id != visible.last?.id { RowDivider() }
            }
          }
        }.id(filter)
      }
      HStack {
        Text("\(visible.count) of \(log.records.count) tasks")
          .font(.system(size: 13)).monospacedDigit().foregroundStyle(scheme.detail)
        Spacer()
        Button("Delete All…", role: .destructive) { confirmingClear = true }
          .buttonStyle(QuietButton(critical: true)).disabled(log.records.isEmpty)
      }.padding(.top, 8).padding(.bottom, 20)
    }
    .padding(.horizontal, Metrics.margin)
    .alert("Delete all diagnostics?", isPresented: $confirmingClear) {
      Button("Delete All", role: .destructive) { log.clear() }
      Button("Cancel", role: .cancel) {}
    } message: {
      Text("This removes all local tasks, including flagged issues and notes. Exported ZIP files are kept.")
    }
    .alert("Couldn’t export diagnostics", isPresented: Binding(
      get: { exportError != nil }, set: { if !$0 { exportError = nil } }
    )) {
      Button("OK", role: .cancel) {}
    } message: { Text(exportError ?? "") }
  }

  private func export() {
    let panel = NSSavePanel()
    panel.allowedContentTypes = [.zip]
    panel.nameFieldStringValue = "Sidekick-Diagnostics-\(Date.now.ISO8601Format().prefix(10)).zip"
    panel.message = "Save all tasks, including notes and any retained text. Review the ZIP before sharing it."
    panel.prompt = "Export"
    panel.begin { result in
      guard result == .OK, let url = panel.url else { return }
      exporting = true
      Task { @MainActor in
        defer { exporting = false }
        do {
          try await log.export(to: url)
          NSWorkspace.shared.activateFileViewerSelecting([url])
        } catch {
          exportError = error.localizedDescription
        }
      }
    }
  }
}

private struct DiagnosticRow: View {
  @InterfaceColors private var scheme
  let record: DiagnosticRecord
  let flag: () -> Void
  @State private var expanded = false
  @State private var editing = false
  @State private var category = ""
  @State private var note = ""
  @State private var confirmingDelete = false

  var body: some View {
    VStack(alignment: .leading, spacing: 6) {
      HStack {
        Button { expanded.toggle() } label: {
          HStack(spacing: 6) {
            Image(systemName: expanded ? "chevron.down" : "chevron.right").frame(width: 12)
            VStack(alignment: .leading, spacing: 2) {
              Text(record.mode).fontWeight(.semibold)
              Text(record.started.formatted(date: .abbreviated, time: .standard))
                .font(.caption).foregroundStyle(scheme.detail)
            }
          }.contentShape(Rectangle())
        }.accessibilityHint("Toggle activity details")
        Spacer()
        if record.flagged {
          Label("Flagged", systemImage: "flag.fill").foregroundStyle(scheme.highlight)
        } else {
          if record.suspected { Text("Suspected").foregroundStyle(scheme.critical) }
          Button(action: flag) { Label("Flag", systemImage: "flag") }.foregroundStyle(scheme.highlight)
        }
        Button(role: .destructive) { confirmingDelete = true } label: {
          Image(systemName: "trash").frame(width: 24, height: 24)
        }.accessibilityLabel("Delete task")
      }.buttonStyle(Pressable())
      if !record.outcome.isEmpty { Text(record.outcome).font(.callout).foregroundStyle(scheme.detail) }
      if record.flagged { feedback }
      if expanded {
        VStack(alignment: .leading, spacing: 6) {
          ForEach(record.events.indices, id: \.self) { index in
            let event = record.events[index]
            VStack(alignment: .leading, spacing: 2) {
              HStack(alignment: .firstTextBaseline) {
                Text(event.date.formatted(date: .omitted, time: .standard)).monospacedDigit()
                Text(event.stage).fontWeight(.medium)
                  .foregroundStyle(event.suspected ? scheme.critical : scheme.text)
              }.font(.caption)
              if !event.detail.isEmpty { Text(event.detail).font(.callout).textSelection(.enabled) }
            }
          }
        }.frame(maxWidth: .infinity, alignment: .leading).padding(10)
          .background(scheme.wash, in: RoundedRectangle(cornerRadius: 10))
      }
    }
    .alert("Delete this task and its notes?", isPresented: $confirmingDelete) {
      Button("Delete", role: .destructive) { Diagnostics.shared.delete(record.id) }
      Button("Cancel", role: .cancel) {}
    }
  }

  @ViewBuilder private var feedback: some View {
    if editing {
      Picker("Issue", selection: $category) {
        Text("Unspecified").tag("")
        ForEach(diagnosticCategories, id: \.self) { Text($0).tag($0) }
      }
      TextField("What went wrong? (optional)", text: $note, axis: .vertical)
        .lineLimit(1...4).fieldChrome()
      HStack {
        Button("Save") {
          Diagnostics.shared.feedback(record.id, category: category, note: note)
          editing = false
        }
        Button("Cancel") { editing = false }
      }.buttonStyle(QuietButton(height: 28))
    } else {
      HStack {
        if !record.category.isEmpty { Text(record.category).fontWeight(.medium) }
        Button(record.note.isEmpty && record.category.isEmpty ? "Add feedback…" : "Edit feedback…") {
          category = record.category
          note = record.note
          editing = true
        }.buttonStyle(Pressable()).foregroundStyle(scheme.highlight)
      }
      if !record.note.isEmpty { Text(record.note).font(.callout).textSelection(.enabled) }
    }
  }
}
