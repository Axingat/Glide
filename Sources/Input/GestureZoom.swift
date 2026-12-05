import Foundation
import CoreGraphics

/// 私有 NSEventTypeGesture(29) 捏合事件合成器。
enum GestureZoom {
    static let eventType = CGEventType(rawValue: 29)!
    static let gestureSubtype = CGEventField(rawValue: 0x6E)! // Magnify = 0x08
    static let magnificationField = CGEventField(rawValue: 113)!
    static let phaseField = CGEventField(rawValue: 132)!

    static func post(magnification: Double, phase: ZoomPhase) -> CGEvent? {
        guard let source = CGEventSource(stateID: .combinedSessionState),
              let event = CGEvent(source: source) else { return nil }
        event.type = eventType
        event.setIntegerValueField(gestureSubtype, value: 0x08)
        event.setDoubleValueField(magnificationField, value: magnification)
        event.setIntegerValueField(phaseField, value: phase.fieldValue)
        SyntheticScroll.markForSynthetic(event)
        return event
    }
}
