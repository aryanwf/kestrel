import Foundation
import simd

struct ScanPose {
    var rotation: simd_double3x3
    var translation: SIMD3<Double>

    static let identity = ScanPose(rotation: matrix_identity_double3x3, translation: .zero)

    init(rotation: simd_double3x3, translation: SIMD3<Double>) {
        self.rotation = rotation
        self.translation = translation
    }

    init(_ matrix: simd_float4x4) {
        let c0 = SIMD3<Double>(Double(matrix.columns.0.x), Double(matrix.columns.0.y), Double(matrix.columns.0.z))
        let c1 = SIMD3<Double>(Double(matrix.columns.1.x), Double(matrix.columns.1.y), Double(matrix.columns.1.z))
        let c2 = SIMD3<Double>(Double(matrix.columns.2.x), Double(matrix.columns.2.y), Double(matrix.columns.2.z))
        rotation = simd_double3x3(columns: (c0, c1, c2))
        translation = SIMD3(Double(matrix.columns.3.x), Double(matrix.columns.3.y), Double(matrix.columns.3.z))
    }

    var matrix: simd_float4x4 {
        let r = rotation
        return simd_float4x4(columns: (
            SIMD4(Float(r.columns.0.x), Float(r.columns.0.y), Float(r.columns.0.z), 0),
            SIMD4(Float(r.columns.1.x), Float(r.columns.1.y), Float(r.columns.1.z), 0),
            SIMD4(Float(r.columns.2.x), Float(r.columns.2.y), Float(r.columns.2.z), 0),
            SIMD4(Float(translation.x), Float(translation.y), Float(translation.z), 1)))
    }

    var inverse: ScanPose {
        let transposed = rotation.transpose
        return ScanPose(rotation: transposed, translation: -(transposed * translation))
    }

    static func * (lhs: ScanPose, rhs: ScanPose) -> ScanPose {
        ScanPose(rotation: lhs.rotation * rhs.rotation, translation: lhs.rotation * rhs.translation + lhs.translation)
    }

    func applied(_ delta: [Double]) -> ScanPose {
        let step = ScanPose(rotation: ScanRotation.exp(SIMD3(delta[0], delta[1], delta[2])), translation: SIMD3(delta[3], delta[4], delta[5]))
        return self * step
    }
}

enum ScanRotation {
    static func skew(_ a: SIMD3<Double>) -> simd_double3x3 {
        simd_double3x3(columns: (SIMD3(0, a.z, -a.y), SIMD3(-a.z, 0, a.x), SIMD3(a.y, -a.x, 0)))
    }

    static func exp(_ w: SIMD3<Double>) -> simd_double3x3 {
        let angle = simd_length(w)
        guard angle > 1e-12 else { return matrix_identity_double3x3 }
        let k = skew(w / angle)
        return matrix_identity_double3x3 + k * sin(angle) + (k * k) * (1 - cos(angle))
    }

    static func log(_ r: simd_double3x3) -> SIMD3<Double> {
        let trace = r.columns.0.x + r.columns.1.y + r.columns.2.z
        let angle = acos(min(1, max(-1, (trace - 1) / 2)))
        guard angle > 1e-9 else { return .zero }
        let axis = SIMD3(r.columns.1.z - r.columns.2.y, r.columns.2.x - r.columns.0.z, r.columns.0.y - r.columns.1.x)
        let scale = angle / (2 * sin(angle))
        return axis * scale
    }
}

struct ScanICPResult {
    var transform: ScanPose
    var inlierFraction: Float
    var rms: Float
}

enum ScanICP {
    private static let iterations = 14
    private static let normalAgreement: Float = 0.85

