import AppKit
import AVFoundation
import CoreImage
import CoreMedia
import CoreGraphics
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers

struct CaptureFrameRecord: Codable, Identifiable, Sendable {
    var id: Int { index }
    let index: Int
    let filename: String
    let wallTime: Date
    let captureSeconds: Double
    let estimatedVideoSeconds: Double?
    let width: Int
    let height: Int
}

struct CaptureManifest: Codable, Sendable {
    let schemaVersion: Int
    let sourceApplication: String
    let sourceWindow: String
    let captureStartedAt: Date
    let assumedVideoStartSeconds: Double?
    let captureDurationSeconds: Double?
    let cropRegion: [Double]?
    let timelineBasis: String
    let frames: [CaptureFrameRecord]
}

struct CapturePreview: @unchecked Sendable {
    let image: NSImage
    let record: CaptureFrameRecord?
    var warning: String? = nil
}

struct CaptureWindow: Identifiable {
    let window: SCWindow
    let id: CGWindowID
    let title: String
    let applicationName: String
    let applicationBundleID: String
    let width: Int
    let height: Int
    var label: String { "\(applicationName) — \(title)（\(width)×\(height)）" }
}

@available(macOS 14.0, *)
private final class ContentSharingPickerObserver: NSObject, SCContentSharingPickerObserver {
    var onSelection: ((SCContentFilter) -> Void)?
    var onCancel: (() -> Void)?
    var onFailure: ((Error) -> Void)?

    func contentSharingPicker(_ picker: SCContentSharingPicker, didUpdateWith filter: SCContentFilter, for stream: SCStream?) {
        onSelection?(filter)
    }

    func contentSharingPicker(_ picker: SCContentSharingPicker, didCancelFor stream: SCStream?) {
        onCancel?()
    }

    func contentSharingPickerStartDidFailWithError(_ error: Error) {
        onFailure?(error)
    }
}

@MainActor
final class WindowCaptureModel: ObservableObject {
    @Published var windows: [CaptureWindow] = []
    @Published var selectedWindowID: CGWindowID?
    @Published var previewImage: NSImage?
    @Published var selectedRegion = CGRect(x: 0.08, y: 0.12, width: 0.84, height: 0.72)
    @Published var isSelectingRegion = false
    @Published var isPreviewing = false
    @Published var isRecording = false
    @Published var isPaused = false
    @Published var elapsedSeconds = 0.0
    @Published var frameCount = 0
    @Published var sessionDirectory: URL?
    @Published var completedSessionDirectory: URL?
    @Published var captureManifest: CaptureManifest?
    @Published private(set) var hasSystemSelectedWindow = false
    @Published private(set) var systemSelectedWindowSummary = ""
    @Published var message = "窗口采集尚未启动。"

    private var shareableContent: SCShareableContent?
    private var selectedContentFilter: SCContentFilter?
    private var contentPickerObserver: AnyObject?
    private var stream: SCStream?
    private var recorder: ScreenFrameRecorder?
    private var clockTimer: Timer?
    private var captureStartDate = Date()
    private var videoStartSeconds: Double?
    private var sourceApplication = ""
    private var sourceWindowTitle = ""
    private var requestedScreenCaptureAccessThisLaunch = false

    var selectedWindow: CaptureWindow? { windows.first { $0.id == selectedWindowID } }

    func selectLegacyWindow(_ id: CGWindowID?) {
        selectedWindowID = id
        if id != nil {
            selectedContentFilter = nil
            hasSystemSelectedWindow = false
        }
    }

    /// Uses the macOS content picker to authorize exactly one user-selected window.
    /// This is the preferred path on macOS 14+, and does not depend on global
    /// SCShareableContent window enumeration or a Screen Recording preflight flag.
    func presentSystemWindowPicker() {
        guard !isPreviewing else { message = "请先停止当前预览，再选择另一个窗口。"; return }
        guard #available(macOS 14.0, *) else {
            message = "系统窗口选择器需要 macOS 14 或更新版本。请使用“刷新可选窗口”并授权屏幕录制。"
            return
        }

