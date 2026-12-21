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

  static func main() async {
    typealias Read = LiveVisualRead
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
