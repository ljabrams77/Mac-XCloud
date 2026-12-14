import Combine
import CoreAudio
import Foundation
import SwiftUI

/// Plays the stream's sound on a chosen output while every other app stays on
/// the system's. The page can't pick a device itself (WebKit only lists
/// speakers with microphone access), so this taps the audio of this app's
/// WebKit processes, mutes it, and replays it on the chosen device.
/// Needs macOS 14.4 and the user's approval to record system audio.
final class AudioOutputRouter: ObservableObject {
    static let shared = AudioOutputRouter()

    struct Device: Identifiable, Hashable {
        let id: String
        let name: String
    }

    private static let defaultsKey = "xcgAudioOutputUID"
    private static let routePrefix = "xcg.route."

    @Published private(set) var devices: [Device] = []
    @Published private(set) var problem: String?
    /// Empty means "whatever the system is using".
    @Published var selectedUID = UserDefaults.standard.string(forKey: AudioOutputRouter.defaultsKey) ?? "" {
        didSet {
            UserDefaults.standard.set(selectedUID, forKey: Self.defaultsKey)
            update()
        }
    }

    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateID = AudioObjectID(kAudioObjectUnknown)
    private var ioProc: AudioDeviceIOProcID?
    private var routed: (processes: [AudioObjectID], uid: String)?
    private var listening = false

    func start() {
        guard #available(macOS 14.4, *), !listening else { return }
        listening = true
        for selector in [kAudioHardwarePropertyDevices, kAudioHardwarePropertyProcessObjectList] {
            var address = Self.address(selector)
            AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main) { [weak self] _, _ in
                MainActor.assumeIsolated { self?.update() }
            }
        }
        update()
    }

    /// Re-reads devices and processes and rebuilds the route only if it changed.
    private func update() {
        guard #available(macOS 14.4, *) else { return }
        devices = Self.outputDevices()
        let processes = Self.childProcesses()
        guard !selectedUID.isEmpty, devices.contains(where: { $0.id == selectedUID }), !processes.isEmpty else {
            stop()
            return
        }
        if let routed, routed.processes == processes, routed.uid == selectedUID { return }
        stop()
        problem = nil

        let tap = CATapDescription(stereoMixdownOfProcesses: processes)
        tap.isPrivate = true
        tap.muteBehavior = .mutedWhenTapped
        var status = AudioHardwareCreateProcessTap(tap, &tapID)
        if status == noErr {
            let aggregate: [String: Any] = [
                kAudioAggregateDeviceNameKey: "Mac Xcloud Output",
                kAudioAggregateDeviceUIDKey: Self.routePrefix + UUID().uuidString,
                kAudioAggregateDeviceMainSubDeviceKey: selectedUID,
                kAudioAggregateDeviceIsPrivateKey: true,
                kAudioAggregateDeviceTapAutoStartKey: true,
                kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: selectedUID]],
                kAudioAggregateDeviceTapListKey: [[
                    kAudioSubTapUIDKey: tap.uuid.uuidString,
                    kAudioSubTapDriftCompensationKey: true
                ]]
            ]
            status = AudioHardwareCreateAggregateDevice(aggregate as CFDictionary, &aggregateID)
        }
        if status == noErr { status = AudioDeviceCreateIOProcIDWithBlock(&ioProc, aggregateID, nil, makeRouteBlock()) }
        if status == noErr { status = AudioDeviceStart(aggregateID, ioProc) }
        guard status == noErr else {
            stop()
            problem = "Couldn't switch the output (error \(status))."
            NSLog("Audio route failed: %d", status)
            return
        }
        routed = (processes, selectedUID)
        NSLog("Audio route started for %d processes", processes.count)
    }

    private func stop() {
        guard #available(macOS 14.4, *) else { return }
        if aggregateID != kAudioObjectUnknown {
            if let ioProc {
                AudioDeviceStop(aggregateID, ioProc)
                AudioDeviceDestroyIOProcID(aggregateID, ioProc)
            }
            AudioHardwareDestroyAggregateDevice(aggregateID)
        }
        if tapID != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(tapID) }
        ioProc = nil
        aggregateID = AudioObjectID(kAudioObjectUnknown)
        tapID = AudioObjectID(kAudioObjectUnknown)
        routed = nil
    }

    // MARK: Core Audio lookups

    private static func address(_ selector: AudioObjectPropertySelector,
                                scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    private static func ids(_ selector: AudioObjectPropertySelector) -> [AudioObjectID] {
        var address = address(selector)
        var size: UInt32 = 0
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr else { return [] }
        var result = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &result) == noErr else { return [] }
        return result
    }

    private static func string(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = address(selector)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value?.takeRetainedValue() as String?
    }

    private static func outputDevices() -> [Device] {
        ids(kAudioHardwarePropertyDevices).compactMap { id in
            var streams = address(kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeOutput)
            var size: UInt32 = 0
            guard AudioObjectGetPropertyDataSize(id, &streams, 0, nil, &size) == noErr, size > 0,
                  let uid = string(id, kAudioDevicePropertyDeviceUID), !uid.hasPrefix(routePrefix),
                  let name = string(id, kAudioObjectPropertyName) else { return nil }
            return Device(id: uid, name: name)
        }
    }

    /// The audio clients macOS holds this app responsible for, other than the
    /// app itself (tapping ourselves would feed the route back into itself).
    @available(macOS 14.4, *)
    private static func childProcesses() -> [AudioObjectID] {
        typealias Responsible = @convention(c) (pid_t) -> pid_t
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "responsibility_get_pid_responsible_for_pid") else { return [] }
        let responsible = unsafeBitCast(symbol, to: Responsible.self)
        let own = getpid()
        return ids(kAudioHardwarePropertyProcessObjectList).filter { object in
            var address = address(kAudioProcessPropertyPID)
            var pid: pid_t = 0
            var size = UInt32(MemoryLayout<pid_t>.size)
            guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &pid) == noErr else { return false }
            return pid != own && responsible(pid) == own
        }.sorted()
    }
}

