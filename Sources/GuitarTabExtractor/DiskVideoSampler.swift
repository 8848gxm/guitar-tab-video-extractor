import Foundation
import AVFoundation
import ImageIO
import UniformTypeIdentifiers

/// Disk-backed, resumable sampling of a user-selected local video. It does not
/// declare the score complete; later overlap checks and user review still apply.
enum DiskVideoSampler {
    struct Checkpoint: Codable {
        let sourceURL: String
        let duration: Double
        let interval: Double
        let sourceFileSize: Int64
        let sourceModifiedSeconds: Double
        var failedIndices: [Int]
        var finished: Bool
    }
    struct Output: Sendable {
        let directory: URL
        let records: [CaptureFrameRecord]
        let duration: Double
        let warning: String?
    }
    static func extract(source: URL, directory: URL, resume: Bool,
                        progress: @escaping @Sendable (Double, Int) -> Void = { _, _ in }) async throws -> Output {
        let fm = FileManager.default
        let stateURL = directory.appendingPathComponent("video-checkpoint.json")
        let lineURL = directory.appendingPathComponent("frames.jsonl")
        let manifestURL = directory.appendingPathComponent("manifest.json")
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601; encoder.outputFormatting = [.sortedKeys]
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        let asset = AVURLAsset(url: source)
        func sourceIdentity() throws -> (Int64, Double) {
            let attributes = try fm.attributesOfItem(atPath:source.path)
            guard let size = (attributes[.size] as? NSNumber)?.int64Value,
                  let modified = attributes[.modificationDate] as? Date else {
                throw NSError(domain:"本地视频",code:10,userInfo:[NSLocalizedDescriptionKey:"无法确认源视频文件状态，已停止抽帧。"])
            }
            return (size, modified.timeIntervalSince1970)
        }
        let identity = try sourceIdentity()
        let duration = CMTimeGetSeconds(try await asset.load(.duration))
        guard duration.isFinite, duration > 0, duration <= 86_400 else {
            throw NSError(domain:"本地视频",code:1,userInfo:[NSLocalizedDescriptionKey:"视频时长无效或超过24小时；未生成完整结果。"])
        }
        let interval = 0.24
        var state = Checkpoint(sourceURL: source.standardizedFileURL.absoluteString, duration: duration, interval: interval,
                               sourceFileSize:identity.0,sourceModifiedSeconds:identity.1,failedIndices: [], finished: false)
        var records: [CaptureFrameRecord] = []
        if resume {
            let old = try decoder.decode(Checkpoint.self, from: Data(contentsOf: stateURL))
            guard old.sourceURL == state.sourceURL, abs(old.duration-duration) < 0.1, old.interval == interval,
                  old.sourceFileSize == identity.0, old.sourceModifiedSeconds == identity.1 else {
                throw NSError(domain:"本地视频",code:2,userInfo:[NSLocalizedDescriptionKey:"恢复记录与原视频或时长不一致；未更改原记录。"])
            }
            state = old
            let contents = try String(contentsOf: lineURL, encoding:.utf8)
            var seen = Set<Int>()
            for line in contents.split(separator:"\n") {
                let record = try decoder.decode(CaptureFrameRecord.self, from:Data(line.utf8))
                guard fm.fileExists(atPath:directory.appendingPathComponent(record.filename).path), seen.insert(record.index).inserted else {
                    throw NSError(domain:"本地视频",code:3,userInfo:[NSLocalizedDescriptionKey:"已有抽帧记录缺失或重复，停止恢复；原始数据保留。"])
                }
                records.append(record)
            }
        } else {
            guard !fm.fileExists(atPath:directory.path) else {
                throw NSError(domain:"本地视频",code:4,userInfo:[NSLocalizedDescriptionKey:"抽帧目录已存在，拒绝覆盖。"])
            }
            try fm.createDirectory(at:directory,withIntermediateDirectories:true)
            guard fm.createFile(atPath:lineURL.path,contents:nil) else { throw NSError(domain:"本地视频",code:5) }
        }
        let fh = try FileHandle(forWritingTo:lineURL); defer { try? fh.close() }
        try fh.seekToEnd()
        let generator = AVAssetImageGenerator(asset:asset); generator.appliesPreferredTrackTransform = true
        generator.requestedTimeToleranceBefore = .zero; generator.requestedTimeToleranceAfter = .zero
        let lastIndex = Int(ceil(duration / interval))
        var present = Set(records.map(\.index)), failures = Set(state.failedIndices)
        if present.count < lastIndex + 1 { state.finished = false }
        let created = Date()
        func saveManifest() throws {
            let basis = failures.isEmpty && state.finished ? "本地视频文件解码时间戳；抽帧完成，谱面完整性仍需核对" : "本地视频文件解码时间戳；抽帧未完成或存在失败，谱面不能标记完整"
            let manifest = CaptureManifest(schemaVersion:1,sourceApplication:"本地视频",sourceWindow:source.absoluteString,captureStartedAt:created,
                                           assumedVideoStartSeconds:0,captureDurationSeconds:duration,cropRegion:[0,0,1,1],timelineBasis:basis,
                                           frames:records.sorted{$0.index<$1.index})
            try encoder.encode(manifest).write(to:manifestURL,options:.atomic)
            try encoder.encode(state).write(to:stateURL,options:.atomic)
        }
        try saveManifest()
        for index in 0...lastIndex {
            try Task.checkCancellation()
            if present.contains(index) { failures.remove(index); continue }
            let requested = index == lastIndex ? max(0, duration - 0.001) : Double(index) * interval
            var actual = CMTime.zero
            let image: CGImage
            do {
                image = try generator.copyCGImage(at:CMTime(seconds:requested,preferredTimescale:600),actualTime:&actual)
            } catch {
                failures.insert(index); state.failedIndices = failures.sorted(); state.finished = false
                if index % 25 == 0 { try fh.synchronize(); try saveManifest() }
                progress(Double(index+1)/Double(lastIndex+1),records.count)
                continue
            }
            let base = String(format:"frame-%06d.png",index)
            var name = base
            if fm.fileExists(atPath:directory.appendingPathComponent(name).path) { name = String(format:"frame-%06d-retry-%@.png",index,UUID().uuidString) }
            let target = directory.appendingPathComponent(name)
            guard let dest = CGImageDestinationCreateWithURL(target as CFURL,UTType.png.identifier as CFString,1,nil) else { throw NSError(domain:"本地视频",code:6) }
            CGImageDestinationAddImage(dest,image,nil)
            guard CGImageDestinationFinalize(dest) else { throw NSError(domain:"本地视频",code:7) }
            let timestamp = CMTimeGetSeconds(actual)
            guard timestamp.isFinite else { throw NSError(domain:"本地视频",code:8) }
            let rec = CaptureFrameRecord(index:index,filename:name,wallTime:Date(),captureSeconds:timestamp,estimatedVideoSeconds:timestamp,width:image.width,height:image.height)
            var line=try encoder.encode(rec); line.append(0x0a); try fh.write(contentsOf:line)
            records.append(rec); present.insert(index); failures.remove(index)
            state.failedIndices = failures.sorted(); state.finished = false
            if index % 25 == 0 { try fh.synchronize(); try saveManifest() }
            progress(Double(index+1)/Double(lastIndex+1),records.count)
        }
        try fh.synchronize(); state.failedIndices = failures.sorted()
        let finalIdentity = try sourceIdentity()
        guard finalIdentity.0 == identity.0, finalIdentity.1 == identity.1 else {
            state.finished = false; try saveManifest()
            throw NSError(domain:"本地视频",code:11,userInfo:[NSLocalizedDescriptionKey:"抽帧期间源视频发生变化，结果不能标记完整；已有帧已保留。"])
        }
        state.finished = failures.isEmpty; try saveManifest()
        let warning = failures.isEmpty ? nil : "有 \(failures.count) 个请求时间无法解码，抽帧未完成；保留已有帧，可继续抽帧或核对原视频。"
        return Output(directory:directory,records:records.sorted{$0.index<$1.index},duration:duration,warning:warning)
    }
}
