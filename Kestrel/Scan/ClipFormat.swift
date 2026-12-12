import Compression
import Foundation

struct ClipFrameInfo: Codable {
    var time: Double
    var offset: UInt64
    var length: Int
    var colourIndex: Int
}

struct ClipIndex: Codable {
    var width: Int
    var height: Int
    var intrinsics: [Float]
    var geometryBasis: [Float]
    var imageBasis: [Float]
    var displayMirrored: Bool
    var minRange: Float
    var maxRange: Float
    var sensor: String
    var colourTimes: [Double]
    var frames: [ClipFrameInfo]

    var duration: Double { frames.last?.time ?? 0 }
}

enum ClipCodec {
    static let unitMetres: Float = 0.001

    static func quantise(base: UnsafeRawPointer, rowBytes: Int, width: Int, height: Int, isHalf: Bool,
                         minRange: Float, maxRange: Float, into output: UnsafeMutablePointer<UInt16>) {
        for y in 0..<height {
            let row = base.advanced(by: y * rowBytes)
            for x in 0..<width {
                let value: Float = isHalf
                    ? Float(row.load(fromByteOffset: x * 2, as: Float16.self))
                    : row.load(fromByteOffset: x * 4, as: Float.self)
                if value.isFinite, value > minRange, value < maxRange {
                    output[y * width + x] = UInt16(min(65535, (value / unitMetres).rounded()))
                } else {
                    output[y * width + x] = 0
                }
            }
        }
    }

    static func compress(_ values: UnsafePointer<UInt16>, count: Int) -> Data? {
        var planes = [UInt8](repeating: 0, count: count * 2)
        var previous: UInt16 = 0
        for i in 0..<count {
            let residual = values[i] &- previous
            previous = values[i]
            planes[i] = UInt8(truncatingIfNeeded: residual)
            planes[count + i] = UInt8(truncatingIfNeeded: residual >> 8)
        }
        var output = [UInt8](repeating: 0, count: count * 2 + 1024)
        let written = output.withUnsafeMutableBufferPointer { destination in
            planes.withUnsafeBufferPointer { source in
                compression_encode_buffer(destination.baseAddress!, destination.count, source.baseAddress!, source.count,
                                          nil, COMPRESSION_LZFSE)
            }
        }
        guard written > 0 else { return nil }
        return Data(output[0..<written])
    }

    static func decompress(_ data: Data, count: Int, into values: UnsafeMutablePointer<UInt16>) -> Bool {
        var planes = [UInt8](repeating: 0, count: count * 2)
        let produced = planes.withUnsafeMutableBufferPointer { destination in
            data.withUnsafeBytes { source -> Int in
                guard let base = source.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return compression_decode_buffer(destination.baseAddress!, destination.count, base, source.count,
                                                 nil, COMPRESSION_LZFSE)
            }
        }
        guard produced == count * 2 else { return false }
        var previous: UInt16 = 0
        for i in 0..<count {
            let residual = UInt16(planes[i]) | (UInt16(planes[count + i]) << 8)
            previous = previous &+ residual
            values[i] = previous
        }
        return true
    }
}
