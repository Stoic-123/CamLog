import SwiftUI
import UIKit

@main
struct LogCameraApp: App {
    @StateObject private var engine = LogCameraEngine()

    init() {
        UIDevice.current.beginGeneratingDeviceOrientationNotifications()
    }

    var body: some Scene {
        WindowGroup {
            CinemaCameraView(engine: engine, lutManager: engine.lutManager)
        }
    }
}
