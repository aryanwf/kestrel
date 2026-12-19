import Observation
import AVFoundation
import CoreImage
import UIKit
import VideoToolbox

@Observable
final class ClipRecorder: @unchecked Sendable {
    private(set) var isRecording = false
    private(set) var isEnabled = false
    private(set) var startDate: Date?
    private(set) var message: String?

    private static let longestSide: CGFloat = 480
    private static let maximumBacklog = 4

    private let engine: NightVisionEngine?
    private let writerQueue = DispatchQueue(label: "kestrel.clip.writer", qos: .userInitiated)
    private let stateLock = NSLock()
    @ObservationIgnored private var backlog = 0
    @ObservationIgnored private var active = false
    @ObservationIgnored private var recordingID = UUID()

    @ObservationIgnored private var folder: URL?
    @ObservationIgnored private var depthHandle: FileHandle?
    @ObservationIgnored private var offset: UInt64 = 0
    @ObservationIgnored private var frames: [ClipFrameInfo] = []
    @ObservationIgnored private var colourTimes: [Double] = []
    @ObservationIgnored private var firstTime: Double?
    @ObservationIgnored private var width = 0
    @ObservationIgnored private var height = 0
    @ObservationIgnored private var header: ClipIndex?
    @ObservationIgnored private var writer: AVAssetWriter?
    @ObservationIgnored private var writerInput: AVAssetWriterInput?
    @ObservationIgnored private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
    @ObservationIgnored private var transfer: VTPixelTransferSession?
    @ObservationIgnored private var thumbnail: UIImage?
    @ObservationIgnored private var lastWrittenTime = -1.0

    init(engine: NightVisionEngine?) {
        self.engine = engine
    }

    func setEnabled(_ enabled: Bool) {
        if isEnabled != enabled { isEnabled = enabled }
        if !enabled, isRecording { stop() }
    }

    func toggle() {
        if isRecording { stop() } else { start() }
    }

