import SwiftUI
import Photos
import PhotosUI
import AVKit
import AVFoundation
import ImageIO

// MARK: - App

@main
struct PhotoCleanerApp: App {
    var body: some Scene {
        WindowGroup { ContentView() }
    }
}

// MARK: - Basic types

enum MediaFilter: String, CaseIterable, Identifiable {
    case photos = "Photos"       // ordinary still photos only: no screenshots, Live Photos, or videos
    case all = "All"
    case videos = "Videos"
    case screenshots = "Screenshots"
    case live = "Live"
    case big = "50 MB+"
    case blurry = "Blurry"
    case duplicates = "Duplicates"
    var id: String { rawValue }
}

enum SortKey: String, CaseIterable, Identifiable {
    case size = "Size"
    case date = "Date"
    var id: String { rawValue }
}

/// Cached per-asset record (stored on disk so the app doesn't rescan on every launch).
struct Rec: Codable {
    var local: Int64      // bytes actually stored on this iPhone
    var total: Int64      // bytes including parts that live only in iCloud
    var mod: Double       // modification date, to detect edits
    var blur: Float?      // Laplacian variance (low = blurry)
    var hash: String?     // dHash hex; "-" = could not analyze
    var size: Int64 { SizeMode.countICloud ? total : local }
}

/// Global display switches (mirrors the Settings toggles).
enum SizeMode {
    static var countICloud = UserDefaults.standard.object(forKey: "countICloud") as? Bool ?? true
    static var allowDownloads = UserDefaults.standard.bool(forKey: "allowDownloads")
    static func sync(_ count: Bool, _ downloads: Bool) {
        countICloud = count
        allowDownloads = downloads
    }
}

struct MediaItem: Identifiable, Hashable, @unchecked Sendable {
    let id: String
    let asset: PHAsset
    let local: Int64
    let total: Int64

    /// Size shown and sorted by: includes iCloud-only parts when that setting is on.
    var size: Int64 { SizeMode.countICloud ? total : local }

    var isVideo: Bool { asset.mediaType == .video }
    var isScreenshot: Bool { asset.mediaSubtypes.contains(.photoScreenshot) }
    var isLive: Bool { asset.mediaSubtypes.contains(.photoLive) }
    var isBurst: Bool { asset.representsBurst }
    var date: Date { asset.creationDate ?? .distantPast }

    static func == (l: MediaItem, r: MediaItem) -> Bool { l.id == r.id }
    func hash(into h: inout Hasher) { h.combine(id) }
}

struct SectionData: Identifiable {
    let id: String
    let title: String?
    let items: [MediaItem]
}

struct Part: Identifiable {
    var id: String { label }
    let label: String
    let bytes: Int64
    let local: Bool
}

func formatBytes(_ n: Int64) -> String {
    ByteCountFormatter.string(fromByteCount: n, countStyle: .file)
}

extension PHAssetResource {
    // Undocumented but widely used KVC keys; guarded so a missing key can't crash.
    var sizeBytes: Int64 {
        guard responds(to: NSSelectorFromString("fileSize")) else { return 0 }
        return (value(forKey: "fileSize") as? CLong).map(Int64.init) ?? 0
    }
    var isLocal: Bool {
        guard responds(to: NSSelectorFromString("locallyAvailable")) else { return true }
        return (value(forKey: "locallyAvailable") as? Bool) ?? true
    }
}

// MARK: - Toast (top banner, disappears after 3 s)

@MainActor
final class Toaster: ObservableObject {
    @Published var text: String?
    private var token = 0

    func show(_ s: String) {
        token += 1
        let mine = token
        text = s
        Task {
            try? await Task.sleep(for: .seconds(3))
            if mine == token { text = nil }
        }
    }
}

struct ToastLayer: ViewModifier {
    @ObservedObject var toaster: Toaster
    func body(content: Content) -> some View {
        content
            .overlay(alignment: .top) {
                if let t = toaster.text {
                    Text(t)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 16).padding(.vertical, 10)
                        .liquidGlass(in: Capsule())
                        .padding(.horizontal, 12)
                        .padding(.top, 8)
                        .transition(.move(edge: .top).combined(with: .opacity))
                }
            }
            .animation(.spring(duration: 0.35), value: toaster.text)
    }
}

extension View {
    func toastLayer(_ t: Toaster) -> some View { modifier(ToastLayer(toaster: t)) }
}

// MARK: - Image analysis (blur + perceptual hash), fully on-device

enum Analyzer {
    static func run(_ batch: [PHAsset]) -> [(String, Float, String)?] {
        var out = [(String, Float, String)?](repeating: nil, count: batch.count)
        let lock = NSLock()
        let workers = 3
        DispatchQueue.concurrentPerform(iterations: workers) { w in
            var i = w
            while i < batch.count {
                autoreleasepool {
                    let r = analyze(batch[i])
                    lock.lock(); out[i] = r; lock.unlock()
                }
                i += workers
            }
        }
        return out
    }

    static func analyze(_ asset: PHAsset) -> (String, Float, String) {
        let opts = PHImageRequestOptions()
        opts.isSynchronous = true
        opts.deliveryMode = .highQualityFormat
        opts.resizeMode = .exact
        opts.isNetworkAccessAllowed = SizeMode.allowDownloads
        var img: UIImage?
        PHImageManager.default().requestImage(
            for: asset,
            targetSize: CGSize(width: 512, height: 512),
            contentMode: .aspectFill,
            options: opts
        ) { i, _ in img = i }

        let side = 128
        guard let cg = img?.cgImage, let g = grayBuffer(cg, side: side) else {
            return (asset.localIdentifier, 0, "-")
        }
        let blur = laplacianVariance(g, side: side)
        let h = dHash(g, side: side)
        return (asset.localIdentifier, blur, String(h, radix: 16))
    }

    static func grayBuffer(_ cg: CGImage, side: Int) -> [UInt8]? {
        var buf = [UInt8](repeating: 0, count: side * side)
        let ok = buf.withUnsafeMutableBytes { p -> Bool in
            guard let ctx = CGContext(
                data: p.baseAddress, width: side, height: side,
                bitsPerComponent: 8, bytesPerRow: side,
                space: CGColorSpaceCreateDeviceGray(),
                bitmapInfo: CGImageAlphaInfo.none.rawValue
            ) else { return false }
            ctx.interpolationQuality = .medium
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: side, height: side))
            return true
        }
        return ok ? buf : nil
    }

    static func laplacianVariance(_ g: [UInt8], side: Int) -> Float {
        var sum = 0.0, sumSq = 0.0
        var n = 0.0
        g.withUnsafeBufferPointer { p in
            for y in 1..<(side - 1) {
                for x in 1..<(side - 1) {
                    let i = y * side + x
                    let v = 4 * Int(p[i]) - Int(p[i - 1]) - Int(p[i + 1]) - Int(p[i - side]) - Int(p[i + side])
                    let d = Double(v)
                    sum += d; sumSq += d * d; n += 1
                }
            }
        }
        let mean = sum / n
        return Float(sumSq / n - mean * mean)
    }

    /// 64-bit difference hash from a 9x8 grid of block averages.
    static func dHash(_ g: [UInt8], side: Int) -> UInt64 {
        var cells = [Double](repeating: 0, count: 9 * 8)
        for cy in 0..<8 {
            let y0 = cy * side / 8, y1 = (cy + 1) * side / 8
            for cx in 0..<9 {
                let x0 = cx * side / 9, x1 = (cx + 1) * side / 9
                var s = 0, c = 0
                for y in y0..<y1 { for x in x0..<x1 { s += Int(g[y * side + x]); c += 1 } }
                cells[cy * 9 + cx] = Double(s) / Double(max(c, 1))
            }
        }
        var h: UInt64 = 0
        var bit: UInt64 = 0
        for cy in 0..<8 {
            for cx in 0..<8 {
                if cells[cy * 9 + cx] > cells[cy * 9 + cx + 1] { h |= (1 << bit) }
                bit += 1
            }
        }
        return h
    }
}

struct DupCandidate: @unchecked Sendable {
    let item: MediaItem
    let hash: UInt64
}

enum DuplicateFinder {
    /// Groups photos with identical pixel size and near-identical hash (Hamming distance <= 3).
    /// Uses 4x16-bit multi-index buckets so it stays fast on large libraries.
    static func groups(_ c: [DupCandidate]) -> [[MediaItem]] {
        var byDim: [String: [Int]] = [:]
        for (i, x) in c.enumerated() {
            byDim["\(x.item.asset.pixelWidth)x\(x.item.asset.pixelHeight)", default: []].append(i)
        }
        var parent = Array(0..<c.count)
        func find(_ x: Int) -> Int {
            var x = x
            while parent[x] != x { parent[x] = parent[parent[x]]; x = parent[x] }
            return x
        }
        func union(_ a: Int, _ b: Int) {
            let ra = find(a), rb = find(b)
            if ra != rb { parent[ra] = rb }
        }
        for (_, idxs) in byDim where idxs.count > 1 {
            for chunk in 0..<4 {
                var buckets: [UInt16: [Int]] = [:]
                for i in idxs {
                    buckets[UInt16((c[i].hash >> UInt64(chunk * 16)) & 0xFFFF), default: []].append(i)
                }
                for (_, b) in buckets where b.count > 1 && b.count <= 200 {
                    for x in 0..<b.count {
                        for y in (x + 1)..<b.count {
                            if (c[b[x]].hash ^ c[b[y]].hash).nonzeroBitCount <= 3 { union(b[x], b[y]) }
                        }
                    }
                }
            }
        }
        var roots: [Int: [MediaItem]] = [:]
        for i in 0..<c.count { roots[find(i), default: []].append(c[i].item) }
        var result = roots.values.filter { $0.count > 1 }.map { $0.sorted { $0.size > $1.size } }
        result.sort { a, b in
            let sa = a.dropFirst().reduce(Int64(0)) { $0 + $1.size }
            let sb = b.dropFirst().reduce(Int64(0)) { $0 + $1.size }
            return sa > sb
        }
        return result
    }
}

// MARK: - Editing tools (compress screenshots, Live Photo -> still / video)

enum EditKind { case compress, photoCompress, liveStill, liveVideo, liveBoth }

struct EditRequest {
    var items: [MediaItem]
    var kind: EditKind?          // nil = Live Photo menu still has to be answered
}

