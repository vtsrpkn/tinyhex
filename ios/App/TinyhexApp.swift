import AVFoundation
import SwiftUI

/// iOS lets only an app ask for the microphone, so this one asks, explains the setup and offers a place to try it.
@main
struct TinyhexApp: App {
    var body: some Scene { WindowGroup { SetupView() } }
}

struct SetupView: View {
    @State private var mic = AVAudioApplication.shared.recordPermission
    @State private var text = ""
    @FocusState private var trying: Bool
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scene

    var body: some View {
        NavigationStack {
            Form {
                Section("1. Microphone") {
                    switch mic {
                    case .granted: Label("Allowed", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                    case .denied: Button("Allow it in Settings", action: settings)
                    default: Button("Allow the microphone") { Task { _ = await AVAudioApplication.requestRecordPermission(); refresh() } }
                    }
                }
                Section {
                    Button("Open Settings", action: settings)
                } header: {
                    Text("2. Keyboard")
                } footer: {
                    Text("Tap Keyboards, turn on tinyhex, then Allow Full Access. iOS does not let a keyboard record without it. tinyhex never goes online: speech is recognized on this iPhone.")
                }
                Section {
                    TextField("Hold the globe key and choose tinyhex", text: $text, axis: .vertical).lineLimit(4...10).focused($trying)
                } header: {
                    Text("3. Try it")
                }
            }
            .navigationTitle("tinyhex")
        }
        .onChange(of: scene) { refresh() }
        #if targetEnvironment(simulator)
        // scripts/ios.sh --test reads the dictated text from here.
        .onAppear {
            guard ProcessInfo.processInfo.arguments.contains("--test") else { return }
            trying = true
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { chooseKeyboard() }
        }
        .onChange(of: text) { try? text.write(toFile: "/tmp/tinyhex-sim.txt", atomically: true, encoding: .utf8) }
        #endif
    }

    private func refresh() { mic = AVAudioApplication.shared.recordPermission }
    private func settings() { openURL(URL(string: UIApplication.openSettingsURLString)!) }
}

#if targetEnvironment(simulator)
/// Switches to tinyhex as the globe key would. Private UIKit, so only for the test.
@MainActor
private func chooseKeyboard() {
    let id = Bundle.main.bundleIdentifier! + ".keyboard"
    guard let modes = NSClassFromString("UIKeyboardInputModeController") as? NSObject.Type,
          let modeType = NSClassFromString("UIKeyboardInputMode") as? NSObject.Type,
          let controller = modes.perform(NSSelectorFromString("sharedInputModeController"))?.takeUnretainedValue() as? NSObject,
          let mode = modeType.perform(NSSelectorFromString("keyboardInputModeWithIdentifier:"), with: id)?.takeUnretainedValue()
    else { return }
    controller.perform(NSSelectorFromString("setCurrentInputMode:"), with: mode)
    if let impl = NSClassFromString("UIKeyboardImpl") as? NSObject.Type,
       let active = impl.perform(NSSelectorFromString("activeInstance"))?.takeUnretainedValue() as? NSObject {
        active.perform(NSSelectorFromString("setInputMode:"), with: id)
    }
}
#endif
