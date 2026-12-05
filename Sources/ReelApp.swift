import SwiftUI

@main
struct ReelApp: App {
    init() {
        DebugLog.installCrashHandler()
        DebugLog.log("Reel launch")
        LUTLibrary.shared.ensureFolderAndReload()
    }

    var body: some Scene {
        WindowGroup {
            MainCameraView()
                .toolAccent(CU.Palette.cinema)
                .preferredColorScheme(.dark)
        }
    }
}
