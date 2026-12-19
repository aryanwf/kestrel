import CoreImage
import CoreVideo
import ImageIO
import QuartzCore
import simd

struct ScanKeyframe {
    var jpeg: Data
    var volumeToCamera: simd_float4x4
    var intrinsics: SIMD4<Float>
    var basis: SIMD4<Float>
    var imageBasis: SIMD4<Float>
    var depthSize: SIMD2<Float>
    var imageSize: SIMD2<Float>
    var sharpness: Float
    var serial = -1

    var cameraPosition: SIMD3<Float> {
        let inverse = volumeToCamera.inverse
        return SIMD3(inverse.columns.3.x, inverse.columns.3.y, inverse.columns.3.z)
    }
}

struct ScanKeyframeSet {
    static let storageLimit = 150 * 1024 * 1024

    var keyframes: [ScanKeyframe]
    var volumeToModel: simd_float4x4

    var byteCount: Int { keyframes.reduce(0) { $0 + $1.jpeg.count } }
}

extension ScanKeyframeSet {
    private static let magic: UInt32 = 0x4D52_464B
    private static let floatsPerKeyframe = 33

    func encoded() -> Data {
        var data = Data()
        var header: [UInt32] = [Self.magic, 1, UInt32(keyframes.count), 0]
        header.withUnsafeBytes { data.append(contentsOf: $0) }
        Self.matrixFloats(volumeToModel).withUnsafeBytes { data.append(contentsOf: $0) }
        for keyframe in keyframes {
            var floats = Self.matrixFloats(keyframe.volumeToCamera)
            floats.append(contentsOf: [keyframe.intrinsics.x, keyframe.intrinsics.y, keyframe.intrinsics.z, keyframe.intrinsics.w])
            floats.append(contentsOf: [keyframe.basis.x, keyframe.basis.y, keyframe.basis.z, keyframe.basis.w])
            floats.append(contentsOf: [keyframe.imageBasis.x, keyframe.imageBasis.y, keyframe.imageBasis.z, keyframe.imageBasis.w])
            floats.append(contentsOf: [keyframe.depthSize.x, keyframe.depthSize.y, keyframe.imageSize.x, keyframe.imageSize.y])
            floats.append(keyframe.sharpness)
            floats.withUnsafeBytes { data.append(contentsOf: $0) }
            var length = UInt32(keyframe.jpeg.count)
            withUnsafeBytes(of: &length) { data.append(contentsOf: $0) }
            data.append(keyframe.jpeg)
        }
        return data
    }

    init?(data: Data) {
        let headerBytes = 16
        let matrixBytes = 64
        guard data.count >= headerBytes + matrixBytes else { return nil }
        let magic = data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 0, as: UInt32.self) }
        let count = Int(data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 8, as: UInt32.self) })
        guard magic == Self.magic else { return nil }
        func floats(at offset: Int, count: Int) -> [Float] {
            data.withUnsafeBytes { raw in (0..<count).map { raw.loadUnaligned(fromByteOffset: offset + $0 * 4, as: Float.self) } }
        }
        volumeToModel = Self.matrix(floats(at: headerBytes, count: 16))
        var offset = headerBytes + matrixBytes
        var keyframes: [ScanKeyframe] = []
        let recordBytes = Self.floatsPerKeyframe * 4
        for _ in 0..<count {
            guard data.count >= offset + recordBytes + 4 else { return nil }
            let values = floats(at: offset, count: Self.floatsPerKeyframe)
            offset += recordBytes
            let length = Int(data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: offset, as: UInt32.self) })
            offset += 4
            guard data.count >= offset + length else { return nil }
            let jpeg = data.subdata(in: offset..<(offset + length))
            offset += length
            keyframes.append(ScanKeyframe(
                jpeg: jpeg, volumeToCamera: Self.matrix(Array(values[0..<16])),
                intrinsics: SIMD4(values[16], values[17], values[18], values[19]),
                basis: SIMD4(values[20], values[21], values[22], values[23]),
                imageBasis: SIMD4(values[24], values[25], values[26], values[27]),
                depthSize: SIMD2(values[28], values[29]), imageSize: SIMD2(values[30], values[31]),
                sharpness: values[32]))
        }
        self.keyframes = keyframes
    }

    private static func matrixFloats(_ matrix: simd_float4x4) -> [Float] {
        [matrix.columns.0, matrix.columns.1, matrix.columns.2, matrix.columns.3].flatMap { [$0.x, $0.y, $0.z, $0.w] }
    }

    private static func matrix(_ values: [Float]) -> simd_float4x4 {
        simd_float4x4(columns: (SIMD4(values[0], values[1], values[2], values[3]), SIMD4(values[4], values[5], values[6], values[7]),
                                SIMD4(values[8], values[9], values[10], values[11]), SIMD4(values[12], values[13], values[14], values[15])))
    }
}