struct EditOutcome {
    var newBytes: Int64 = 0
    var usedFrame = false
}

enum MediaEditor {
    static func resources(_ asset: PHAsset) -> (still: PHAssetResource?, video: PHAssetResource?) {
        let rs = PHAssetResource.assetResources(for: asset)
        let still = rs.first { $0.type == .fullSizePhoto } ?? rs.first { $0.type == .photo }
        let video = rs.first { $0.type == .fullSizePairedVideo } ?? rs.first { $0.type == .pairedVideo }
        return (still, video)
    }

    static func readData(_ res: PHAssetResource) async -> Data? {
        await withCheckedContinuation { cont in
            var buf = Data()
            let o = PHAssetResourceRequestOptions()
            o.isNetworkAccessAllowed = SizeMode.allowDownloads
            PHAssetResourceManager.default().requestData(
                for: res, options: o,
                dataReceivedHandler: { buf.append($0) },
                completionHandler: { err in cont.resume(returning: err == nil ? buf : nil) }
            )
        }
    }

    static func writeFile(_ res: PHAssetResource, to url: URL) async -> Bool {
        await withCheckedContinuation { cont in
            let o = PHAssetResourceRequestOptions()
            o.isNetworkAccessAllowed = SizeMode.allowDownloads
            PHAssetResourceManager.default().writeData(for: res, toFile: url, options: o) { err in
                cont.resume(returning: err == nil)
            }
        }
    }

    /// Re-encodes an existing image source directly, retaining EXIF/color metadata and
    /// HEIF HDR gain maps when present. The source dimensions are not reduced.
    static func encodeHEIC(from source: CGImageSource, quality: CGFloat) -> Data? {
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            output, "public.heic" as CFString, 1, nil
        ) else { return nil }

        var options: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: quality,
            kCGImageDestinationMergeMetadata: kCFBooleanTrue as Any
        ]
        // The preserve-gain-map destination option is part of the newer ImageIO SDKs.
        if #available(iOS 18.0, *) {
            options[kCGImageDestinationPreserveGainMap] = kCFBooleanTrue
        }
        CGImageDestinationAddImageFromSource(destination, source, 0, options as CFDictionary)

        // Preserve the depth/portrait matte sidecars that can accompany computational photos.
        for auxiliaryType in [kCGImageAuxiliaryDataTypeDepth,
                              kCGImageAuxiliaryDataTypePortraitEffectsMatte] {
            if let auxiliary = CGImageSourceCopyAuxiliaryDataInfoAtIndex(source, 0, auxiliaryType) {
                CGImageDestinationAddAuxiliaryDataInfo(destination, auxiliaryType, auxiliary)
            }
        }

        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
    }

    static func encodeHEIC(_ cg: CGImage, quality: CGFloat, orientation: UInt32?) -> Data? {
        let data = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(data, "public.heic" as CFString, 1, nil) else { return nil }
        var opts: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality]
        if let orientation { opts[kCGImagePropertyOrientation] = orientation }
        CGImageDestinationAddImage(dest, cg, opts as CFDictionary)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return data as Data
    }

    static func saveNewPhoto(_ data: Data, uti: String, like asset: PHAsset, keepDate: Bool) async -> Bool {
        do {
            try await PHPhotoLibrary.shared().performChanges {
                let req = PHAssetCreationRequest.forAsset()
                let o = PHAssetResourceCreationOptions()
                o.uniformTypeIdentifier = uti
                req.addResource(with: .photo, data: data, options: o)
                if keepDate { req.creationDate = asset.creationDate }
                req.location = asset.location
                req.isFavorite = asset.isFavorite
            }
            return true
        } catch {
            return false
        }
    }

    static func process(kind: EditKind, asset: PHAsset, keepDate: Bool) async -> EditOutcome? {
        switch kind {
        case .compress: return await compress(asset, keepDate: keepDate)
        case .photoCompress: return await compressPhoto(asset, keepDate: keepDate)
        case .liveStill: return await liveStill(asset, keepDate: keepDate)
        case .liveVideo: return await liveVideo(asset, keepDate: keepDate)
        case .liveBoth:
            guard let v = await liveVideo(asset, keepDate: keepDate) else { return nil }
            guard let s = await liveStill(asset, keepDate: keepDate) else { return nil }
            return EditOutcome(newBytes: v.newBytes + s.newBytes, usedFrame: s.usedFrame)
        }
    }

    /// Screenshot (usually PNG) -> compressed HEIC copy, same pixels and colour space.
    static func compress(_ asset: PHAsset, keepDate: Bool) async -> EditOutcome? {
        let rs = PHAssetResource.assetResources(for: asset)
        guard let res = rs.first(where: { $0.type == .fullSizePhoto }) ?? rs.first(where: { $0.type == .photo }),
              let data = await readData(res),
              let src = CGImageSourceCreateWithData(data as CFData, nil),
              let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
        let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
        let orientation = props?[kCGImagePropertyOrientation] as? UInt32
        guard let heic = encodeHEIC(cg, quality: 0.75, orientation: orientation),
              heic.count < data.count else { return nil }           // skip if it wouldn't be smaller
        guard await saveNewPhoto(heic, uti: "public.heic", like: asset, keepDate: keepDate) else { return nil }
        return EditOutcome(newBytes: Int64(heic.count))
    }

    /// Compress an ordinary camera still to HEIC without downsampling.
    /// RAW assets are deliberately skipped; the result is saved only when smaller.
    static func compressPhoto(_ asset: PHAsset, keepDate: Bool) async -> EditOutcome? {
        guard asset.mediaType == .image,
              !asset.mediaSubtypes.contains(.photoScreenshot),
              !asset.mediaSubtypes.contains(.photoLive) else { return nil }

        let resources = PHAssetResource.assetResources(for: asset)
        // Some ProRAW assets contain both a rendered still and a RAW sidecar.
        // Skip the whole asset so the RAW original cannot be silently discarded.
        if resources.contains(where: {
            let uti = $0.uniformTypeIdentifier.lowercased()
            return uti.contains("raw") || uti.contains("dng")
        }) { return nil }

        guard let resource = resources.first(where: { $0.type == .fullSizePhoto })
                ?? resources.first(where: { $0.type == .photo }) else { return nil }

        guard let original = await readData(resource),
              let source = CGImageSourceCreateWithData(original as CFData, nil),
              CGImageSourceGetCount(source) == 1 else { return nil }

        let hasHDRGainMap = CGImageSourceCopyAuxiliaryDataInfoAtIndex(
            source, 0, kCGImageAuxiliaryDataTypeHDRGainMap
        ) != nil
        // iOS 17 lacks the destination gain-map preservation switch; skip HDR rather
        // than create a smaller SDR-only copy that would visibly lose highlights.
        if hasHDRGainMap && !ProcessInfo.processInfo.isOperatingSystemAtLeast(
            OperatingSystemVersion(majorVersion: 18, minorVersion: 0, patchVersion: 0)
        ) { return nil }

        guard let compressed = encodeHEIC(from: source, quality: 0.80),
              compressed.count < original.count else { return nil }

        guard await saveNewPhoto(compressed, uti: "public.heic", like: asset, keepDate: keepDate) else {
            return nil
        }
        return EditOutcome(newBytes: Int64(compressed.count))
    }

    /// Live Photo -> a normal HEIC still. Compare the embedded still with sampled
    /// motion frames and use a clearly sharper frame when one exists.
    static func liveStill(_ asset: PHAsset, keepDate: Bool) async -> EditOutcome? {
        guard let stillResource = resources(asset).still,
              let stillData = await readData(stillResource),
              let source = CGImageSourceCreateWithData(stillData as CFData, nil),
              let stillCG = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }

        let stillSharpness = sharpness(stillCG)
        let hasHDRGainMap = CGImageSourceCopyAuxiliaryDataInfoAtIndex(
            source, 0, kCGImageAuxiliaryDataTypeHDRGainMap
        ) != nil
        // Don't replace an HDR still with a frame that may have lost its gain map.
        let bestMotionFrame = hasHDRGainMap ? nil : await bestLiveFrame(asset, baselineSharpness: stillSharpness)
        if let frame = bestMotionFrame,
           let heic = encodeHEIC(frame, quality: 0.88, orientation: nil),
           await saveNewPhoto(heic, uti: "public.heic", like: asset, keepDate: keepDate) {
            return EditOutcome(newBytes: Int64(heic.count), usedFrame: true)
        }

        let uti = stillResource.uniformTypeIdentifier.lowercased()
        if uti == "public.heic" || uti == "public.heif" {
            guard await saveNewPhoto(stillData, uti: "public.heic", like: asset, keepDate: keepDate) else { return nil }
            return EditOutcome(newBytes: Int64(stillData.count), usedFrame: false)
        }

        guard let heic = encodeHEIC(from: source, quality: 0.88),
              await saveNewPhoto(heic, uti: "public.heic", like: asset, keepDate: keepDate) else { return nil }
        return EditOutcome(newBytes: Int64(heic.count), usedFrame: false)
    }

    /// Samples 15 points from the Live Photo motion clip. The still is retained unless
    /// a sampled frame is at least 8% sharper, avoiding arbitrary frame changes.
    static func bestLiveFrame(_ asset: PHAsset, baselineSharpness: Float) async -> CGImage? {
        guard let videoResource = resources(asset).video else { return nil }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("LiveFrame-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let filename = videoResource.originalFilename.isEmpty ? "live-photo.mov" : videoResource.originalFilename
        let url = directory.appendingPathComponent(filename)
        guard await writeFile(videoResource, to: url) else { return nil }

        let video = AVURLAsset(url: url)
        guard let duration = try? await video.load(.duration) else { return nil }
        let seconds = CMTimeGetSeconds(duration)
        guard seconds.isFinite, seconds > 0.25 else { return nil }

        let generator = AVAssetImageGenerator(asset: video)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 2048, height: 2048)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero

        var best: CGImage?
        var bestScore = baselineSharpness
        for sample in 1...15 {
            let fraction = Double(sample) / 16.0
            let time = CMTime(seconds: seconds * fraction, preferredTimescale: 600)
            guard let frame = try? generator.copyCGImage(at: time, actualTime: nil) else { continue }
            let score = sharpness(frame)
            if score > bestScore {
                bestScore = score
                best = frame
            }
        }
        guard bestScore >= baselineSharpness * 1.08 else { return nil }
        return best
    }

    /// Save the Live Photo's inner video as a normal video.
    static func liveVideo(_ asset: PHAsset, keepDate: Bool) async -> EditOutcome? {
        guard let videoRes = resources(asset).video else { return nil }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let name = videoRes.originalFilename.isEmpty ? "live.mov" : videoRes.originalFilename
        let url = dir.appendingPathComponent(name)
        guard await writeFile(videoRes, to: url) else { return nil }
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? videoRes.sizeBytes
        do {
            try await PHPhotoLibrary.shared().performChanges {
                let req = PHAssetCreationRequest.forAsset()
                let o = PHAssetResourceCreationOptions()
                o.shouldMoveFile = true
                req.addResource(with: .video, fileURL: url, options: o)
                if keepDate { req.creationDate = asset.creationDate }
                req.location = asset.location
            }
        } catch {
            try? FileManager.default.removeItem(at: dir)
            return nil
        }
        return EditOutcome(newBytes: size)
    }

    /// Laplacian variance at ~512 px, so frames and the still are compared on the same scale.
    static func sharpness(_ cg: CGImage) -> Float {
        let w0 = Double(cg.width), h0 = Double(cg.height)
        let scale = 512.0 / max(w0, h0)
        let w = max(Int(w0 * scale), 16), h = max(Int(h0 * scale), 16)
        var buf = [UInt8](repeating: 0, count: w * h)
        let ok = buf.withUnsafeMutableBytes { p -> Bool in
            guard let ctx = CGContext(
                data: p.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
            ) else { return false }
            ctx.interpolationQuality = .high
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard ok else { return 0 }
        var sum = 0.0, sumSq = 0.0, n = 0.0
        buf.withUnsafeBufferPointer { p in
            for y in 1..<(h - 1) {
                for x in 1..<(w - 1) {
                    let i = y * w + x
                    let v = 4 * Int(p[i]) - Int(p[i - 1]) - Int(p[i + 1]) - Int(p[i - w]) - Int(p[i + w])
                    let d = Double(v)
                    sum += d; sumSq += d * d; n += 1
                }
            }
        }
        let mean = sum / n
        return Float(sumSq / n - mean * mean)
    }
}

