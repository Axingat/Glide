import Foundation
import CoreGraphics
// MARK: - C 回调

let eventTapCallback: CGEventTapCallBack = { proxy, type, event, refcon in
    guard let refcon else { return Unmanaged.passUnretained(event) }
    let delegate = Unmanaged<AppDelegate>.fromOpaque(refcon).takeUnretainedValue()

    switch type {
    case .scrollWheel:
        return Unmanaged.passUnretained(event)
    case .leftMouseDown, .leftMouseUp, .leftMouseDragged,
         .rightMouseDown, .rightMouseUp, .rightMouseDragged,
         .otherMouseDown, .otherMouseUp, .otherMouseDragged,
         .mouseMoved, .keyDown, .keyUp, .flagsChanged:
        return delegate.handle(event: event)
    case .tapDisabledByTimeout, .tapDisabledByUserInput:
        delegate.reenableTapAfterSystemDisable(type)
        return Unmanaged.passUnretained(event)
    default:
        return Unmanaged.passUnretained(event)
    }
}
