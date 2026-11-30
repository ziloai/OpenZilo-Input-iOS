import OpenZiloSpeech
import SwiftUI
import UIKit

final class AppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        // Create the model immediately: when iOS relaunches the app in the background to
        // restore a Bluetooth connection, the central manager must be recreated at launch.
        MainActor.assumeIsolated { AppModel.shared.start() }
        return true
    }

    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        guard identifier == SpeechModels.backgroundSessionIdentifier else {
            completionHandler()
            return
        }
        MainActor.assumeIsolated { AppModel.shared.speechModels.backgroundEventsCompletion = completionHandler }
    }

    func applicationWillTerminate(_ application: UIApplication) {
        MainActor.assumeIsolated { AppModel.shared.dictation.applicationWillTerminate() }
    }
}

@main
struct OpenZiloApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @Environment(\.scenePhase) private var scenePhase

    var body: some Scene {
        WindowGroup {
            ContentView(model: AppModel.shared)
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active { AppModel.shared.becameActive() }
        }
    }
}

@MainActor
struct ContentView: View {
    let model: AppModel
    @SceneStorage("selectedTab") private var tab = 0

    var body: some View {
        TabView(selection: $tab) {
            RingView(model: model)
                .tabItem { Label(L("ui_tab_ring"), systemImage: "circle.circle") }
                .tag(0)
            FirmwareView(model: model)
                .tabItem { Label(L("ui_tab_firmware"), systemImage: "arrow.down.circle") }
                .tag(1)
            DictationView(model: model)
                .tabItem { Label(L("ui_tab_dictation"), systemImage: "keyboard") }
                .tag(2)
            TranslatorView(model: model)
                .tabItem { Label(L("ui_tab_translator"), systemImage: "bubble.left.and.text.bubble.right") }
                .tag(3)
        }
    }
}
