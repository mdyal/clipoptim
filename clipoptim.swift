import AppKit
import ImageIO

setvbuf(stdout, nil, _IOLBF, 0)

// MARK: - Settings

let pngQuality = "70-95"
let jpegMaxQuality = "80"
let imageBudget: Double = 4  // seconds before giving up and leaving the clipboard alone
let pdfBudget: Double = 15
let panelSeconds: Double = 5  // how long the results panel stays up

// MARK: - Tools and paths

let fm = FileManager.default
/// Finds a Homebrew tool on Apple Silicon or Intel.
func brew(_ name: String) -> URL? {
    ["/opt/homebrew/bin", "/usr/local/bin"]
        .map { URL(fileURLWithPath: "\($0)/\(name)") }
        .first { fm.isExecutableFile(atPath: $0.path) }
}
let compressors = ["pngquant", "oxipng", "jpegoptim", "gifsicle"]  // all required
let found = Dictionary(uniqueKeysWithValues: compressors.compactMap { name in brew(name).map { (name, $0) } })
func tool(_ name: String) -> URL { found[name]! }  // safe: startup exits if any is missing
let qpdf = brew("qpdf")  // required for PDFs
let gs = brew("gs")      // optional: lossy PDF compression

let workDir = fm.homeDirectoryForCurrentUser.appendingPathComponent("Library/Caches/clipoptim", isDirectory: true)
let fileExts: Set<String> = qpdf == nil ? ["png", "jpg", "jpeg", "gif"] : ["png", "jpg", "jpeg", "gif", "pdf"]
let dataTypes: [(NSPasteboard.PasteboardType, String)] = [
    (.png, "png"),
    (NSPasteboard.PasteboardType("public.jpeg"), "jpg"),
    (NSPasteboard.PasteboardType("com.compuserve.gif"), "gif"),
]
// Rich content (text, documents, password managers) that also carries an image preview must be left alone.
let skipTypes: Set<NSPasteboard.PasteboardType> = [
    .string, .rtf, .rtfd, .pdf,
    NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"),
    NSPasteboard.PasteboardType("org.nspasteboard.TransientType"),
]
let gsArgs = [
    "-sDEVICE=pdfwrite", "-dPDFSETTINGS=/ebook", "-dColorConversionStrategy=/RGB", "-dCompatibilityLevel=1.6",
    "-dSAFER", "-dBATCH", "-dNOPAUSE", "-dQUIET", "-dAutoRotatePages=/None", "-dDetectDuplicateImages=true",
    "-dSubsetFonts=true", "-dCompressFonts=true",
]

// MARK: - State

enum Clip {
    case files([URL])
    case data(Data, NSPasteboard.PasteboardType, String)

    var hasPDF: Bool {
        if case .files(let urls) = self { return urls.contains { $0.pathExtension.lowercased() == "pdf" } }
        return false
    }
}

let pb = NSPasteboard.general
var lastCount = pb.changeCount
var busy = false
var clipboardJobDir: URL?  // job folder whose files are on the clipboard now; kept by cleanOld
let worker = DispatchQueue(label: "clipoptim")
let bytes = ByteCountFormatter()

// MARK: - Helpers

func log(_ s: String) { print("\(Date()) \(s)") }

func size(_ u: URL) -> Int { (try? fm.attributesOfItem(atPath: u.path)[.size] as? Int) ?? 0 }

/// The tags a JPEG needs to display upright and at the right size; nil if the defaults are fine.
func displayTags(_ jpeg: URL) -> CGMutableImageMetadata? {
    guard let src = CGImageSourceCreateWithURL(jpeg as CFURL, nil),
          let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] else { return nil }
    let orientation = props[kCGImagePropertyOrientation] as? Int ?? 1
    let dpi = props[kCGImagePropertyDPIWidth] as? Double ?? 72
    guard orientation != 1 || dpi != 72 else { return nil }
    let tags = CGImageMetadataCreateMutable()
    func set(_ key: CFString, _ value: Any) {
        CGImageMetadataSetValueMatchingImageProperty(tags, kCGImagePropertyTIFFDictionary, key, value as CFTypeRef)
    }
    set(kCGImagePropertyTIFFOrientation, orientation)
    set(kCGImagePropertyTIFFXResolution, dpi)
    set(kCGImagePropertyTIFFYResolution, props[kCGImagePropertyDPIHeight] as? Double ?? dpi)
    set(kCGImagePropertyTIFFResolutionUnit, 2)  // inches
    return tags
}

