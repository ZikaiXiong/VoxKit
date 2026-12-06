import Foundation
import CoreAudio
import AVFoundation

/// Microphone input management: enumerates input devices via CoreAudio and refreshes live on hot-plug events.
final class AudioDeviceManager: ObservableObject {
    static let shared = AudioDeviceManager()

    struct Device: Identifiable, Hashable {
        let id: String          // device UID (persistent)
        let name: String
        let audioID: AudioDeviceID
    }

    @Published private(set) var devices: [Device] = []

    private init() {
        refresh()
        startListening()
    }

    func refresh() {
        let list = Self.inputDevices()
        DispatchQueue.main.async { self.devices = list }
    }

    func name(forUID uid: String) -> String? {
        devices.first { $0.id == uid }?.name
    }

    /// Explicit resolution outcome for the recording start path — distinguishes
    /// "follow system default" from "the picked device vanished" so the caller can
    /// fall back *and* reset the stale selection (instead of silently treating an
    /// unplugged mic as "default").
    enum Resolution: Equatable {
        case systemDefault                 // empty UID → follow the system default
        case resolved(AudioDeviceID)       // UID found among current input devices
        case unavailable                   // UID set but no matching device is present
    }

    /// Pure resolution against an explicit device list — hardware-free, so the
    /// fallback logic is unit-testable.
    static func resolution(uid: String, in devices: [Device]) -> Resolution {
        guard !uid.isEmpty else { return .systemDefault }
        if let match = devices.first(where: { $0.id == uid }) { return .resolved(match.audioID) }
        return .unavailable
    }

    /// Fresh-queried resolution used at recording start (the cached `devices` list
    /// updates asynchronously on hot-plug, so re-enumerate for an accurate answer).
    func resolutionForRecording(uid: String) -> Resolution {
        Self.resolution(uid: uid, in: Self.inputDevices())
    }

    /// Device UID for a live AudioDeviceID (for logging / diagnostics).
    static func uid(for id: AudioDeviceID) -> String? {
        stringProperty(id, selector: kAudioDevicePropertyDeviceUID, scope: kAudioObjectPropertyScopeGlobal)
    }

    /// Human-readable device name for a live AudioDeviceID (for logging).
    static func name(for id: AudioDeviceID) -> String? {
        stringProperty(id, selector: kAudioObjectPropertyName, scope: kAudioObjectPropertyScopeGlobal)
    }

    // MARK: CoreAudio

    private static func inputDevices() -> [Device] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        let system = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr, size > 0 else { return [] }

        let count = Int(size) / MemoryLayout<AudioDeviceID>.size
        var ids = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &ids) == noErr else { return [] }

        return ids.compactMap { deviceID in
            guard hasInputStreams(deviceID) else { return nil }
            guard let name = stringProperty(deviceID, selector: kAudioObjectPropertyName, scope: kAudioObjectPropertyScopeGlobal),
                  let uid = stringProperty(deviceID, selector: kAudioDevicePropertyDeviceUID, scope: kAudioObjectPropertyScopeGlobal),
                  !name.isEmpty else { return nil }
            return Device(id: uid, name: name, audioID: deviceID)
        }
    }

    private static func hasInputStreams(_ deviceID: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        let status = AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &size)
        return status == noErr && size > 0
    }

    private static func stringProperty(_ deviceID: AudioDeviceID, selector: AudioObjectPropertySelector, scope: AudioObjectPropertyScope) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector, mScope: scope,
            mElement: kAudioObjectPropertyElementMain)
        var cfString: CFString? = nil
        var size = UInt32(MemoryLayout<CFString?>.size)
        let status = withUnsafeMutablePointer(to: &cfString) { ptr in
            AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, ptr)
        }
        guard status == noErr, let cf = cfString else { return nil }
        return cf as String
    }

    // MARK: Hot-plug listener

    private func startListening() {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain)
        AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject), &address, DispatchQueue.main
        ) { [weak self] _, _ in
            self?.refresh()
        }
    }
}
