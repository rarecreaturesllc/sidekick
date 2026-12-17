import SwiftUI

struct HistoryPage: View {
  @InterfaceColors private var scheme
  @ObservedObject var history: History
  let session: Session

  var body: some View {
    VStack(alignment: .leading, spacing: 15) {
      HStack(alignment: .firstTextBaseline) {
        heading("History")
        Spacer()
        Button(role: .destructive) {
          history.clear()
        } label: {
          Label("Delete All", systemImage: "trash")
            .fontWeight(.medium).foregroundStyle(scheme.critical)
        }
        .buttonStyle(Pressable())
        .disabled(history.entries.isEmpty && history.problem == nil)
        .help("Delete every transcript immediately, including hidden search results.")
      }
      VStack(alignment: .leading, spacing: 8) {
        Text("Keep transcripts").font(.system(size: 14, weight: .semibold))
        Segments(options: Retention.allCases, selected: history.retention, choose: history.set) {
          Text($0.label)
        }
        Text("A shorter period deletes older transcripts immediately. Off clears all history.")
          .font(.callout).foregroundStyle(scheme.detail).lineSpacing(2)
          .fixedSize(horizontal: false, vertical: true)
      }
      if let problem = history.problem {
        Text(problem).foregroundStyle(scheme.critical).fixedSize(horizontal: false, vertical: true)
      }
      if history.entries.isEmpty {
        Divider()
        empty
      } else {
        Transcripts(history: history, session: session)
      }
    }.padding(.horizontal, 28).onAppear { history.expire() }
  }

  private var empty: some View {
    VStack(spacing: 9) {
      Spacer()
      CompanionFace().frame(width: 90, height: 90).background(
        Circle().fill(scheme.dark ? scheme.bright : .clear))
      Text(history.retention == .off ? "History is off" : "No transcripts yet")
        .font(.system(size: 17, weight: .bold, design: .rounded))
      Text(
        history.retention == .off
          ? "New dictations won’t appear here."
          : "Search and reuse your dictations here.\nSidekick never saves audio."
      ).foregroundStyle(scheme.detail).multilineTextAlignment(.center).lineSpacing(3)
      Spacer()
    }.frame(maxWidth: .infinity)
  }
}

private struct Transcripts: View {
  @InterfaceColors private var scheme
  @ObservedObject var history: History
  let session: Session
  @State private var query = ""
  @FocusState private var searching: Bool

  var body: some View {
    let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
    let matches =
      term.isEmpty
      ? history.entries
      : history.entries.filter {
        $0.text.localizedStandardContains(term)
      }
    VStack(spacing: 11) {
      HStack(spacing: 7) {
        Button {
          searching = true
        } label: {
          Image(systemName: "magnifyingglass")
        }
        .accessibilityLabel("Search transcripts").keyboardShortcut("f", modifiers: .command)
        TextField("Search transcripts", text: $query).textFieldStyle(.plain).focused($searching)
          .onExitCommand {
            if query.isEmpty { searching = false } else { query = "" }
          }
        if !query.isEmpty {
          Text("\(matches.count) of \(history.entries.count)")
            .font(.caption).monospacedDigit().foregroundStyle(scheme.detail)
          Button {
            query = ""
            searching = true
          } label: {
            Image(systemName: "xmark.circle.fill")
          }.accessibilityLabel("Clear search")
        }
      }
      .buttonStyle(Pressable()).padding(.horizontal, 10).frame(height: 33)
      .background(scheme.raised, in: RoundedRectangle(cornerRadius: 10))
      .overlay(
        RoundedRectangle(cornerRadius: 10).strokeBorder(
          searching ? scheme.highlight : scheme.hairline, lineWidth: searching ? 2 : 1))
      if matches.isEmpty {
        VStack(spacing: 9) {
          Spacer()
          Text("No matching transcripts").font(.headline)
          Button("Clear search") {
            query = ""
            searching = true
          }
          .buttonStyle(Pressable()).foregroundStyle(scheme.highlight)
          Spacer()
        }
      } else {
        ScrollView {
          LazyVStack(alignment: .leading, spacing: 10) {
            ForEach(matches) { entry in
              TranscriptRow(entry: entry, term: term, session: session) { history.remove(entry.id) }
              Divider()
            }
          }.padding(.bottom, 15)
        }.id(term)
      }
    }
  }
}

