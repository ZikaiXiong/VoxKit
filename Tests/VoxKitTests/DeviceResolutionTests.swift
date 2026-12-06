import XCTest
import CoreAudio
@testable import VoxKit

/// Pure-logic tests for input-device resolution + fallback. Hardware-free: we
/// pass a synthetic device list, so the "selected mic vanished" branch is
/// testable without unplugging anything.
final class DeviceResolutionTests: XCTestCase {

    private func dev(_ uid: String, _ id: AudioDeviceID) -> AudioDeviceManager.Device {
        AudioDeviceManager.Device(id: uid, name: uid, audioID: id)
    }

    func testEmptyUIDFollowsSystemDefault() {
        let devices = [dev("AppleHDA:1", 42)]
        XCTAssertEqual(AudioDeviceManager.resolution(uid: "", in: devices), .systemDefault)
    }

    func testKnownUIDResolvesToItsAudioID() {
        let devices = [dev("BuiltInMic", 11), dev("WirelessMicRx", 77), dev("AirPods", 99)]
        XCTAssertEqual(AudioDeviceManager.resolution(uid: "WirelessMicRx", in: devices), .resolved(77))
    }

    func testMissingUIDIsUnavailable() {
        // The exact failure the user hit: a previously-picked mic is gone.
        let devices = [dev("BuiltInMic", 11), dev("AirPods", 99)]
        XCTAssertEqual(AudioDeviceManager.resolution(uid: "WirelessMicRx", in: devices), .unavailable)
    }

    func testMissingUIDWhenListEmptyIsUnavailable() {
        XCTAssertEqual(AudioDeviceManager.resolution(uid: "Anything", in: []), .unavailable)
    }

    func testResolutionIsExactMatchNotPrefix() {
        let devices = [dev("Mic", 1), dev("Mic2", 2)]
        XCTAssertEqual(AudioDeviceManager.resolution(uid: "Mic", in: devices), .resolved(1))
        XCTAssertEqual(AudioDeviceManager.resolution(uid: "Mic2", in: devices), .resolved(2))
        XCTAssertEqual(AudioDeviceManager.resolution(uid: "Mi", in: devices), .unavailable)
    }
}
