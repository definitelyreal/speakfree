// Claude · 2026-11-30
import XCTest
@testable import SpeakFreeLib

/// Opt-in: uses the real built-in microphone. Run with
/// `SPEAKFREE_HARDWARE_TESTS=1 swift test --filter DeviceAudioSessionHardwareTests`.
/// To cover the Bluetooth regression, first make a Bluetooth headset (call profile)
/// the system default input; the pinned built-in mic must still deliver audio.
final class DeviceAudioSessionHardwareTests: XCTestCase {
    func testBuiltInMicDeliversPacketsRegardlessOfSystemDefaultInput() throws {
        guard ProcessInfo.processInfo.environment["SPEAKFREE_HARDWARE_TESTS"] == "1" else {
            throw XCTSkip("set SPEAKFREE_HARDWARE_TESTS=1 to use the microphone")
        }
        guard let mic = AudioDeviceCatalog.inputDevices().first(where: { $0.isBuiltIn }) else {
            throw XCTSkip("no built-in microphone")
        }
        let defaultName = AudioDeviceCatalog.defaultInputDevice()?.name
        print("system default input: \(defaultName ?? "unknown"); capturing from \(mic.name)")
        let session = DeviceAudioSession()
        let lock = NSLock()
        var samples = 0
        var failures: [String] = []
        session.start(device: mic, packet: { packet in
            lock.lock(); samples += packet.samples.count; lock.unlock()
        }, failure: { message in
            lock.lock(); failures.append(message); lock.unlock()
        })
        Thread.sleep(forTimeInterval: 3)
        session.stop()
        lock.lock(); defer { lock.unlock() }
        print("captured \(samples) samples at 16 kHz; failures: \(failures)")
        XCTAssertTrue(failures.isEmpty, "capture failed: \(failures)")
        // 3 s at 16 kHz is 48 000; allow startup and clock-guard warmup.
        XCTAssertGreaterThan(samples, 32_000, "built-in mic delivered (almost) no audio")
    }
}
