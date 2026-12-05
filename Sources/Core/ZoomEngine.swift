import Foundation

struct ZoomFrame: Equatable {
    let magnification: Double
    let phase: ZoomPhase
}

/// 滚轮格数 → 平滑 magnification 流；目标按 0.35 指数逼近，8ms 帧。
struct ZoomEngine {
    static let pointsPerGrid = ZoomGrid.pointsPerGrid
    static let defaultStep = 0.05
    static let maxFrameFactor = 3.0
    static let approach = 0.35
    static let tailThreshold = 0.002
    static let frameInterval: TimeInterval = 0.008
    static let idleTimeout: TimeInterval = 0.100

    var stepPerGrid: Double
    private var target = 0.0
    private(set) var emitted = 0.0
    private var lastInput: TimeInterval = 0
    private var lastEmit: TimeInterval?
    private(set) var isActive = false

    init(stepPerGrid: Double = ZoomStepConfig.defaultValue) {
        self.stepPerGrid = ZoomStepConfig.snapped(stepPerGrid)
    }

    mutating func consume(wheelPoints: Double, at now: TimeInterval) -> [ZoomFrame] {
        lastInput = now
        target += wheelPoints / Self.pointsPerGrid * stepPerGrid
        return emitDue(now)
    }

    mutating func tick(at now: TimeInterval) -> [ZoomFrame] {
        emitDue(now)
    }

    /// 帧驱动入口：先推进一步指数逼近，再在 target 归零且空闲 100ms 后发 ended。
    mutating func flush(at now: TimeInterval) -> [ZoomFrame] {
        var frames = emitDue(now)
        if isActive, abs(target) < 1e-12, now - lastInput >= Self.idleTimeout {
            frames.append(ZoomFrame(magnification: 0, phase: .ended))
            isActive = false
            lastEmit = nil
        }
        return frames
    }

    mutating func cancel() {
        target = 0
        isActive = false
        lastEmit = nil
    }

    private mutating func emitDue(_ now: TimeInterval) -> [ZoomFrame] {
        guard abs(target) > 1e-12 else { return [] }
        if isActive, let lastEmit, now - lastEmit < Self.frameInterval {
            return []
        }
        lastEmit = now
        let cap = Self.maxFrameFactor * stepPerGrid
        let proposed = target * Self.approach
        let tail = abs(target) < Self.tailThreshold ||
            abs(proposed) < abs(target) * 0.02
        var chunks: [Double] = []
        if tail {
            // 尾部再拆两帧，保持单调递减并精确收尾。
            let first = target * 0.52
            chunks = [first, target - first]
        } else {
            var chunk = target * Self.approach
            if abs(chunk) > cap {
                chunk = target < 0 ? -cap : cap
            }
            chunks = [chunk]
        }
        var frames: [ZoomFrame] = []
        for chunk in chunks where abs(chunk) > 1e-12 {
            let phase: ZoomPhase = isActive ? .changed : .began
            isActive = true
            emitted += chunk
            frames.append(ZoomFrame(magnification: chunk, phase: phase))
        }
        target = tail ? 0 : target - chunks.reduce(0, +)
        if abs(target) < 1e-15 { target = 0 }
        return frames
    }
}
