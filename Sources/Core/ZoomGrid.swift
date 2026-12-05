import Foundation

/// 滚轮事件 → 缩放格数。非连续鼠标每个事件固定 ±1 格；连续事件按 60pt/格折算。
enum ZoomGrid {
    static let pointsPerGrid = 60.0

    static func grids(continuous: Bool,
                      lineDelta: Double,
                      pointDelta: Double) -> Double {
        let sign: Double = lineDelta != 0 ? (lineDelta > 0 ? 1 : -1)
            : (pointDelta >= 0 ? 1 : -1)
        if !continuous {
            return sign
        }
        return pointDelta / pointsPerGrid
    }

    static func wheelPoints(continuous: Bool,
                            lineDelta: Double,
                            pointDelta: Double) -> Double {
        grids(continuous: continuous,
              lineDelta: lineDelta,
              pointDelta: pointDelta) * pointsPerGrid
    }
}