/// Writes `tags` into a JPEG without re-encoding it.
func write(_ tags: CGImageMetadata, to jpeg: URL) -> Bool {
    let out = NSMutableData()
    guard let data = try? Data(contentsOf: jpeg),
          let src = CGImageSourceCreateWithData(data as CFData, nil), let type = CGImageSourceGetType(src),
          let dest = CGImageDestinationCreateWithData(out, type, 1, nil),
          CGImageDestinationCopyImageSource(dest, src, [kCGImageDestinationMetadata: tags] as CFDictionary, nil)
    else { return false }
    return out.write(to: jpeg, atomically: true)
}

func snapshot() -> Clip? {
    if let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL], !urls.isEmpty {
        return urls.contains { fileExts.contains($0.pathExtension.lowercased()) } ? .files(urls) : nil
    }
    let types = Set(pb.types ?? [])
    guard types.isDisjoint(with: skipTypes) else { return nil }
    for (t, ext) in dataTypes where types.contains(t) {
        if let d = pb.data(forType: t) { return .data(d, t, ext) }
    }
    if types.contains(.tiff), let d = pb.data(forType: .tiff),
       let png = NSBitmapImageRep(data: d)?.representation(using: .png, properties: [:]) {
        return .data(png, .png, "png")
    }
    return nil
}

/// Runs a tool until it exits or `deadline` passes; nil means it was killed or couldn't start.
func run(_ exe: URL, _ args: [String], deadline: Date) -> Int32? {
    let remaining = deadline.timeIntervalSinceNow
    guard remaining > 0.2 else { return nil }
    let p = Process()
    p.executableURL = exe
    p.arguments = args
    p.standardOutput = FileHandle.nullDevice
    p.standardError = FileHandle.nullDevice
    let done = DispatchSemaphore(value: 0)
    p.terminationHandler = { _ in done.signal() }
    do { try p.run() } catch {
        log("failed to run \(exe.lastPathComponent): \(error)")
        return nil
    }
    if done.wait(timeout: .now() + remaining) == .timedOut {
        p.terminate()
        log("\(exe.lastPathComponent) ran out of time")
        return nil
    }
    return p.terminationStatus
}

func oxipng(_ input: URL, _ out: URL, deadline: Date) -> Bool {
    let secs = String(max(1, Int(deadline.timeIntervalSinceNow) - 1))
    return run(tool("oxipng"), ["-o", "2", "--strip", "safe", "--timeout", secs, "--out", out.path, input.path],
               deadline: deadline) == 0
}

// MARK: - Compression

/// Compresses `input` into `outDir/<same name>`; never modifies `input`.
func compress(_ input: URL, into outDir: URL, deadline: Date) -> URL? {
    let out = outDir.appendingPathComponent(input.lastPathComponent)
    guard (try? fm.createDirectory(at: outDir, withIntermediateDirectories: true)) != nil else { return nil }
    // Intermediate files get a unique name so they can't collide with `out`.
    let scratch = outDir.appendingPathComponent(".\(UUID().uuidString)")
    let ok: Bool
    switch input.pathExtension.lowercased() {
    case "png":
        // pngquant exits non-zero when it can't hit the quality floor; fall back to lossless.
        let quantized = scratch.appendingPathExtension("png")
        if run(tool("pngquant"), ["--quality", pngQuality, "--speed", "3", "--skip-if-larger", "--strip",
                                  "--output", quantized.path, input.path], deadline: deadline) == 0 {
            ok = oxipng(quantized, out, deadline: deadline) || (try? fm.moveItem(at: quantized, to: out)) != nil
        } else {
            ok = oxipng(input, out, deadline: deadline)
        }
    case "jpg", "jpeg":
        // Drop all metadata (including location) except the ICC profile, then put back orientation and DPI.
        let stripped = run(tool("jpegoptim"), ["-q", "--strip-com", "--strip-iptc", "--strip-xmp", "--strip-exif",
                                               "-m\(jpegMaxQuality)", "--dest=\(outDir.path)", input.path],
                           deadline: deadline) == 0 && size(out) > 0
        ok = stripped && (displayTags(input).map { write($0, to: out) } ?? true)
    case "gif":
        ok = run(tool("gifsicle"), ["-O3", "-o", out.path, input.path], deadline: deadline) == 0
    case "pdf":
        guard let qpdf else { return nil }
        // Rewriting with Ghostscript would drop encryption, so only PDFs that qpdf confirms are unencrypted
        // (exit code 2) get the lossy pass; everything else gets qpdf's lossless pass.
        let unencrypted = run(qpdf, ["--is-encrypted", input.path], deadline: deadline) == 2
        let rewritten = scratch.appendingPathExtension("pdf")
        if unencrypted, let gs,
           run(gs, gsArgs + ["-sOutputFile=\(rewritten.path)", input.path], deadline: deadline) == 0,
           size(rewritten) > 0, size(rewritten) < size(input) {
            ok = (try? fm.moveItem(at: rewritten, to: out)) != nil
        } else {
            // qpdf exit code 3 means it succeeded with warnings.
            let status = run(qpdf, ["--object-streams=generate", "--compress-streams=y", "--recompress-flate",
                                    "--compression-level=9", input.path, out.path], deadline: deadline)
            ok = status == 0 || status == 3
        }
    default:
        return nil
    }
    let s = size(out)
    return ok && s > 0 && s < size(input) ? out : nil
}

