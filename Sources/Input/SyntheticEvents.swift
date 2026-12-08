import Foundation
import CoreGraphics
/// 只由本进程生成、带双标记的事件。
enum SyntheticScroll {
    static let magic: Int64 = 0x574845454C494E41          // "WHEELINA"
    static let ownerMarker: Int64 = 0x494E45525449414C    // "INERTIAL"
    static let maxPixelDelta = 2000
    private static let source = CGEventSource(stateID: .hidSystemState)

    /// 唯一发送路径：continuous=1 + 像素字段，不写 scroll/momentum phase 字段。
    /// 亚像素由 fixed 承载：point 取整，fixed = points*65536/10。
    static func wheelGridEvent(axis: ScrollAxis, deltaPoints: Double) -> CGEvent? {
        makeEvent(axis: axis, deltaPoints: deltaPoints)
    }

    static func wheelGridEvent(axis: ScrollAxis, deltaPoints: Int) -> CGEvent? {
        wheelGridEvent(axis: axis, deltaPoints: Double(deltaPoints))
    }

    private static func makeEvent(axis: ScrollAxis,
                                  deltaPoints: Double) -> CGEvent? {
        guard let source else { return nil }
        let clamped = max(min(deltaPoints, Double(maxPixelDelta)),
                          -Double(maxPixelDelta))
        // 内部水平轴「向右为正」；CG axis2 正方向是向左，所以这里取反。
        let fieldDelta = axis == .horizontal ? -clamped : clamped
        guard let event = CGEvent(scrollWheelEvent2Source: source,
                                  units: .pixel,
                                  wheelCount: 2,
                                  wheel1: 0,
                                  wheel2: 0,
                                  wheel3: 0) else { return nil }

        // point 是整数像素，fixed 保留亚像素；line 沿用 point/10。
        let pointValue = Int64(fieldDelta.rounded(.towardZero))
        let fixedValue = Int64(fieldDelta * 65536.0 / 10.0)
        let axis1Point: Int64 = axis == .vertical ? pointValue : 0
        let axis2Point: Int64 = axis == .horizontal ? pointValue : 0
        let axis1Fixed: Int64 = axis == .vertical ? fixedValue : 0
        let axis2Fixed: Int64 = axis == .horizontal ? fixedValue : 0
        event.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        // OpenLogi 实测写序：先整数行，再 fixed-point，最后 point；
        // point 最后写才是权威值，否则 <10pt 会被 8pt/行量化掉。
        event.setIntegerValueField(.scrollWheelEventDeltaAxis1, value: axis1Point / 10)
        event.setIntegerValueField(.scrollWheelEventDeltaAxis2, value: axis2Point / 10)
        event.setIntegerValueField(.scrollWheelEventFixedPtDeltaAxis1, value: axis1Fixed)
        event.setIntegerValueField(.scrollWheelEventFixedPtDeltaAxis2, value: axis2Fixed)
        event.setIntegerValueField(.scrollWheelEventPointDeltaAxis1, value: axis1Point)
        event.setIntegerValueField(.scrollWheelEventPointDeltaAxis2, value: axis2Point)
        mark(event)
        return event
    }

    /// 把滚动事件定向到惯性绑定窗口：Anchor 保持窗口内滚动上下文，
    /// 目标 pid + window 字段让 AppKit 把事件交给原窗口，而不是鼠标下的窗口。
    static func address(_ event: CGEvent, to target: InertiaTarget) {
        event.location = target.anchor
        event.setIntegerValueField(.eventTargetUnixProcessID, value: Int64(target.pid))
        event.setIntegerValueField(.mouseEventWindowUnderMousePointer,
                                   value: Int64(target.windowID))
        event.setIntegerValueField(.mouseEventWindowUnderMousePointerThatCanHandleThisEvent,
                                   value: Int64(target.windowID))
        if let windowField = CGEventField(rawValue: 51) {
            event.setIntegerValueField(windowField, value: Int64(target.windowID))
        }
        if let routeField = CGEventField(rawValue: 58) {
            event.setIntegerValueField(routeField, value: 1)
        }
    }

    /// 给重放的触发键点击打标记，避免被自己的 tap 再当成触发键按下。
    static func markForReplay(_ event: CGEvent) {
        mark(event)
    }

    static func markForSynthetic(_ event: CGEvent) {
        mark(event)
    }

    private static func mark(_ event: CGEvent) {
        // 魔数 + 内部状态：自己发出的事件必须被自己跳过。
        event.setIntegerValueField(.eventSourceUserData, value: magic)
        event.setIntegerValueField(.eventSourceUserID, value: ownerMarker)
    }

    /// 任一标记命中即认定是自己的事件；宁可多跳过，也绝不自己喂自己。
    static func isMine(_ event: CGEvent) -> Bool {
        event.getIntegerValueField(.eventSourceUserData) == magic ||
            event.getIntegerValueField(.eventSourceUserID) == ownerMarker
    }
}
