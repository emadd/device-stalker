//  Where to call DeviceStalker.activate() — pick whichever your app already has.
//  It must run once, early, on the main thread.

#if DEBUG
import UIKit

// 1. UIApplicationDelegate (UIKit lifecycle, or SwiftUI + @UIApplicationDelegateAdaptor)
final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        DeviceStalker.activate()
        return true
    }
}

// 2. Pure SwiftUI, no delegate — the App's init runs once before any scene.
//
//    @main
//    struct MyApp: App {
//        init() {
//            #if DEBUG
//            DeviceStalker.activate()
//            #endif
//        }
//        var body: some Scene { WindowGroup { ContentView() } }
//    }
//
//    A .task on the root view also works, but fires after the first frame —
//    so the very first touch of a launch can be missed. init() cannot.
#endif