    static func align(source: ScanDepthCloud, target: ScanDepthCloud, initial: ScanPose) -> ScanICPResult? {
        var pose = initial
        var valid = 0
        for i in 0..<source.vertices.count where source.normals[i] != .zero { valid += 1 }
        guard valid > 200 else { return nil }
        var inlierFraction: Float = 0
        var rms: Float = 1
        for iteration in 0..<iterations {
            let threshold: Float = iteration < 4 ? 0.04 : (iteration < 8 ? 0.02 : 0.012)
            let rotation = simd_float3x3(columns: (SIMD3(Float(pose.rotation.columns.0.x), Float(pose.rotation.columns.0.y), Float(pose.rotation.columns.0.z)),
                                                   SIMD3(Float(pose.rotation.columns.1.x), Float(pose.rotation.columns.1.y), Float(pose.rotation.columns.1.z)),
                                                   SIMD3(Float(pose.rotation.columns.2.x), Float(pose.rotation.columns.2.y), Float(pose.rotation.columns.2.z))))
            let translation = SIMD3<Float>(Float(pose.translation.x), Float(pose.translation.y), Float(pose.translation.z))
            var normalMatrix = [Double](repeating: 0, count: 36)
            var gradient = [Double](repeating: 0, count: 6)
            var count = 0
            var squares: Double = 0
            for i in 0..<source.vertices.count {
                let normal = source.normals[i]
                guard normal != .zero else { continue }
                let point = rotation * source.vertices[i] + translation
                guard point.z > 0.05 else { continue }
                let rx = target.basis.x * point.x + target.basis.z * point.y
                let ry = target.basis.y * point.x + target.basis.w * point.y
                let u = Int((rx * target.intrinsics.x / point.z + target.intrinsics.z).rounded(.down))
                let v = Int((ry * target.intrinsics.y / point.z + target.intrinsics.w).rounded(.down))
                guard u >= 0, v >= 0, u < target.width, v < target.height else { continue }
                let targetNormal = target.normals[v * target.width + u]
                guard targetNormal != .zero else { continue }
                let offset = point - target.vertices[v * target.width + u]
                guard simd_length(offset) < threshold, simd_dot(rotation * normal, targetNormal) > normalAgreement else { continue }
                let residual = Double(simd_dot(targetNormal, offset))
                let moment = simd_cross(point, targetNormal)
                let jacobian = [Double(moment.x), Double(moment.y), Double(moment.z), Double(targetNormal.x), Double(targetNormal.y), Double(targetNormal.z)]
                for a in 0..<6 {
                    gradient[a] += jacobian[a] * residual
                    for b in a..<6 { normalMatrix[a * 6 + b] += jacobian[a] * jacobian[b] }
                }
                squares += residual * residual
                count += 1
            }
            inlierFraction = Float(count) / Float(valid)
            rms = count > 0 ? Float((squares / Double(count)).squareRoot()) : 1
            guard count >= 100 else { return nil }
            for a in 0..<6 {
                for b in 0..<a { normalMatrix[a * 6 + b] = normalMatrix[b * 6 + a] }
                normalMatrix[a * 6 + a] += 1e-9 + 1e-7 * normalMatrix[a * 6 + a]
            }
            guard let step = ScanLinearSolver.solve(normalMatrix, size: 6, rightHand: gradient.map { -$0 }) else { return nil }
            let rotationStep = ScanRotation.exp(SIMD3(step[0], step[1], step[2]))
            pose = ScanPose(rotation: rotationStep * pose.rotation,
                            translation: rotationStep * pose.translation + SIMD3(step[3], step[4], step[5]))
        }
        return ScanICPResult(transform: pose, inlierFraction: inlierFraction, rms: rms)
    }
}

enum ScanLinearSolver {
    static func solve(_ matrix: [Double], size: Int, rightHand: [Double]) -> [Double]? {
        var l = [Double](repeating: 0, count: size * size)
        var ok = true
        matrix.withUnsafeBufferPointer { a in
            l.withUnsafeMutableBufferPointer { factor in
                for i in 0..<size {
                    for j in 0...i {
                        var sum = a[i * size + j]
                        for k in 0..<j { sum -= factor[i * size + k] * factor[j * size + k] }
                        if i == j {
                            if sum <= 1e-18 {
                                ok = false
                                return
                            }
                            factor[i * size + i] = sum.squareRoot()
                        } else {
                            factor[i * size + j] = sum / factor[j * size + j]
                        }
                    }
                }
            }
        }
        guard ok else { return nil }
        var y = [Double](repeating: 0, count: size)
        for i in 0..<size {
            var sum = rightHand[i]
            for k in 0..<i { sum -= l[i * size + k] * y[k] }
            y[i] = sum / l[i * size + i]
        }
        var x = [Double](repeating: 0, count: size)
        for i in stride(from: size - 1, through: 0, by: -1) {
            var sum = y[i]
            for k in (i + 1)..<size where k < size { sum -= l[k * size + i] * x[k] }
            x[i] = sum / l[i * size + i]
        }
        return x
    }
}

struct ScanPoseGraphResult {
    var poses: [simd_float4x4]
    var odometryEdges: Int
    var loopEdges: Int
    var loopErrorBefore: Double
    var loopErrorAfter: Double
    var maxShift: Float
    var meanShift: Float
    var maxTurnDegrees: Float
    var meanTurnDegrees: Float

    var needsReintegration: Bool { maxShift > ScanPoseGraph.reintegrationShift || maxTurnDegrees > ScanPoseGraph.reintegrationTurn }
}

enum ScanPoseGraph {
    static let reintegrationShift: Float = 0.004
    static let reintegrationTurn: Float = 0.5