// MARK: - Library model

@MainActor
final class LibraryModel: ObservableObject {
    enum Policy {
        case launch(autoRefresh: Bool)
        case incremental
        case full
    }

    @Published var items: [MediaItem] = []
    @Published var version = 0
    @Published var isLoading = false
    @Published var progress = 0.0
    @Published var denied = false
    @Published var pendingCount = 0
    @Published var busyText: String?

    @Published var analyzing = false
    @Published var analysisDone = 0
    @Published var analysisTotal = 0
    @Published var analysisVersion = 0
    @Published var dupGroups: [[MediaItem]] = []

    private(set) var recs: [String: Rec] = [:]
    private(set) var hasLoadedOnce = false
    private var cacheLoaded = false
    private var pending: [PHAsset] = []
    private var analysisTask: Task<Void, Never>?

    // MARK: Loading

    func refresh(_ policy: Policy) async {
        guard !isLoading else { return }
        let status = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        guard status == .authorized || status == .limited else {
            denied = true
            return
        }
        denied = false
        isLoading = true
        progress = 0
        defer { isLoading = false }

        if !cacheLoaded {
            recs = await Task.detached(priority: .userInitiated) { Self.loadCache() }.value
            cacheLoaded = true
        }
        if case .full = policy {
            analysisTask?.cancel()
            analyzing = false
            recs = [:]
            dupGroups = []
        }

        // Enumerate the library (cheap: no file-size lookups) and split into cached / new.
        let snapshot = recs
        let split: ([MediaItem], [PHAsset], [String: Rec]) = await Task.detached(priority: .userInitiated) {
            let assets = Self.fetchAll()
            var known: [MediaItem] = []
            var pend: [PHAsset] = []
            var kept: [String: Rec] = [:]
            known.reserveCapacity(assets.count)
            for a in assets {
                let id = a.localIdentifier
                let mod = a.modificationDate?.timeIntervalSince1970 ?? 0
                if let r = snapshot[id], r.mod == mod {
                    known.append(MediaItem(id: id, asset: a, local: r.local, total: r.total))
                    kept[id] = r
                } else {
                    pend.append(a)
                }
            }
            return (known, pend, kept)
        }.value

        recs = split.2
        items = split.0
        version += 1
        pending = split.1

        let shouldMeasure: Bool
        switch policy {
        case .launch(let auto):
            // Skip the rescan unless the user asked for it, 50+ items are new, or this is the first run.
            shouldMeasure = auto || pending.count >= 50 || (items.isEmpty && !pending.isEmpty)
        case .incremental, .full:
            shouldMeasure = true
        }
        pendingCount = shouldMeasure ? 0 : pending.count

        if shouldMeasure && !pending.isEmpty {
            await measurePending()
        } else if shouldMeasure {
            saveCache()
        }
        hasLoadedOnce = true
        refreshDuplicates()
    }

    private func measurePending() async {
        let list = pending
        var built = items
        let total = max(list.count, 1)
        let chunk = 1000
        for start in stride(from: 0, to: list.count, by: chunk) {
            let part = Array(list[start..<min(start + chunk, list.count)])
            let measured: [(String, Rec)] = await Task.detached(priority: .userInitiated) {
                part.map { ($0.localIdentifier, Self.measure($0)) }
            }.value
            for (i, pair) in measured.enumerated() {
                recs[pair.0] = pair.1
                built.append(MediaItem(id: pair.0, asset: part[i], local: pair.1.local, total: pair.1.total))
            }
            items = built
            version += 1
            progress = Double(min(start + chunk, list.count)) / Double(total)
        }
        pending = []
        pendingCount = 0
        saveCache()
    }

    nonisolated static func fetchAll() -> [PHAsset] {
        let o = PHFetchOptions()
        o.includeAllBurstAssets = false
        o.predicate = NSPredicate(
            format: "mediaType == %d OR mediaType == %d",
            PHAssetMediaType.image.rawValue, PHAssetMediaType.video.rawValue
        )
        let r = PHAsset.fetchAssets(with: o)
        var out: [PHAsset] = []
        out.reserveCapacity(r.count)
        r.enumerateObjects { a, _, _ in out.append(a) }
        return out
    }

    nonisolated static func measure(_ asset: PHAsset) -> Rec {
        var local: Int64 = 0
        var total: Int64 = 0
        for res in PHAssetResource.assetResources(for: asset) {
            let n = res.sizeBytes
            total += n
            if res.isLocal { local += n }
        }
        return Rec(local: local, total: total,
                   mod: asset.modificationDate?.timeIntervalSince1970 ?? 0,
                   blur: nil, hash: nil)
    }

    nonisolated static func breakdown(of asset: PHAsset) -> [Part] {
        var bytes: [String: Int64] = [:]
        var local: [String: Bool] = [:]
        var order: [String] = []
        for res in PHAssetResource.assetResources(for: asset) {
            let label: String
            switch res.type {
            case .photo: label = "Original photo"
            case .fullSizePhoto: label = "Edited photo"
            case .alternatePhoto: label = "Alternate photo"
            case .pairedVideo: label = "Live video"
            case .fullSizePairedVideo: label = "Edited Live video"
            case .video: label = "Original video"
            case .fullSizeVideo: label = "Edited video"
            case .adjustmentData: label = "Edit data"
            default: label = "Other"
            }
            if bytes[label] == nil { order.append(label) }
            bytes[label, default: 0] += res.sizeBytes
            local[label] = (local[label] ?? true) && res.isLocal
        }
        return order.compactMap { l in
            guard let b = bytes[l], b > 0 else { return nil }
            return Part(label: l, bytes: b, local: local[l] ?? true)
        }
    }

    // MARK: Cache