private struct TranscriptRow: View {
  @InterfaceColors private var scheme
  let entry: Entry
  let term: String
  let session: Session
  let remove: () -> Void
  @State private var expanded = false
  @State private var copied = false

  var body: some View {
    VStack(alignment: .leading, spacing: 5) {
      HStack(spacing: 6) {
        Text(entry.date.formatted(date: .abbreviated, time: .shortened))
          .font(.callout).foregroundStyle(scheme.detail)
        Spacer(minLength: 0)
        InsertButton(session: session, entry: entry)
        Button {
          let board = NSPasteboard.general
          board.prepareForNewContents(with: .currentHostOnly)
          if board.setString(entry.text, forType: .string) { copied = true }
        } label: {
          Image(systemName: copied ? "checkmark" : "doc.on.doc")
            .frame(width: 26, height: 26).contentShape(Rectangle())
        }
        .accessibilityLabel(copied ? "Copied" : "Copy transcript")
        .help(copied ? "Copied" : "Copy transcript")
        .task(id: copied) {
          guard copied else { return }
          try? await Task.sleep(for: .seconds(2))
          if !Task.isCancelled { copied = false }
        }
        Button(role: .destructive, action: remove) {
          Image(systemName: "trash").frame(width: 26, height: 26).contentShape(Rectangle())
        }.help("Delete transcript").accessibilityLabel("Delete transcript")
      }
      .buttonStyle(Pressable())
      transcript
        .font(.system(size: 14)).lineSpacing(2).textSelection(.enabled)
    }.accessibilityElement(children: .contain)
  }

  @ViewBuilder private var transcript: some View {
    let text = Text(entry.text).frame(maxWidth: .infinity, alignment: .leading)
    if expanded {
      text.fixedSize(horizontal: false, vertical: true)
      expandButton
    } else if !term.isEmpty, let match = entry.text.localizedStandardRange(of: term) {
      // Surface matches deep in a long recording without expanding every result.
      let prefix = entry.text[..<match.lowerBound].suffix(42)
      let suffix = entry.text[match.upperBound...].prefix(95)
      let clippedStart = prefix.startIndex > entry.text.startIndex
      let clippedEnd = suffix.endIndex < entry.text.endIndex
      let start = clippedStart ? prefix.firstIndex(where: \.isWhitespace) : nil
      let end = clippedEnd ? suffix.lastIndex(where: \.isWhitespace) : nil
      let before = prefix[(start ?? prefix.startIndex)...]
      let after = suffix[..<(end ?? suffix.endIndex)]
      var hit: AttributedString {
        var content = AttributedString(entry.text[match])
        content.backgroundColor = scheme.wash
        content.inlinePresentationIntent = .stronglyEmphasized
        return content
      }
      Text("\(clippedStart ? "…" : "")\(before)\(hit)\(after)\(clippedEnd ? "…" : "")")
        .fixedSize(horizontal: false, vertical: true)
      if clippedStart || clippedEnd { expandButton }
    } else {
      ViewThatFits(in: .vertical) {
        text.fixedSize(horizontal: false, vertical: true)
        VStack(alignment: .leading, spacing: 5) {
          text.lineLimit(3)
          expandButton
        }
      }.frame(maxHeight: 82).fixedSize(horizontal: false, vertical: true)
    }
  }

  private var expandButton: some View {
    Button(expanded ? "Show less" : "Show more") { expanded.toggle() }
      .buttonStyle(Pressable()).foregroundStyle(scheme.highlight)
      .font(.system(size: 12, weight: .semibold))
  }
}

// Keep session updates local to the action. Typing and filtering a long history
// should be independent of changes to the current dictation preview.
private struct InsertButton: View {
  @InterfaceColors private var scheme
  @ObservedObject var session: Session
  let entry: Entry

  var body: some View {
    Button {
      session.stageForInsertion(entry.text, entryID: entry.id)
    } label: {
      Label("Insert", systemImage: "character.cursor.ibeam")
        .font(.system(size: 12, weight: .semibold))
        .foregroundStyle(scheme.highlight)
        .padding(.horizontal, 9).frame(height: 26)
        .background(scheme.wash, in: Capsule()).contentShape(Capsule())
    }
    .disabled(session.busy)
    .help("Choose a text field to insert this transcript.")
    .accessibilityLabel("Insert transcript")
  }
}
