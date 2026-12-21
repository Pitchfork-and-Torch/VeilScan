import SwiftUI
import VeilScanCore

@main
struct VeilScanApp: App {
    init() {
        ApplePlatform.install()
    }

    var body: some Scene {
        WindowGroup {
            RootView()
                .preferredColorScheme(.dark)
                .tint(Theme.teal)
        }
    }
}
