import Cocoa
import FlutterMacOS
import Vision
import CoreImage
import AVFoundation
import Speech

class MainFlutterWindow: NSWindow {
  override func awakeFromNib() {
    let flutterViewController = FlutterViewController()
    var windowFrame = self.frame
    // Roomy enough for sidebar + results + details panel; never larger than the screen.
    if let screen = NSScreen.main?.visibleFrame {
      let w = min(1360, screen.width * 0.92), h = min(860, screen.height * 0.9)
      windowFrame = NSRect(x: screen.midX - w / 2, y: screen.midY - h / 2, width: w, height: h)
    }
    self.contentViewController = flutterViewController
    self.setFrame(windowFrame, display: true)
    self.minSize = NSSize(width: 520, height: 480)
    self.title = "Abracadabra"

    RegisterGeneratedPlugins(registry: flutterViewController)
    VisionOcr.register(with: flutterViewController.engine.binaryMessenger)
    VideoAnalysis.register(with: flutterViewController.engine.binaryMessenger)
    // Quitting: the window goes away at once while the index is saved behind it.
    let windowChannel = FlutterMethodChannel(
      name: "smart_file_search/window", binaryMessenger: flutterViewController.engine.binaryMessenger)
    windowChannel.setMethodCallHandler { [weak self] call, result in
      if call.method == "hide" {
        self?.orderOut(nil)
        result(nil)
      } else {
        result(FlutterMethodNotImplemented)
      }
    }

    super.awakeFromNib()
  }
}

/// On-device OCR through Apple's Vision framework (same engine as Live Text).
/// Far more accurate than Tesseract on screenshots, photos and stylised text.
enum VisionOcr {
  private static let queue = DispatchQueue(label: "vision-ocr", qos: .userInitiated, attributes: .concurrent)