    func start() {
        guard !isRecording, isEnabled, let engine else { return }
        let id = UUID()
        let directory = ScanStore.shared.folder(for: id)
        guard (try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)) != nil,
              FileManager.default.createFile(atPath: directory.appendingPathComponent("depth.bin").path, contents: nil),
              let handle = try? FileHandle(forWritingTo: directory.appendingPathComponent("depth.bin")) else {
            show("Could not start the 3D clip")
            return
        }
        writerQueue.sync {
            recordingID = id
            folder = directory
            depthHandle = handle
            offset = 0
            frames = []
            colourTimes = []
            firstTime = nil
            width = 0
            height = 0
            header = nil
            writer = nil
            writerInput = nil
            adaptor = nil
            thumbnail = nil
            lastWrittenTime = -1
        }
        stateLock.lock()
        active = true
        backlog = 0
        stateLock.unlock()
        engine.setClipSink { [weak self] frame in self?.append(frame) }
        startDate = Date()
        isRecording = true
    }

    func stop() {
        guard isRecording else { return }
        isRecording = false
        startDate = nil
        engine?.setClipSink(nil)
        stateLock.lock()
        active = false
        stateLock.unlock()
        let id = recordingID
        writerQueue.async { [weak self] in self?.finish(id: id) }
    }

    private func show(_ text: String) {
        DispatchQueue.main.async {
            self.message = text
            DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
                if self?.message == text { self?.message = nil }
            }
        }
    }

    private func append(_ frame: DepthFrame) {
        stateLock.lock()
        let accept = active && backlog < Self.maximumBacklog
        if accept { backlog += 1 }
        stateLock.unlock()
        guard accept else { return }

        let buffer = frame.buffer
        let type = CVPixelBufferGetPixelFormatType(buffer)
        let isHalf = type == kCVPixelFormatType_DepthFloat16
        guard isHalf || type == kCVPixelFormatType_DepthFloat32 else {
            releaseBacklog()
            return
        }
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        let count = width * height
        nonisolated(unsafe) let values = UnsafeMutablePointer<UInt16>.allocate(capacity: count)
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        if let base = CVPixelBufferGetBaseAddress(buffer) {
            ClipCodec.quantise(base: base, rowBytes: CVPixelBufferGetBytesPerRow(buffer), width: width, height: height,
                               isHalf: isHalf, minRange: frame.sensor.minRangeMetres, maxRange: frame.sensor.maxRangeMetres,
                               into: values)
        }
        CVPixelBufferUnlockBaseAddress(buffer, .readOnly)

        let id = recordingID
        writerQueue.async { [weak self] in
            defer {
                values.deallocate()
                self?.releaseBacklog()
            }
            self?.write(frame, values: values, width: width, height: height, id: id)
        }
    }

    private func releaseBacklog() {
        stateLock.lock()
        backlog = max(0, backlog - 1)
        stateLock.unlock()
    }

    private func write(_ frame: DepthFrame, values: UnsafeMutablePointer<UInt16>, width: Int, height: Int, id: UUID) {
        guard id == recordingID, let handle = depthHandle else { return }
        if header == nil {
            self.width = width
            self.height = height
            let geometry = DepthOrientation(quarterTurns: frame.orientation.quarterTurns, mirrored: false)
            header = ClipIndex(width: width, height: height, intrinsics: [frame.intrinsics.x, frame.intrinsics.y, frame.intrinsics.z, frame.intrinsics.w],
                               geometryBasis: [geometry.basis.x, geometry.basis.y, geometry.basis.z, geometry.basis.w],
                               imageBasis: [frame.imageOrientation.basis.x, frame.imageOrientation.basis.y,
                                            frame.imageOrientation.basis.z, frame.imageOrientation.basis.w],
                               displayMirrored: frame.orientation.mirrored, minRange: frame.sensor.minRangeMetres,
                               maxRange: frame.sensor.maxRangeMetres, sensor: frame.sensor.title, colourTimes: [], frames: [])
        }
        guard width == self.width, height == self.height, let payload = ClipCodec.compress(values, count: width * height) else { return }
        if firstTime == nil { firstTime = frame.time }
        let time = max(0, frame.time - (firstTime ?? frame.time))
        guard time > lastWrittenTime else { return }
        lastWrittenTime = time

        var colourIndex = -1
        if let colour = frame.colour, appendColour(colour, time: time) {
            colourIndex = colourTimes.count
            colourTimes.append(time)
        }
        var length = UInt32(payload.count)
        let prefix = Data(bytes: &length, count: 4)
        do {
            try handle.write(contentsOf: prefix)
            try handle.write(contentsOf: payload)
        } catch {
            return
        }
        frames.append(ClipFrameInfo(time: time, offset: offset + 4, length: payload.count, colourIndex: colourIndex))
        offset += UInt64(4 + payload.count)
    }

    private func appendColour(_ buffer: CVPixelBuffer, time: Double) -> Bool {
        guard let folder else { return false }
        let sourceWidth = CVPixelBufferGetWidth(buffer)
        let sourceHeight = CVPixelBufferGetHeight(buffer)
        if writer == nil {
            let scale = min(1, Self.longestSide / CGFloat(max(sourceWidth, sourceHeight)))
            let outputWidth = max(16, Int(CGFloat(sourceWidth) * scale) / 2 * 2)
            let outputHeight = max(16, Int(CGFloat(sourceHeight) * scale) / 2 * 2)
            let url = folder.appendingPathComponent("colour.mov")
            try? FileManager.default.removeItem(at: url)
            guard let newWriter = try? AVAssetWriter(url: url, fileType: .mov) else { return false }
            let settings: [String: Any] = [
                AVVideoCodecKey: AVVideoCodecType.hevc,
                AVVideoWidthKey: outputWidth,
                AVVideoHeightKey: outputHeight,
                AVVideoCompressionPropertiesKey: [
                    AVVideoAverageBitRateKey: 4_000_000,
                    AVVideoMaxKeyFrameIntervalKey: 1,
                    AVVideoExpectedSourceFrameRateKey: 30
                ]
            ]
            let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
            input.expectsMediaDataInRealTime = true
            let attributes: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: outputWidth,
                kCVPixelBufferHeightKey as String: outputHeight
            ]
            let newAdaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: attributes)
            guard newWriter.canAdd(input) else { return false }
            newWriter.add(input)
            guard newWriter.startWriting() else { return false }
            newWriter.startSession(atSourceTime: .zero)
            var session: VTPixelTransferSession?
            VTPixelTransferSessionCreate(allocator: nil, pixelTransferSessionOut: &session)
            writer = newWriter
            writerInput = input
            adaptor = newAdaptor
            transfer = session
        }
        guard let input = writerInput, let adaptor, let pool = adaptor.pixelBufferPool, let transfer,
              input.isReadyForMoreMediaData else { return false }
        var output: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &output) == kCVReturnSuccess, let small = output,
              VTPixelTransferSessionTransferImage(transfer, from: buffer, to: small) == noErr else { return false }
        guard adaptor.append(small, withPresentationTime: CMTime(seconds: time, preferredTimescale: 1000)) else { return false }
        if thumbnail == nil {
            let image = CIImage(cvPixelBuffer: small)
            if let cg = Imaging.context.createCGImage(image, from: image.extent) {
                thumbnail = UIImage(cgImage: cg)
            }
        }
        return true
    }

    private func finish(id: UUID) {
        guard id == recordingID, let folder, var index = header, !frames.isEmpty else {
            cleanup(removing: folder)
            show("The 3D clip was too short")
            return
        }
        try? depthHandle?.close()
        depthHandle = nil
        let finalFrames = frames
        let finalTimes = colourTimes
        let image = thumbnail
        let sensorTitle = index.sensor
        let finishGroup = DispatchGroup()
        if let writerInput, let writer {
            finishGroup.enter()
            writerInput.markAsFinished()
            writer.finishWriting { finishGroup.leave() }
        }
        finishGroup.wait()
        self.writer = nil
        self.writerInput = nil
        self.adaptor = nil
        if let transfer { VTPixelTransferSessionInvalidate(transfer) }
        transfer = nil

        index.frames = finalFrames
        index.colourTimes = finalTimes
        guard let data = try? JSONEncoder().encode(index),
              (try? data.write(to: folder.appendingPathComponent("index.json"))) != nil else {
            cleanup(removing: folder)
            show("The 3D clip could not be saved")
            return
        }
        if let image { ScanStore.shared.saveThumbnail(image, for: id) }
        let bytes = Self.size(of: folder)
        let date = Date()
        let record = ScanRecord(id: id, name: ScanStore.shared.defaultName(kind: .clip, date: date), date: date, kind: .clip,
                                sensor: sensorTitle, bytes: bytes, vertexCount: 0, triangleCount: 0, dimensions: [],
                                duration: index.duration, frameCount: finalFrames.count)
        ScanStore.shared.addClip(record)
        show("3D clip saved")
    }

    private func cleanup(removing folder: URL?) {
        try? depthHandle?.close()
        depthHandle = nil
        writer?.cancelWriting()
        writer = nil
        writerInput = nil
        adaptor = nil
        if let folder { try? FileManager.default.removeItem(at: folder) }
    }

    private static func size(of folder: URL) -> Int {
        let files = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey])) ?? []
        return files.reduce(0) { $0 + ((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
    }
}
