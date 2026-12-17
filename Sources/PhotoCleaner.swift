import SwiftUI
import Photos
import PhotosUI
import AVKit

// MARK: - App

@main
struct PhotoCleanerApp: App {
    var body: some Scene {
        WindowGroup { ContentView() }
    }
}

// MARK: - Basic types

enum MediaFilter: String, CaseIterable, Identifiable {
    case all = "All"
    case photos = "Photos"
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
    var isNormalPhoto: Bool { !isVideo && !isScreenshot && !isLive }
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

// MARK: - Liquid Glass Styling

struct LiquidGlassModifier: ViewModifier {
    var cornerRadius: CGFloat = 20
    var tint: Color = .clear
    var interactive: Bool = true

    func body(content: Content) -> some View {
        content
            .background {
                ZStack {
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill(.ultraThinMaterial)
                    if tint != .clear {
                        RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                            .fill(tint.opacity(0.22))
                    }
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [
                                    Color.white.opacity(interactive ? 0.34 : 0.22),
                                    Color.white.opacity(0.05),
                                    Color.clear
                                ],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                }
            }
            .overlay {
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(
                        LinearGradient(
                            colors: [
                                Color.white.opacity(0.65),
                                Color.white.opacity(0.18),
                                Color.white.opacity(0.35)
                            ],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        ),
                        lineWidth: 0.85
                    )
            }
            .shadow(color: Color.black.opacity(0.14), radius: 12, x: 0, y: 6)
    }
}

extension View {
    func liquidGlass(cornerRadius: CGFloat = 20, tint: Color = .clear, interactive: Bool = true) -> some View {
        modifier(LiquidGlassModifier(cornerRadius: cornerRadius, tint: tint, interactive: interactive))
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
                        .foregroundStyle(.primary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 18).padding(.vertical, 11)
                        .liquidGlass(cornerRadius: 22)
                        .padding(.horizontal, 14)
                        .padding(.top, 10)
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
        opts.resizeMode = .fast
        opts.isNetworkAccessAllowed = false          // never touches the network
        var img: UIImage?
        PHImageManager.default().requestImage(
            for: asset,
            targetSize: CGSize(width: 192, height: 192),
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

enum EditKind { case compress, shrinkPhoto, compressVideo, liveStill, liveVideo, liveBoth }

enum VideoQualityPreset: String, CaseIterable, Identifiable {
    case hevc1080 = "1080p HEVC"
    case hevcHigh = "High HEVC"
    case medium = "Smaller"

    var id: String { rawValue }

    var avPreset: String {
        switch self {
        case .hevc1080: return AVAssetExportPresetHEVC1920x1080
        case .hevcHigh: return AVAssetExportPresetHEVCHighestQuality
        case .medium: return AVAssetExportPresetMediumQuality
        }
    }

    var fallbackPresets: [String] {
        switch self {
        case .hevc1080: return [AVAssetExportPresetHEVC1920x1080, AVAssetExportPresetHEVCHighestQuality, AVAssetExportPresetMediumQuality]
        case .hevcHigh: return [AVAssetExportPresetHEVCHighestQuality, AVAssetExportPresetHEVC1920x1080, AVAssetExportPresetMediumQuality]
        case .medium: return [AVAssetExportPresetMediumQuality, AVAssetExportPresetHEVC1920x1080]
        }
    }

    var subtitle: String {
        switch self {
        case .hevc1080: return "Balanced"
        case .hevcHigh: return "Max clarity"
        case .medium: return "Smallest file"
        }
    }
}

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

    static func process(kind: EditKind, asset: PHAsset, keepDate: Bool, videoPreset: VideoQualityPreset = .hevc1080) async -> EditOutcome? {
        switch kind {
        case .compress: return await compress(asset, keepDate: keepDate)
        case .shrinkPhoto: return await shrinkPhoto(asset, keepDate: keepDate)
        case .compressVideo: return await compressVideo(asset, keepDate: keepDate, quality: videoPreset)
        case .liveStill: return await liveStill(asset, keepDate: keepDate)
        case .liveVideo: return await liveVideo(asset, keepDate: keepDate)
        case .liveBoth:
            guard let v = await liveVideo(asset, keepDate: keepDate) else { return nil }
            guard let s = await liveStill(asset, keepDate: keepDate) else { return nil }
            return EditOutcome(newBytes: v.newBytes + s.newBytes, usedFrame: s.usedFrame)
        }
    }

    /// Re-encodes a video to HEVC (preferring 1080p HEVC when smaller than original) and saves it to Photos.
    static func compressVideo(_ asset: PHAsset, keepDate: Bool, quality: VideoQualityPreset = .hevc1080) async -> EditOutcome? {
        let origBytes: Int64 = {
            let rs = PHAssetResource.assetResources(for: asset)
            let vRes = rs.first { $0.type == .video } ?? rs.first { $0.type == .fullSizeVideo }
            return vRes?.sizeBytes ?? 0
        }()

        let avAsset: AVAsset? = await withCheckedContinuation { cont in
            let opts = PHVideoRequestOptions()
            opts.isNetworkAccessAllowed = SizeMode.allowDownloads
            opts.deliveryMode = .highQualityFormat
            PHImageManager.default().requestAVAsset(forVideo: asset, options: opts) { asset, _, _ in
                cont.resume(returning: asset)
            }
        }
        guard let avAsset else { return nil }

        let presets = quality.fallbackPresets
        let compatible = await AVAssetExportSession.exportPresets(compatibleWith: avAsset)
        guard let preset = presets.first(where: { compatible.contains($0) }) else { return nil }

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let outURL = dir.appendingPathComponent("compressed.mp4")

        guard let session = AVAssetExportSession(asset: avAsset, presetName: preset) else {
            try? FileManager.default.removeItem(at: dir)
            return nil
        }
        session.outputURL = outURL
        session.outputFileType = .mp4
        session.shouldOptimizeForNetworkUse = true

        await session.export()
        guard session.status == .completed else {
            try? FileManager.default.removeItem(at: dir)
            return nil
        }

        let newBytes = (try? outURL.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
        guard newBytes > 0, (origBytes == 0 || newBytes < origBytes) else {
            try? FileManager.default.removeItem(at: dir)
            return nil
        }

        do {
            try await PHPhotoLibrary.shared().performChanges {
                let req = PHAssetCreationRequest.forAsset()
                let o = PHAssetResourceCreationOptions()
                o.shouldMoveFile = true
                req.addResource(with: .video, fileURL: outURL, options: o)
                if keepDate { req.creationDate = asset.creationDate }
                req.location = asset.location
            }
            try? FileManager.default.removeItem(at: dir)
            return EditOutcome(newBytes: newBytes)
        } catch {
            try? FileManager.default.removeItem(at: dir)
            return nil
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

    /// Normal still photo -> smaller HEIC copy (re-encodes at 0.65 quality if smaller than original).
    static func shrinkPhoto(_ asset: PHAsset, keepDate: Bool) async -> EditOutcome? {
        let rs = PHAssetResource.assetResources(for: asset)
        guard let res = rs.first(where: { $0.type == .fullSizePhoto }) ?? rs.first(where: { $0.type == .photo }),
              let data = await readData(res),
              let src = CGImageSourceCreateWithData(data as CFData, nil),
              let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
        let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
        let orientation = props?[kCGImagePropertyOrientation] as? UInt32
        guard let heic = encodeHEIC(cg, quality: 0.65, orientation: orientation),
              heic.count < data.count else { return nil }
        guard await saveNewPhoto(heic, uti: "public.heic", like: asset, keepDate: keepDate) else { return nil }
        return EditOutcome(newBytes: Int64(heic.count))
    }

    /// Live Photo -> normal compressed HEIC picture (drops the ~3s video AND shrinks the still photo like Shrink).
    static func liveStill(_ asset: PHAsset, keepDate: Bool) async -> EditOutcome? {
        guard let stillRes = resources(asset).still, let data = await readData(stillRes) else { return nil }
        if let src = CGImageSourceCreateWithData(data as CFData, nil),
           let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) {
            let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
            let orientation = props?[kCGImagePropertyOrientation] as? UInt32
            if let heic = encodeHEIC(cg, quality: 0.65, orientation: orientation),
               heic.count < data.count {
                guard await saveNewPhoto(heic, uti: "public.heic", like: asset, keepDate: keepDate) else { return nil }
                return EditOutcome(newBytes: Int64(heic.count))
            }
        }
        let uti = stillRes.uniformTypeIdentifier.lowercased()
        if uti == "public.heic" || uti == "public.heif" {
            guard await saveNewPhoto(data, uti: "public.heic", like: asset, keepDate: keepDate) else { return nil }
            return EditOutcome(newBytes: Int64(data.count))
        }
        guard let src = CGImageSourceCreateWithData(data as CFData, nil),
              let cg = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
        let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
        let orientation = props?[kCGImagePropertyOrientation] as? UInt32
        guard let heic = encodeHEIC(cg, quality: 0.65, orientation: orientation),
              await saveNewPhoto(heic, uti: "public.heic", like: asset, keepDate: keepDate) else { return nil }
        return EditOutcome(newBytes: Int64(heic.count))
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
    @Published var hiddenIDs: Set<String> = Set(UserDefaults.standard.stringArray(forKey: "hiddenMediaIDs") ?? [])
    var lastScrollIDs: [String: String] = (UserDefaults.standard.dictionary(forKey: "lastScrollIDs") as? [String: String]) ?? [:]

    var lastScrollFractions: [String: Double] = [:]

    func updateScrollFraction(filter: MediaFilter, fraction: Double) {
        lastScrollFractions[filter.rawValue] = min(max(fraction, 0), 1)
    }

    func saveScrollPosition(filter: MediaFilter, itemID: String?, fraction: Double? = nil) {
        if let itemID {
            lastScrollIDs[filter.rawValue] = itemID
        } else {
            lastScrollIDs.removeValue(forKey: filter.rawValue)
        }
        if let fraction {
            lastScrollFractions[filter.rawValue] = min(max(fraction, 0), 1)
        } else if itemID == nil {
            lastScrollFractions[filter.rawValue] = 0
        }
        UserDefaults.standard.set(lastScrollIDs, forKey: "lastScrollIDs")
    }

    private(set) var recs: [String: Rec] = [:]
    private(set) var hasLoadedOnce = false
    private var cacheLoaded = false
    private var pending: [PHAsset] = []
    private var analysisTask: Task<Void, Never>?

    // MARK: Loading

    func hide(_ id: String) {
        hiddenIDs.insert(id)
        UserDefaults.standard.set(Array(hiddenIDs), forKey: "hiddenMediaIDs")
        version += 1
    }

    func unhideAll() {
        hiddenIDs.removeAll()
        UserDefaults.standard.removeObject(forKey: "hiddenMediaIDs")
        version += 1
    }

    func refresh(_ policy: Policy, clearHidden: Bool = false) async {
        guard !isLoading else { return }
        if clearHidden && !hiddenIDs.isEmpty {
            hiddenIDs.removeAll()
            UserDefaults.standard.removeObject(forKey: "hiddenMediaIDs")
        }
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
    func performEdit(kind: EditKind, items: [MediaItem], keepDate: Bool, deleteOriginals: Bool, videoPreset: VideoQualityPreset = .hevc1080) async -> (String, Set<String>) {
        let todo = items.filter {
            switch kind {
            case .compress: return $0.isScreenshot
            case .shrinkPhoto: return !$0.isVideo && !$0.isScreenshot
            case .compressVideo: return $0.isVideo
            case .liveStill, .liveVideo, .liveBoth: return $0.isLive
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
                await MediaEditor.process(kind: kind, asset: asset, keepDate: keepDate, videoPreset: videoPreset)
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
                ? "Saved \(n) compressed copies · delete originals to free ≈\(formatBytes(saved))"
                : "Compressed \(n) · freed ≈\(formatBytes(saved))"
        case .shrinkPhoto:
            msg = deleted.isEmpty
                ? "Saved \(n) smaller copies · delete originals to free ≈\(formatBytes(saved))"
                : "Shrank \(n) photos · freed ≈\(formatBytes(saved))"
        case .compressVideo:
            msg = deleted.isEmpty
                ? "Saved \(n) compressed videos · delete originals to free ≈\(formatBytes(saved))"
                : "Compressed \(n) videos · freed ≈\(formatBytes(saved))"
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
        if okIDs.isEmpty { msg = "Nothing saved · \(failed) skipped (iCloud-only, unreadable, or already small)" }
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

// MARK: - Liquid Glass Live Photo & Edit Modal

struct EditOptionsView: View {
    let kind: EditKind
    let count: Int
    let onStart: (_ keepDate: Bool, _ deleteOriginals: Bool, _ videoPreset: VideoQualityPreset) -> Void
    let onCancel: () -> Void

    // Default option on Delete as requested
    @State private var deleteOriginals = true
    @State private var keepDate = true
    @State private var videoPreset: VideoQualityPreset = .hevc1080

    private var title: String {
        switch kind {
        case .compress: return "Compress \(count) Screenshot\(count == 1 ? "" : "s")"
        case .shrinkPhoto: return "Shrink \(count) Photo\(count == 1 ? "" : "s")"
        case .compressVideo: return "Compress \(count) Video\(count == 1 ? "" : "s")"
        case .liveStill: return "Convert \(count) Live Photo\(count == 1 ? "" : "s")"
        case .liveVideo: return "Extract Video from \(count) Live Photo\(count == 1 ? "" : "s")"
        case .liveBoth: return "Split \(count) Live Photo\(count == 1 ? "" : "s")"
        }
    }

    private var subtitle: String {
        switch kind {
        case .compress: return "Re-encodes PNG screenshots to space-saving HEIC."
        case .shrinkPhoto: return "Re-encodes photos to a smaller HEIC copy."
        case .compressVideo: return "Re-encodes video to space-saving HEVC."
        case .liveStill: return "Saves the crisp still frame as a standard HEIC photo."
        case .liveVideo: return "Saves the embedded ~3s video clip separately."
        case .liveBoth: return "Saves both the normal HEIC photo and video clip."
        }
    }

    private var note: String {
        if kind == .liveVideo && deleteOriginals {
            return "Deleting the originals will remove their still pictures too."
        }
        return deleteOriginals
            ? "Originals will be deleted after saving new copies. iOS will ask for confirmation."
            : "Originals stay untouched. Deleting originals is required to free storage space."
    }

    var body: some View {
        ZStack {
            Color.black.opacity(0.32)
                .ignoresSafeArea()
                .onTapGesture { onCancel() }

            VStack(alignment: .leading, spacing: 18) {
                HStack(alignment: .top) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(title)
                            .font(.title3.weight(.bold))
                        Text(subtitle)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button {
                        onCancel()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(.secondary)
                            .frame(width: 30, height: 30)
                            .background(.ultraThinMaterial, in: Circle())
                    }
                }

                VStack(alignment: .leading, spacing: 10) {
                    Text("Original Files")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .textCase(.uppercase)

                    HStack(spacing: 10) {
                        glassOptionButton(
                            title: "Delete Originals",
                            subtitle: "Free space now",
                            icon: "trash.fill",
                            selected: deleteOriginals,
                            accent: .red
                        ) {
                            withAnimation(.spring(duration: 0.25)) { deleteOriginals = true }
                        }

                        glassOptionButton(
                            title: "Keep Originals",
                            subtitle: "Save as copy",
                            icon: "square.on.square",
                            selected: !deleteOriginals,
                            accent: .blue
                        ) {
                            withAnimation(.spring(duration: 0.25)) { deleteOriginals = false }
                        }
                    }

                    Text(note)
                        .font(.caption)
                        .foregroundStyle(deleteOriginals ? .red.opacity(0.9) : .secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if kind == .compressVideo {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Video Quality")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .textCase(.uppercase)

                        HStack(spacing: 8) {
                            ForEach(VideoQualityPreset.allCases) { preset in
                                let selected = videoPreset == preset
                                Button {
                                    withAnimation(.spring(duration: 0.22)) { videoPreset = preset }
                                } label: {
                                    VStack(spacing: 2) {
                                        Text(preset.rawValue)
                                            .font(.caption.weight(.semibold))
                                            .lineLimit(1)
                                            .minimumScaleFactor(0.85)
                                        Text(preset.subtitle)
                                            .font(.caption2)
                                            .foregroundStyle(selected ? Color.white.opacity(0.88) : .secondary)
                                    }
                                    .foregroundStyle(selected ? Color.white : Color.primary)
                                    .frame(maxWidth: .infinity)
                                    .padding(.vertical, 8)
                                    .padding(.horizontal, 4)
                                    .background(
                                        selected ? Color.accentColor : Color.primary.opacity(0.05),
                                        in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                                    )
                                    .overlay {
                                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                                            .strokeBorder(selected ? Color.white.opacity(0.5) : Color.white.opacity(0.22), lineWidth: 0.8)
                                    }
                                }
                                .buttonStyle(.plain)
                            }
                        }
                    }
                }

                Toggle(isOn: $keepDate) {
                    Label("Preserve original date & location", systemImage: "calendar")
                        .font(.subheadline)
                }
                .tint(.accentColor)

                HStack(spacing: 12) {
                    Button {
                        onCancel()
                    } label: {
                        Text("Cancel")
                            .font(.subheadline.weight(.semibold))
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 13)
                            .liquidGlass(cornerRadius: 16)
                    }
                    .buttonStyle(.plain)

                    Button {
                        onStart(keepDate, deleteOriginals, videoPreset)
                    } label: {
                        Label(
                            deleteOriginals ? "Save & Delete" : "Save Copies",
                            systemImage: deleteOriginals ? "sparkles" : "checkmark"
                        )
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 13)
                        .background(
                            LinearGradient(
                                colors: deleteOriginals
                                    ? [Color.red, Color.orange]
                                    : [Color.accentColor, Color.blue],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ),
                            in: RoundedRectangle(cornerRadius: 16, style: .continuous)
                        )
                        .overlay {
                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .strokeBorder(Color.white.opacity(0.45), lineWidth: 0.8)
                        }
                        .shadow(color: (deleteOriginals ? Color.red : Color.accentColor).opacity(0.35), radius: 10, y: 4)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(22)
            .liquidGlass(cornerRadius: 28)
            .padding(.horizontal, 18)
        }
    }

    private func glassOptionButton(
        title: String,
        subtitle: String,
        icon: String,
        selected: Bool,
        accent: Color,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Image(systemName: icon)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(selected ? accent : .secondary)
                    Spacer()
                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(selected ? accent : .secondary.opacity(0.5))
                }
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                Text(subtitle)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(selected ? accent.opacity(0.14) : Color.primary.opacity(0.04))
            }
            .overlay {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(selected ? accent.opacity(0.75) : Color.white.opacity(0.25), lineWidth: selected ? 1.5 : 0.8)
            }
        }
        .buttonStyle(.plain)
    }
}

struct LiveEditorMenuModal: View {
    let count: Int
    let onSelect: (EditKind) -> Void
    let onCancel: () -> Void

    var body: some View {
        ZStack {
            Color.black.opacity(0.32)
                .ignoresSafeArea()
                .onTapGesture { onCancel() }

            VStack(alignment: .leading, spacing: 16) {
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Label("Live Editor", systemImage: "livephoto")
                            .font(.title3.weight(.bold))
                        Text("\(count) Live Photo\(count == 1 ? "" : "s") selected")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button { onCancel() } label: {
                        Image(systemName: "xmark")
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(.secondary)
                            .frame(width: 30, height: 30)
                            .background(.ultraThinMaterial, in: Circle())
                    }
                }

                VStack(spacing: 10) {
                    menuRow(
                        title: "Convert to Normal Picture",
                        desc: "Remove video & compress still to small HEIC",
                        icon: "photo",
                        tint: .blue
                    ) { onSelect(.liveStill) }

                    menuRow(
                        title: "Extract Video Only",
                        desc: "Save the embedded ~3s motion clip",
                        icon: "video",
                        tint: .purple
                    ) { onSelect(.liveVideo) }

                    menuRow(
                        title: "Picture + Video (Separate)",
                        desc: "Split into two standalone files",
                        icon: "square.split.2x1",
                        tint: .orange
                    ) { onSelect(.liveBoth) }
                }
            }
            .padding(22)
            .liquidGlass(cornerRadius: 28)
            .padding(.horizontal, 18)
        }
    }

    private func menuRow(title: String, desc: String, icon: String, tint: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 14) {
                Image(systemName: icon)
                    .font(.headline)
                    .foregroundStyle(tint)
                    .frame(width: 38, height: 38)
                    .background(tint.opacity(0.16), in: RoundedRectangle(cornerRadius: 12, style: .continuous))

                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                    Text(desc)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.secondary)
            }
            .padding(12)
            .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.28), lineWidth: 0.8)
            }
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Edit dialogs + busy overlay

struct EditActions: ViewModifier {
    @ObservedObject var model: LibraryModel
    @ObservedObject var toaster: Toaster
    @Binding var request: EditRequest?
    let onFinished: (Set<String>) -> Void

    private func run(keepDate: Bool, deleteOriginals: Bool, videoPreset: VideoQualityPreset) {
        guard let req = request, let kind = req.kind else { return }
        request = nil
        Task {
            let (msg, deleted) = await model.performEdit(
                kind: kind,
                items: req.items,
                keepDate: keepDate,
                deleteOriginals: deleteOriginals,
                videoPreset: videoPreset
            )
            toaster.show(msg)
            onFinished(deleted)
        }
    }

    func body(content: Content) -> some View {
        content
            .overlay {
                if let req = request {
                    Group {
                        if let kind = req.kind {
                            EditOptionsView(
                                kind: kind,
                                count: req.items.count,
                                onStart: { keepDate, del, preset in run(keepDate: keepDate, deleteOriginals: del, videoPreset: preset) },
                                onCancel: { withAnimation(.spring(duration: 0.25)) { request = nil } }
                            )
                        } else {
                            LiveEditorMenuModal(
                                count: req.items.count,
                                onSelect: { kind in
                                    withAnimation(.spring(duration: 0.25)) {
                                        request?.kind = kind
                                    }
                                },
                                onCancel: { withAnimation(.spring(duration: 0.25)) { request = nil } }
                            )
                        }
                    }
                    .transition(.opacity.combined(with: .scale(scale: 0.96)))
                }
            }
            .animation(.spring(duration: 0.28), value: request != nil)
            .animation(.spring(duration: 0.28), value: request?.kind)
            .overlay {
                if let t = model.busyText {
                    ZStack {
                        Color.black.opacity(0.38).ignoresSafeArea()
                        VStack(spacing: 12) {
                            ProgressView()
                                .controlSize(.large)
                            Text(t)
                                .font(.subheadline.weight(.semibold))
                        }
                        .padding(24)
                        .liquidGlass(cornerRadius: 24)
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
    @AppStorage("hasSeenIntroGuide") private var hasSeenIntroGuide = false
    @State private var showIntroGuide = false

    @State private var pageID: MediaFilter? = MediaFilter(rawValue: UserDefaults.standard.string(forKey: "lastActiveTab") ?? "") ?? .all
    @State private var sortKey: SortKey = .size
    @State private var descending = true
    @State private var cache = ListCache()

    @State private var selecting = false
    @State private var selection = Set<String>()
    @State private var dragSelecting = false
    @State private var cachedSelectedBytes: Int64 = 0
    @State private var cachedSelectedKinds: (shots: Int, lives: Int, photos: Int, videos: Int) = (0, 0, 0, 0)
    @State private var preview: PreviewRequest?
    @State private var showSettings = false
    @State private var editRequest: EditRequest?
    @State private var jobDebounce: Task<Void, Never>?

    // Auto-hide top bar on scroll down, reveal on scroll up
    @State private var hideTopChrome = false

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
        if model.hiddenIDs.contains(it.id) { return false }
        switch f {
        case .all: return true
        case .photos: return it.isNormalPhoto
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
            return model.dupGroups.enumerated().compactMap { i, rawGroup in
                let g = rawGroup.filter { !model.hiddenIDs.contains($0.id) }
                guard g.count > 1 else { return nil }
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

    private var selectedBytes: Int64 { cachedSelectedBytes }

    private func recomputeSelectionStats() {
        if cache.byIDVersion != model.version {
            cache.byID = Dictionary(model.items.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
            cache.byIDVersion = model.version
        }
        var bytes: Int64 = 0
        var shots = 0, lives = 0, photos = 0, videos = 0
        for id in selection {
            if let it = cache.byID[id] {
                bytes += it.size
                if it.isScreenshot { shots += 1 }
                if it.isLive { lives += 1 }
                if it.isVideo { videos += 1 }
                if !it.isVideo && !it.isScreenshot { photos += 1 }
            } else {
                bytes += model.recs[id]?.size ?? 0
            }
        }
        cachedSelectedBytes = bytes
        cachedSelectedKinds = (shots, lives, photos, videos)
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
                    ZStack(alignment: .top) {
                        pager

                        VStack(spacing: 6) {
                            chipBar

                            if model.isLoading {
                                VStack(spacing: 3) {
                                    ProgressView(value: model.progress)
                                    Text("Measuring new items… \(Int(model.progress * 100))%")
                                        .font(.caption2).foregroundStyle(.secondary)
                                }
                                .padding(.horizontal, 14).padding(.vertical, 8)
                                .liquidGlass(cornerRadius: 16)
                                .padding(.horizontal, 12)
                            }
                        }
                        .offset(y: hideTopChrome ? -110 : 0)
                        .opacity(hideTopChrome ? 0 : 1)
                        .allowsHitTesting(!hideTopChrome)
                        .animation(.spring(duration: 0.3, bounce: 0.12), value: hideTopChrome)
                    }
                }
            }
            .navigationTitle("Photo Cleaner")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(hideTopChrome ? .hidden : .visible, for: .navigationBar)
            .toolbar { toolbarContent }
            .toolbarBackground(.ultraThinMaterial, for: .navigationBar)
            .safeAreaInset(edge: .bottom) { if selecting { selectionBar } }
            .task {
                if !hasSeenIntroGuide {
                    showIntroGuide = true
                }
                await model.refresh(.launch(autoRefresh: refreshOnLaunch))
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active && model.hasLoadedOnce {
                    Task { await model.refresh(.launch(autoRefresh: refreshOnLaunch)) }
                }
            }
            .onChange(of: pageID) { _, new in
                if let new {
                    UserDefaults.standard.set(new.rawValue, forKey: "lastActiveTab")
                }
                withAnimation(.spring(duration: 0.28)) {
                    hideTopChrome = false
                }
                // Only start analysis once you stay on the tab (not while swiping past it).
                jobDebounce?.cancel()
                if new == .blurry || new == .duplicates {
                    jobDebounce = Task {
                        try? await Task.sleep(for: .seconds(1))
                        if !Task.isCancelled { await model.requestJob("blur") }
                    }
                }
            }
            .onChange(of: countICloud) { _, _ in model.refreshDuplicates(); recomputeSelectionStats() }
            .onChange(of: selection) { _, _ in recomputeSelectionStats() }
            .fullScreenCover(item: $preview) { req in
                PreviewView(model: model, toaster: toaster, list: req.list, index: req.index)
            }
            .sheet(isPresented: $showSettings) {
                SettingsView(
                    model: model,
                    onRefresh: { Task { await model.refresh(.incremental, clearHidden: true) } },
                    onFull: { Task { await model.refresh(.full, clearHidden: true) } }
                )
            }
        }
        .toastLayer(toaster)
        .modifier(EditActions(model: model, toaster: toaster, request: $editRequest,
                              onFinished: { _ in selection.removeAll(); selecting = false }))
        .overlay {
            if showIntroGuide {
                OnboardingGuideModal {
                    withAnimation(.spring(duration: 0.28)) {
                        hasSeenIntroGuide = true
                        showIntroGuide = false
                    }
                }
                .transition(.opacity.combined(with: .scale(scale: 0.96)))
            }
        }
        .animation(.spring(duration: 0.3), value: showIntroGuide)
    }

    // MARK: Chips + pager

    private var chipBar: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(MediaFilter.allCases) { f in
                        Button {
                            withAnimation(.spring(duration: 0.28)) { pageID = f }
                        } label: {
                            Text(f.rawValue)
                                .font(.subheadline.weight(.semibold))
                                .padding(.horizontal, 14).padding(.vertical, 8)
                                .background {
                                    if current == f {
                                        Capsule()
                                            .fill(
                                                LinearGradient(
                                                    colors: [Color.accentColor, Color.accentColor.opacity(0.75)],
                                                    startPoint: .topLeading,
                                                    endPoint: .bottomTrailing
                                                )
                                            )
                                    } else {
                                        Capsule()
                                            .fill(.ultraThinMaterial)
                                    }
                                }
                                .overlay {
                                    Capsule()
                                        .strokeBorder(
                                            Color.white.opacity(current == f ? 0.55 : 0.35),
                                            lineWidth: 0.8
                                        )
                                }
                                .foregroundStyle(current == f ? Color.white : Color.primary)
                                .shadow(color: Color.black.opacity(0.08), radius: 6, y: 2)
                        }
                        .buttonStyle(.plain)
                        .id("chip-\(f.rawValue)")
                    }
                }
                .padding(.horizontal, 12).padding(.vertical, 8)
            }
            .onChange(of: pageID) { _, new in
                if let new { withAnimation { proxy.scrollTo("chip-\(new.rawValue)", anchor: .center) } }
            }
        }
    }

    private func isAdjacentTab(_ f: MediaFilter) -> Bool {
        let all = MediaFilter.allCases
        guard let curIdx = all.firstIndex(of: current),
              let idx = all.firstIndex(of: f) else { return true }
        return abs(curIdx - idx) <= 1
    }

    private var pager: some View {
        TabView(selection: $pageID) {
            ForEach(MediaFilter.allCases) { f in
                GridPage(
                    filter: f,
                    sections: isAdjacentTab(f) ? sections(for: f) : (cache.d[f] ?? []),
                    model: model,
                    selecting: $selecting,
                    selection: $selection,
                    dragSelecting: $dragSelecting,
                    topInset: hideTopChrome ? 8 : 54,
                    onScrollDirection: { isScrollingDown in
                        if hideTopChrome != isScrollingDown {
                            withAnimation(.spring(duration: 0.28)) {
                                hideTopChrome = isScrollingDown
                            }
                        }
                    },
                    onOpen: { item, list in
                        if let i = list.firstIndex(of: item) {
                            preview = PreviewRequest(list: list, index: i)
                        }
                    },
                    onRefresh: { await model.refresh(.incremental, clearHidden: true) },
                    onAutoSelectDuplicates: autoSelectDuplicates
                )
                .tag(Optional(f))
            }
        }
        .tabViewStyle(.page(indexDisplayMode: .never))
        .onAppear {
            // Keep scroll state synced on launch
        }
        .background {
            // Disable UIPageViewController horizontal paging while in multi-select mode
            TabViewPagingToggle(isEnabled: !selecting)
        }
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
                    .font(.subheadline.weight(.medium))
            }
        }
        ToolbarItemGroup(placement: .topBarTrailing) {
            if model.pendingCount > 0 && !model.isLoading {
                Button {
                    Task { await model.refresh(.incremental, clearHidden: true) }
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "arrow.clockwise")
                            .font(.caption2.weight(.bold))
                        Text("\(model.pendingCount) new")
                            .font(.caption.weight(.semibold))
                    }
                    .foregroundStyle(Color.accentColor)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color.accentColor.opacity(0.14), in: Capsule())
                }
                .buttonStyle(.plain)
            }
            Button(selecting ? "Done" : "Select") {
                withAnimation(.spring(duration: 0.25)) {
                    selecting.toggle()
                    if !selecting { selection.removeAll() }
                }
            }
            .fontWeight(.semibold)
            Button { showSettings = true } label: { Image(systemName: "gearshape") }
        }
    }