        let picker = SCContentSharingPicker.shared
        var configuration = SCContentSharingPickerConfiguration()
        configuration.allowedPickerModes = [.singleWindow]
        configuration.allowsChangingSelectedContent = false
        picker.defaultConfiguration = configuration

        if let contentPickerObserver = contentPickerObserver as? ContentSharingPickerObserver { picker.remove(contentPickerObserver) }
        let observer = ContentSharingPickerObserver()
        observer.onSelection = { [weak self] filter in
            Task { @MainActor [weak self] in self?.acceptSystemSelectedWindow(filter) }
        }
        observer.onCancel = { [weak self] in
            Task { @MainActor [weak self] in
                self?.stopSystemContentPicker()
                self?.message = "已取消窗口选择。"
            }
        }
        observer.onFailure = { [weak self] error in
            Task { @MainActor [weak self] in
                self?.stopSystemContentPicker()
                self?.message = "macOS 系统窗口选择器启动失败：\(error.localizedDescription)"
            }
        }
        contentPickerObserver = observer
        picker.add(observer)
        picker.isActive = true
        picker.present(using: .window)
        message = "请在 macOS 系统选择器中选中视频窗口。该选择只授权采集此窗口。"
    }

    @available(macOS 14.0, *)
    private func acceptSystemSelectedWindow(_ filter: SCContentFilter) {
        stopSystemContentPicker()
        if #available(macOS 15.2, *), let window = filter.includedWindows.first {
            sourceApplication = window.owningApplication?.applicationName ?? "系统选择窗口"
            sourceWindowTitle = window.title?.isEmpty == false ? window.title! : "用户选择的窗口"
            systemSelectedWindowSummary = "\(sourceApplication) — \(sourceWindowTitle)"
            if window.owningApplication?.bundleIdentifier == Bundle.main.bundleIdentifier {
                selectedContentFilter = nil
                hasSystemSelectedWindow = false
                message = "系统选择器选中了本应用窗口。请重新选择哔哩哔哩或浏览器中的视频窗口。"
                return
            }
        } else {
            sourceApplication = "系统选择窗口"
            sourceWindowTitle = "用户选择的窗口"
            systemSelectedWindowSummary = "macOS 已选择一个窗口（系统未提供标题）"
        }
        selectedContentFilter = filter
        selectedWindowID = nil
        windows = []
        hasSystemSelectedWindow = true
        message = "已选中：\(systemSelectedWindowSummary)。请确认这是视频窗口，再点击“预览选中窗口”。"
    }

    @available(macOS 14.0, *)
    private func stopSystemContentPicker() {
        if let contentPickerObserver = contentPickerObserver as? ContentSharingPickerObserver {
            SCContentSharingPicker.shared.remove(contentPickerObserver)
        }
        contentPickerObserver = nil
        SCContentSharingPicker.shared.isActive = false
    }

    func openBilibili() {
        guard let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.bilibili.bilibiliPC") else {
            message = "没有找到哔哩哔哩 Mac 应用，改为在默认浏览器打开 B 站。"
            if let url = URL(string: "https://www.bilibili.com") {
                let config = NSWorkspace.OpenConfiguration(); config.activates = false
                NSWorkspace.shared.open(url, configuration: config) { _, error in
                    Task { @MainActor in if let error { self.message = "打开 B 站失败：\(error.localizedDescription)" } }
                }
            }
            return
        }
        let config = NSWorkspace.OpenConfiguration(); config.activates = false
        NSWorkspace.shared.openApplication(at: appURL, configuration: config) { _, error in
            Task { @MainActor in self.message = error == nil ? "已在后台启动哔哩哔哩。请在播放器中打开视频，再点击“系统选择窗口”。" : "启动哔哩哔哩失败：\(error!.localizedDescription)" }
        }
    }

    func refreshWindows() {
        guard ensureScreenCapturePermission() else {
            windows = []; selectedWindowID = nil; shareableContent = nil
            return
        }
        message = "正在读取可采集窗口；首次使用时 macOS 可能请求屏幕录制权限。"
        Task {
            do {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                shareableContent = content
                windows = content.windows
                    .filter { $0.isOnScreen && $0.windowLayer == 0 && $0.frame.width >= 240 && $0.frame.height >= 140 }
                    .map { window in
                        CaptureWindow(window: window, id: window.windowID,
                                      title: window.title?.isEmpty == false ? window.title! : "未命名窗口",
                                      applicationName: window.owningApplication?.applicationName ?? "未知应用",
                                      applicationBundleID: window.owningApplication?.bundleIdentifier ?? "",
                                      width: Int(window.frame.width), height: Int(window.frame.height))
                    }
                    .sorted { $0.applicationName.localizedCaseInsensitiveCompare($1.applicationName) == .orderedAscending }
                selectedContentFilter = nil
                hasSystemSelectedWindow = false
                if selectedWindowID == nil || !windows.contains(where: { $0.id == selectedWindowID }) { selectedWindowID = windows.first?.id }
                message = "找到 \(windows.count) 个可见窗口。选择视频窗口后点击“预览选中窗口”。"
            } catch {
                windows = []
                let preflight = CGPreflightScreenCaptureAccess() ? "系统预检显示已授权" : "系统预检仍显示未授权"
                let bundleID = Bundle.main.bundleIdentifier ?? "未知 Bundle ID"
                let appPath = Bundle.main.bundleURL.path
                message = "无法读取窗口列表：\(error.localizedDescription)（\(preflight)；\(bundleID)）。请改用“系统选择窗口”；如仍要用旧列表，请在“系统设置 → 隐私与安全性 → 录屏与系统录音”允许本应用。当前应用：\(appPath)"
            }
        }
    }

    private func ensureScreenCapturePermission() -> Bool {
        if CGPreflightScreenCaptureAccess() { return true }
        let bundleID = Bundle.main.bundleIdentifier ?? "未知 Bundle ID"
        guard !requestedScreenCaptureAccessThisLaunch else {
            message = "本次启动后系统预检仍未授权。请改用“系统选择窗口”；旧列表需要在“系统设置 → 隐私与安全性 → 录屏与系统录音”启用本应用并完全退出重开。当前 Bundle ID：\(bundleID)"
            return false
        }
        requestedScreenCaptureAccessThisLaunch = true
        message = "正在请求 macOS 官方屏幕录制授权…"
        guard CGRequestScreenCaptureAccess() else {
            message = "macOS 尚未确认全局屏幕录制授权。请改用“系统选择窗口”；如需旧列表，再到“系统设置 → 隐私与安全性 → 录屏与系统录音”开启本应用并重启。当前 Bundle ID：\(bundleID)"
            return false
        }
        // Apple requires a relaunch after a newly granted Screen Recording permission
        // before ScreenCaptureKit can use the updated TCC decision.
        message = "macOS 已报告授权。请完全退出并重新打开应用，再点击“刷新可选窗口”。当前 Bundle ID：\(bundleID)"
        return false
    }

    func startPreview(videoStartText: String) {
        guard stream == nil else { message = "窗口流已经启动。"; return }
        let legacyWindow = selectedWindow
        let filter: SCContentFilter
        let captureSize: CGSize
        if let selectedContentFilter {
            filter = selectedContentFilter
            if #available(macOS 14.0, *) {
                let pixels = selectedContentFilter.contentRect.size.applying(CGAffineTransform(scaleX: CGFloat(selectedContentFilter.pointPixelScale), y: CGFloat(selectedContentFilter.pointPixelScale)))
                captureSize = pixels.width > 0 && pixels.height > 0 ? pixels : CGSize(width: 960, height: 540)
            } else {
                captureSize = CGSize(width: 960, height: 540)
            }
        } else {
            guard ensureScreenCapturePermission() else {
                windows = []; selectedWindowID = nil; shareableContent = nil
                return
            }
            guard let legacyWindow, shareableContent != nil else {
                message = "请先点击“系统选择窗口”，或刷新窗口列表并选择一个视频窗口。"
                if shareableContent == nil { refreshWindows() }
                return
            }
            filter = SCContentFilter(desktopIndependentWindow: legacyWindow.window)
            captureSize = CGSize(width: legacyWindow.width * 2, height: legacyWindow.height * 2)
            sourceApplication = legacyWindow.applicationName
            sourceWindowTitle = legacyWindow.title
        }
        guard selectedContentFilter != nil || legacyWindow != nil else {
            message = "请先通过 macOS 系统选择器选择视频窗口，或使用已授权的窗口列表。"
            return
        }
        let trimmedStart = videoStartText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmedStart.isEmpty || Self.parseTime(trimmedStart) != nil else {
            message = "起始时间格式无效，请使用 mm:ss 或 hh:mm:ss；留空则只记录采集相对时间。"
            return
        }
        videoStartSeconds = Self.parseTime(trimmedStart)
        let width = max(320, min(1920, Int(captureSize.width)))
        let height = max(180, min(1080, Int(captureSize.height)))
        let configuration = SCStreamConfiguration()
        configuration.width = width; configuration.height = height
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: 15)
        configuration.queueDepth = 3
        configuration.showsCursor = false
        configuration.capturesAudio = false
        let recorder = ScreenFrameRecorder(videoStartSeconds: videoStartSeconds) { [weak self] update in
            Task { @MainActor [weak self] in self?.receive(update) }
        }
        let newStream = SCStream(filter: filter, configuration: configuration, delegate: recorder)
        do {
            try newStream.addStreamOutput(recorder, type: .screen, sampleHandlerQueue: recorder.sampleQueue)
        } catch {
            message = "无法准备窗口采集：\(error.localizedDescription)"
            return
        }
        self.recorder = recorder; self.stream = newStream
        Task {
            do {
                try await newStream.startCapture()
                isPreviewing = true
                let selectedName = legacyWindow?.label ?? "macOS 系统选择的窗口"
                message = "已连接“\(selectedName)”。拖动预览可框选谱面区域；此时还未保存帧。"
            } catch {
                self.stream = nil; self.recorder = nil; isPreviewing = false
                message = "窗口采集启动失败：\(error.localizedDescription)。如果系统选择器路径失败，可尝试在“系统设置 → 隐私与安全性 → 录屏与系统录音”开启本应用，然后完全退出重开。"
            }
        }
    }

    func beginRecording() {
        guard isPreviewing, let recorder else { message = "请先选择窗口并启动预览。"; return }
        do {
            let root = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Documents/吉他谱视频提取器/采集项目", isDirectory: true)
            let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "-")
            let dir = root.appendingPathComponent("\(stamp)-\(UUID().uuidString.prefix(8))", isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try recorder.beginRecording(in: dir, cropRegion: selectedRegion)
            sessionDirectory = dir; captureStartDate = Date()
            completedSessionDirectory = nil; captureManifest = nil
            isRecording = true; isPaused = false; elapsedSeconds = 0; frameCount = 0
            clockTimer?.invalidate()
            clockTimer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in self?.elapsedSeconds = self?.recorder?.activeElapsed ?? 0 }
            }
            message = videoStartSeconds == nil
                ? "正在采集选定窗口。当前只记录相对采集时间；如需视频时间，请填写起始时间并以 1× 连续播放，暂停播放器时同步暂停采集。"
                : "正在采集选定窗口。时间将按起始时间 + 1× 有效采集时长估算；暂停播放器时同步暂停采集，拖动进度条或变速后请重新校准。"
        } catch { message = "无法创建本地采集目录：\(error.localizedDescription)" }
    }

    func togglePause() {
        guard isRecording, let recorder else { return }
        isPaused.toggle(); recorder.setPaused(isPaused)
        message = isPaused ? "采集已暂停。请同时暂停播放器；继续前保持原视频时间位置不变。" : "采集已继续。时间轴按有效采集时长推算。"
    }

    func stop() {
        guard let stream else { return }
        let wasRecording = isRecording
        let finishedDirectory = wasRecording ? sessionDirectory : nil
        clockTimer?.invalidate(); clockTimer = nil
        Task {
            do { try await stream.stopCapture() }
            catch { message = "停止采集时出现提示：\(error.localizedDescription)" }
            captureManifest = recorder?.finish(sourceApplication: sourceApplication, sourceWindow: sourceWindowTitle, captureStartedAt: captureStartDate)
            frameCount = recorder?.savedFrameCount ?? frameCount
            elapsedSeconds = recorder?.activeElapsed ?? elapsedSeconds
            self.stream = nil; recorder = nil; isPreviewing = false; isRecording = false; isPaused = false
            if let finishedDirectory {
                completedSessionDirectory = finishedDirectory
                message = "采集已保存到 \(finishedDirectory.path)，共 \(frameCount) 张有效帧。正在自动拼接。"
            } else { message = "预览已停止。" }
        }
    }

    func loadCaptureProject() {
        let panel = NSOpenPanel(); panel.title = "选择采集项目目录"; panel.canChooseFiles = false; panel.canChooseDirectories = true; panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        let manifestURL = url.appendingPathComponent("manifest.json")
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        guard let data = try? Data(contentsOf: manifestURL), let manifest = try? decoder.decode(CaptureManifest.self, from: data) else {
            message = "该目录没有完整的 manifest.json；你仍可通过“导入画面帧”载入其中 PNG 图片。"
            return
        }
        sessionDirectory = url; frameCount = manifest.frames.count
        captureManifest = manifest; completedSessionDirectory = url
        videoStartSeconds = manifest.assumedVideoStartSeconds
        if let values = manifest.cropRegion, values.count == 4 {
            selectedRegion = CGRect(x: values[0], y: values[1], width: values[2], height: values[3])
        }
        if let first = manifest.frames.first { previewImage = NSImage(contentsOf: url.appendingPathComponent(first.filename)) }
        message = "已载入采集记录：\(manifest.frames.count) 帧；时间映射为\(manifest.timelineBasis)。"
    }

    private func receive(_ update: CapturePreview) {
        if update.image.size.width > 0 && update.image.size.height > 0 { previewImage = update.image }
        if let record = update.record { frameCount = record.index; elapsedSeconds = record.captureSeconds }
        if let warning = update.warning { message = warning }
    }

    static func parseTime(_ text: String) -> Double? {
        let parts = text.split(separator: ":").compactMap { Double($0) }
        guard !parts.isEmpty, parts.count <= 3 else { return nil }
        return parts.reversed().enumerated().reduce(0.0) { $0 + $1.element * pow(60, Double($1.offset)) }
    }
}