    private static let minimumGap = 6
    private static let candidatesPerFrame = 3
    private static let maximumPairs = 260
    private static let maximumDistance = 0.2
    private static let maximumAngle = 30.0 * Double.pi / 180
    private static let minimumInliers: Float = 0.3
    private static let maximumRms: Float = 0.004
    private static let maximumJump = 0.05
    private static let maximumJumpAngle = 10.0 * Double.pi / 180
    private static let odometryTranslationSigma = 0.002
    private static let odometryRotationSigma = 0.001
    private static let loopTranslationSigma = 0.003
    private static let loopRotationSigma = 0.004

    struct Edge {
        var first: Int
        var second: Int
        var measurement: ScanPose
        var translationWeight: Double
        var rotationWeight: Double
        var isLoop: Bool
    }

    static func measure(_ source: ScanDepthCloud, to target: ScanDepthCloud, guess: ScanPose) -> (transform: ScanPose, rms: Float)? {
        guard let result = ScanICP.align(source: source, target: target, initial: guess),
              result.inlierFraction >= minimumInliers, result.rms <= maximumRms else { return nil }
        let jump = guess.inverse * result.transform
        guard simd_length(jump.translation) < maximumJump, simd_length(ScanRotation.log(jump.rotation)) < maximumJumpAngle else { return nil }
        return (result.transform, result.rms)
    }

    static func candidatePairs(_ poses: [ScanPose]) -> [(Int, Int)] {
        var pairs: [(first: Int, second: Int, cost: Double)] = []
        for i in 0..<poses.count {
            var local: [(first: Int, second: Int, cost: Double)] = []
            for j in (i + minimumGap)..<max(poses.count, i + minimumGap) where j < poses.count {
                let relative = poses[i].inverse * poses[j]
                let distance = simd_length(relative.translation)
                let angle = simd_length(ScanRotation.log(relative.rotation))
                guard distance < maximumDistance, angle < maximumAngle else { continue }
                local.append((i, j, distance + angle * 0.2))
            }
            local.sort { $0.cost < $1.cost }
            pairs.append(contentsOf: local.prefix(candidatesPerFrame))
        }
        pairs.sort { $0.cost < $1.cost }
        return pairs.prefix(maximumPairs).map { ($0.first, $0.second) }
    }

    static func optimise(_ frames: [ScanDepthFrame]) -> ScanPoseGraphResult? {
        let count = frames.count
        guard count >= minimumGap + 2 else { return nil }
        let original = frames.map { ScanPose($0.cameraToVolume) }

        var clouds = [ScanDepthCloud?](repeating: nil, count: count)
        clouds.withUnsafeMutableBufferPointer { buffer in
            DispatchQueue.concurrentPerform(iterations: count) { buffer[$0] = ScanDepthCodec.cloud(frames[$0]) }
        }

        var edges: [Edge] = []
        for i in 0..<(count - 1) {
            edges.append(Edge(first: i, second: i + 1, measurement: original[i].inverse * original[i + 1],
                              translationWeight: 1 / odometryTranslationSigma, rotationWeight: 1 / odometryRotationSigma, isLoop: false))
        }
        let odometry = edges.count

        let pairs = candidatePairs(original)
        var measured = [Edge?](repeating: nil, count: pairs.count)
        measured.withUnsafeMutableBufferPointer { buffer in
            DispatchQueue.concurrentPerform(iterations: pairs.count) { index in
                let (i, j) = pairs[index]
                guard let source = clouds[j], let target = clouds[i],
                      let result = measure(source, to: target, guess: original[i].inverse * original[j]) else { return }
                let scale = 1 + Double(result.rms) / 0.002
                buffer[index] = Edge(first: i, second: j, measurement: result.transform,
                                     translationWeight: 1 / (loopTranslationSigma * scale), rotationWeight: 1 / (loopRotationSigma * scale), isLoop: true)
            }
        }
        edges.append(contentsOf: measured.compactMap { $0 })
        let loops = edges.count - odometry
        guard loops > 0 else { return nil }

        let before = loopError(edges, poses: original)
        var poses = optimise(original, edges: edges)
        let kept = edges.filter { edge in
            !edge.isLoop || errorNorm(edge, poses) < 4
        }
        if kept.count < edges.count { poses = optimise(original, edges: kept) }
        let finalLoops = kept.filter { $0.isLoop }
        let after = loopError(kept, poses: poses)

        var maxShift: Float = 0
        var totalShift: Float = 0
        var maxTurn: Float = 0
        var totalTurn: Float = 0
        for i in 0..<count {
            let shift = Float(simd_length(poses[i].translation - original[i].translation))
            let turn = Float(simd_length(ScanRotation.log(original[i].rotation.transpose * poses[i].rotation))) * 180 / .pi
            maxShift = max(maxShift, shift)
            maxTurn = max(maxTurn, turn)
            totalShift += shift
            totalTurn += turn
        }
        return ScanPoseGraphResult(poses: poses.map { $0.matrix }, odometryEdges: odometry, loopEdges: finalLoops.count,
                                   loopErrorBefore: before, loopErrorAfter: after, maxShift: maxShift,
                                   meanShift: totalShift / Float(count), maxTurnDegrees: maxTurn, meanTurnDegrees: totalTurn / Float(count))
    }