    nonisolated static var cacheURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("cache-v1.json")
    }

    nonisolated static func loadCache() -> [String: Rec] {
        guard let d = try? Data(contentsOf: cacheURL),
              let r = try? JSONDecoder().decode([String: Rec].self, from: d) else { return [:] }
        return r
    }

    func saveCache() {
        let snapshot = recs
        Task.detached(priority: .utility) {
            if let d = try? JSONEncoder().encode(snapshot) {
                try? d.write(to: Self.cacheURL, options: .atomic)
            }
        }
    }

    // MARK: Blur + duplicates analysis

    func blur(of id: String) -> Float? {
        guard let r = recs[id], r.hash != "-" else { return nil }
        return r.blur
    }

    private func startAnalysis() {
        guard !analyzing else { return }
        let targets = items
            .filter { !$0.isVideo && recs[$0.id]?.hash == nil }
            .sorted { $0.date > $1.date }
            .map(\.asset)
        guard !targets.isEmpty else { return }
        activeJob = "blur"
        analyzing = true
        analysisDone = 0
        analysisTotal = targets.count
        analysisTask = Task {
            var processed = 0
            let batchSize = 240
            for start in stride(from: 0, to: targets.count, by: batchSize) {
                if Task.isCancelled { break }
                let batch = Array(targets[start..<min(start + batchSize, targets.count)])
                let results: [(String, Float, String)?] = await Task.detached(priority: .utility) {
                    Analyzer.run(batch)
                }.value
                for r in results {
                    if let r, var rec = recs[r.0] {
                        rec.blur = r.1
                        rec.hash = r.2
                        recs[r.0] = rec
                    }
                }
                processed += batch.count
                analysisDone = processed
                analysisVersion += 1
                if processed % 2400 == 0 {
                    saveCache()
                    refreshDuplicates()
                }
            }
            analyzing = false
            saveCache()
            refreshDuplicates()
            analysisVersion += 1
            jobFinished("blur")
        }
    }

    // MARK: Background analysis job (blur + duplicates)

    private var activeJob: String?

    func requestJob(_ key: String) {
        if activeJob == key { return }
        if activeJob == nil, key == "blur" { startAnalysis() }
    }

    func stopJob(_ key: String) {
        if key == "blur" { analysisTask?.cancel() }
    }

    private func jobFinished(_ key: String) {
        if activeJob == key { activeJob = nil }
    }

    func resetAnalysis() {
        analysisTask?.cancel()
        analyzing = false
        for k in recs.keys {
            recs[k]?.blur = nil
            recs[k]?.hash = nil
        }
        dupGroups = []
        analysisVersion += 1
        saveCache()
        // Restart once the cancelled run has wound down.
        Task {
            for _ in 0..<40 {
                if activeJob != "blur" { break }
                try? await Task.sleep(for: .milliseconds(250))
            }
            requestJob("blur")
        }
    }

    func refreshDuplicates() {
        let cands: [DupCandidate] = items.compactMap { it in
            guard !it.isVideo, !it.isScreenshot,
                  let hs = recs[it.id]?.hash, hs != "-",
                  let h = UInt64(hs, radix: 16),
                  h.nonzeroBitCount > 6, h.nonzeroBitCount < 58 else { return nil }
            return DupCandidate(item: it, hash: h)
        }
        Task.detached(priority: .utility) {
            let groups = DuplicateFinder.groups(cands)
            await MainActor.run {
                self.dupGroups = groups
                self.analysisVersion += 1
            }
        }
    }

    // MARK: Edit (compress screenshots / convert Live Photos)

    /// Runs the edit on each item, optionally deletes the originals afterwards.
    /// Returns a short summary for the toast and the ids that were deleted.
    func performEdit(kind: EditKind, items: [MediaItem], keepDate: Bool, deleteOriginals: Bool) async -> (String, Set<String>) {
        let todo = items.filter { item in
            switch kind {
            case .compress: return item.isScreenshot
            case .photoCompress: return item.asset.mediaType == .image && !item.isScreenshot && !item.isLive
            case .liveStill, .liveVideo, .liveBoth: return item.isLive
            }
        }
        guard !todo.isEmpty else { return ("Nothing to do for the selected items", []) }

        var okIDs = Set<String>()
        var failed = 0
        var origBytes: Int64 = 0
        var newBytes: Int64 = 0
        var frames = 0

        for (i, it) in todo.enumerated() {
            busyText = "Working… \(i + 1)/\(todo.count)"
            let asset = it.asset
            let r = await Task.detached(priority: .userInitiated) {
                await MediaEditor.process(kind: kind, asset: asset, keepDate: keepDate)
            }.value
            if let r {
                okIDs.insert(it.id)
                origBytes += it.size
                newBytes += r.newBytes
                if r.usedFrame { frames += 1 }
            } else {
                failed += 1
            }
        }

        if !okIDs.isEmpty {
            busyText = "Updating…"
            await refresh(.incremental)         // measure the newly saved copies
        }

        var deleted = Set<String>()
        if deleteOriginals && !okIDs.isEmpty {
            if await delete(ids: okIDs) != nil { deleted = okIDs }
        }
        busyText = nil

        let n = okIDs.count
        let saved = max(origBytes - newBytes, 0)
        var msg: String
        switch kind {
        case .compress:
            msg = deleted.isEmpty
                ? "Saved \(n) compressed screenshots · delete originals to free ≈\(formatBytes(saved))"
                : "Compressed \(n) screenshots · freed ≈\(formatBytes(saved))"
        case .photoCompress:
            msg = deleted.isEmpty
                ? "Saved \(n) optimized photos · potential space saved ≈\(formatBytes(saved)); originals kept"
                : "Optimized \(n) photos · freed ≈\(formatBytes(saved))"
        case .liveStill:
            msg = deleted.isEmpty
                ? "Saved \(n) normal photos · delete originals to free ≈\(formatBytes(saved))"
                : "Converted \(n) to normal photos · freed ≈\(formatBytes(saved))"
        case .liveVideo:
            msg = deleted.isEmpty ? "Saved \(n) videos" : "Saved \(n) videos · originals deleted"
        case .liveBoth:
            msg = deleted.isEmpty ? "Saved \(n) photos + videos" : "Saved \(n) photos + videos · originals deleted"
        }
        if frames > 0 { msg += " · \(frames) from a sharper video frame" }
        if failed > 0 { msg += " · \(failed) skipped" }
        if okIDs.isEmpty {
            msg = kind == .photoCompress
                ? "Nothing optimized · selected photos may be RAW, iCloud-only, unreadable, or already smaller than the HEIC result"
                : "Nothing saved · \(failed) skipped (iCloud-only, unreadable, or already small)"
        }
        return (msg, deleted)
    }

    // MARK: Delete

    /// Returns freed bytes, or nil if the user declined the system prompt / it failed.
    func delete(ids: Set<String>) async -> Int64? {
        let targets = items.filter { ids.contains($0.id) }
        guard !targets.isEmpty else { return 0 }
        let freed = targets.reduce(Int64(0)) { $0 + $1.size }
        let assets = targets.map(\.asset)
        do {
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.deleteAssets(assets as NSArray)
            }
        } catch {
            return nil
        }
        items.removeAll { ids.contains($0.id) }
        for id in ids { recs.removeValue(forKey: id) }
        dupGroups = dupGroups
            .map { g in g.filter { !ids.contains($0.id) } }
            .filter { $0.count > 1 }
        version += 1
        saveCache()
        return freed
    }
}

// MARK: - Section cache

struct Sig: Equatable {
    var version = -1
    var analysisVersion = -1
    var sort: SortKey = .size
    var desc = true
    var blur = 0.0
    var countICloud = true
}

final class ListCache {
    var d: [MediaFilter: [SectionData]] = [:]
    var sig = Sig()
    var sigs: [MediaFilter: Sig] = [:]
    var byID: [String: MediaItem] = [:]
    var byIDVersion = -1
}

struct PreviewRequest: Identifiable {
    let id = UUID()
    let list: [MediaItem]
    let index: Int
}

extension View {
    /// Native Liquid Glass on iOS 26+, material fallback on iOS 17–25.
    @ViewBuilder
    func liquidGlass<S: Shape>(in shape: S) -> some View {
        if #available(iOS 26.0, *) {
            self.glassEffect(in: shape)
        } else {
            self.background(.ultraThinMaterial, in: shape)
        }
    }
}

struct EditOptionsView: View {
    let kind: EditKind
    let count: Int
    let onStart: (_ keepDate: Bool, _ deleteOriginals: Bool) -> Void
    let onCancel: () -> Void

    @State private var deleteOriginals: Bool

    init(kind: EditKind, count: Int,
         onStart: @escaping (_ keepDate: Bool, _ deleteOriginals: Bool) -> Void,
         onCancel: @escaping () -> Void) {
        self.kind = kind
        self.count = count
        self.onStart = onStart
        self.onCancel = onCancel
        // Live Photo conversions default to deleting the original Live Photo after
        // the new still/video has been saved. Other optimizations keep originals.
        _deleteOriginals = State(initialValue: kind == .liveStill || kind == .liveVideo || kind == .liveBoth)
    }

    private var title: String {
        switch kind {
        case .compress: return "Compress \(count) screenshot\(count == 1 ? "" : "s") to HEIC"
        case .photoCompress: return "Optimize \(count) photo\(count == 1 ? "" : "s") to HEIC"
        case .liveStill: return "Convert \(count) Live Photo\(count == 1 ? "" : "s") to normal pictures"
        case .liveVideo: return "Save the video of \(count) Live Photo\(count == 1 ? "" : "s")"
        case .liveBoth: return "Save picture + video for \(count) Live Photo\(count == 1 ? "" : "s")"
        }
    }

    private var note: String {
        if kind == .liveVideo && deleteOriginals { return "Deleting the original Live Photo also removes its still picture." }
        if kind == .photoCompress && !deleteOriginals {
            return "The optimized HEIC copy is saved at full pixel dimensions. The original stays; delete it later to reclaim the space."
        }
        return deleteOriginals
            ? "Originals are deleted only after the new copies are saved. iOS will ask you to confirm."
            : "Originals stay untouched. Deleting them later is what actually frees space."
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 10) {
                Image(systemName: kind == .liveStill || kind == .liveVideo || kind == .liveBoth ? "livephoto" : "sparkles")
                    .font(.title2)
                    .foregroundStyle(.tint)
                Text(title).font(.headline)
            }

            VStack(alignment: .leading, spacing: 8) {
                Text("Original photo handling").font(.subheadline.weight(.semibold))
                HStack(spacing: 10) {
                    Button {
                        deleteOriginals = false
                    } label: {
                        Label("Keep", systemImage: deleteOriginals ? "archivebox" : "checkmark.circle.fill")
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                            .foregroundStyle(deleteOriginals ? .primary : .white)
                            .background(deleteOriginals ? Color.clear : Color.accentColor.opacity(0.9), in: Capsule())
                    }
                    Button {
                        deleteOriginals = true
                    } label: {
                        Label("Delete", systemImage: deleteOriginals ? "checkmark.circle.fill" : "trash")
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                            .foregroundStyle(deleteOriginals ? .white : .primary)
                            .background(deleteOriginals ? Color.red.opacity(0.88) : Color.clear, in: Capsule())
                    }
                }
                .buttonStyle(.plain)
                .liquidGlass(in: Capsule())
                Text(note).font(.footnote).foregroundStyle(.secondary)
            }

            HStack {
                Button("Cancel", role: .cancel) { onCancel() }
                Spacer()
                Button {
                    onStart(true, deleteOriginals)
                } label: {
                    Text(deleteOriginals ? "Save, then delete original" : "Save optimized copy").bold()
                }
                .buttonStyle(.borderedProminent)
                .tint(deleteOriginals ? .red : .accentColor)
            }
        }
        .padding(22)
        .liquidGlass(in: RoundedRectangle(cornerRadius: 28, style: .continuous))
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .presentationBackground(.clear)
        .presentationDragIndicator(.visible)
        .presentationDetents([.height(300)])
    }
}

// MARK: - Edit dialogs + busy overlay

struct EditActions: ViewModifier {
    @ObservedObject var model: LibraryModel
    @ObservedObject var toaster: Toaster
    @Binding var request: EditRequest?
    let onFinished: (Set<String>) -> Void

    @State private var chosen: EditKind?

    private var stage1: Binding<Bool> {
        Binding(
            get: { request != nil && request?.kind == nil && chosen == nil },
            set: { if !$0, chosen == nil, request?.kind == nil { request = nil } }
        )
    }

    private var stage2: Binding<Bool> {
        Binding(get: { request?.kind != nil }, set: { if !$0 { request = nil } })
    }

