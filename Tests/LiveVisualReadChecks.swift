// swiftc -O -parse-as-library Sources/{LiveNativeCatalog,LiveVisualRead}.swift Tests/LiveVisualReadChecks.swift -o .build/visual-read-check
import AppKit

@main enum LiveVisualReadChecks {
  static func fixture() -> Data {
    let image = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1280, pixelsHigh: 720,
      bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
      colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: image)
    NSColor.white.setFill()
    NSRect(x: 0, y: 0, width: 1280, height: 720).fill()
    ("HELLO WORLD" as NSString).draw(at: NSPoint(x: 60, y: 560),
      withAttributes: [.font: NSFont.systemFont(ofSize: 48), .foregroundColor: NSColor.black])
    NSGraphicsContext.restoreGraphicsState()
    return image.representation(using: .jpeg, properties: [.compressionFactor: 0.85])!
  }

  static func page(_ lines: [String]) -> Data {
    let image = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 1920, pixelsHigh: 1200,
      bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
      colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: image)
    NSColor.white.setFill()
    NSRect(x: 0, y: 0, width: 1920, height: 1200).fill()
    for (i, line) in lines.enumerated() {
      (line as NSString).draw(at: NSPoint(x: 60, y: 1160 - i * 28),
        withAttributes: [.font: NSFont.systemFont(ofSize: 17), .foregroundColor: NSColor.black])
    }
    NSGraphicsContext.restoreGraphicsState()
    return image.representation(using: .jpeg, properties: [.compressionFactor: 0.84])!
  }

  static func main() async {
    typealias Read = LiveVisualRead
    // A stalled or empty accurate read gives way to the fast one, on time.
    func line(_ text: String) -> [Read.Line] { [Read.Line(string: text, confidence: 1)] }
    func race(_ wait: Double, _ accurate: [Read.Line], _ fast: [Read.Line]) -> (String?, Bool, Double) {
      let start = ProcessInfo.processInfo.systemUptime
      let result = Read.recognize(within: 0.4, accurate: { Thread.sleep(forTimeInterval: wait); return accurate }, fast: { fast })
      return (result.lines.first?.string, result.quick, ProcessInfo.processInfo.systemUptime - start)
    }
    let prompt = race(0, line("accurate"), line("fast"))
    precondition(prompt.0 == "accurate" && !prompt.1)
    let empty0 = race(0, [], line("fast"))
    precondition(empty0.0 == "fast" && empty0.1)
    let stalled = race(3, line("accurate"), line("fast"))
    precondition(stalled.0 == "fast" && stalled.1 && stalled.2 < 2, "Waited \(stalled.2) s")
    // The stalled read still holds the queue: no pile-up, same answer in time.
    let behind = race(0, line("accurate"), line("fast"))
    precondition(behind.0 == "fast" && behind.1 && behind.2 < 2)
    let neither = race(0, [], [])
    precondition(neither.0 == nil)
    let cold = ProcessInfo.processInfo.systemUptime
    await Read.warm()
    print("Accurate reader loaded in", Int((ProcessInfo.processInfo.systemUptime - cold) * 1000), "ms")
    Read.patience = 60 // the texts below are exact, on a Mac of any load
    // Apple's reader can drop a space, or read 0 as O, more so on a virtual Mac.
    // Every line must be right apart from those two.
    func tight(_ text: String) -> String { text.replacingOccurrences(of: " ", with: "").replacingOccurrences(of: "O", with: "0") }
    // An ordinary full page: more than 20 lines, digits next to letters.
    let short = (0..<30).map { "Row \($0): order 48\($0) ships on Tuesday" }
    let whole = await Read.inspect("Can you please read the screen?", image: page(short), pid: nil)
    precondition(whole.answer.map(tight) == tight(short.joined(separator: "\n")), "Page read \(whole.answer ?? "nil")")
    let long = (0..<40).map { "Row \($0): the quick brown fox jumps over the lazy dog, order 48\($0) ships on Tuesday" }
    let cut = await Read.inspect("Read my screen, please", image: page(long), pid: nil)
    // The exact text is checked above. Here: it starts at the top and says it was cut.
    precondition(cut.answer.map { tight($0).hasPrefix(tight("Row 0:")) && $0.contains(" more lines.") } == true,
      "Long page read \(cut.answer ?? "nil")")
    // A question about moving something, or about a window, is not a display crop.
    for query in ["How do I move this window to the right half of the screen?", "what is next to the button in the top left",
                  "What's in the top left of this window?"] {
      let none = await Read.inspect(query, image: fixture(), pid: nil)
      precondition(none.detail == nil && none.answer == nil, query)
    }
    precondition(Read.region("read the text from the top left", width: 1280, height: 720) != nil)
    // Second display, left of and above the main one, at 2x scale down to 1920 wide.
    let area = CGRect(x: -2560, y: -200, width: 2560, height: 1440)
    precondition(Read.pixels(CGRect(x: -2560, y: -200, width: 1280, height: 720), in: area, width: 1920, height: 1080)
      == CGRect(x: 0, y: 0, width: 960, height: 540))
    precondition(Read.pixels(CGRect(x: -640, y: 520, width: 1280, height: 1440), in: area, width: 1920, height: 1080)
      == CGRect(x: 1440, y: 540, width: 480, height: 540))
    precondition(Read.pixels(CGRect(x: 100, y: 0, width: 800, height: 600), in: area, width: 1920, height: 1080) == nil)
    precondition(Read.intent(Read.normalized(" What app   am I USING? ")) == .app)
    precondition(Read.intent(Read.normalized("Read the focused button.")) == .button)
    for query in ["Read the text and explain it", "Read the button", "Read my password", "Click this",
                  "Translate the text", "What app am I using for coding?"] {
      precondition(Read.intent(Read.normalized(query)) == .model)
    }
    for query in ["left", "compare top right and bottom left", "top right or upper left", "bottom"] {
      precondition(Read.region(query, width: 1280, height: 720) == nil)
    }
    precondition(Read.region("bottom-right", width: 1280, height: 720) == CGRect(x: 512, y: 288, width: 768, height: 432))
    for query in ["notification center", "left sidebar or right half", "all the top bar",
                  "top left compared with bottom right", "left half except the top bar", "right click"] {
      precondition(Read.region(query, width: 1280, height: 720) == nil)
    }
    precondition(Read.region("left half", width: Int.max, height: 720) == nil)
    precondition(Read.region("right half", width: 1280, height: 0) == nil)
    precondition(Read.region("right sidebar", width: 1280, height: 720) == CGRect(x: 853, y: 0, width: 427, height: 720))
    precondition(Read.region("bottom bar", width: 1280, height: 720) == CGRect(x: 0, y: 576, width: 1280, height: 144))
    precondition(Read.region("what's in the center of my screen", width: 1280, height: 720)
      == CGRect(x: 320, y: 180, width: 640, height: 360))
    let jpeg = fixture()
    for query in ["Read the left sidebar", "Read the text in the upper-left corner",
                  "Read the text on the left half of the screen", "Read the top third"] {
      let local = await Read.inspect(query, image: jpeg, pid: nil)
      precondition(local.answer == "HELLO WORLD" && local.detail == nil, query)
    }
    let right = await Read.inspect("What's on the right half?", image: jpeg, pid: nil)
    let rightImage = NSBitmapImageRep(data: right.detail!)!
    precondition(rightImage.pixelsWide == 640 && rightImage.pixelsHigh == 720)
    let empty = await Read.inspect("Read the text", image: right.detail!, pid: nil)
    precondition(empty.answer == nil)
    for query in ["Which button is focused?", "What app is this?", "Explain this", "What changed?"] {
      let result = await Read.inspect(query, image: jpeg, pid: nil)
      precondition(result.answer == nil && result.detail == nil)
    }
    let failed = await Read.inspect("Read the screen", image: Data([0, 1]), pid: nil)
    precondition(failed.answer == nil)
    let detail = await Read.inspect("What's in the upper-left corner?", image: jpeg, pid: nil)
    let opposite = await Read.inspect("What's in the lower-right corner?", image: jpeg, pid: nil)
    let cornerText = await Read.inspect("Read the text in the upper left corner.", image: jpeg, pid: nil)
    precondition(cornerText.answer == "HELLO WORLD" && cornerText.detail == nil)
    let blank = await Read.inspect("Read the text", image: opposite.detail!, pid: nil)
    precondition(blank.answer == nil)
    for sample in [detail.detail!, jpeg, jpeg, jpeg] {
      let start = ProcessInfo.processInfo.systemUptime
      let result = await Read.inspect("Please read the text.", image: sample, pid: nil)
      let elapsed = (ProcessInfo.processInfo.systemUptime - start) * 1000
      precondition(result.answer == "HELLO WORLD", "Unexpected fixture OCR \(String(describing: result.answer))")
      print("Fixture OCR passed in \(Int(elapsed)) ms")
    }
  }
}
