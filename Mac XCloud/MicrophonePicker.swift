import Combine
import CoreAudio
import Foundation
import SwiftUI

/// Which microphone party and game chat use, without changing the Mac's own
/// input. The page opens the mic, so the choice is handed to it by name.
final class MicrophonePicker: ObservableObject {
    static let shared = MicrophonePicker()

    private static let defaultsKey = "xcgMicrophoneName"

    @Published private(set) var names: [String] = []
    /// Empty means "whatever the system is using".
    @Published var selected = UserDefaults.standard.string(forKey: MicrophonePicker.defaultsKey) ?? "" {
        didSet { UserDefaults.standard.set(selected, forKey: Self.defaultsKey) }
    }

    /// Stores the choice where the page's microphone script reads it.
    var pageScript: String {
        let data = (try? JSONEncoder().encode([selected])) ?? Data("[\"\"]".utf8)
        return "try { localStorage.setItem('xcg.mic', \(String(decoding: data, as: UTF8.self))[0]) } catch (e) {}"
    }

    private init() {
        var address = AudioOutputRouter.address(kAudioHardwarePropertyDevices)
        AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.refresh() }
        }
        refresh()
    }

    private func refresh() {
        names = AudioOutputRouter.ids(kAudioHardwarePropertyDevices).compactMap { id in
            var streams = AudioOutputRouter.address(kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeInput)
            var size: UInt32 = 0
            guard AudioObjectGetPropertyDataSize(id, &streams, 0, nil, &size) == noErr, size > 0,
                  let uid = AudioOutputRouter.string(id, kAudioDevicePropertyDeviceUID),
                  !uid.hasPrefix(AudioOutputRouter.routePrefix) else { return nil }
            return AudioOutputRouter.string(id, kAudioObjectPropertyName)
        }
    }
}

struct MicrophoneMenu: View {
    @ObservedObject private var picker = MicrophonePicker.shared
    let apply: (String) -> Void

    var body: some View {
        Picker("Chat Microphone", selection: $picker.selected) {
            Text("System Default").tag("")
            ForEach(picker.names, id: \.self) { Text($0).tag($0) }
            if !picker.selected.isEmpty, !picker.names.contains(picker.selected) {
                Text("\(picker.selected) (not connected)").tag(picker.selected)
            }
        }
        .pickerStyle(.inline)
        .onChange(of: picker.selected) { _ in apply(picker.pageScript) }
        Text("Rejoin the party after changing it")
    }
}