    private func choose(_ k: EditKind) {
        chosen = k
        // Let the first dialog finish dismissing before showing the second.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) {
            request?.kind = k
            chosen = nil
        }
    }

    private func run(keepDate: Bool, deleteOriginals: Bool) {
        guard let req = request, let kind = req.kind else { return }
        request = nil
        Task {
            let (msg, deleted) = await model.performEdit(kind: kind, items: req.items,
                                                         keepDate: keepDate, deleteOriginals: deleteOriginals)
            toaster.show(msg)
            onFinished(deleted)
        }
    }

    func body(content: Content) -> some View {
        content
            .confirmationDialog("Live Editor", isPresented: stage1, titleVisibility: .visible) {
                Button("Convert to normal picture") { choose(.liveStill) }
                Button("Only video") { choose(.liveVideo) }
                Button("Picture + video (separate)") { choose(.liveBoth) }
                Button("Cancel", role: .cancel) { request = nil }
            } message: {
                Text("A normal picture keeps the current shot and is saved as HEIC.")
            }
            .sheet(isPresented: stage2) {
                EditOptionsView(
                    kind: request?.kind ?? .compress,
                    count: request?.items.count ?? 0,
                    onStart: { keepDate, del in run(keepDate: keepDate, deleteOriginals: del) },
                    onCancel: { request = nil }
                )
            }
            .overlay {
                if let t = model.busyText {
                    ZStack {
                        Color.black.opacity(0.45).ignoresSafeArea()
                        VStack(spacing: 10) {
                            ProgressView().tint(.white)
                            Text(t).font(.footnote).foregroundStyle(.white)
                        }
                        .padding(20)
                        .liquidGlass(in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                    }
                }
            }
    }
}

// MARK: - Main view

struct ContentView: View {
    @StateObject private var model = LibraryModel()
    @StateObject private var toaster = Toaster()
    @Environment(\.scenePhase) private var scenePhase

    @AppStorage("refreshOnLaunch") private var refreshOnLaunch = false
    @AppStorage("blurThreshold") private var blurThreshold = 60.0
    @AppStorage("countICloud") private var countICloud = true
    @AppStorage("allowDownloads") private var allowDownloads = false

    @State private var pageID: MediaFilter? = .photos
    @State private var filtersVisible = true
    @State private var sortKey: SortKey = .size
    @State private var descending = true
    @State private var cache = ListCache()

    @State private var selecting = false
    @State private var selection = Set<String>()
    @State private var dragSelecting = false
    @State private var preview: PreviewRequest?
    @State private var showSettings = false
    @State private var editRequest: EditRequest?
    @State private var jobDebounce: Task<Void, Never>?

    private var current: MediaFilter { pageID ?? .all }

    // MARK: Data

    private func sig(for f: MediaFilter) -> Sig {
        var g = Sig(version: model.version, analysisVersion: 0, sort: sortKey, desc: descending,
                    blur: 0, countICloud: countICloud)
        switch f {
        case .blurry: g.analysisVersion = model.analysisVersion; g.blur = blurThreshold
        case .duplicates: g.analysisVersion = model.analysisVersion
        default: break
        }
        return g
    }

    private func sections(for f: MediaFilter) -> [SectionData] {
        let g = sig(for: f)
        if cache.sigs[f] == g, let c = cache.d[f] { return c }
        let built = buildSections(f)
        cache.d[f] = built
        cache.sigs[f] = g
        return built
    }

    private func include(_ it: MediaItem, _ f: MediaFilter) -> Bool {
        switch f {
        case .photos: return it.asset.mediaType == .image && !it.isScreenshot && !it.isLive
        case .all: return true
        case .videos: return it.isVideo
        case .screenshots: return it.isScreenshot
        case .live: return it.isLive
        case .big: return it.size > 50_000_000
        case .blurry:
            guard !it.isVideo, !it.isScreenshot, let b = model.blur(of: it.id) else { return false }
            return b < Float(blurThreshold)
        case .duplicates: return false
        }
    }

    private func buildSections(_ f: MediaFilter) -> [SectionData] {
        if f == .duplicates {
            return model.dupGroups.enumerated().map { i, g in
                let extra = g.dropFirst().reduce(Int64(0)) { $0 + $1.size }
                return SectionData(
                    id: "dup-\(i)",
                    title: "Group \(i + 1) · \(g.count) photos · \(formatBytes(extra)) extra",
                    items: g
                )
            }
        }
        let base = model.items.filter { include($0, f) }
        let sorted = base.sorted {
            switch sortKey {
            case .size: return descending ? $0.size > $1.size : $0.size < $1.size
            case .date: return descending ? $0.date > $1.date : $0.date < $1.date
            }
        }
        return [SectionData(id: "main", title: nil, items: sorted)]
    }

    private var selectedBytes: Int64 {
        selection.reduce(Int64(0)) { $0 + (model.recs[$1]?.size ?? 0) }
    }

    // MARK: Body

    var body: some View {
        let _ = SizeMode.sync(countICloud, allowDownloads)
        NavigationStack {
            Group {
                if model.denied {
                    ContentUnavailableView(
                        "Photos access needed",
                        systemImage: "photo.on.rectangle.angled",
                        description: Text("Allow access in Settings › Privacy & Security › Photos.")
                    )
                } else {
                    VStack(spacing: 0) {
                        if filtersVisible {
                            chipBar
                                .transition(.move(edge: .top).combined(with: .opacity))
                        }
                        if model.isLoading {
                            VStack(spacing: 3) {
                                ProgressView(value: model.progress)
                                Text("Measuring new items… \(Int(model.progress * 100))%")
                                    .font(.caption2).foregroundStyle(.secondary)
                            }
                            .padding(.horizontal).padding(.bottom, 4)
                        } else if model.pendingCount > 0 {
                            HStack {
                                Text("\(model.pendingCount) new items")
                                    .font(.footnote)
                                Spacer()
                                Button("Refresh") { Task { await model.refresh(.incremental) } }
                                    .font(.footnote.weight(.semibold))
                            }
                            .padding(.horizontal).padding(.bottom, 6)
                        }
                        pager
                    }
                }
            }
            .navigationTitle("Photo Cleaner")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { toolbarContent }
            .safeAreaInset(edge: .bottom) { if selecting { selectionBar } }
            .task { await model.refresh(.launch(autoRefresh: refreshOnLaunch)) }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active && model.hasLoadedOnce {
                    Task { await model.refresh(.launch(autoRefresh: refreshOnLaunch)) }
                }
            }
            .onChange(of: pageID) { _, new in
                // Only start analysis once you stay on the tab (not while swiping past it).
                jobDebounce?.cancel()
                if new == .blurry || new == .duplicates {
                    jobDebounce = Task {
                        try? await Task.sleep(for: .seconds(1))
                        if !Task.isCancelled { await model.requestJob("blur") }
                    }
                }
            }
            .onChange(of: countICloud) { _, _ in model.refreshDuplicates() }
            .fullScreenCover(item: $preview) { req in
                PreviewView(model: model, toaster: toaster, list: req.list, index: req.index)
            }
            .sheet(isPresented: $showSettings) {
                SettingsView(
                    model: model,
                    onRefresh: { Task { await model.refresh(.incremental) } },
                    onFull: { Task { await model.refresh(.full) } }
                )
            }
        }
        .toastLayer(toaster)
        .modifier(EditActions(model: model, toaster: toaster, request: $editRequest,
                              onFinished: { _ in selection.removeAll(); selecting = false }))
    }

    // MARK: Chips + pager

    private var chipBar: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(MediaFilter.allCases) { f in
                        Button {
                            withAnimation { pageID = f }
                        } label: {
                            Text(f.rawValue)
                                .font(.subheadline.weight(.medium))
                                .padding(.horizontal, 13).padding(.vertical, 7)
                                .background(current == f ? Color.accentColor.opacity(0.82) : Color.clear, in: Capsule())
                                .foregroundStyle(current == f ? Color.white : Color.primary)
                                .liquidGlass(in: Capsule())
                        }
                        .id("chip-\(f.rawValue)")
                    }
                }
                .padding(.horizontal).padding(.vertical, 8)
            }
            .onChange(of: pageID) { _, new in
                if let new { withAnimation { proxy.scrollTo("chip-\(new.rawValue)", anchor: .center) } }
            }
        }
    }

    private var pager: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(spacing: 0) {
                ForEach(MediaFilter.allCases) { f in
                    GridPage(
                        filter: f,
                        sections: sections(for: f),
                        model: model,
                        selecting: $selecting,
                        selection: $selection,
                        dragSelecting: $dragSelecting,
                        filtersVisible: $filtersVisible,
                        onOpen: { item, list in
                            if let i = list.firstIndex(of: item) {
                                preview = PreviewRequest(list: list, index: i)
                            }
                        },
                        onRefresh: { await model.refresh(.incremental) },
                        onAutoSelectDuplicates: autoSelectDuplicates
                    )
                    .containerRelativeFrame(.horizontal)
                    .id(f)
                }
            }
            .scrollTargetLayout()
        }
        .scrollTargetBehavior(.paging)
        .scrollPosition(id: $pageID)
        .scrollDisabled(selecting || dragSelecting)
    }

    // MARK: Toolbar / selection bar

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            Menu {
                Picker("Sort by", selection: $sortKey) {
                    ForEach(SortKey.allCases) { Text($0.rawValue).tag($0) }
                }
                Button {
                    descending.toggle()
                } label: {
                    Label(descending ? "Largest / newest first" : "Smallest / oldest first",
                          systemImage: "arrow.up.arrow.down")
                }
            } label: {
                Label("\(sortKey.rawValue) \(descending ? "↓" : "↑")",
                      systemImage: "arrow.up.arrow.down.circle")
            }
        }
        ToolbarItemGroup(placement: .topBarTrailing) {
            Button(selecting ? "Cancel" : "Select") {
                selecting.toggle()
                if !selecting { selection.removeAll() }
            }
            Button { showSettings = true } label: { Image(systemName: "gearshape") }
        }
    }

    private func kinds() -> (shots: Int, lives: Int, photos: Int) {
        if cache.byIDVersion != model.version {
            cache.byID = Dictionary(model.items.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            cache.byIDVersion = model.version
        }
        var shots = 0, lives = 0, photos = 0
        for id in selection {
            if let item = cache.byID[id] {
                if item.isScreenshot { shots += 1 }
                else if item.isLive { lives += 1 }
                else if item.asset.mediaType == .image { photos += 1 }
            }
        }
        return (shots, lives, photos)
    }

    private var selectionBar: some View {
        let counts = kinds()
        return ZStack {
            HStack {
                Button("Select all") {
                    selection = Set(sections(for: current).flatMap(\.items).map(\.id))
                }
                .lineLimit(1)
                Spacer(minLength: 8)
                Button(role: .destructive) {
                    deleteSelected()
                } label: {
                    Image(systemName: "trash")
                        .font(.body.weight(.semibold))
                        .padding(10)
                }
                .disabled(selection.isEmpty)
            }

            HStack(spacing: 18) {
                if counts.shots > 0 {
                    Button { startCompress() } label: {
                        Label("Compress", systemImage: "arrow.down.right.and.arrow.up.left")
                            .font(.body.weight(.semibold)).lineLimit(1)
                    }
                }
                if counts.photos > 0 {
                    Button { startPhotoOptimize() } label: {
                        Label("Optimize", systemImage: "sparkles")
                            .font(.body.weight(.semibold)).lineLimit(1)
                    }
                }
                if counts.lives > 0 {
                    Button { startLive() } label: {
                        Label("Live Editor", systemImage: "livephoto")
                            .font(.body.weight(.semibold)).lineLimit(1)
                    }
                }
            }
            .lineLimit(1)
            .minimumScaleFactor(0.8)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .liquidGlass(in: Capsule())
        .padding(.horizontal, 10)
        .padding(.vertical, 4)
    }

    private func selectedItems() -> [MediaItem] {
        let ids = selection
        return model.items.filter { ids.contains($0.id) }
    }

    private func startCompress() {
        let shots = selectedItems().filter { $0.isScreenshot }
        if shots.isEmpty { toaster.show("Select some screenshots first") }
        else { editRequest = EditRequest(items: shots, kind: .compress) }
    }

    private func startPhotoOptimize() {
        let photos = selectedItems().filter {
            $0.asset.mediaType == .image && !$0.isScreenshot && !$0.isLive
        }
        if photos.isEmpty { toaster.show("Select ordinary photos first") }
        else { editRequest = EditRequest(items: photos, kind: .photoCompress) }
    }

    private func startLive() {
        let lives = selectedItems().filter { $0.isLive }
        if lives.isEmpty { toaster.show("Select some Live Photos first") }
        else { editRequest = EditRequest(items: lives, kind: nil) }
    }

    private func autoSelectDuplicates() {
        selection = Set(model.dupGroups.flatMap { $0.dropFirst().map(\.id) })
        selecting = true
    }

    private func deleteSelected() {
        let ids = selection
        Task {
            if let freed = await model.delete(ids: ids) {
                selection.removeAll()
                selecting = false
                toaster.show("Deleted \(ids.count) items · freed \(formatBytes(freed))")
            }
        }
    }
}

// MARK: - One swipeable page (grid)

struct FramePref: PreferenceKey {
    static var defaultValue: [String: CGRect] = [:]
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue()) { $1 }
    }
}