private final class ScreenFrameRecorder: NSObject, SCStreamOutput, SCStreamDelegate {
    let sampleQueue = DispatchQueue(label: "local.guitartabextractor.capture", qos: .userInitiated)
    private let callback: @Sendable (CapturePreview) -> Void
    private let ciContext = CIContext(options: [.useSoftwareRenderer: false])
    private let lock = NSLock()
    private let videoStartSeconds: Double?
    private var cropRegion = CGRect(x: 0, y: 0, width: 1, height: 1)
    private var directory: URL?
    private var lineHandle: FileHandle?
    private var records: [CaptureFrameRecord] = []
    private var previousSignature: [UInt8]?
    private var previousDimensions = CGSize.zero
    private var lastSavedUptime: TimeInterval = 0
    private var lastPreviewUptime: TimeInterval = 0
    private var startedUptime: TimeInterval?
    private var pausedAt: TimeInterval?
    private var pausedDuration: TimeInterval = 0
    private var recording = false
    private var paused = false
    private var consecutiveBlackFrames = 0
    private var blackFrameWarningSent = false

    init(videoStartSeconds: Double?, callback: @escaping @Sendable (CapturePreview) -> Void) {
        self.videoStartSeconds = videoStartSeconds; self.callback = callback
    }

    var savedFrameCount: Int { sampleQueue.sync { records.count } }
    var activeElapsed: Double { lock.lock(); defer { lock.unlock() }; return activeElapsedLocked(now: ProcessInfo.processInfo.systemUptime) }