  static func register(with messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(name: "smart_file_search/ocr", binaryMessenger: messenger)
    channel.setMethodCallHandler { call, result in
      switch call.method {
      case "isAvailable":
        result(true)
      case "configureIndic":
        guard let args = call.arguments as? [String: Any], let bin = args["bin"] as? String,
              let dir = args["tessdata"] as? String, let langs = args["languages"] as? String
        else {
          result(FlutterError(code: "bad_args", message: "bin, tessdata, languages required", details: nil))
          return
        }
        IndicOcr.configure(bin: bin, tessdata: dir, languages: langs)
        result(nil)
      case "recognize":
        guard let args = call.arguments as? [String: Any], let path = args["path"] as? String else {
          result(FlutterError(code: "bad_args", message: "path required", details: nil))
          return
        }
        let pages = args["pages"] as? [Int]
        queue.async {
          let text = recognize(path: path, pages: pages)
          DispatchQueue.main.async { result(text) }
        }
      case "analyzeImage":
        // Text + what the picture shows (objects, scenes, clothing…), in one pass.
        guard let args = call.arguments as? [String: Any], let path = args["path"] as? String else {
          result(FlutterError(code: "bad_args", message: "path required", details: nil))
          return
        }
        let pages = args["pages"] as? [Int]
        queue.async {
          let out = analyzeImage(path: path, pages: pages)
          DispatchQueue.main.async { result(out) }
        }
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  /// Labels below this are dropped. Calibrated on real photos: correct labels such as
  /// "koi" often score 0.3–0.5 because the classifier spreads confidence over related labels.
  private static let labelFloor: Float = 0.3
  /// Close-ups (people, salient objects) are classified too – at most this many.
  private static let maxCrops = 3

  private static func analyzeImage(path: String, pages: [Int]? = nil) -> [String: Any] {
    let url = URL(fileURLWithPath: path)
    if url.pathExtension.lowercased() == "pdf" {
      return ["text": recognizePdf(url: url, pages: pages), "labels": [[Any]]()]
    }
    let none: [String: Any] = ["text": "", "labels": [[Any]]()]
    return autoreleasepool {
      // Size and orientation from the file's header – nothing decoded yet.
      guard let src = CGImageSourceCreateWithURL(url as CFURL, nil) else { return none }
      let info = header(src)
      // Icons and bullets: Vision reads only shape guesses ("X", "Q", "+") and false
      // labels in them. Their name stays searchable.
      if info.side > 0 && info.side < minSide { return none }
      guard let image = decode(src, side: info.side) else { return none }
      let up = info.orientation
      let closeUps = info.side >= minCloseUpSide
      let handler = VNImageRequestHandler(cgImage: image, orientation: up, options: [:])
      let text = textRequest()
      let classify = VNClassifyImageRequest()
      let salient = VNGenerateObjectnessBasedSaliencyImageRequest()
      let people = VNDetectHumanRectanglesRequest()
      if #available(macOS 12.0, *) { people.upperBodyOnly = false }
      let faces = VNDetectFaceRectanglesRequest()
      try? handler.perform(closeUps ? [text, classify, salient, people, faces] : [text, classify])
      let lines = (text.results ?? []).compactMap { $0.topCandidates(1).first?.string }
        + IndicOcr.lines(image, orientation: up)

      // Whole picture first, then close-ups of people and the main objects: small
      // subjects (a bird on a rock, a saree on a person) score far higher on their own.
      var best: [String: Float] = [:]
      for o in classify.results ?? [] where o.confidence >= labelFloor { best[o.identifier] = o.confidence }
      let boxes = closeUps
        ? (people.results ?? []).map { $0.boundingBox } + (salient.results?.first?.salientObjects ?? []).map { $0.boundingBox }
        : []
      // Close-ups through Vision's region of interest on the same picture – no cropped
      // copy. A cropped CGImage shares the picture's memory, and Vision read past its end
      // for a crop touching the right edge: the app crashed mid-analysis (EXC_BAD_ACCESS
      // in memmove, reproduced on a 64 px PNG), leaving the pictures after it unread.
      // Regions are in the same (oriented, normalised) space as the boxes found above.
      // Also measured: 35 % faster than one handler per crop, same labels for 92 of 100.
      let regions = cropRegions(boxes) + (closeUps ? neckRegions(faces.results ?? []) : [])
      let closeReqs = regions.map { box -> VNClassifyImageRequest in
        let r = VNClassifyImageRequest()
        r.regionOfInterest = box
        return r
      }
      if !closeReqs.isEmpty { try? handler.perform(closeReqs) }
      for r in closeReqs {
        for o in r.results ?? [] {
          let c = o.confidence * 0.9 // a close-up is a little less sure than the whole view
          if c >= labelFloor { best[o.identifier] = max(best[o.identifier] ?? 0, c) }
        }
      }
      let labels = best.sorted { $0.value > $1.value }.prefix(20).map { [$0.key, Double($0.value)] as [Any] }
      return ["text": lines.joined(separator: "\n"), "labels": Array(labels)]
    }
  }

  /// Long side Vision gets. Camera photos are 12–48 MP; text is still read reliably at
  /// this size and the whole analysis takes a fraction of the time.
  private static let maxSide = 2560

  /// Pictures smaller than this (longest side, pixels) aren't analysed. Measured on 3,000
  /// PNGs: below 32 px (27 % of them, nearly all icons) Vision read only shape guesses
  /// and labelled transparent icons "night sky" – each for ~26 ms.
  private static let minSide = 32

  /// Close-ups (saliency, people, up to 3 crops classified) from this size up. Below it a
  /// crop is a few dozen pixels: measured, they added only false labels ("sky") while
  /// doubling the time (72 → 31 ms at 32–63 px, 84 → 45 ms at 128–255 px).
  private static let minCloseUpSide = 256

  /// Longest side and orientation, from one read of the header.
  private static func header(_ src: CGImageSource) -> (side: Int, orientation: CGImagePropertyOrientation) {
    let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
    let w = props?[kCGImagePropertyPixelWidth] as? Int ?? 0
    let h = props?[kCGImagePropertyPixelHeight] as? Int ?? 0
    let raw = props?[kCGImagePropertyOrientation] as? UInt32 ?? 1
    return (max(w, h), CGImagePropertyOrientation(rawValue: raw) ?? .up)
  }

  /// The first image, decoded once (Vision and every close-up share the pixels instead
  /// of each decoding the file again), scaled down if large. The pixels keep their stored
  /// orientation (no transform), so `orientation` and `crop` still apply.
  private static func decode(_ src: CGImageSource, side: Int? = nil) -> CGImage? {
    let side = side ?? header(src).side
    if side > maxSide {
      let options: [CFString: Any] = [
        kCGImageSourceCreateThumbnailFromImageAlways: true,
        kCGImageSourceThumbnailMaxPixelSize: maxSide,
        kCGImageSourceCreateThumbnailWithTransform: false,
        kCGImageSourceShouldCacheImmediately: true,
      ]
      if let small = CGImageSourceCreateThumbnailAtIndex(src, 0, options as CFDictionary) { return small }
    }
    return CGImageSourceCreateImageAtIndex(src, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
  }

  private static func orientation(_ src: CGImageSource) -> CGImagePropertyOrientation {
    header(src).orientation
  }

  /// Padded, de-duplicated regions worth a close look (normalised, lower-left origin).
  private static func cropRegions(_ boxes: [CGRect]) -> [CGRect] {
    var out: [CGRect] = []
    for b in boxes {
      let r = b.insetBy(dx: -b.width * 0.15, dy: -b.height * 0.15)
        .intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
      let area = r.width * r.height
      if area < 0.04 || area > 0.85 { continue } // too small to classify / same as the whole view
      if out.contains(where: { overlap($0, r) > 0.7 }) { continue }
      out.append(r)
      if out.count == maxCrops { break }
    }
    return out
  }

  private static func overlap(_ a: CGRect, _ b: CGRect) -> CGFloat {
    let i = a.intersection(b)
    if i.isNull { return 0 }
    let inter = i.width * i.height
    return inter / (a.width * a.height + b.width * b.height - inter)
  }

  /// Ears to shoulders for up to two faces: where worn jewellery is (earrings,
  /// necklaces). Seen as part of a whole person, it is a few pixels and rarely named;
  /// measured on photos of people wearing it, this close-up raised "jewelry" from
  /// 0.11–0.65 to 0.50–0.75, and gave it to no photo without any.
  private static let maxNeckRegions = 2

  private static func neckRegions(_ faces: [VNFaceObservation]) -> [CGRect] {
    faces.sorted { $0.boundingBox.width * $0.boundingBox.height > $1.boundingBox.width * $1.boundingBox.height }
      .prefix(maxNeckRegions)
      .map { f -> CGRect in
        let r = f.boundingBox // normalised, lower-left origin: below the chin is lower y
        return CGRect(x: r.minX - r.width * 0.6, y: r.minY - r.height * 1.4, width: r.width * 2.2, height: r.height * 2.7)
          .intersection(CGRect(x: 0, y: 0, width: 1, height: 1))
      }
      .filter { !$0.isNull && $0.width * $0.height >= 0.01 }
  }

  private static func textRequest() -> VNRecognizeTextRequest {
    let request = VNRecognizeTextRequest()
    request.recognitionLevel = .accurate
    request.usesLanguageCorrection = true
    request.minimumTextHeight = 0.008
    if #available(macOS 13.0, *) {
      request.automaticallyDetectsLanguage = true
    }
    return request
  }

  /// Max pages read from one scanned PDF – a guard against runaway files only, never a
  /// shortcut (30 pages left the rest of long scans unsearchable).
  private static let maxPdfPages = 2000

  private static func recognize(path: String, pages: [Int]? = nil) -> String {
    let url = URL(fileURLWithPath: path)
    if url.pathExtension.lowercased() == "pdf" {
      return recognizePdf(url: url, pages: pages)
    }
    return autoreleasepool {
      guard let src = CGImageSourceCreateWithURL(url as CFURL, nil), let image = decode(src) else { return "" }
      return read(image, orientation: orientation(src))
    }
  }

  /// Pages without a text layer: render each and read it. [only]: 0-based pages to read
  /// (the scanned pages of a PDF that has text elsewhere); nil reads every page.
  private static func recognizePdf(url: URL, pages only: [Int]? = nil) -> String {
    guard let doc = CGPDFDocument(url as CFURL), doc.numberOfPages > 0 else { return "" }
    let wanted = (only ?? Array(0..<doc.numberOfPages))
      .filter { $0 >= 0 && $0 < doc.numberOfPages }
      .prefix(maxPdfPages)
    // Pages are read side by side – up to 4 at once, each worker with its own copy of the
    // document – not one after another: a 200-page scan took minutes on one core. The
    // text is joined in page order.
    let list = Array(wanted)
    let workers = min(4, list.count)
    var texts = [String](repeating: "", count: list.count)
    let lock = NSLock()
    DispatchQueue.concurrentPerform(iterations: workers) { w in
      guard let own = CGPDFDocument(url as CFURL) else { return }
      var k = w
      while k < list.count {
        let text: String = autoreleasepool {
          guard let page = own.page(at: list[k] + 1), let image = render(page) else { return "" }
          return read(image)
        }
        lock.lock()
        texts[k] = text
        lock.unlock()
        k += workers
      }
    }
    return texts.filter { !$0.isEmpty }.joined(separator: "\n\n")
  }

  private static func render(_ page: CGPDFPage) -> CGImage? {
    let box = page.getBoxRect(.mediaBox)
    guard box.width > 0, box.height > 0 else { return nil }
    let scale = min(3.0, 2400 / max(box.width, box.height)) // ~2400 px on the long side
    let w = Int(box.width * scale), h = Int(box.height * scale)
    guard let ctx = CGContext(
      data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
    else { return nil }
    ctx.setFillColor(CGColor(gray: 1, alpha: 1))
    ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
    ctx.scaleBy(x: scale, y: scale)
    ctx.translateBy(x: -box.minX, y: -box.minY)
    ctx.drawPDFPage(page)
    return ctx.makeImage()
  }

  /// Vision's lines, then any Hindi / Tamil lines Tesseract reads in the same picture.
  /// Vision's lines, then any Hindi / Tamil lines Tesseract reads in the same picture.
  static func read(_ image: CGImage, orientation: CGImagePropertyOrientation = .up) -> String {
    let lines = run(VNImageRequestHandler(cgImage: image, orientation: orientation, options: [:]))
    let indic = IndicOcr.lines(image, orientation: orientation)
    if indic.isEmpty { return lines }
    return ([lines].filter { !$0.isEmpty } + indic).joined(separator: "\n")
  }

  static func run(_ handler: VNImageRequestHandler) -> String {
    let request = textRequest()
    do {
      try handler.perform([request])
    } catch {
      return ""
    }
    let lines = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
    return lines.joined(separator: "\n")
  }
}

/// Hindi and Tamil text, which Apple Vision doesn't read: Tesseract (installed by the user)
/// with the models bundled in the app. Dart says where both are; until then nothing runs.
/// Only lines with a confidently read Devanagari or Tamil word are kept – Vision already
/// has the English, and Tesseract turns plain photos and Latin text into low-confidence noise.
enum IndicOcr {
  private static let lock = NSLock()
  private static var config: (bin: String, tessdata: String, languages: String)?
  /// Tesseract's per-word confidence (0–100). Real text scores 80+, noise under 30.
  private static let minConfidence = 60.0
  private static let context = CIContext(options: [.useSoftwareRenderer: false])

  static func configure(bin: String, tessdata: String, languages: String) {
    lock.lock(); config = (bin, tessdata, languages); lock.unlock()
  }

  private static var current: (bin: String, tessdata: String, languages: String)? {
    lock.lock(); defer { lock.unlock() }; return config
  }

  static func lines(_ image: CGImage, orientation: CGImagePropertyOrientation = .up) -> [String] {
    guard let c = current else { return [] }
    // Tesseract doesn't rotate pictures itself: hand it the upright view.
    var upright = image
    if orientation != .up,
       let turned = context.createCGImage(
         CIImage(cgImage: image).oriented(orientation), from: CIImage(cgImage: image).oriented(orientation).extent) {
      upright = turned
    }
    let png = FileManager.default.temporaryDirectory.appendingPathComponent("sfs-ocr-\(UUID().uuidString).png")
    defer { try? FileManager.default.removeItem(at: png) }
    guard let dest = CGImageDestinationCreateWithURL(png as CFURL, "public.png" as CFString, 1, nil) else { return [] }
    CGImageDestinationAddImage(dest, upright, nil)
    guard CGImageDestinationFinalize(dest) else { return [] }

    let p = Process()
    // Through env: Dart may have found Tesseract on PATH by its bare name.
    p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    p.arguments = [c.bin, png.path, "stdout", "-l", c.languages, "--tessdata-dir", c.tessdata,
                   "--psm", "3", "-c", "tessedit_create_tsv=1"]
    var env = ProcessInfo.processInfo.environment
    env["OMP_THREAD_LIMIT"] = "1" // one thread each: several pictures are read at once
    env["PATH"] = (env["PATH"] ?? "/usr/bin:/bin") + ":/opt/homebrew/bin:/usr/local/bin"
    p.environment = env
    let out = Pipe()
    p.standardOutput = out
    p.standardError = FileHandle.nullDevice
    do { try p.run() } catch { return [] }
    let timer = DispatchWorkItem { if p.isRunning { p.terminate() } }
    DispatchQueue.global().asyncAfter(deadline: .now() + 20, execute: timer)
    let data = out.fileHandleForReading.readDataToEndOfFile()
    p.waitUntilExit()
    timer.cancel()
    guard p.terminationStatus == 0 else { return [] }
    return parse(String(decoding: data, as: UTF8.self))
  }

  /// TSV rows: level, page, block, paragraph, line, word, left, top, width, height, conf, text.
  static func parse(_ tsv: String) -> [String] {
    var order: [String] = []
    var words: [String: [String]] = [:]
    var indic = Set<String>()
    for row in tsv.split(separator: "\n").dropFirst() {
      let c = row.split(separator: "\t", omittingEmptySubsequences: false)
      guard c.count >= 12, c[0] == "5", let conf = Double(c[10]), conf >= minConfidence else { continue }
      let word = String(c[11]).replacingOccurrences(of: "\u{200C}", with: "")
        .replacingOccurrences(of: "\u{200D}", with: "").trimmingCharacters(in: .whitespacesAndNewlines)
      if word.isEmpty { continue }
      let key = "\(c[2]).\(c[3]).\(c[4])"
      if words[key] == nil { order.append(key) }
      words[key, default: []].append(word)
      if isIndic(word) { indic.insert(key) }
    }
    return order.filter { indic.contains($0) }.map { words[$0]!.joined(separator: " ") }
  }

  /// At least two Devanagari or Tamil characters – a lone one is usually noise.
  private static func isIndic(_ word: String) -> Bool {
    word.unicodeScalars.filter { (0x0900...0x097F).contains($0.value) || (0x0B80...0x0BFF).contains($0.value) }
      .count >= 2
  }
}

/// Reads a video's content with timestamps, entirely on-device:
///  • frames sampled through AVFoundation → Apple Vision reads the on-screen text
///  • the audio track → Apple's on-device Speech recogniser (never the server one)
/// Returns [{"t": seconds, "text": String}]: every spoken word timed on its own, then the
/// on-screen text. Each run is in time order; they are not interleaved, so a spoken phrase
/// stays contiguous (and searchable as a phrase) in the joined text.
enum VideoAnalysis {
  private static let queue = DispatchQueue(label: "video-analysis", qos: .utility)
  private static let lock = NSLock()
  private static var _cancelled = false
  private static var cancelled: Bool {
    get { lock.lock(); defer { lock.unlock() }; return _cancelled }
    set { lock.lock(); _cancelled = newValue; lock.unlock() }
  }

  /// At most this many frames are read per video; short videos get one every 2 s.
  private static let maxFrames = 400.0
  private static let minFrameStep = 2.0
  /// Audio is recognised in chunks of this length (keeps memory flat, allows stopping).
  private static let speechChunk = 60.0

  private static var channel: FlutterMethodChannel?

  /// How far the video being read has got, 0–1 – the Search screen shows it as a percentage.
  /// Sent at most every 1 %.
  private static func reporter(_ path: String) -> (Double) -> Void {
    var last = -1.0
    return { fraction in
      let f = min(max(fraction, 0), 1)
      guard f - last >= 0.01 || (f >= 1 && last < 1) else { return }
      last = f
      DispatchQueue.main.async { channel?.invokeMethod("progress", arguments: ["path": path, "fraction": f]) }
    }
  }

  static func register(with messenger: FlutterBinaryMessenger) {
    let channel = FlutterMethodChannel(name: "smart_file_search/video", binaryMessenger: messenger)
    Self.channel = channel
    channel.setMethodCallHandler { call, result in
      switch call.method {
      case "isAvailable":
        result(true)
      case "cancel":
        cancelled = true
        result(nil)
      case "speechStatus":
        result(speechStatus())
      case "requestSpeech":
        // Asked once when the user presses Start – never mid-analysis.
        guard hasUsageDescription else { result(false); return }
        SFSpeechRecognizer.requestAuthorization { status in
          DispatchQueue.main.async { result(status == .authorized) }
        }
      case "analyze":
        guard let args = call.arguments as? [String: Any], let path = args["path"] as? String else {
          result(FlutterError(code: "bad_args", message: "path required", details: nil))
          return
        }
        let budget = (args["budgetSeconds"] as? Double) ?? 600
        cancelled = false
        queue.async {
          let segments = analyze(path: path, budget: budget)
          DispatchQueue.main.async { result(segments) }
        }
      default:
        result(FlutterMethodNotImplemented)
      }
    }
  }

  private static func analyze(path: String, budget: Double) -> [[String: Any]] {
    let asset = AVURLAsset(url: URL(fileURLWithPath: path))
    let duration = CMTimeGetSeconds(asset.duration)
    guard duration.isFinite, duration > 0 else { return [] }
    let deadline = Date().addingTimeInterval(budget)
    func stop() -> Bool { cancelled || Date() > deadline }

    // Speech takes longer than reading frames: frames are the first 40 % when both run.
    let report = reporter(path)
    let speaks = !asset.tracks(withMediaType: .audio).isEmpty && authorized()
    let frameShare = speaks ? 0.4 : 1.0
    report(0)
    let frames = frameText(asset, duration: duration, stop: stop) { report($0 * frameShare) }
    let words = stop() || !speaks
      ? [] : speech(asset, duration: duration, stop: stop) { report(frameShare + $0 * (1 - frameShare)) }
    return words + frames
  }

  // ---------------------------------------------------------------- on-screen text

  private static func frameText(
    _ asset: AVURLAsset, duration: Double, stop: () -> Bool, progress: (Double) -> Void
  ) -> [[String: Any]] {
    guard !asset.tracks(withMediaType: .video).isEmpty else { return [] }
    let gen = AVAssetImageGenerator(asset: asset)
    gen.appliesPreferredTrackTransform = true
    gen.maximumSize = CGSize(width: 1920, height: 1920)
    let step = max(minFrameStep, duration / maxFrames)
    let tolerance = CMTime(seconds: step / 4, preferredTimescale: 600)
    gen.requestedTimeToleranceBefore = tolerance
    gen.requestedTimeToleranceAfter = tolerance

    var out: [[String: Any]] = []
    var previous = Set<String>()
    var t = min(0.5, duration / 2)
    while t < duration, !stop() {
      progress(t / duration)
      autoreleasepool {
        var actual = CMTime.zero
        guard let image = try? gen.copyCGImage(at: CMTime(seconds: t, preferredTimescale: 600), actualTime: &actual)
        else { return }
        let lines = VisionOcr.read(image)
          .split(separator: "\n").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        // Only lines that just appeared: a slide's text is timed to when it first shows.
        let fresh = lines.filter { !previous.contains($0) }
        if !fresh.isEmpty {
          let at = CMTimeGetSeconds(actual)
          out.append(["t": at.isFinite ? at : t, "text": fresh.joined(separator: "\n")])
        }
        previous = Set(lines)
      }
      t += step
    }
    return out
  }

  // ---------------------------------------------------------------- speech

  /// Speech permission may be touched only when this app answers for itself – otherwise
  /// macOS checks the launcher's Info.plist and kills the app (see ResponsibleProcess).
  private static var hasUsageDescription: Bool {
    ResponsibleProcess.isSelf
      && Bundle.main.object(forInfoDictionaryKey: "NSSpeechRecognitionUsageDescription") is String
  }

  private static func speechStatus() -> String {
    guard hasUsageDescription else { return "unavailable" }
    switch SFSpeechRecognizer.authorizationStatus() {
    case .authorized: return "granted"
    case .notDetermined: return "notAsked"
    default: return "denied"
    }
  }

  /// Speech is used only once the user allowed it when the app started;
  /// a background video never brings up the system prompt by itself.
  private static func authorized() -> Bool {
    hasUsageDescription && SFSpeechRecognizer.authorizationStatus() == .authorized
  }

  private static func speech(
    _ asset: AVURLAsset, duration: Double, stop: () -> Bool, progress: (Double) -> Void
  ) -> [[String: Any]] {
    guard !asset.tracks(withMediaType: .audio).isEmpty, authorized(),
          let recognizer = SFSpeechRecognizer(), recognizer.isAvailable,
          recognizer.supportsOnDeviceRecognition
    else { return [] }
    recognizer.queue = OperationQueue()

    let tmp = FileManager.default.temporaryDirectory
      .appendingPathComponent("sfs-audio-\(UUID().uuidString).m4a")
    defer { try? FileManager.default.removeItem(at: tmp) }

    var out: [[String: Any]] = []
    var start = 0.0
    while start < duration, !stop() {
      progress(start / duration)
      let length = min(speechChunk, duration - start)
      if exportAudio(asset, from: start, length: length, to: tmp) {
        out += recognize(tmp, offset: start, with: recognizer)
      }
      try? FileManager.default.removeItem(at: tmp)
      start += speechChunk
    }
    return out
  }

  private static func exportAudio(_ asset: AVURLAsset, from: Double, length: Double, to url: URL) -> Bool {
    guard let export = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A) else { return false }
    export.outputURL = url
    export.outputFileType = .m4a
    export.timeRange = CMTimeRange(
      start: CMTime(seconds: from, preferredTimescale: 600),
      duration: CMTime(seconds: length, preferredTimescale: 600))
    let done = DispatchSemaphore(value: 0)
    export.exportAsynchronously { done.signal() }
    if done.wait(timeout: .now() + 120) == .timedOut {
      export.cancelExport()
      return false
    }
    return export.status == .completed
  }

  /// Every recognised word with its own start time, so playback can start on the exact word.
  private static func recognize(_ url: URL, offset: Double, with recognizer: SFSpeechRecognizer) -> [[String: Any]] {
    let request = SFSpeechURLRecognitionRequest(url: url)
    request.requiresOnDeviceRecognition = true
    request.shouldReportPartialResults = false
    if #available(macOS 13.0, *) { request.addsPunctuation = true }

    let done = DispatchSemaphore(value: 0)
    var transcription: SFTranscription?
    let task = recognizer.recognitionTask(with: request) { result, error in
      if let result = result { transcription = result.bestTranscription }
      if error != nil || (result?.isFinal ?? false) { done.signal() }
    }
    if done.wait(timeout: .now() + 180) == .timedOut { task.cancel() }
    return (transcription?.segments ?? []).map { ["t": offset + $0.timestamp, "text": $0.substring] }
  }
}