/// Deletes job folders older than a day, except the one whose files are on the clipboard.
func cleanOld(keeping keep: URL?) {
    let cutoff = Date().addingTimeInterval(-86400)
    for d in (try? fm.contentsOfDirectory(at: workDir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? [] {
        guard d.standardizedFileURL != keep?.standardizedFileURL else { continue }
        if let m = try? d.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate, m < cutoff {
            try? fm.removeItem(at: d)
        }
    }
}

func process(_ clip: Clip, in jobDir: URL, deadline: Date) -> (Clip, before: Int, after: Int)? {
    switch clip {
    case .files(let urls):
        var out = urls, before = 0, after = 0
        for (i, u) in urls.enumerated() where fileExts.contains(u.pathExtension.lowercased()) {
            guard let c = compress(u, into: jobDir.appendingPathComponent(String(i)), deadline: deadline) else { continue }
            out[i] = c
            before += size(u)
            after += size(c)
        }
        return after > 0 ? (.files(out), before, after) : nil
    case .data(let data, let type, let ext):
        let input = jobDir.appendingPathComponent("in/clipboard.\(ext)")
        guard (try? fm.createDirectory(at: input.deletingLastPathComponent(), withIntermediateDirectories: true)) != nil,
              (try? data.write(to: input)) != nil,
              let c = compress(input, into: jobDir.appendingPathComponent("out"), deadline: deadline),
              let opt = try? Data(contentsOf: c) else { return nil }
        return (.data(opt, type, ext), data.count, opt.count)
    }
}

func write(_ clip: Clip) {
    pb.clearContents()
    switch clip {
    case .files(let urls):
        pb.writeObjects(urls as [NSURL])
    case .data(let d, let t, _):
        let item = NSPasteboardItem()
        item.setData(d, forType: t)
        pb.writeObjects([item])
    }
}

func describe(_ clip: Clip) -> String {
    switch clip {
    case .files(let urls) where urls.count == 1: return urls[0].lastPathComponent
    case .files(let urls): return "\(urls.count) files"
    case .data(_, _, let ext): return ext.uppercased()
    }
}

// MARK: - Results panel

/// Panel controls must react to the first click, since the app is never active.
final class PanelButton: NSButton {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// Thumbnail that can be dragged out as the compressed file(s).
final class Thumbnail: NSImageView, NSDraggingSource {
    var urls: [URL] = []
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {}  // claim the click so mouseDragged arrives
    override func mouseDragged(with event: NSEvent) {
        let items = urls.map { url in
            let item = NSDraggingItem(pasteboardWriter: url as NSURL)
            item.setDraggingFrame(bounds, contents: image)
            return item
        }
        guard !items.isEmpty else { return }
        beginDraggingSession(with: items, event: event, source: self)
    }
    // Copy only, so a drag can never move the user's files.
    func draggingSession(_: NSDraggingSession, sourceOperationMaskFor _: NSDraggingContext) -> NSDragOperation { .copy }
    func draggingSession(_: NSDraggingSession, willBeginAt _: NSPoint) { results.timer?.invalidate() }
    func draggingSession(_: NSDraggingSession, endedAt _: NSPoint, operation _: NSDragOperation) { results.hide() }
}

final class ResultsPanel: NSObject {
    let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 300, height: 76),
                        styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
    let thumb = Thumbnail()
    let name = NSTextField(labelWithString: "")
    let detail = NSTextField(labelWithString: "")
    var timer: Timer?
    var original: Clip?

    override init() {
        super.init()
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.backgroundColor = .clear

        let background = NSVisualEffectView(frame: panel.frame)
        background.material = .popover
        background.state = .active
        background.wantsLayer = true
        background.layer?.cornerRadius = 12
        background.layer?.masksToBounds = true
        panel.contentView = background

        thumb.frame = NSRect(x: 10, y: 10, width: 56, height: 56)
        thumb.imageScaling = .scaleProportionallyUpOrDown
        thumb.toolTip = "Drag to use the compressed file"
        name.frame = NSRect(x: 76, y: 50, width: 190, height: 17)
        name.font = .systemFont(ofSize: 12, weight: .semibold)
        name.lineBreakMode = .byTruncatingMiddle
        detail.frame = NSRect(x: 76, y: 33, width: 214, height: 16)
        detail.font = .systemFont(ofSize: 11)
        detail.textColor = .secondaryLabelColor
        let restore = PanelButton(title: "Restore original", target: self, action: #selector(restoreOriginal))
        restore.controlSize = .small
        restore.font = .systemFont(ofSize: 11)
        restore.sizeToFit()
        restore.setFrameOrigin(NSPoint(x: 74, y: 7))
        let close = PanelButton(image: NSImage(systemSymbolName: "xmark", accessibilityDescription: "Close")!,
                                target: self, action: #selector(hide))
        close.isBordered = false
        close.frame = NSRect(x: 274, y: 50, width: 16, height: 16)
        for view in [thumb, name, detail, restore, close] { background.addSubview(view) }
    }

    func show(_ title: String, _ message: String, files: [URL], original: Clip) {
        self.original = original
        name.stringValue = title
        detail.stringValue = message
        thumb.urls = files
        thumb.image = files.first.map(preview)
        // Bottom-right corner of the screen the pointer is on.
        let screen = NSScreen.screens.first { $0.frame.contains(NSEvent.mouseLocation) } ?? NSScreen.main
        if let area = screen?.visibleFrame {
            panel.setFrameOrigin(NSPoint(x: area.maxX - panel.frame.width - 16, y: area.minY + 16))
        }
        panel.orderFrontRegardless()
        hideLater()
    }

    func preview(_ url: URL) -> NSImage {
        let options = [kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceThumbnailMaxPixelSize: 112,
                       kCGImageSourceCreateThumbnailWithTransform: true] as CFDictionary
        guard let src = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(src, 0, options) else {
            return NSWorkspace.shared.icon(forFile: url.path)
        }
        return NSImage(cgImage: image, size: .zero)
    }

    func hideLater() {
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: panelSeconds, repeats: false) { [self] _ in
            // Stay up while the pointer is on the panel.
            if panel.frame.contains(NSEvent.mouseLocation) { hideLater() } else { hide() }
        }
    }

    @objc func hide() {
        timer?.invalidate()
        panel.orderOut(nil)
        original = nil
        thumb.image = nil
    }

    @objc func restoreOriginal() {
        // Skip if something else was copied in the meantime.
        if let original, pb.changeCount == lastCount {
            write(original)
            lastCount = pb.changeCount  // don't compress it again
            clipboardJobDir = nil
            log("restored original")
        }
        hide()
    }
}

// MARK: - Main

let missing = compressors.filter { found[$0] == nil }
guard missing.isEmpty else {
    log("missing \(missing.joined(separator: ", ")); run: brew install \(missing.joined(separator: " "))")
    exit(0)  // a clean exit, so launchd (KeepAlive SuccessfulExit=false) doesn't relaunch it in a loop
}
log("watching clipboard" + (qpdf == nil ? " (PDFs off: qpdf not found)" : gs == nil ? " (PDFs lossless only: gs not found)" : ""))

let app = NSApplication.shared
app.setActivationPolicy(.accessory)  // no Dock icon
let results = ResultsPanel()

Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { _ in
    guard !busy, pb.changeCount != lastCount else { return }
    lastCount = pb.changeCount
    results.hide()
    let count = lastCount
    let start = Date()
    guard let clip = snapshot() else { return }
    busy = true
    let keep = clipboardJobDir
    let jobDir = workDir.appendingPathComponent(UUID().uuidString, isDirectory: true)
    let deadline = start.addingTimeInterval(clip.hasPDF ? pdfBudget : imageBudget)
    worker.async {
        cleanOld(keeping: keep)
        let result = process(clip, in: jobDir, deadline: deadline)
        DispatchQueue.main.async {
            busy = false
            let secs = String(format: "%.1fs", Date().timeIntervalSince(start))
            guard let (out, before, after) = result else {
                log("\(describe(clip)): nothing saved (\(secs))")
                return
            }
            guard pb.changeCount == count else {
                log("clipboard changed while compressing; discarded")
                return
            }
            write(out)
            lastCount = pb.changeCount
            let files: [URL]
            switch out {
            case .files(let urls):
                files = urls
                clipboardJobDir = jobDir
            case .data(_, _, let ext):
                files = [jobDir.appendingPathComponent("out/clipboard.\(ext)")]
            }
            let pct = 100 - after * 100 / before
            let msg = "\(bytes.string(fromByteCount: Int64(before))) → \(bytes.string(fromByteCount: Int64(after))) (−\(pct)%)"
            log("\(describe(out)): \(msg) in \(secs)")
            results.show(describe(out), msg, files: files, original: clip)
        }
    }
}

app.run()