    private func kinds() -> (shots: Int, lives: Int, photos: Int, videos: Int) {
        cachedSelectedKinds
    }

    /// Liquid Glass bottom selection bar:
    /// - Bottom middle: `Page 15` when no editable action applies, or contextual Editor / Compress / Shrink button covering `Page 15` when items are selected
    /// - Top-right corner: live badge showing how many items are selected
    private var selectionBar: some View {
        let k = kinds()
        let hasEditorAction = k.lives > 0 || k.shots > 0 || k.photos > 0 || k.videos > 0
        return ZStack(alignment: .topTrailing) {
            ZStack {
                HStack(spacing: 6) {
                    Button {
                        let allIDs = Set(sections(for: current).flatMap(\.items).map(\.id))
                        if selection.count == allIDs.count && !allIDs.isEmpty {
                            selection.removeAll()
                        } else {
                            selection = allIDs
                        }
                    } label: {
                        Text("All")
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 8)
                            .background(Color.primary.opacity(0.06), in: Capsule())
                    }
                    .buttonStyle(.plain)

                    Spacer()

                    Button(role: .destructive) {
                        deleteSelected()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "trash.fill")
                            Text(selection.isEmpty ? "Delete" : formatBytes(selectedBytes))
                        }
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(selection.isEmpty ? AnyShapeStyle(.secondary) : AnyShapeStyle(.white))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(
                            selection.isEmpty ? Color.primary.opacity(0.06) : Color.red.opacity(0.88),
                            in: Capsule()
                        )
                    }
                    .buttonStyle(.plain)
                    .disabled(selection.isEmpty)
                }

