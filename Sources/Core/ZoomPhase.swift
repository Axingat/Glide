import Foundation

/// 捏合手势相位；数值映射到私有 CGEvent phase 字段。
enum ZoomPhase: Equatable {
    case began
    case changed
    case ended

    var fieldValue: Int64 {
        switch self {
        case .began: return 1
        case .changed: return 2
        case .ended: return 4
        }
    }
}
