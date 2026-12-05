import Foundation
import AppKit
if DebugPan.enabled {
    DebugPan.start()
}
if DebugZoom.enabled {
    DebugZoom.start()
}

let application = NSApplication.shared
let appDelegate = AppDelegate()
application.delegate = appDelegate
_ = application.setActivationPolicy(.accessory)
application.run()