final class ScanKeyframeRecorder: @unchecked Sendable {
    static let normalCapacity = 40
    static let reducedCapacity = 24

    private static let evaluationInterval = 0.16
    private static let spacingDegrees: Float = 10
    private static let replaceRatio: Float = 1.25
    private static let blurRatio: Float = 0.45
    private static let referenceDecay: Float = 0.985
    private static let minimumInlierFraction: Float = 0.3
    private static let jpegQuality = 0.85
    private static let archiveInterval = 0.3
    private static let archiveCapacity = 150
    private static let reducedArchiveCapacity = 90
    private static let archiveMotionMetres: Float = 0.006
    private static let archiveMotionRadians: Float = 0.02
    private static let loopMinimumGap = 12
    private static let loopMinimumSpacing = 8
    private static let loopMaximumDistance: Float = 0.12
    private static let loopMaximumRadians: Float = 0.35
    private static let loopMinimumInliers: Float = 0.4
    private static let loopMaximumRms: Float = 0.003
    private static let loopAttemptLimit = 40

    private struct Candidate {
        let colour: CVPixelBuffer
        let depth: CVPixelBuffer
        let cameraToVolume: simd_float4x4
        let time: Double
        let volumeToCamera: simd_float4x4
        let intrinsics: SIMD4<Float>
        let basis: SIMD4<Float>
        let imageBasis: SIMD4<Float>
        let depthSize: SIMD2<Float>
        let direction: SIMD3<Float>
    }

    private let lock = NSLock()
    private let queue = DispatchQueue(label: "kestrel.scan.keyframes", qos: .utility)
    private let colourSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    private var enabled = false
    private var busy = false
    private var capacity = ScanKeyframeRecorder.normalCapacity
    private var centre = SIMD3<Float>.zero
    private var lastEvaluation = 0.0
    private var sharpnessReference: Float = 0
    private var keyframes: [ScanKeyframe] = []
    private var directions: [SIMD3<Float>] = []
    private var storedBytes = 0
    private var archive: [ScanDepthFrame] = []
    private var archiveInterval = ScanKeyframeRecorder.archiveInterval
    private var archiveLimit = ScanKeyframeRecorder.archiveCapacity
    private var lastArchiveTime = 0.0
    private var lastArchivedPose = matrix_identity_float4x4
    private var serial = 0
    private var detectsLoops = false
    private var loopAttempts = 0
    private var lastLoopArchiveIndex = -1000
    private var loopTotal = 0
    private var lastDrift: Float = 0

    var onLoopClosed: ((Float, Float) -> Void)?