struct GridScrollOffsetPref: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}

struct GridContentHeightPref: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = max(value, nextValue()) }
}

struct GridPage: View {
    let filter: MediaFilter
    let sections: [SectionData]
    @ObservedObject var model: LibraryModel
    @Binding var selecting: Bool
    @Binding var selection: Set<String>
    @Binding var dragSelecting: Bool
    @Binding var filtersVisible: Bool
    let onOpen: (MediaItem, [MediaItem]) -> Void
    let onRefresh: () async -> Void
    let onAutoSelectDuplicates: () -> Void

    @State private var itemFrames: [String: CGRect] = [:]
    @State private var dragAdds: Bool?
    @State private var lastScrollOffset: CGFloat = 0
    @State private var currentScrollOffset: CGFloat = 0
    @State private var contentHeight: CGFloat = 1
    @State private var viewportHeight: CGFloat = 1
    @State private var isScrubbing = false

    private let columns = [GridItem(.adaptive(minimum: 110), spacing: 2)]

    private var flat: [MediaItem] { sections.flatMap(\.items) }

    private var summary: String {
        let all = flat
        let bytes = all.reduce(Int64(0)) { $0 + $1.size }
        return "\(all.count) items · \(formatBytes(bytes))\(SizeMode.countICloud ? " incl. iCloud" : " on this iPhone")"
    }

    var body: some View {
        GeometryReader { viewport in
            ScrollViewReader { scrollProxy in
                ZStack(alignment: .trailing) {
                    ScrollView {
                        VStack(spacing: 0) {
                            GeometryReader { marker in
                                Color.clear.preference(
                                    key: GridScrollOffsetPref.self,
                                    value: -marker.frame(in: .named("grid-scroll-\(filter.rawValue)")).minY
                                )
                            }
                            .frame(height: 0)

                            Text(summary)
                                .font(.footnote).foregroundStyle(.secondary)
                                .padding(.bottom, 6)

                            if filter == .blurry || filter == .duplicates { analysisBanner }
                            if filter == .duplicates && !model.dupGroups.isEmpty {
                                Button { onAutoSelectDuplicates() } label: {
                                    Label("Auto-select extras (keeps the largest of each group)",
                                          systemImage: "checkmark.circle")
                                        .font(.footnote.weight(.semibold))
                                }
                                .padding(.bottom, 8)
                            }

                            if flat.isEmpty {
                                emptyState.padding(.top, 60)
                            } else {
                                LazyVGrid(columns: columns, spacing: 2) {
                                    ForEach(sections) { section in
                                        Section {
                                            ForEach(section.items) { item in cell(item).id(item.id) }
                                        } header: {
                                            if let title = section.title {
                                                Text(title)
                                                    .font(.footnote.weight(.semibold))
                                                    .frame(maxWidth: .infinity, alignment: .leading)
                                                    .padding(.horizontal, 8).padding(.vertical, 6)
                                                    .background(Color.gray.opacity(0.12))
                                            }
                                        }
                                    }
                                }
                                .coordinateSpace(name: "grid")
                                .onPreferenceChange(FramePref.self) { itemFrames = $0 }
                                // In Select mode, a finger swipe paints selection across tiles.
                                .simultaneousGesture(
                                    DragGesture(minimumDistance: 6, coordinateSpace: .named("grid"))
                                        .onChanged { value in
                                            guard selecting else { return }
                                            dragSelecting = true
                                            applyDrag(at: value.location)
                                        }
                                        .onEnded { _ in
                                            dragSelecting = false
                                            dragAdds = nil
                                        }
                                )
                                // Long-press from browse mode still enters selection and starts a swipe.
                                .simultaneousGesture(
                                    LongPressGesture(minimumDuration: 0.3)
                                        .sequenced(before: DragGesture(minimumDistance: 0, coordinateSpace: .named("grid")))
                                        .onChanged { value in
                                            if case .second(true, let drag) = value {
                                                if !selecting { selecting = true }
                                                dragSelecting = true
                                                if let point = drag?.location { applyDrag(at: point) }
                                            }
                                        }
                                        .onEnded { _ in
                                            dragSelecting = false
                                            dragAdds = nil
                                        }
                                )
                            }
                        }
                        .background(GeometryReader { content in
                            Color.clear.preference(key: GridContentHeightPref.self, value: content.size.height)
                        })
                    }
                    .coordinateSpace(name: "grid-scroll-\(filter.rawValue)")
                    .scrollIndicators(.visible)
                    .scrollDisabled(dragSelecting)
                    .refreshable { await onRefresh() }
                    .onPreferenceChange(GridScrollOffsetPref.self) { offset in
                        let delta = offset - lastScrollOffset
                        if offset < 3 {
                            withAnimation(.easeOut(duration: 0.2)) { filtersVisible = true }
                        } else if delta > 2 {
                            withAnimation(.easeOut(duration: 0.2)) { filtersVisible = false }
                        } else if delta < -2 {
                            withAnimation(.easeOut(duration: 0.2)) { filtersVisible = true }
                        }
                        lastScrollOffset = offset
                        currentScrollOffset = max(0, offset)
                    }
                    .onPreferenceChange(GridContentHeightPref.self) { contentHeight = max($0, 1) }
                    .onAppear { viewportHeight = viewport.size.height }
                    .onChange(of: viewport.size.height) { _, value in viewportHeight = value }

                    // Larger thumb while touched; drag it to jump through the grid.
                    if contentHeight > viewportHeight + 20 {
                        let trackHeight = max(viewport.size.height - 12, 1)
                        let thumbHeight = min(trackHeight, max(42, trackHeight * viewportHeight / contentHeight))
                        let maxThumbTravel = max(trackHeight - thumbHeight, 0)
                        let progress = min(max(currentScrollOffset / max(contentHeight - viewportHeight, 1), 0), 1)
                        ZStack(alignment: .top) {
                            Capsule().fill(Color.secondary.opacity(0.14))
                                .frame(width: isScrubbing ? 10 : 4, height: trackHeight)
                            Capsule().fill(Color.secondary.opacity(isScrubbing ? 0.85 : 0.55))
                                .frame(width: isScrubbing ? 10 : 4, height: thumbHeight)
                                .offset(y: maxThumbTravel * progress)
                        }
                        .frame(width: 18, height: trackHeight)
                        .contentShape(Rectangle())
                        .gesture(
                            DragGesture(minimumDistance: 0)
                                .onChanged { value in
                                    isScrubbing = true
                                    let p = min(max(value.location.y / trackHeight, 0), 1)
                                    let index = min(max(Int(p * CGFloat(max(flat.count - 1, 0))), 0), max(flat.count - 1, 0))
                                    if flat.indices.contains(index) {
                                        scrollProxy.scrollTo(flat[index].id, anchor: .top)
                                    }
                                }
                                .onEnded { _ in isScrubbing = false }
                        )
                        .animation(.easeOut(duration: 0.12), value: isScrubbing)
                        .padding(.trailing, 1)
                    }
                }
            }
        }
    }

    private var banner: (running: Bool, done: Int, total: Int) {
        (model.analyzing, model.analysisDone, model.analysisTotal)
    }

