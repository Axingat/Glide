import Foundation

struct ZoomFrame: Equatable {
    let magnification: Double
    let phase: ZoomPhase
}

/// 滚轮位移 → 捏合 magnification；8ms 帧节奏，100ms 空闲 ended。
struct ZoomEngine {
    static let pointsPerGrid = ZoomGrid.pointsPerGrid
    static let defaultStep = 0.05
    static let maxFrameFactor = 3.0
    static let frameInterval: TimeInterval = 0.008
    static let idleTimeout: TimeInterval = 0.100

    var stepPerGrid: Double
    private var pending = 0.0
    private var lastInput: TimeInterval = 0
    private var lastEmit: TimeInterval?
    private(set) var isActive = false

    init(stepPerGrid: Double = ZoomStepConfig.defaultValue) {
        self.stepPerGrid = ZoomStepConfig.snapped(stepPerGrid)
    }

    mutating func consume(wheelPoints: Double, at now: TimeInterval) -> [ZoomFrame] {
        lastInput = now
        let grids = wheelPoints / Self.pointsPerGrid
        pending += grids * stepPerGrid
        return emitDue(now)
    }

    mutating func tick(at now: TimeInterval) -> [ZoomFrame] {
        emitDue(now)
    }

    /// 帧驱动入口：先排空到点位移，再在空闲 100ms 后发 ended。
    mutating func flush(at now: TimeInterval) -> [ZoomFrame] {
        var frames = emitDue(now)
        if isActive, now - lastInput >= Self.idleTimeout {
            frames.append(ZoomFrame(magnification: 0, phase: .ended))
            isActive = false
            pending = 0
            lastEmit = nil
        }
        return frames
    }

    mutating func cancel() {
        pending = 0
        isActive = false
        lastEmit = nil
    }

    private mutating func emitDue(_ now: TimeInterval) -> [ZoomFrame] {
        guard abs(pending) > 1e-12 else { return [] }
        if isActive, let lastEmit, now - lastEmit < Self.frameInterval {
            return []
        }
        let cap = Self.maxFrameFactor * stepPerGrid
        let magnitude = max(-cap, min(cap, pending))
        pending -= magnitude
        let phase: ZoomPhase = isActive ? .changed : .began
        isActive = true
        lastEmit = now
        return [ZoomFrame(magnification: magnitude, phase: phase)]
    }
}