    var loopSummary: (count: Int, driftMetres: Float) {
        lock.lock()
        defer { lock.unlock() }
        return (loopTotal, lastDrift)
    }

    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return keyframes.count
    }

    func begin(centre: SIMD3<Float>, capacity: Int, detectsLoops: Bool) {
        queue.sync {}
        lock.lock()
        self.centre = centre
        self.capacity = capacity
        enabled = true
        busy = false
        lastEvaluation = 0
        sharpnessReference = 0
        keyframes = []
        directions = []
        storedBytes = 0
        archive = []
        archiveInterval = Self.archiveInterval
        archiveLimit = capacity < Self.normalCapacity ? Self.reducedArchiveCapacity : Self.archiveCapacity
        lastArchiveTime = 0
        lastArchivedPose = matrix_identity_float4x4
        serial = 0
        self.detectsLoops = detectsLoops
        loopAttempts = 0
        lastLoopArchiveIndex = -1000
        loopTotal = 0
        lastDrift = 0
        lock.unlock()
    }

    func limit(to newCapacity: Int) {
        queue.async { [self] in
            lock.lock()
            capacity = min(capacity, newCapacity)
            while keyframes.count > capacity, let weakest = keyframes.indices.min(by: { keyframes[$0].sharpness < keyframes[$1].sharpness }) {
                storedBytes -= keyframes[weakest].jpeg.count
                keyframes.remove(at: weakest)
                directions.remove(at: weakest)
            }
            archiveLimit = min(archiveLimit, Self.reducedArchiveCapacity)
            while archive.count > archiveLimit { thinArchive() }
            lock.unlock()
        }
    }

    func finish() -> [ScanKeyframe] {
        lock.lock()
        enabled = false
        lock.unlock()
        queue.sync {}
        lock.lock()
        defer { lock.unlock() }
        return keyframes
    }

    func archivedFrames() -> [ScanDepthFrame] {
        queue.sync {}
        lock.lock()
        defer { lock.unlock() }
        return archive
    }

    func discard() {
        lock.lock()
        enabled = false
        lock.unlock()
        queue.sync {}
        lock.lock()
        keyframes = []
        directions = []
        archive = []
        storedBytes = 0
        lock.unlock()
    }

    func consider(_ state: ScanPoseState, _ input: ScanInput, integrated: Bool) {
        guard integrated, state.isTracking, state.lostFrames == 0, state.last.w >= Self.minimumInlierFraction,
              let colour = input.colour, input.head?.tracked ?? true else { return }
        let now = CACurrentMediaTime()
        lock.lock()
        guard enabled, !busy, now - lastEvaluation >= Self.evaluationInterval else {
            lock.unlock()
            return
        }
        busy = true
        lastEvaluation = now
        let offset = state.position - centre
        lock.unlock()
        let length = simd_length(offset)
        guard length > 0.02 else {
            release()
            return
        }
        let candidate = Candidate(colour: colour, depth: input.depth, cameraToVolume: state.camToWorld, time: now,
                                  volumeToCamera: state.worldToCam, intrinsics: input.intrinsics,
                                  basis: input.geometryBasis, imageBasis: input.imageBasis,
                                  depthSize: SIMD2(Float(CVPixelBufferGetWidth(input.depth)), Float(CVPixelBufferGetHeight(input.depth))),
                                  direction: offset / length)
        queue.async { [self] in
            evaluate(candidate)
            release()
        }
    }

    private func release() {
        lock.lock()
        busy = false
        lock.unlock()
    }

    private func evaluate(_ candidate: Candidate) {
        lock.lock()
        let frameSerial = serial
        serial += 1
        lock.unlock()
        let storedKeyframe = storeKeyframe(candidate, serial: frameSerial)
        archiveFrame(candidate, serial: frameSerial, forced: storedKeyframe)
    }

    private func storeKeyframe(_ candidate: Candidate, serial frameSerial: Int) -> Bool {
        let sharpness = Self.sharpness(of: candidate.colour)
        lock.lock()
        sharpnessReference = max(sharpnessReference * Self.referenceDecay, sharpness)
        let reference = sharpnessReference
        let threshold = cos(Self.spacingDegrees * .pi / 180)
        var nearest: Int?
        var nearestCosine: Float = -2
        for (index, direction) in directions.enumerated() {
            let cosine = simd_dot(direction, candidate.direction)
            if cosine > nearestCosine {
                nearestCosine = cosine
                nearest = index
            }
        }
        let isNewView = nearest == nil || nearestCosine < threshold
        let replaces = !isNewView && nearest.map { sharpness > keyframes[$0].sharpness * Self.replaceRatio } == true
        let hasRoom = keyframes.count < capacity
        lock.unlock()
        guard sharpness >= reference * Self.blurRatio, (isNewView && hasRoom) || replaces else { return false }
        guard let jpeg = jpeg(of: candidate.colour) else { return false }

        lock.lock()
        defer { lock.unlock() }
        let freed = replaces ? (nearest.map { keyframes[$0].jpeg.count } ?? 0) : 0
        guard storedBytes - freed + jpeg.count <= ScanKeyframeSet.storageLimit else { return false }
        var frame = ScanKeyframe(
            jpeg: jpeg, volumeToCamera: candidate.volumeToCamera, intrinsics: candidate.intrinsics, basis: candidate.basis,
            imageBasis: candidate.imageBasis, depthSize: candidate.depthSize,
            imageSize: SIMD2(Float(CVPixelBufferGetWidth(candidate.colour)), Float(CVPixelBufferGetHeight(candidate.colour))),
            sharpness: sharpness)
        frame.serial = frameSerial
        if replaces, let nearest {
            storedBytes -= keyframes[nearest].jpeg.count
            keyframes[nearest] = frame
            directions[nearest] = candidate.direction
        } else {
            keyframes.append(frame)
            directions.append(candidate.direction)
        }
        storedBytes += jpeg.count
        return true
    }

    private func archiveFrame(_ candidate: Candidate, serial frameSerial: Int, forced: Bool) {
        lock.lock()
        let waited = candidate.time - lastArchiveTime >= archiveInterval
        let reference = lastArchivedPose
        lock.unlock()
        let relative = reference.inverse * candidate.cameraToVolume
        let moved = simd_length(SIMD3(relative.columns.3.x, relative.columns.3.y, relative.columns.3.z)) > Self.archiveMotionMetres
            || acos(min(1, max(-1, (relative.columns.0.x + relative.columns.1.y + relative.columns.2.z - 1) / 2))) > Self.archiveMotionRadians
        guard forced || (waited && moved), let packed = ScanDepthCodec.compress(candidate.depth) else { return }
        let frame = ScanDepthFrame(serial: frameSerial, cameraToVolume: candidate.cameraToVolume, intrinsics: candidate.intrinsics,
                                   basis: candidate.basis, imageBasis: candidate.imageBasis, width: packed.width,
                                   height: packed.height, depth: packed.data)
        lock.lock()
        archive.append(frame)
        lastArchiveTime = candidate.time
        lastArchivedPose = candidate.cameraToVolume
        if archive.count > archiveLimit { thinArchive() }
        let index = archive.count - 1
        let search = detectsLoops
        lock.unlock()
        if search { detectLoop(at: index) }
    }

    private func thinArchive() {
        let protected = Set(keyframes.map(\.serial))
        var kept: [ScanDepthFrame] = []
        for (index, frame) in archive.enumerated() where index % 2 == 0 || protected.contains(frame.serial) {
            kept.append(frame)
        }
        archive = kept
        archiveInterval *= 1.6
        lastLoopArchiveIndex = -1000
    }

    private func detectLoop(at index: Int) {
        lock.lock()
        let frames = archive
        let attempts = loopAttempts
        lock.unlock()
        guard index < frames.count, index >= Self.loopMinimumGap, index - lastLoopArchiveIndex >= Self.loopMinimumSpacing,
              attempts < Self.loopAttemptLimit else { return }
        let current = ScanPose(frames[index].cameraToVolume)
        var best: Int?
        var bestCost = Double.greatestFiniteMagnitude
        for j in 0...(index - Self.loopMinimumGap) {
            let relative = ScanPose(frames[j].cameraToVolume).inverse * current
            let distance = simd_length(relative.translation)
            let angle = simd_length(ScanRotation.log(relative.rotation))
            guard distance < Double(Self.loopMaximumDistance), angle < Double(Self.loopMaximumRadians) else { continue }
            let cost = distance + angle * 0.2
            if cost < bestCost {
                bestCost = cost
                best = j
            }
        }
        guard let partner = best else { return }
        lock.lock()
        loopAttempts += 1
        lock.unlock()
        let predicted = ScanPose(frames[partner].cameraToVolume).inverse * current
        guard let source = ScanDepthCodec.cloud(frames[index]), let target = ScanDepthCodec.cloud(frames[partner]),
              let result = ScanICP.align(source: source, target: target, initial: predicted),
              result.inlierFraction >= Self.loopMinimumInliers, result.rms <= Self.loopMaximumRms else { return }
        let jump = predicted.inverse * result.transform
        let drift = Float(simd_length(jump.translation))
        let turn = Float(simd_length(ScanRotation.log(jump.rotation))) * 180 / .pi
        guard drift < 0.08 else { return }
        lastLoopArchiveIndex = index
        lock.lock()
        loopTotal += 1
        lastDrift = drift
        lock.unlock()
        ScanLog.shared.add(String(format: "loop closed frame %d to %d drift %.1fcm %.1fdeg inl %.0f%% rms %.1fmm", index, partner,
                                  drift * 100, turn, result.inlierFraction * 100, result.rms * 1000))
        DispatchQueue.main.async { [weak self] in self?.onLoopClosed?(drift, turn) }
    }
    private func jpeg(of buffer: CVPixelBuffer) -> Data? {
        let options = [CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String): Self.jpegQuality]
        return Imaging.context.jpegRepresentation(of: CIImage(cvPixelBuffer: buffer), colorSpace: colourSpace, options: options)
    }

    private static func sharpness(of buffer: CVPixelBuffer) -> Float {
        guard CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA else { return 0 }
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return 0 }
        let step = 4
        let columns = CVPixelBufferGetWidth(buffer) / step
        let rows = CVPixelBufferGetHeight(buffer) / step
        let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
        guard columns > 20, rows > 20 else { return 0 }
        let pixels = base.assumingMemoryBound(to: UInt8.self)
        func luma(_ column: Int, _ row: Int) -> Float {
            let pixel = pixels + row * step * rowBytes + column * step * 4
            return Float(Int(pixel[0]) * 29 + Int(pixel[1]) * 150 + Int(pixel[2]) * 77) / 256
        }
        var sum: Float = 0
        var sumOfSquares: Float = 0
        var count: Float = 0
        for row in (rows / 5)..<(rows * 4 / 5) {
            for column in (columns / 5)..<(columns * 4 / 5) {
                let response = 4 * luma(column, row) - luma(column - 1, row) - luma(column + 1, row)
                    - luma(column, row - 1) - luma(column, row + 1)
                sum += response
                sumOfSquares += response * response
                count += 1
            }
        }
        guard count > 0 else { return 0 }
        let mean = sum / count
        return sumOfSquares / count - mean * mean
    }
}