    private func cell(_ item: MediaItem) -> some View {
        Cell(item: item, selecting: selecting, selected: selection.contains(item.id))
            .background(
                GeometryReader { proxy in
                    Color.clear.preference(
                        key: FramePref.self,
                        value: [item.id: proxy.frame(in: .named("grid"))]
                    )
                }
            )
            .onTapGesture {
                if selecting {
                    if selection.contains(item.id) { selection.remove(item.id) } else { selection.insert(item.id) }
                } else {
                    onOpen(item, flat)
                }
            }
    }

    private func applyDrag(at point: CGPoint) {
        guard let id = itemFrames.first(where: { $0.value.contains(point) })?.key else { return }
        if dragAdds == nil { dragAdds = !selection.contains(id) }
        if dragAdds == true { selection.insert(id) } else { selection.remove(id) }
    }

    @ViewBuilder
    private var analysisBanner: some View {
        if banner.running {
            VStack(spacing: 3) {
                ProgressView(value: Double(banner.done), total: Double(max(banner.total, 1)))
                HStack {
                    Text("Analyzing newest first… \(banner.done)/\(banner.total)")
                        .font(.caption2).foregroundStyle(.secondary)
                    Spacer()
                    Button("Stop") { model.stopJob("blur") }
                        .font(.caption2.weight(.semibold))
                }
                Text("Blur detection is a rough sharpness estimate. Preview photos at full size before deleting them.")
                    .font(.caption2).foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal).padding(.bottom, 8)
        }
    }

    @ViewBuilder
    private var emptyState: some View {
        switch filter {
        case .blurry:
            ContentUnavailableView("No blurry photos", systemImage: "camera.metering.unknown",
                                   description: Text(model.analyzing ? "Still analyzing…" : "Raise the blur threshold in Settings to flag more."))
        case .duplicates:
            ContentUnavailableView("No duplicates found", systemImage: "square.on.square",
                                   description: Text(model.analyzing ? "Still analyzing…" : "Only photos with the same pixel size and near-identical content are grouped."))
        default:
            ContentUnavailableView("Nothing here", systemImage: "photo")
        }
    }
}

// MARK: - Grid cell

struct Cell: View {
    let item: MediaItem
    let selecting: Bool
    let selected: Bool
    var tag: String? = nil

    var body: some View {
        Color.gray.opacity(0.15)
            .aspectRatio(1, contentMode: .fit)
            .overlay(Thumbnail(asset: item.asset))
            .clipped()
            .overlay(alignment: .bottomLeading) {
                HStack(spacing: 3) {
                    if item.local < item.total {
                        Image(systemName: "icloud").font(.system(size: 9))
                    }
                    Text(item.size == 0 && item.total > 0 ? "iCloud" : formatBytes(item.size))
                        .font(.caption2.bold())
                }
                .padding(.horizontal, 5).padding(.vertical, 2)
                .background(Color.black.opacity(0.6))
                .foregroundStyle(.white)
                .clipShape(RoundedRectangle(cornerRadius: 4))
                .padding(4)
            }
            .overlay(alignment: .topLeading) {
                if item.isLive {
                    Text("LIVE")
                        .font(.system(size: 9, weight: .bold))
                        .padding(.horizontal, 4).padding(.vertical, 2)
                        .background(Color.yellow)
                        .foregroundStyle(.black)
                        .clipShape(RoundedRectangle(cornerRadius: 3))
                        .padding(4)
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if let tag {
                    Text(tag)
                        .font(.system(size: 9, weight: .bold))
                        .padding(.horizontal, 5).padding(.vertical, 2)
                        .background(Color.orange)
                        .foregroundStyle(.white)
                        .clipShape(RoundedRectangle(cornerRadius: 4))
                        .padding(4)
                }
                if item.isVideo {
                    let s = Int(item.asset.duration)
                    Text(String(format: "%d:%02d", s / 60, s % 60))
                        .font(.caption2)
                        .foregroundStyle(.white)
                        .shadow(radius: 2)
                        .padding(4)
                }
            }
            .overlay(alignment: .topTrailing) {
                if selecting {
                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                        .font(.title3)
                        .foregroundStyle(selected ? Color.accentColor : Color.white)
                        .shadow(radius: 2)
                        .padding(4)
                }
            }
            .overlay { if selected { Color.accentColor.opacity(0.25) } }
            .contentShape(Rectangle())
    }
}

struct Thumbnail: View {
    let asset: PHAsset
    @State private var image: UIImage?
    @State private var requestID: PHImageRequestID?
    @State private var unavailable = false

    var body: some View {
        ZStack {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else if unavailable {
                Image(systemName: "icloud.slash")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ProgressView().controlSize(.small)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
        .onAppear {
            guard image == nil, requestID == nil else { return }
            let options = PHImageRequestOptions()
            options.deliveryMode = .highQualityFormat
            options.resizeMode = .exact
            options.isNetworkAccessAllowed = SizeMode.allowDownloads
            requestID = PHImageManager.default().requestImage(
                for: asset,
                targetSize: CGSize(width: 560, height: 560),
                contentMode: .aspectFill,
                options: options
            ) { result, info in
                DispatchQueue.main.async {
                    let degraded = (info?[PHImageResultIsDegradedKey] as? Bool) ?? false
                    if let result, !degraded {
                        image = result
                        unavailable = false
                    } else if result == nil,
                              (info?[PHImageCancelledKey] as? Bool) != true {
                        unavailable = true
                    }
                }
            }
        }
        .onDisappear {
            if let id = requestID { PHImageManager.default().cancelImageRequest(id) }
            requestID = nil
        }
    }
}

// MARK: - Full-screen preview

struct PreviewView: View {
    @ObservedObject var model: LibraryModel
    @ObservedObject var toaster: Toaster
    @State private var list: [MediaItem]
    @State private var index: Int
    @State private var dragY: CGFloat = 0
    @State private var zoom: CGFloat = 1
    @State private var editRequest: EditRequest?
    @State private var parts: [Part] = []
    @Environment(\.dismiss) private var dismiss

    init(model: LibraryModel, toaster: Toaster, list: [MediaItem], index: Int) {
        _model = ObservedObject(wrappedValue: model)
        _toaster = ObservedObject(wrappedValue: toaster)
        _list = State(initialValue: list)
        _index = State(initialValue: index)
    }

    private var current: MediaItem? { list.indices.contains(index) ? list[index] : nil }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            if let item = current {
                media(item)
                    .id(item.id)
                    .offset(y: dragY)
                    .scaleEffect(1 - min(dragY / 1500, 0.15))
            }
        }
        .contentShape(Rectangle())
        .simultaneousGesture(dragGesture)
        .overlay(alignment: .top) { topBar }
        .overlay(alignment: .bottom) { bottomPanel }
        .toastLayer(toaster)
        .onChange(of: current?.id) { _, _ in zoom = 1 }
        .modifier(EditActions(model: model, toaster: toaster, request: $editRequest, onFinished: { deleted in
            guard !deleted.isEmpty else { return }
            list.removeAll { deleted.contains($0.id) }
            if list.isEmpty { dismiss() } else { index = min(index, list.count - 1) }
        }))
        .task(id: current?.id) {
            if let c = current { parts = LibraryModel.breakdown(of: c.asset) } else { parts = [] }
        }
        .preferredColorScheme(.dark)
    }

    @ViewBuilder
    private func media(_ item: MediaItem) -> some View {
        if item.isVideo {
            VideoView(asset: item.asset)
        } else {
            // Photos, screenshots and Live Photos: pinch / double-tap to zoom, drag to pan.
            ZoomView(scale: $zoom) {
                ZStack {
                    StillView(asset: item.asset, highRes: zoom > 1.5)
                    if item.isLive {
                        LivePhotoPlayer(asset: item.asset)
                            .opacity(zoom > 1.01 ? 0 : 1)
                            .allowsHitTesting(zoom <= 1.01)
                    }
                }
            }
        }
    }

    // Swipe down = close, swipe sideways = previous / next.
    private var dragGesture: some Gesture {
        DragGesture(minimumDistance: 12)
            .onChanged { v in
                if zoom > 1.01 { return }
                if abs(v.translation.height) > abs(v.translation.width), v.translation.height > 0 {
                    dragY = v.translation.height
                }
            }
            .onEnded { v in
                if zoom > 1.01 { return }
                let dx = v.translation.width
                let dy = v.translation.height
                if abs(dy) > abs(dx), dy > 140 || v.predictedEndTranslation.height > 450 {
                    dismiss()
                } else if abs(dx) > abs(dy), abs(dx) > 70 {
                    step(dx < 0 ? 1 : -1)
                    withAnimation { dragY = 0 }
                } else {
                    withAnimation(.spring) { dragY = 0 }
                }
            }
    }

    private func step(_ d: Int) {
        let n = index + d
        if list.indices.contains(n) { index = n }
    }

    private var topBar: some View {
        HStack {
            Text("\(min(index + 1, list.count)) / \(list.count)")
                .font(.footnote.weight(.semibold))
            Spacer()
            if let d = current?.date, d != .distantPast {
                Text(d.formatted(date: .abbreviated, time: .shortened))
                    .font(.footnote)
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 16).padding(.vertical, 8)
        .liquidGlass(in: Capsule())
        .padding(.horizontal, 10).padding(.top, 8)
    }

    private var bottomPanel: some View {
        VStack(spacing: 10) {
            if let item = current {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Size: \(formatBytes(item.size))")
                        .font(.headline)
                    if item.total > item.local {
                        Text("On this iPhone: \(formatBytes(item.local)) · iCloud only: \(formatBytes(item.total - item.local))")
                            .font(.caption)
                    }
                    ForEach(parts) { p in
                        Text("\(p.label): \(formatBytes(p.bytes))\(p.local ? "" : " (iCloud only)")")
                            .font(.caption)
                    }
                    if item.isLive {
                        Text("Why so big? A Live Photo = the still photo + a ~3 s video with sound.")
                            .font(.caption2).foregroundStyle(.white.opacity(0.7))
                            .padding(.top, 2)
                    }
                }
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            HStack {
                actionButton("Close", "xmark", .white.opacity(0.18)) { dismiss() }
                Spacer()
                if let item = current, item.isScreenshot {
                    actionButton("Compress", "arrow.down.right.and.arrow.up.left", .blue.opacity(0.8)) {
                        editRequest = EditRequest(items: [item], kind: .compress)
                    }
                    Spacer()
                } else if let item = current, item.isLive {
                    actionButton("Live Editor", "livephoto", .blue.opacity(0.8)) {
                        editRequest = EditRequest(items: [item], kind: nil)
                    }
                    Spacer()
                } else if let item = current, item.asset.mediaType == .image {
                    actionButton("Optimize", "sparkles", .blue.opacity(0.8)) {
                        editRequest = EditRequest(items: [item], kind: .photoCompress)
                    }
                    Spacer()
                }
                actionButton("Delete", "trash", .red.opacity(0.85)) { deleteCurrent() }
            }
        }
        .padding(.horizontal, 16).padding(.top, 12).padding(.bottom, 10)
        .liquidGlass(in: RoundedRectangle(cornerRadius: 26, style: .continuous))
        .padding(.horizontal, 8).padding(.bottom, 8)
    }

    private func actionButton(_ title: String, _ icon: String, _ bg: Color, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 16).padding(.vertical, 10)
                .background(bg.opacity(0.55), in: Capsule())
                .liquidGlass(in: Capsule())
        }
    }