    private static func residual(_ edge: Edge, _ first: ScanPose, _ second: ScanPose) -> [Double] {
        let error = edge.measurement.inverse * (first.inverse * second)
        let turn = ScanRotation.log(error.rotation)
        let move = error.translation
        return [turn.x * edge.rotationWeight, turn.y * edge.rotationWeight, turn.z * edge.rotationWeight,
                move.x * edge.translationWeight, move.y * edge.translationWeight, move.z * edge.translationWeight]
    }

    private static func errorNorm(_ edge: Edge, _ poses: [ScanPose]) -> Double {
        let values = residual(edge, poses[edge.first], poses[edge.second])
        return (values.reduce(0) { $0 + $1 * $1 } / 6).squareRoot()
    }

    private static func loopError(_ edges: [Edge], poses: [ScanPose]) -> Double {
        var total = 0.0
        var count = 0
        for edge in edges where edge.isLoop {
            let error = edge.measurement.inverse * (poses[edge.first].inverse * poses[edge.second])
            total += simd_length(error.translation)
            count += 1
        }
        return count > 0 ? total / Double(count) : 0
    }

    private static func optimise(_ start: [ScanPose], edges: [Edge]) -> [ScanPose] {
        let count = start.count
        let size = (count - 1) * 6
        var poses = start
        var damping = 1e-3
        var cost = totalCost(edges, poses)
        for _ in 0..<8 {
            var normal = [Double](repeating: 0, count: size * size)
            var gradient = [Double](repeating: 0, count: size)
            for edge in edges {
                let base = residual(edge, poses[edge.first], poses[edge.second])
                var jacobian = [[Double]](repeating: [Double](repeating: 0, count: 12), count: 6)
                for parameter in 0..<12 {
                    var plus = [Double](repeating: 0, count: 6)
                    var minus = plus
                    let epsilon = 1e-6
                    plus[parameter % 6] = epsilon
                    minus[parameter % 6] = -epsilon
                    let first = parameter < 6
                    let upper = residual(edge, first ? poses[edge.first].applied(plus) : poses[edge.first],
                                         first ? poses[edge.second] : poses[edge.second].applied(plus))
                    let lower = residual(edge, first ? poses[edge.first].applied(minus) : poses[edge.first],
                                         first ? poses[edge.second] : poses[edge.second].applied(minus))
                    for row in 0..<6 { jacobian[row][parameter] = (upper[row] - lower[row]) / (2 * epsilon) }
                }
                let nodes = [edge.first, edge.second]
                for (a, nodeA) in nodes.enumerated() where nodeA > 0 {
                    for row in 0..<6 {
                        var sum = 0.0
                        for k in 0..<6 { sum += jacobian[k][a * 6 + row] * base[k] }
                        gradient[(nodeA - 1) * 6 + row] += sum
                    }
                    for (b, nodeB) in nodes.enumerated() where nodeB > 0 {
                        for row in 0..<6 {
                            for column in 0..<6 {
                                var sum = 0.0
                                for k in 0..<6 { sum += jacobian[k][a * 6 + row] * jacobian[k][b * 6 + column] }
                                normal[((nodeA - 1) * 6 + row) * size + (nodeB - 1) * 6 + column] += sum
                            }
                        }
                    }
                }
            }
            var accepted = false
            for _ in 0..<5 {
                var damped = normal
                for i in 0..<size { damped[i * size + i] += damping * (1 + normal[i * size + i]) }
                guard let step = ScanLinearSolver.solve(damped, size: size, rightHand: gradient.map { -$0 }) else {
                    damping *= 10
                    continue
                }
                var candidate = poses
                for node in 1..<count { candidate[node] = poses[node].applied(Array(step[((node - 1) * 6)..<(node * 6)])) }
                let candidateCost = totalCost(edges, candidate)
                if candidateCost < cost {
                    let improvement = cost - candidateCost
                    poses = candidate
                    cost = candidateCost
                    damping = max(damping / 3, 1e-9)
                    accepted = improvement > 1e-9 * max(cost, 1)
                    break
                }
                damping *= 10
            }
            if !accepted { break }
        }
        return poses
    }

    private static func totalCost(_ edges: [Edge], _ poses: [ScanPose]) -> Double {
        var total = 0.0
        for edge in edges {
            for value in residual(edge, poses[edge.first], poses[edge.second]) { total += value * value }
        }
        return total
    }
}