/// Runs on Core Audio's real-time thread: copy the tapped stereo to the first
/// two output channels, nothing else.
nonisolated private func makeRouteBlock() -> AudioDeviceIOBlock {
    { _, input, _, output, _ in
        let inputs = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        let outputs = UnsafeMutableAudioBufferListPointer(output)
        for buffer in outputs {
            if let data = buffer.mData { memset(data, 0, Int(buffer.mDataByteSize)) }
        }
        // The tap is the last input stream (a headset's own mic comes first).
        guard inputs.count > 0 else { return }
        let tap = inputs[inputs.count - 1]
        let inChannels = Int(tap.mNumberChannels)
        guard inChannels > 0, let source = tap.mData?.assumingMemoryBound(to: Float32.self) else { return }
        let frames = Int(tap.mDataByteSize) / (MemoryLayout<Float32>.size * inChannels)
        var channel = 0
        for buffer in outputs {
            let width = Int(buffer.mNumberChannels)
            defer { channel += width }
            guard width > 0, let destination = buffer.mData?.assumingMemoryBound(to: Float32.self) else { continue }
            let count = min(frames, Int(buffer.mDataByteSize) / (MemoryLayout<Float32>.size * width))
            for offset in 0..<width where channel + offset < 2 {
                let from = min(channel + offset, inChannels - 1)
                for frame in 0..<count { destination[frame * width + offset] = source[frame * inChannels + from] }
            }
        }
    }
}

struct AudioOutputMenu: View {
    @ObservedObject private var router = AudioOutputRouter.shared

    var body: some View {
        if #available(macOS 14.4, *) {
            Picker("Play Game Sound On", selection: $router.selectedUID) {
                Text("System Default").tag("")
                ForEach(router.devices) { Text($0.name).tag($0.id) }
            }
            .pickerStyle(.inline)
            if let problem = router.problem { Text(problem) }
        } else {
            Text("Needs macOS 14.4 or later")
        }
    }
}
