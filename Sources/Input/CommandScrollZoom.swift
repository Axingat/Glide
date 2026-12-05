import Foundation
import CoreGraphics

/// ⌘+滚轮退路：复用无相位连续滚动字段，带 Command 修饰与自识别标记。
enum CommandScrollZoom {
    static func post(points: Double) -> CGEvent? {
        guard let source = CGEventSource(stateID: .combinedSessionState),
              let event = CGEvent(scrollWheelEvent2Source: source,
                                  units: .pixel,
                                  wheelCount: 1,
                                  wheel1: 0,
                                  wheel2: 0,
                                  wheel3: 0) else { return nil }
        let point = Int64(points.rounded(.towardZero))
        let fixed = Int64(points * 65536.0 / 10.0)
        event.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        event.setIntegerValueField(.scrollWheelEventDeltaAxis1, value: point / 10)
        event.setIntegerValueField(.scrollWheelEventFixedPtDeltaAxis1, value: fixed)
        event.setIntegerValueField(.scrollWheelEventPointDeltaAxis1, value: point)
        event.flags = .maskCommand
        SyntheticScroll.markForSynthetic(event)
        return event
    }
}