    private func deleteCurrent() {
        guard let item = current else { return }
        Task {
            if let freed = await model.delete(ids: [item.id]) {
                toaster.show("Deleted 1 item · freed \(formatBytes(freed))")
                if let i = list.firstIndex(where: { $0.id == item.id }) {
                    list.remove(at: i)
                    if list.isEmpty { dismiss() } else { index = min(i, list.count - 1) }
                }
            }
        }
    }
}

// MARK: - Zoom container

struct ZoomView<Content: View>: View {
    @Binding var scale: CGFloat
    let content: Content

    init(scale: Binding<CGFloat>, @ViewBuilder content: () -> Content) {
        _scale = scale
        self.content = content()
    }

    @State private var base: CGFloat = 1
    @State private var offset: CGSize = .zero
    @State private var lastOffset: CGSize = .zero

    var body: some View {
        GeometryReader { geo in
            content
                .frame(width: geo.size.width, height: geo.size.height)
                .scaleEffect(scale)
                .offset(offset)
                // Panning only while zoomed in, so swipe-down / swipe-sideways still work at 1x.
                .gesture(
                    DragGesture()
                        .onChanged { v in
                            offset = clamp(CGSize(width: lastOffset.width + v.translation.width,
                                                  height: lastOffset.height + v.translation.height),
                                           geo.size)
                        }
                        .onEnded { _ in lastOffset = offset },
                    including: scale > 1.01 ? .all : .subviews
                )
                .simultaneousGesture(
                    MagnifyGesture()
                        .onChanged { v in
                            scale = min(max(base * v.magnification, 1), 6)
                            offset = clamp(offset, geo.size)
                        }
                        .onEnded { _ in
                            base = scale
                            if scale < 1.05 {
                                withAnimation(.spring(duration: 0.25)) { reset() }
                            } else {
                                lastOffset = offset
                            }
                        }
                )
                .onTapGesture(count: 2) {
                    withAnimation(.spring(duration: 0.3)) {
                        if scale > 1.01 { reset() } else { scale = 2.5; base = 2.5 }
                    }
                }
        }
    }

    private func reset() {
        scale = 1
        base = 1
        offset = .zero
        lastOffset = .zero
    }

    private func clamp(_ o: CGSize, _ size: CGSize) -> CGSize {
        let mx = size.width * (scale - 1) / 2
        let my = size.height * (scale - 1) / 2
        return CGSize(width: min(max(o.width, -mx), mx), height: min(max(o.height, -my), my))
    }
}

// MARK: - Media views (thumbnails/analysis never use the network)

struct StillView: View {
    let asset: PHAsset
    var highRes: Bool = false
    @State private var image: UIImage?
    @State private var missing = false
    @State private var loadedHi = false

    var body: some View {
        ZStack {
            if let image {
                Image(uiImage: image).resizable().scaledToFit()
            } else if missing {
                Text("Not stored on this iPhone")
                    .font(.footnote).foregroundStyle(.white.opacity(0.7))
            } else {
                ProgressView().tint(.white)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear {
            let opts = PHImageRequestOptions()
            opts.deliveryMode = .highQualityFormat
            opts.resizeMode = .exact
            opts.isNetworkAccessAllowed = SizeMode.allowDownloads
            PHImageManager.default().requestImage(
                for: asset,
                targetSize: CGSize(width: 2400, height: 2400),
                contentMode: .aspectFit,
                options: opts
            ) { img, _ in
                DispatchQueue.main.async {
                    if let img { if !loadedHi { image = img } } else if image == nil { missing = true }
                }
            }
        }
        // Zoomed in: swap to a sharper image (up to 4096 px) once.
        .onChange(of: highRes) { _, hi in
            guard hi, !loadedHi else { return }
            loadedHi = true
            let opts = PHImageRequestOptions()
            opts.deliveryMode = .highQualityFormat
            opts.isNetworkAccessAllowed = SizeMode.allowDownloads
            PHImageManager.default().requestImage(
                for: asset,
                targetSize: CGSize(width: 4096, height: 4096),
                contentMode: .aspectFit,
                options: opts
            ) { img, _ in
                DispatchQueue.main.async {
                    if let img { image = img } else { loadedHi = false }
                }
            }
        }
    }
}

final class PlayerUIView: UIView {
    override class var layerClass: AnyClass { AVPlayerLayer.self }
    var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
}

struct PlayerView: UIViewRepresentable {
    let player: AVPlayer
    func makeUIView(context: Context) -> PlayerUIView {
        let v = PlayerUIView()
        v.playerLayer.videoGravity = .resizeAspect
        v.playerLayer.player = player
        return v
    }
    func updateUIView(_ v: PlayerUIView, context: Context) {
        v.playerLayer.player = player
    }
}

struct VideoView: View {
    let asset: PHAsset
    @State private var player: AVPlayer?
    @State private var missing = false

    var body: some View {
        ZStack {
            if let player {
                PlayerView(player: player)
                    .onTapGesture {
                        if player.timeControlStatus == .paused { player.play() } else { player.pause() }
                    }
            } else if missing {
                Text("Not stored on this iPhone")
                    .font(.footnote).foregroundStyle(.white.opacity(0.7))
            } else {
                ProgressView().tint(.white)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear {
            let opts = PHVideoRequestOptions()
            opts.isNetworkAccessAllowed = SizeMode.allowDownloads
            PHImageManager.default().requestPlayerItem(forVideo: asset, options: opts) { item, _ in
                DispatchQueue.main.async {
                    if let item {
                        let p = AVPlayer(playerItem: item)
                        player = p
                        p.play()                     // autoplay
                    } else {
                        missing = true
                    }
                }
            }
        }
        .onDisappear { player?.pause() }
    }
}

struct LivePhotoPlayer: UIViewRepresentable {
    let asset: PHAsset

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> PHLivePhotoView {
        let v = PHLivePhotoView()
        v.contentMode = .scaleAspectFit
        v.backgroundColor = .clear
        context.coordinator.view = v
        v.addGestureRecognizer(UITapGestureRecognizer(target: context.coordinator,
                                                      action: #selector(Coordinator.tap(_:))))
        let opts = PHLivePhotoRequestOptions()
        opts.deliveryMode = .highQualityFormat
        opts.isNetworkAccessAllowed = SizeMode.allowDownloads
        PHImageManager.default().requestLivePhoto(
            for: asset,
            targetSize: CGSize(width: 1400, height: 1400),
            contentMode: .aspectFit,
            options: opts
        ) { photo, info in
            DispatchQueue.main.async {
                guard let photo else { return }
                v.livePhoto = photo
                if (info?[PHImageResultIsDegradedKey] as? Bool) != true {
                    v.startPlayback(with: .full)     // autoplay
                }
            }
        }
        return v
    }

    func updateUIView(_ v: PHLivePhotoView, context: Context) {}

    final class Coordinator: NSObject {
        weak var view: PHLivePhotoView?
        @objc func tap(_ g: UITapGestureRecognizer) {
            view?.startPlayback(with: .full)         // tap to replay
        }
    }
}

// MARK: - Settings

struct SettingsView: View {
    @ObservedObject var model: LibraryModel
    let onRefresh: () -> Void
    let onFull: () -> Void

    @AppStorage("refreshOnLaunch") private var refreshOnLaunch = false
    @AppStorage("blurThreshold") private var blurThreshold = 60.0
    @AppStorage("countICloud") private var countICloud = true
    @AppStorage("allowDownloads") private var allowDownloads = false
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Toggle("Count iCloud items in sizes", isOn: $countICloud)
                    Toggle("Download iCloud originals in preview", isOn: $allowDownloads)
                } header: {
                    Text("iCloud")
                } footer: {
                    Text("Count iCloud items: sizes and sorting include parts that live only in iCloud (marked with a cloud icon); deleting a photo removes it from iCloud too. Download originals: lets the preview fetch full-quality iCloud photos and videos. This is the only feature that uses the network, and it is off by default.")
                }

                Section {
                    Toggle("Refresh on launch", isOn: $refreshOnLaunch)
                    Button("Refresh now") { onRefresh(); dismiss() }
                    Button("Rescan everything") { onFull(); dismiss() }
                } header: {
                    Text("Loading")
                } footer: {
                    Text("Off: the app opens instantly from saved results. It still refreshes by itself when 50 or more new items are found. Refresh now only measures new items; Rescan everything starts from scratch.")
                }

                Section {
                    VStack(alignment: .leading) {
                        Text("Blur threshold: \(Int(blurThreshold))")
                        Slider(value: $blurThreshold, in: 10...300, step: 5)
                    }
                    Button("Re-analyze all photos") { model.resetAnalysis(); dismiss() }
                } header: {
                    Text("Blurry & duplicates")
                } footer: {
                    Text("Higher threshold = more photos flagged as blurry. Duplicates are photos with the same pixel size and near-identical content; screenshots are skipped. Photos that exist only in iCloud can't be analyzed.")
                }

                Section {
                    Text("Sizes include Live Photo video and edited versions. With \"Count iCloud items\" off, parts stored only in iCloud count as 0.")
                        .font(.footnote)
                    Text("Everything runs on this iPhone. The network is only used if you turn on iCloud downloads for previews.")
                        .font(.footnote)
                } header: {
                    Text("About")
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) { Button("Done") { dismiss() } }
            }
        }
    }
}
