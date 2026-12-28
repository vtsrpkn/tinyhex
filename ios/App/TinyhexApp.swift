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
    @Environment(\.colorScheme) private var scheme

    private var accent: Color {
        scheme == .dark ? Color(red: 0.4, green: 0.75, blue: 1) : Color(red: 0, green: 0.33, blue: 0.74)
    }
    private var prompt: Text {
        Text(trying ? "" : "Tap here to start").foregroundColor(.primary.opacity(0.68))
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    switch mic {
                    case .granted:
                        Label("Microphone allowed", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.primary)
                            .imageScale(.large)
                    case .denied:
                        Button("Allow microphone in Settings", systemImage: "1.circle.fill", action: settings)
                    default:
                        Button("Allow microphone", systemImage: "1.circle.fill") {
                            Task { _ = await AVAudioApplication.requestRecordPermission(); refresh() }
                        }
                    }
                    Button(action: settings) {
                        HStack {
                            Label("Set up keyboard", systemImage: mic == .granted ? "2.circle.fill" : "2.circle")
                            Spacer()
                            Image(systemName: "arrow.up.right").font(.subheadline)
                        }
                    }
                    .tint(mic == .granted ? accent : Color(uiColor: .label))
                    .accessibilityHint("Opens Settings")
                } footer: {
                    Text("Tap Keyboards in Settings. Turn on tinyhex, then Allow Full Access for the microphone. Audio stays on this iPhone.")
                        .foregroundStyle(Color(uiColor: .label))
                }
                Section {
                    TextField("Try dictation", text: $text, prompt: prompt, axis: .vertical)
                        .lineLimit(4, reservesSpace: true)
                        .focused($trying)
                        .accessibilityLabel("Try dictation")
                } header: {
                    VStack(alignment: .leading, spacing: 5) {
                        Text("Try dictation").font(.title3.bold())
                        Text("Hold the \(Image(systemName: "globe")) key and choose tinyhex.")
                            .font(.subheadline)
                            .accessibilityLabel("Hold the globe key and choose tinyhex.")
                    }
                    .foregroundStyle(.primary)
                    .padding(.bottom, 4)
                }
            }
            .tint(accent)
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