    func beginRecording(in directory: URL, cropRegion: CGRect) throws {
        let jsonl = directory.appendingPathComponent("frames.jsonl")
        FileManager.default.createFile(atPath: jsonl.path, contents: nil)
        lineHandle = try FileHandle(forWritingTo: jsonl)
        self.directory = directory
        self.cropRegion = cropRegion
        lock.lock(); startedUptime = ProcessInfo.processInfo.systemUptime; recording = true; paused = false; pausedAt = nil; pausedDuration = 0; lock.unlock()
    }

    func setPaused(_ value: Bool) {
        let now = ProcessInfo.processInfo.systemUptime
        lock.lock()
        if value && !paused { paused = true; pausedAt = now }
        else if !value && paused { if let pausedAt { pausedDuration += now - pausedAt }; self.pausedAt = nil; paused = false }
        lock.unlock()
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of outputType: SCStreamOutputType) {
        guard outputType == .screen, sampleBuffer.isValid,
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let first = attachments.first,
              let rawStatus = first[SCStreamFrameInfo.status] as? Int,
              SCFrameStatus(rawValue: rawStatus) == .complete,
              let pixelBuffer = sampleBuffer.imageBuffer else { return }
        let ciImage = CIImage(cvPixelBuffer: pixelBuffer)
        guard let cgImage = ciContext.createCGImage(ciImage, from: ciImage.extent) else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let signature = Self.signature(cgImage)
        // Assess the central picture area instead of the whole window: player chrome
        // can make a protected, black video layer look bright enough to pass an
        // average-luma check. Require almost all center samples to be near-black.
        if Self.nearBlackContentRatio(signature) >= 0.90 {
            consecutiveBlackFrames += 1
        } else {
            consecutiveBlackFrames = 0
            blackFrameWarningSent = false
        }
        let changed = Self.signatureDifference(previousSignature, signature, previousDimensions, CGSize(width: cgImage.width, height: cgImage.height)) > 0.002
        let recordingState: (Bool, Bool, Double) = {
            lock.lock(); defer { lock.unlock() }
            return (recording, paused, activeElapsedLocked(now: now))
        }()
        previousSignature = signature; previousDimensions = CGSize(width: cgImage.width, height: cgImage.height)
        var savedRecord: CaptureFrameRecord?
        if recordingState.0, !recordingState.1, changed, now - lastSavedUptime >= 0.24, let directory {
            do { savedRecord = try save(cgImage, in: directory, elapsed: recordingState.2); lastSavedUptime = now }
            catch { NSLog("Frame save failed: %@", error.localizedDescription) }
        }
        if savedRecord != nil || now - lastPreviewUptime >= 0.25 {
            lastPreviewUptime = now
            let warning: String? = consecutiveBlackFrames >= 30 && !blackFrameWarningSent
                ? "采集流已连接，但视频区域持续近乎全黑；播放器可能使用受保护或不共享的内容层。请检查预览。若播放器画面正常而这里仍黑屏，当前内容无法提取，请改用允许采集的播放器窗口或合法本地视频。"
                : nil
            if warning != nil { blackFrameWarningSent = true }
            let update = CapturePreview(image: NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height)), record: savedRecord, warning: warning)
            callback(update)
        }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        callback(CapturePreview(image: NSImage(size: .zero), record: nil, warning: "窗口采集意外停止：\(error.localizedDescription)。请停止并保存已采集内容，然后检查窗口状态或系统录屏权限。"))
        NSLog("ScreenCaptureKit stream stopped: %@", error.localizedDescription)
    }

    func finish(sourceApplication: String, sourceWindow: String, captureStartedAt: Date) -> CaptureManifest? {
        sampleQueue.sync {}
        try? lineHandle?.synchronize(); try? lineHandle?.close(); lineHandle = nil
        guard let directory else { return nil }
        let manifest = CaptureManifest(schemaVersion: 1, sourceApplication: sourceApplication, sourceWindow: sourceWindow,
                                       captureStartedAt: captureStartedAt, assumedVideoStartSeconds: videoStartSeconds,
                                       captureDurationSeconds: activeElapsed,
                                       cropRegion: [cropRegion.minX, cropRegion.minY, cropRegion.width, cropRegion.height],
                                       timelineBasis: videoStartSeconds == nil ? "仅记录采集相对时间；未校准播放器时间" : "起始时间 + 有效采集时长；假设 1× 连续播放且用户同步暂停采集",
                                       frames: records)
        if let data = try? JSONEncoder.pretty.encode(manifest) { try? data.write(to: directory.appendingPathComponent("manifest.json"), options: .atomic) }
        return manifest
    }

    private func save(_ image: CGImage, in directory: URL, elapsed: Double) throws -> CaptureFrameRecord {
        let index = records.count + 1
        let filename = String(format: "frame-%06d.png", index)
        let url = directory.appendingPathComponent(filename)
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw NSError(domain: "采集", code: 1, userInfo: [NSLocalizedDescriptionKey: "无法创建 PNG 文件。"])
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else { throw NSError(domain: "采集", code: 2, userInfo: [NSLocalizedDescriptionKey: "PNG 写入未完成。"] ) }
        let record = CaptureFrameRecord(index: index, filename: filename, wallTime: Date(), captureSeconds: elapsed,
                                        estimatedVideoSeconds: videoStartSeconds.map { $0 + elapsed }, width: image.width, height: image.height)
        let data = try JSONEncoder().encode(record)
        if let lineHandle { try lineHandle.write(contentsOf: data); try lineHandle.write(contentsOf: Data([0x0A])) }
        records.append(record)
        return record
    }

    private func activeElapsedLocked(now: TimeInterval) -> Double {
        guard let startedUptime else { return 0 }
        let endpoint = paused ? (pausedAt ?? now) : now
        return max(0, endpoint - startedUptime - pausedDuration)
    }

    private static func signature(_ image: CGImage) -> [UInt8] {
        let width = 48, height = 27, bpr = width * 4
        var bytes = [UInt8](repeating: 0, count: bpr * height)
        guard let context = CGContext(data: &bytes, width: width, height: height, bitsPerComponent: 8, bytesPerRow: bpr,
                                      space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return [] }
        context.interpolationQuality = .low; context.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        var result = [UInt8]()
        result.reserveCapacity(width * height)
        for index in stride(from: 0, to: bytes.count, by: 4) {
            let red = UInt16(bytes[index]) * 77
            let green = UInt16(bytes[index + 1]) * 150
            let blue = UInt16(bytes[index + 2]) * 29
            result.append(UInt8((red + green + blue) >> 8))
        }
        return result
    }

    private static func nearBlackContentRatio(_ signature: [UInt8]) -> Double {
        let width = 48, height = 27
        guard signature.count == width * height else { return 0 }
        // Exclude window chrome while retaining most of the central video area.
        let xRange = 5..<43, yRange = 4..<24
        var nearBlack = 0
        var samples = 0
        for y in yRange {
            for x in xRange {
                samples += 1
                if signature[y * width + x] < 32 { nearBlack += 1 }
            }
        }
        return samples == 0 ? 0 : Double(nearBlack) / Double(samples)
    }

    private static func signatureDifference(_ a: [UInt8]?, _ b: [UInt8], _ sizeA: CGSize, _ sizeB: CGSize) -> Double {
        guard let a, a.count == b.count, sizeA == sizeB, !a.isEmpty else { return 1 }
        var sum = 0.0
        for i in a.indices { sum += abs(Double(a[i]) - Double(b[i])) / 255 }
        return sum / Double(a.count)
    }
}

private extension JSONEncoder {
    static var pretty: JSONEncoder { let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]; encoder.dateEncodingStrategy = .iso8601; return encoder }
}