                // Bottom-middle slot: `Page 15` sits dead-center; when editable items are selected, the Editor button covers it in the center
                ZStack {
                    Button {
                        let pageItems = sections(for: current).flatMap(\.items)
                        guard !pageItems.isEmpty else {
                            toaster.show("No items on this page")
                            return
                        }
                        let startIdx: Int
                        if let frac = model.lastScrollFractions[current.rawValue], frac > 0.01 {
                            startIdx = min(max(Int(frac * Double(pageItems.count - 1)), 0), max(pageItems.count - 1, 0))
                        } else if let savedID = model.lastScrollIDs[current.rawValue],
                                  let idx = pageItems.firstIndex(where: { $0.id == savedID }) {
                            startIdx = idx
                        } else {
                            startIdx = 0
                        }
                        var picked: [String] = []
                        picked.reserveCapacity(15)
                        for i in startIdx..<pageItems.count {
                            let id = pageItems[i].id
                            if !selection.contains(id) {
                                picked.append(id)
                                if picked.count == 15 { break }
                            }
                        }
                        if picked.isEmpty {
                            toaster.show("All remaining items selected")
                        } else {
                            selection.formUnion(picked)
                            toaster.show("Selected +\(picked.count) (total \(selection.count))")
                        }
                    } label: {
                        Text("Page 15")
                            .font(.caption.weight(.bold))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(Color.primary.opacity(0.08), in: Capsule())
                            .overlay {
                                Capsule().strokeBorder(Color.white.opacity(0.32), lineWidth: 0.7)
                            }
                    }
                    .buttonStyle(.plain)
                    .opacity(hasEditorAction ? 0 : 1)
                    .allowsHitTesting(!hasEditorAction)

                    if k.lives > 0 {
                        Button { startLive() } label: {
                            Label("Live Editor", systemImage: "livephoto")
                                .font(.subheadline.weight(.bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 16)
                                .padding(.vertical, 9)
                                .background(
                                    LinearGradient(
                                        colors: [Color.accentColor, Color.blue],
                                        startPoint: .topLeading,
                                        endPoint: .bottomTrailing
                                    ),
                                    in: Capsule()
                                )
                                .overlay {
                                    Capsule().strokeBorder(Color.white.opacity(0.45), lineWidth: 0.8)
                                }
                                .shadow(color: Color.accentColor.opacity(0.35), radius: 8, y: 3)
                        }
                        .buttonStyle(.plain)
                    } else if k.shots > 0 {
                        Button { startCompress() } label: {
                            Label("Compress", systemImage: "arrow.down.right.and.arrow.up.left")
                                .font(.subheadline.weight(.bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 16)
                                .padding(.vertical, 9)
                                .background(
                                    LinearGradient(
                                        colors: [Color.accentColor, Color.blue],
                                        startPoint: .topLeading,
                                        endPoint: .bottomTrailing
                                    ),
                                    in: Capsule()
                                )
                                .overlay {
                                    Capsule().strokeBorder(Color.white.opacity(0.45), lineWidth: 0.8)
                                }
                                .shadow(color: Color.accentColor.opacity(0.35), radius: 8, y: 3)
                        }
                        .buttonStyle(.plain)
                    } else if k.photos > 0 {
                        Button { startShrinkPhotos() } label: {
                            Label("Shrink", systemImage: "arrow.down.right.and.arrow.up.left")
                                .font(.subheadline.weight(.bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 16)
                                .padding(.vertical, 9)
                                .background(
                                    LinearGradient(
                                        colors: [Color.accentColor, Color.blue],
                                        startPoint: .topLeading,
                                        endPoint: .bottomTrailing
                                    ),
                                    in: Capsule()
                                )
                                .overlay {
                                    Capsule().strokeBorder(Color.white.opacity(0.45), lineWidth: 0.8)
                                }
                                .shadow(color: Color.accentColor.opacity(0.35), radius: 8, y: 3)
                        }
                        .buttonStyle(.plain)
                    } else if k.videos > 0 {
                        Button { startCompressVideo() } label: {
                            Label("Compress", systemImage: "film.stack")
                                .font(.subheadline.weight(.bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 16)
                                .padding(.vertical, 9)
                                .background(
                                    LinearGradient(
                                        colors: [Color.accentColor, Color.blue],
                                        startPoint: .topLeading,
                                        endPoint: .bottomTrailing
                                    ),
                                    in: Capsule()
                                )
                                .overlay {
                                    Capsule().strokeBorder(Color.white.opacity(0.45), lineWidth: 0.8)
                                }
                                .shadow(color: Color.accentColor.opacity(0.35), radius: 8, y: 3)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .liquidGlass(cornerRadius: 26)

            // Right-top badge showing how many items are selected
            if !selection.isEmpty {
                Text("\(selection.count) selected")
                    .font(.caption2.weight(.bold))
                    .monospacedDigit()
                    .foregroundStyle(.white)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 3)
                    .background(Color.accentColor, in: Capsule())
                    .overlay {
                        Capsule().strokeBorder(Color.white.opacity(0.6), lineWidth: 0.7)
                    }
                    .offset(x: -4, y: -8)
            }
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 4)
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

    private func startShrinkPhotos() {
        let photos = selectedItems().filter { !$0.isVideo && !$0.isScreenshot }
        if photos.isEmpty { toaster.show("Select some photos first") }
        else { editRequest = EditRequest(items: photos, kind: .shrinkPhoto) }
    }

    private func startCompressVideo() {
        let vids = selectedItems().filter { $0.isVideo }
        if vids.isEmpty { toaster.show("Select some videos first") }
        else { editRequest = EditRequest(items: vids, kind: .compressVideo) }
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

// MARK: - Interactive Liquid Glass Fast Scroller

struct FastScroller: View {
    let itemCount: Int
    let scrollFraction: CGFloat
    let currentLabel: String
    let onScrub: (CGFloat) -> Void

    @State private var isTouching = false
    @State private var dragFraction: CGFloat = 0

    var body: some View {
        GeometryReader { geo in
            let height = max(geo.size.height - 36, 1)
            let activeFraction = isTouching ? dragFraction : min(max(scrollFraction, 0), 1)
            let yPos = 18 + activeFraction * height
            let touchWidth: CGFloat = isTouching ? 44 : 26

            ZStack(alignment: .trailing) {
                // Track indicator when touching
                if isTouching {
                    Capsule()
                        .fill(.ultraThinMaterial)
                        .frame(width: 10, height: height)
                        .overlay {
                            Capsule().strokeBorder(Color.white.opacity(0.45), lineWidth: 0.7)
                        }
                        .position(x: geo.size.width - 14, y: 18 + height / 2)
                        .transition(.opacity)
                }

                // Floating date/size bubble when scrubbing
                if isTouching && !currentLabel.isEmpty {
                    Text(currentLabel)
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .liquidGlass(cornerRadius: 16)
                        .position(x: geo.size.width - 96, y: yPos)
                        .transition(.scale(scale: 0.85).combined(with: .opacity))
                }

                // Thumb handle: grows significantly larger when touched
                Capsule()
                    .fill(.regularMaterial)
                    .frame(width: isTouching ? 18 : 7, height: isTouching ? 58 : 36)
                    .overlay {
                        Capsule()
                            .strokeBorder(
                                Color.white.opacity(isTouching ? 0.85 : 0.5),
                                lineWidth: isTouching ? 1.2 : 0.7
                            )
                    }
                    .overlay {
                        if isTouching {
                            VStack(spacing: 3) {
                                Capsule().fill(Color.primary.opacity(0.55)).frame(width: 8, height: 1.5)
                                Capsule().fill(Color.primary.opacity(0.55)).frame(width: 8, height: 1.5)
                                Capsule().fill(Color.primary.opacity(0.55)).frame(width: 8, height: 1.5)
                            }
                        }
                    }
                    .shadow(color: Color.black.opacity(isTouching ? 0.25 : 0.12), radius: isTouching ? 10 : 4, y: 2)
                    .position(x: geo.size.width - (isTouching ? 14 : 8), y: yPos)

                // Dedicated narrow right-edge touch target so center/left vertical scrolling is never intercepted
                Color.clear
                    .frame(width: touchWidth, height: geo.size.height)
                    .contentShape(Rectangle())
                    .position(x: geo.size.width - touchWidth / 2, y: geo.size.height / 2)
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { val in
                                if !isTouching {
                                    withAnimation(.spring(duration: 0.22, bounce: 0.25)) {
                                        isTouching = true
                                    }
                                }
                                let raw = (val.location.y - 18) / height
                                let clamped = min(max(raw, 0), 1)
                                dragFraction = clamped
                                onScrub(clamped)
                            }
                            .onEnded { _ in
                                withAnimation(.spring(duration: 0.28)) {
                                    isTouching = false
                                }
                            }
                    )
            }
        }
        .padding(.vertical, 8)
    }
}

// MARK: - Paging toggle helper (disables TabView left/right swipe during multi-select)

private struct TabViewPagingToggle: UIViewRepresentable {
    let isEnabled: Bool

    func makeUIView(context: Context) -> UIView {
        let v = UIView(frame: .zero)
        v.isUserInteractionEnabled = false
        return v
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        DispatchQueue.main.async {
            guard let scrollView = findPageScrollView(from: uiView) else { return }
            scrollView.isScrollEnabled = isEnabled
        }
    }

    private func findPageScrollView(from view: UIView) -> UIScrollView? {
        var current: UIView? = view.superview
        while let container = current {
            if let sv = findHorizontalPagingScrollView(in: container) {
                return sv
            }
            current = container.superview
        }
        return nil
    }

    private func findHorizontalPagingScrollView(in root: UIView) -> UIScrollView? {
        for sub in root.subviews {
            if let sv = sub as? UIScrollView, sv.isPagingEnabled {
                return sv
            }
            if let found = findHorizontalPagingScrollView(in: sub) {
                return found
            }
        }
        return nil
    }
}

// MARK: - One swipeable page (grid)

struct FramePref: PreferenceKey {
    static var defaultValue: [String: CGRect] = [:]
    static func reduce(value: inout [String: CGRect], nextValue: () -> [String: CGRect]) {
        value.merge(nextValue()) { $1 }
    }
}

struct ScrollOffsetPref: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

final class FrameStore { var frames: [String: CGRect] = [:] }

final class ScrollTracker {
    var prevOffsetY: CGFloat = 0
    var lastReportedFraction: CGFloat = -1
    var contentHeight: CGFloat = 1
    var viewportHeight: CGFloat = 1
}

final class ThumbnailCache {
    static let shared: NSCache<NSString, UIImage> = {
        let c = NSCache<NSString, UIImage>()
        c.countLimit = 1200
        return c
    }()
}

struct GridPage: View {
    let filter: MediaFilter
    let sections: [SectionData]
    @ObservedObject var model: LibraryModel
    @Binding var selecting: Bool
    @Binding var selection: Set<String>
    @Binding var dragSelecting: Bool
    let topInset: CGFloat
    let onScrollDirection: (Bool) -> Void
    let onOpen: (MediaItem, [MediaItem]) -> Void
    let onRefresh: () async -> Void
    let onAutoSelectDuplicates: () -> Void

    @State private var store = FrameStore()
    @State private var tracker = ScrollTracker()
    @State private var dragAdds: Bool?
    @State private var scrollFraction: CGFloat = 0
    @State private var scrubTargetID: String?
    @State private var showBackToTop = false
    @State private var didRestoreScroll = false
    @State private var saveScrollTask: Task<Void, Never>?

    private let columns = [GridItem(.adaptive(minimum: 112), spacing: 1.5)]

    private var flat: [MediaItem] { sections.flatMap(\.items) }

    private var summary: String {
        let all = flat
        let bytes = all.reduce(Int64(0)) { $0 + $1.size }
        return "\(all.count) items · \(formatBytes(bytes))\(SizeMode.countICloud ? " incl. iCloud" : " on this iPhone")"
    }

    private var currentScrubLabel: String {
        let all = flat
        guard !all.isEmpty else { return "" }
        let idx = min(max(Int(scrollFraction * CGFloat(all.count - 1)), 0), all.count - 1)
        let it = all[idx]
        if it.date != .distantPast {
            return it.date.formatted(.dateTime.month(.abbreviated).year())
        }
        return formatBytes(it.size)
    }

    var body: some View {
        GeometryReader { outerGeo in
            ScrollViewReader { scrollProxy in
                ZStack(alignment: .trailing) {
                    ScrollView(.vertical, showsIndicators: true) {
                        VStack(spacing: 0) {
                            Color.clear
                                .frame(height: topInset)
                                .id("top-anchor")
                                .background(
                                    GeometryReader { geo in
                                        Color.clear.preference(
                                            key: ScrollOffsetPref.self,
                                            value: geo.frame(in: .named("scroll")).minY
                                        )
                                    }
                                )

                            Text(summary)
                                .font(.caption2).foregroundStyle(.secondary)
                                .padding(.vertical, 4)

                            if filter == .blurry || filter == .duplicates { analysisBanner }
                            if filter == .duplicates && !model.dupGroups.isEmpty {
                                Button {
                                    onAutoSelectDuplicates()
                                } label: {
                                    Label("Auto-select extras (keeps largest)",
                                          systemImage: "checkmark.circle")
                                        .font(.caption.weight(.semibold))
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 5)
                                        .liquidGlass(cornerRadius: 12)
                                }
                                .buttonStyle(.plain)
                                .padding(.bottom, 6)
                            }

                            if flat.isEmpty {
                                emptyState.padding(.top, 60)
                            } else {
                                LazyVGrid(columns: columns, spacing: 1.5) {
                                    ForEach(sections) { sec in
                                        Section {
                                            ForEach(sec.items) { item in
                                                cell(item)
                                                    .id(item.id)
                                            }
                                        } header: {
                                            if let t = sec.title {
                                                Text(t)
                                                    .font(.caption.weight(.semibold))
                                                    .frame(maxWidth: .infinity, alignment: .leading)
                                                    .padding(.horizontal, 10).padding(.vertical, 5)
                                                    .background(.ultraThinMaterial)
                                            }
                                        }
                                    }
                                }
                                .coordinateSpace(name: "grid")
                                .simultaneousGesture(
                                    DragGesture(minimumDistance: 24, coordinateSpace: .named("grid"))
                                        .onChanged { drag in
                                            if !dragSelecting {
                                                let dx = abs(drag.translation.width)
                                                let dy = abs(drag.translation.height)
                                                guard dx > dy * 2.2 && dx > 28 else { return }
                                                dragSelecting = true
                                                applyDrag(at: drag.startLocation)
                                            }
                                            applyDrag(at: drag.location)
                                        }
                                        .onEnded { _ in
                                            dragSelecting = false
                                            dragAdds = nil
                                        },
                                    including: selecting ? .all : .none
                                )
                            }
                        }
                        .background(
                            GeometryReader { contentGeo in
                                Color.clear
                                    .onAppear { tracker.contentHeight = max(contentGeo.size.height, 1) }
                                    .onChange(of: contentGeo.size.height) { _, h in
                                        tracker.contentHeight = max(h, 1)
                                    }
                            }
                        )
                    }
                    .coordinateSpace(name: "scroll")
                    .onPreferenceChange(ScrollOffsetPref.self) { minY in
                        let delta = minY - tracker.prevOffsetY
                        if abs(delta) > 22 {
                            if minY < -40 && delta < 0 {
                                onScrollDirection(true)
                            } else if delta > 14 || minY >= -12 {
                                onScrollDirection(false)
                            }
                            tracker.prevOffsetY = minY
                        }
                        let shouldShowTopBtn = minY < -260
                        if showBackToTop != shouldShowTopBtn {
                            withAnimation(.spring(duration: 0.25)) {
                                showBackToTop = shouldShowTopBtn
                            }
                        }
                        let maxScroll = max(tracker.contentHeight - tracker.viewportHeight, 1)
                        let nextFraction = min(max(-minY / maxScroll, 0), 1)
                        if abs(nextFraction - tracker.lastReportedFraction) >= 0.02 {
                            tracker.lastReportedFraction = nextFraction
                            scrollFraction = nextFraction
                            model.updateScrollFraction(filter: filter, fraction: Double(nextFraction))
                            scheduleSaveScroll(fraction: nextFraction)
                        }
                    }
                    .scrollDisabled(selecting && dragSelecting)
                    .refreshable { await onRefresh() }

                    if showBackToTop {
                        VStack {
                            Spacer()
                            HStack {
                                Button {
                                    saveScrollTask?.cancel()
                                    model.saveScrollPosition(filter: filter, itemID: nil, fraction: 0)
                                    tracker.lastReportedFraction = 0
                                    scrollFraction = 0
                                    withAnimation(.spring(duration: 0.35)) {
                                        scrollProxy.scrollTo("top-anchor", anchor: .top)
                                        showBackToTop = false
                                    }
                                } label: {
                                    Image(systemName: "arrow.up")
                                        .font(.subheadline.weight(.bold))
                                        .foregroundStyle(.primary)
                                        .frame(width: 42, height: 42)
                                        .liquidGlass(cornerRadius: 21)
                                }
                                .buttonStyle(.plain)
                                .padding(.leading, 16)
                                .padding(.bottom, selecting ? 78 : 16)
                                Spacer()
                            }
                        }
                        .transition(.scale(scale: 0.8).combined(with: .opacity))
                    }

                    if flat.count > 40 {
                        FastScroller(
                            itemCount: flat.count,
                            scrollFraction: scrollFraction,
                            currentLabel: currentScrubLabel
                        ) { fraction in
                            tracker.lastReportedFraction = fraction
                            scrollFraction = fraction
                            let all = flat
                            guard !all.isEmpty else { return }
                            let idx = min(max(Int(fraction * CGFloat(all.count - 1)), 0), all.count - 1)
                            let targetID = all[idx].id
                            if targetID != scrubTargetID {
                                scrubTargetID = targetID
                                scrollProxy.scrollTo(targetID, anchor: .top)
                                model.saveScrollPosition(filter: filter, itemID: targetID)
                            }
                        }
                        .padding(.top, topInset)
                        .padding(.bottom, selecting ? 72 : 8)
                    }
                }
                .onAppear {
                    tracker.viewportHeight = max(outerGeo.size.height, 1)
                    restoreSavedScrollIfNeeded(using: scrollProxy)
                }
                .onChange(of: flat.count) { _, _ in
                    restoreSavedScrollIfNeeded(using: scrollProxy)
                }
                .onChange(of: outerGeo.size.height) { _, h in tracker.viewportHeight = max(h, 1) }
            }
        }
    }

    private var banner: (running: Bool, done: Int, total: Int) {
        (model.analyzing, model.analysisDone, model.analysisTotal)
    }

    private func cell(_ item: MediaItem) -> some View {
        Cell(item: item, selecting: selecting, selected: selecting && selection.contains(item.id))
            .equatable()
            .onTapGesture {
                model.saveScrollPosition(filter: filter, itemID: item.id)
                if selecting {
                    if selection.contains(item.id) { selection.remove(item.id) } else { selection.insert(item.id) }
                } else {
                    onOpen(item, flat)
                }
            }
            .onLongPressGesture(minimumDuration: 0.35) {
                if !selecting { selecting = true }
                if selection.contains(item.id) {
                    selection.remove(item.id)
                } else {
                    selection.insert(item.id)
                }
            }
    }

    private func applyDrag(at point: CGPoint) {
        let all = flat
        guard !all.isEmpty else { return }
        // Fast hit-test using adaptive square cell geometry in "grid" coordinate space
        let totalWidth = max(tracker.viewportHeight > 0 ? UIScreen.main.bounds.width : 390, 112)
        let colCount = max(Int((totalWidth + 1.5) / (112 + 1.5)), 1)
        let cellSide = (totalWidth - CGFloat(colCount - 1) * 1.5) / CGFloat(colCount)
        guard point.x >= 0, point.y >= 0 else { return }
        let col = Int(point.x / (cellSide + 1.5))
        let row = Int(point.y / (cellSide + 1.5))
        guard col >= 0, col < colCount, row >= 0 else { return }
        let idx = row * colCount + col
        guard all.indices.contains(idx) else { return }
        let id = all[idx].id
        if dragAdds == nil { dragAdds = !selection.contains(id) }
        if dragAdds == true { selection.insert(id) } else { selection.remove(id) }
    }

    private func scheduleSaveScroll(fraction: CGFloat) {
        saveScrollTask?.cancel()
        saveScrollTask = Task {
            try? await Task.sleep(for: .milliseconds(280))
            guard !Task.isCancelled else { return }
            let all = flat
            guard !all.isEmpty else { return }
            if fraction <= 0.01 {
                model.saveScrollPosition(filter: filter, itemID: nil, fraction: 0)
            } else {
                let idx = min(max(Int(fraction * CGFloat(all.count - 1)), 0), all.count - 1)
                model.saveScrollPosition(filter: filter, itemID: all[idx].id, fraction: Double(fraction))
            }
        }
    }

    private func restoreSavedScrollIfNeeded(using scrollProxy: ScrollViewProxy) {
        guard !didRestoreScroll else { return }
        let all = flat
        guard !all.isEmpty else { return }
        didRestoreScroll = true
        guard let savedID = model.lastScrollIDs[filter.rawValue],
              all.contains(where: { $0.id == savedID }) else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.08) {
            scrollProxy.scrollTo(savedID, anchor: .top)
            showBackToTop = true
        }
    }

    @ViewBuilder
    private var analysisBanner: some View {
        if banner.running {
            VStack(spacing: 4) {
                ProgressView(value: Double(banner.done), total: Double(max(banner.total, 1)))
                HStack {
                    Text("Analyzing newest first… \(banner.done)/\(banner.total)")
                        .font(.caption2).foregroundStyle(.secondary)
                    Spacer()
                    Button("Stop") { model.stopJob("blur") }
                        .font(.caption2.weight(.semibold))
                }
            }
            .padding(.horizontal, 12).padding(.vertical, 8)
            .liquidGlass(cornerRadius: 14)
            .padding(.horizontal, 12).padding(.bottom, 8)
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

struct Cell: View, Equatable {
    let item: MediaItem
    let selecting: Bool
    let selected: Bool
    var tag: String? = nil

    static func == (lhs: Cell, rhs: Cell) -> Bool {
        lhs.item.id == rhs.item.id &&
        lhs.item.size == rhs.item.size &&
        lhs.selecting == rhs.selecting &&
        lhs.selected == rhs.selected &&
        lhs.tag == rhs.tag
    }

    private var compactSizeText: String {
        if item.size == 0 && item.total > 0 { return "iCloud" }
        return formatBytes(item.size)
    }

    private var compactAgeText: String {
        guard item.date != .distantPast else { return "" }
        let days = max(Int(Date().timeIntervalSince(item.date) / 86_400), 0)
        if days < 1 { return "Today" }
        if days < 30 { return "\(days)d" }
        let months = days / 30
        if months < 12 { return "\(months)mo" }
        return "\(days / 365)y"
    }

    var body: some View {
        Color.black.opacity(0.08)
            .aspectRatio(1, contentMode: .fit)
            .overlay(Thumbnail(asset: item.asset))
            .clipped()
            // Top: subtle item type / age / video length (immersive, minimal)
            .overlay(alignment: .topLeading) {
                HStack(spacing: 4) {
                    if item.isLive {
                        Text("LIVE")
                            .font(.system(size: 8, weight: .bold))
                            .foregroundStyle(.white.opacity(0.92))
                    } else if item.isVideo {
                        let s = Int(item.asset.duration)
                        Text(String(format: "%d:%02d", s / 60, s % 60))
                            .font(.system(size: 8, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.92))
                    }
                    if !compactAgeText.isEmpty {
                        Text(compactAgeText)
                            .font(.system(size: 8, weight: .medium))
                            .foregroundStyle(.white.opacity(0.82))
                    }
                }
                .padding(.horizontal, 4)
                .padding(.vertical, 2)
                .background(Color.black.opacity(0.28), in: Capsule())
                .padding(3)
            }
            .overlay(alignment: .topTrailing) {
                if selecting {
                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                        .font(.body)
                        .foregroundStyle(selected ? Color.accentColor : Color.white)
                        .shadow(color: .black.opacity(0.45), radius: 2)
                        .padding(4)
                }
            }
            // Bottom: compact storage size only so the photo stays immersive
            .overlay(alignment: .bottomLeading) {
                HStack(spacing: 2) {
                    if item.local < item.total {
                        Image(systemName: "icloud")
                            .font(.system(size: 8, weight: .semibold))
                    }
                    Text(compactSizeText)
                        .font(.system(size: 9, weight: .semibold))
                        .lineLimit(1)
                }
                .foregroundStyle(.white.opacity(0.95))
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .background(Color.black.opacity(0.32), in: Capsule())
                .padding(3)
            }
            .overlay(alignment: .bottomTrailing) {
                if let tag {
                    Text(tag)
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 2)
                        .background(Color.orange.opacity(0.75), in: Capsule())
                        .padding(3)
                }
            }
            .overlay {
                if selected {
                    Color.accentColor.opacity(0.22)
                        .overlay {
                            Rectangle()
                                .strokeBorder(Color.accentColor, lineWidth: 2)
                        }
                }
            }
            .contentShape(Rectangle())
    }
}

/// Cached, responsive grid thumbnail loader for silky-smooth scrolling
struct Thumbnail: View {
    let asset: PHAsset
    @State private var image: UIImage?
    @State private var requestID: PHImageRequestID?

    var body: some View {
        ZStack {
            if let image = image ?? ThumbnailCache.shared.object(forKey: asset.localIdentifier as NSString) {
                Image(uiImage: image).resizable().scaledToFill()
            }
        }
        .onAppear {
            let key = asset.localIdentifier as NSString
            if let cached = ThumbnailCache.shared.object(forKey: key) {
                if image == nil { image = cached }
                return
            }
            let opts = PHImageRequestOptions()
            opts.deliveryMode = .opportunistic
            opts.resizeMode = .fast
            opts.isNetworkAccessAllowed = false
            requestID = PHImageManager.default().requestImage(
                for: asset,
                targetSize: CGSize(width: 280, height: 280),
                contentMode: .aspectFill,
                options: opts
            ) { img, _ in
                guard let img else { return }
                ThumbnailCache.shared.setObject(img, forKey: key)
                DispatchQueue.main.async { image = img }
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
    @State private var showDetails = false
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

            TabView(selection: $index) {
                ForEach(Array(list.enumerated()), id: \.element.id) { idx, item in
                    media(item)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .tag(idx)
                }
            }
            .tabViewStyle(.page(indexDisplayMode: .never))
            .offset(y: dragY)
            .scaleEffect(1 - min(max(dragY, 0) / 1500, 0.15))
        }
        .simultaneousGesture(dismissSwipeGesture)
        .overlay(alignment: .top) { topBar }
        .overlay(alignment: .bottom) { bottomPanel }
        .toastLayer(toaster)
        .onChange(of: index) { _, _ in
            zoom = 1
            dragY = 0
        }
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

    // Swipe down to close without interfering with horizontal left/right swiping across photos, videos, and Live Photos.
    private var dismissSwipeGesture: some Gesture {
        DragGesture(minimumDistance: 18)
            .onChanged { v in
                guard zoom <= 1.01 else { return }
                let dx = abs(v.translation.width)
                let dy = v.translation.height
                if dy > 0 && dy > dx * 1.35 {
                    dragY = dy
                }
            }
            .onEnded { v in
                guard zoom <= 1.01 else {
                    dragY = 0
                    return
                }
                let dx = abs(v.translation.width)
                let dy = v.translation.height
                if dy > dx * 1.35 && (dy > 140 || v.predictedEndTranslation.height > 450) {
                    dismiss()
                } else {
                    withAnimation(.spring(duration: 0.25)) { dragY = 0 }
                }
            }
    }

    private var topBar: some View {
        HStack(spacing: 8) {
            Text("\(min(index + 1, list.count))/\(list.count)")
                .font(.caption.weight(.semibold))
                .monospacedDigit()

            Spacer(minLength: 4)

            if let item = current {
                Button {
                    withAnimation(.spring(duration: 0.22)) { showDetails.toggle() }
                } label: {
                    HStack(spacing: 4) {
                        Text(formatBytes(item.size))
                            .font(.caption.weight(.bold))
                        if !parts.isEmpty {
                            Image(systemName: showDetails ? "chevron.up" : "info.circle")
                                .font(.caption2)
                                .foregroundStyle(.white.opacity(0.75))
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Color.white.opacity(0.12), in: Capsule())
                }
                .buttonStyle(.plain)
            }

            Spacer(minLength: 4)

            HStack(spacing: 6) {
                if let d = current?.date, d != .distantPast {
                    Text(d.formatted(date: .abbreviated, time: .shortened))
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.88))
                        .lineLimit(1)
                }
                Button { dismiss() } label: {
                    Image(systemName: "xmark")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.white.opacity(0.9))
                        .frame(width: 22, height: 22)
                        .background(Color.white.opacity(0.14), in: Circle())
                }
                .buttonStyle(.plain)
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 11)
        .padding(.vertical, 6)
        .background(.ultraThinMaterial.opacity(0.65), in: Capsule())
        .overlay {
            Capsule().strokeBorder(Color.white.opacity(0.24), lineWidth: 0.6)
        }
        .padding(.horizontal, 10)
        .padding(.top, 4)
    }

    private var bottomPanel: some View {
        VStack(spacing: 6) {
            if showDetails, let item = current {
                VStack(alignment: .leading, spacing: 2) {
                    if item.total > item.local {
                        Text("iPhone: \(formatBytes(item.local)) · iCloud: \(formatBytes(item.total - item.local))")
                            .font(.caption2)
                    }
                    ForEach(parts) { p in
                        Text("\(p.label): \(formatBytes(p.bytes))\(p.local ? "" : " (iCloud)")")
                            .font(.caption2)
                    }
                }
                .foregroundStyle(.white.opacity(0.92))
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(.ultraThinMaterial.opacity(0.65), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.22), lineWidth: 0.6)
                }
                .transition(.opacity.combined(with: .move(edge: .bottom)))
            }

            HStack(spacing: 8) {
                actionButton("Hide", "eye.slash", .clear) { hideCurrent() }

                Spacer(minLength: 4)

                if let item = current, item.isScreenshot {
                    actionButton("Editor", "arrow.down.right.and.arrow.up.left", .blue) {
                        editRequest = EditRequest(items: [item], kind: .compress)
                    }
                } else if let item = current, item.isLive {
                    actionButton("Editor", "livephoto", .blue) {
                        editRequest = EditRequest(items: [item], kind: nil)
                    }
                } else if let item = current, !item.isVideo {
                    actionButton("Editor", "arrow.down.right.and.arrow.up.left", .blue) {
                        editRequest = EditRequest(items: [item], kind: .shrinkPhoto)
                    }
                } else if let item = current, item.isVideo {
                    actionButton("Editor", "film.stack", .blue) {
                        editRequest = EditRequest(items: [item], kind: .compressVideo)
                    }
                }

                Spacer(minLength: 4)

                actionButton("Delete", "trash", .red) { deleteCurrent() }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(.ultraThinMaterial.opacity(0.65), in: Capsule())
            .overlay {
                Capsule().strokeBorder(Color.white.opacity(0.24), lineWidth: 0.6)
            }
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 4)
    }

    private func actionButton(_ title: String, _ icon: String, _ tint: Color, _ action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Label(title, systemImage: icon)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background {
                    Capsule()
                        .fill(tint == .clear ? Color.white.opacity(0.10) : tint.opacity(0.45))
                }
                .overlay {
                    Capsule().strokeBorder(Color.white.opacity(0.28), lineWidth: 0.6)
                }
        }
        .buttonStyle(.plain)
    }

    private func hideCurrent() {
        guard let item = current else { return }
        model.hide(item.id)
        toaster.show("Hidden until refresh · kept in library")
        if let i = list.firstIndex(where: { $0.id == item.id }) {
            list.remove(at: i)
            if list.isEmpty { dismiss() } else { index = min(i, list.count - 1) }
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
            targetSize: CGSize(width: 1600, height: 1600),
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

// MARK: - First-Launch Liquid Glass Quick Guide

struct OnboardingGuideModal: View {
    let onConfirm: () -> Void

    var body: some View {
        ZStack {
            Color.black.opacity(0.45)
                .ignoresSafeArea()

            VStack(alignment: .leading, spacing: 18) {
                HStack(spacing: 12) {
                    Image(systemName: "sparkles.rectangle.stack.fill")
                        .font(.title2)
                        .foregroundStyle(.white)
                        .frame(width: 46, height: 46)
                        .background(
                            LinearGradient(
                                colors: [Color.cyan, Color.blue],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ),
                            in: RoundedRectangle(cornerRadius: 14, style: .continuous)
                        )

                    VStack(alignment: .leading, spacing: 2) {
                        Text("Welcome to Photo Cleaner")
                            .font(.title3.weight(.bold))
                        Text("Quick tips to free up storage fast")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }

                VStack(alignment: .leading, spacing: 14) {
                    guideRow(
                        icon: "livephoto",
                        tint: .orange,
                        title: "Why Live Photos Are So Big",
                        detail: "Every Live Photo stores a full still image plus a ~3-second video with audio. Use Live Editor to turn them into regular HEIC photos and free up to 70% space."
                    )

                    guideRow(
                        icon: "arrow.down.right.and.arrow.up.left",
                        tint: .blue,
                        title: "How to Shrink Normal Photos",
                        detail: "Large 12MP–48MP photos or PNG screenshots take extra space. Tap Shrink (or Compress) to re-encode them into space-saving HEIC copies while keeping date & location."
                    )

                    guideRow(
                        icon: "eye.slash.fill",
                        tint: .purple,
                        title: "Hide Button in Full-Screen View",
                        detail: "Want to keep a large photo? Tap Hide at the bottom-left when viewing it—it stays in your iPhone library and stays hidden here until you refresh."
                    )
                }

                Button(action: onConfirm) {
                    Label("Got It · Don't Show Again", systemImage: "checkmark.circle.fill")
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 14)
                        .background(
                            LinearGradient(
                                colors: [Color.accentColor, Color.blue],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ),
                            in: RoundedRectangle(cornerRadius: 16, style: .continuous)
                        )
                        .overlay {
                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .strokeBorder(Color.white.opacity(0.45), lineWidth: 0.8)
                        }
                        .shadow(color: Color.accentColor.opacity(0.35), radius: 10, y: 4)
                }
                .buttonStyle(.plain)
            }
            .padding(22)
            .liquidGlass(cornerRadius: 28)
            .padding(.horizontal, 18)
        }
    }

    private func guideRow(icon: String, tint: Color, title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: icon)
                .font(.headline)
                .foregroundStyle(tint)
                .frame(width: 34, height: 34)
                .background(tint.opacity(0.15), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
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
                    if !model.hiddenIDs.isEmpty {
                        Button("Unhide \(model.hiddenIDs.count) hidden item\(model.hiddenIDs.count == 1 ? "" : "s")") {
                            model.unhideAll()
                            dismiss()
                        }
                    }
                    Button("Show Quick Guide") {
                        UserDefaults.standard.set(false, forKey: "hasSeenIntroGuide")
                        dismiss()
                    }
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
