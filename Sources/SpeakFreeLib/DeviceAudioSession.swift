// ai-suggestion:unverified · session:01a081f3-bd8e-71d1-a126-f9fcd04b00f8 · 2026-09-09
// Claude · 2026-11-30 · input-only AUHAL replaces AVAudioEngine (Bluetooth headset stall)
import AVFoundation
import AudioToolbox
import CoreAudio
import CTryCatch

protocol DeviceCapturing: AnyObject {
    func start(device: AudioInputDevice, packet: @escaping (CapturePacket) -> Void,
               failure: @escaping (String) -> Void)
    func stop()
}

/// All driver calls and unit references belong to this independent worker. A
/// blocked Bluetooth start cannot hold up the built-in stream, routing, or the UI.
///
/// Capture uses a standalone input-only AUHAL bound to exactly one device, NOT
/// AVAudioEngine. AVAudioEngine's input node is created on the system default
/// input and is clocked together with the engine's output node. When a Bluetooth
/// headset is the default input (call profile, 16 kHz), that graph is stopped by a
/// stream of configuration changes and the pinned built-in mic delivers ZERO
/// frames ("No audio reached the recorder"). Reproduced 2026-11-30 with a Bose
/// QC headset: AVAudioEngine 0 frames in 4 s on 3/3 runs (one -10868 start failure),
/// input-only AUHAL 192 000 frames in 4 s on 3/3 runs. This unit never touches the
/// default input or any output device, so headset route changes cannot reach it.
final class DeviceAudioSession: DeviceCapturing {
    private let worker = DispatchQueue(label: "com.speakfree.devicecapture.\(UUID())", qos: .userInitiated)
    /// Converts and delivers rendered audio off the real-time I/O thread.
    private let tapQueue = DispatchQueue(label: "com.speakfree.devicecapture.tap.\(UUID())", qos: .userInitiated)
    private var unit: InputUnit?
    private var listeners: [(AudioObjectID, AudioObjectPropertyAddress, AudioObjectPropertyListenerBlock)] = []
    private var reportedDeviceChange = false // worker only
    private let cancelLock = NSLock()
    private var cancelled = false
    private var isCancelled: Bool { cancelLock.lock(); defer { cancelLock.unlock() }; return cancelled }
    private static let budgetLock = NSLock()
    private static var starting: [String: Int] = [:]
    private static func acquire(_ uid: String) -> Bool {
        budgetLock.lock(); defer { budgetLock.unlock() }
        guard (starting[uid] ?? 0) < 2 else { return false }
        starting[uid, default: 0] += 1; return true
    }
    private static func release(_ uid: String) {
        budgetLock.lock(); defer { budgetLock.unlock() }
        starting[uid, default: 1] -= 1
    }

    func start(device: AudioInputDevice, packet: @escaping (CapturePacket) -> Void,
               failure: @escaping (String) -> Void) {
        worker.async {
            guard !self.isCancelled else { return }
            guard Self.acquire(device.uid) else { failure("Microphone driver is still busy with earlier startup requests"); return }
            defer { Self.release(device.uid) }
            var exception: NSError?
            var swiftError: Error?
            let okay = CTryCatch({
                do { try self.configure(device: device, packet: packet, failure: failure) }
                catch { swiftError = error }
            }, &exception)
            if !okay || swiftError != nil {
                failure(exception?.localizedDescription ?? swiftError?.localizedDescription ?? "Audio startup failed")
                self.retire()
            }
        }
    }

    private func configure(device: AudioInputDevice, packet: @escaping (CapturePacket) -> Void,
                           failure: @escaping (String) -> Void) throws {
        let unit = try InputUnit(deviceID: device.id)
        self.unit = unit // Failed candidates also stay worker-owned.
        guard !isCancelled else { throw CaptureError.invalid("Capture request superseded") }
        let format = unit.format
        guard AudioRecorder.isCaptureFormatUsable(engineRate: format.sampleRate,
            engineChannels: format.channelCount, deviceRate: device.nominalSampleRate,
            deviceChannels: device.inputChannels, deviceIsBluetooth: device.isBluetooth) else {
            throw CaptureError.invalid("Unsettled format: \(format.sampleRate) Hz / \(format.channelCount) ch; hardware \(device.nominalSampleRate) Hz")
        }
        let target = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1)!
        guard let resampler = AudioBufferResampler(inputFormat: format, outputFormat: target) else {
            throw CaptureError.invalid("Cannot convert microphone format")
        }
        watchDevice(device.id, failure: failure)

        // tapQueue only: same contract as the former AVAudioEngine tap block.
        var clock = CaptureClockGuard()
        var rejected = 0
        var outputTime: Double?
        var failed = false
        unit.onBuffer = { [weak self] buffer, hostTime in
            self?.tapQueue.async {
                guard !failed, let self, !self.isCancelled else { return }
                let time = AVAudioTime.seconds(forHostTime: hostTime)
                guard clock.accept(start: time, frames: Int(buffer.frameLength), rate: buffer.format.sampleRate) else {
                    rejected += 1
                    if outputTime != nil || rejected >= 8 {
                        failed = true
                        failure("Microphone timestamps disagree with its sample rate")
                    }
                    return
                }
                rejected = 0
                guard let converted = resampler.convert(buffer), let data = converted.floatChannelData?[0] else { return }
                let start = outputTime ?? time
                let samples = Array(UnsafeBufferPointer(start: data, count: Int(converted.frameLength)))
                outputTime = start + Double(samples.count) / 16_000
                packet(CapturePacket(start: start, samples: samples))
            }
        }
        unit.onInvalidTimestamp = {
            failure("Microphone format changed during capture")
        }
        try unit.start()
        DiagnosticLogger.shared.log("Capture: started \(device.name), \(format.sampleRate) Hz / \(format.channelCount) ch; checking sample clock")
    }

    /// Replaces AVAudioEngineConfigurationChange: a disappearing device or a
    /// changed nominal rate ends this stream; the coordinator restarts it. HAL
    /// listener blocks run on the worker, never blocking the HAL notification thread.
    private func watchDevice(_ deviceID: AudioDeviceID, failure: @escaping (String) -> Void) {
        let selectors: [(AudioObjectPropertySelector, String)] = [
            (kAudioDevicePropertyDeviceIsAlive, "Microphone disconnected during capture"),
            (kAudioDevicePropertyNominalSampleRate, "Microphone sample rate changed during capture"),
        ]
        for (selector, message) in selectors {
            var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal,
                                                     mElement: kAudioObjectPropertyElementMain)
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                guard let self, !self.isCancelled, !self.reportedDeviceChange else { return }
                self.reportedDeviceChange = true
                failure(message)
            }
            if AudioObjectAddPropertyListenerBlock(deviceID, &address, worker, block) == noErr {
                listeners.append((deviceID, address, block))
            }
        }
    }

    func stop() {
        cancelLock.lock(); cancelled = true; cancelLock.unlock()
        worker.async { self.retire() }
    }

    private func retire() {
        for (deviceID, address, block) in listeners {
            var address = address
            AudioObjectRemovePropertyListenerBlock(deviceID, &address, worker, block)
        }
        listeners = []
        // Stopping a Bluetooth device can block; never on the worker or main.
        BackgroundDisposal.retire(&unit, prepare: { $0.dispose() })
    }

    enum CaptureError: LocalizedError {
        case invalid(String)
        var errorDescription: String? { if case .invalid(let message) = self { return message }; return nil }
    }
}

/// An AUHAL with input enabled, output disabled, bound to one device before
/// initialization. The I/O callback only renders into a fresh buffer and hands it
/// off; conversion and delivery happen on the session's tap queue.
final class InputUnit {
    let format: AVAudioFormat
    var onBuffer: ((AVAudioPCMBuffer, UInt64) -> Void)?
    var onInvalidTimestamp: (() -> Void)?
    private let unit: AudioUnit
    private let maxFrames: AVAudioFrameCount
    private var reportedInvalidTimestamp = false // I/O thread only
    private var disposed = false

    init(deviceID: AudioDeviceID) throws {
        var description = AudioComponentDescription(
            componentType: kAudioUnitType_Output, componentSubType: kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
        guard let component = AudioComponentFindNext(nil, &description) else {
            throw DeviceAudioSession.CaptureError.invalid("No input audio unit")
        }
        var instance: AudioUnit?
        try Self.check(AudioComponentInstanceNew(component, &instance), "Input unit creation failed")
        guard let instance else { throw DeviceAudioSession.CaptureError.invalid("No input audio unit") }
        unit = instance
        do {
            // Order matters (TN2091): enable input / disable output, then bind the device.
            var on: UInt32 = 1, off: UInt32 = 0
            try Self.check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Input, 1,
                                                &on, UInt32(MemoryLayout<UInt32>.size)), "Enabling microphone input failed")
            try Self.check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_EnableIO, kAudioUnitScope_Output, 0,
                                                &off, UInt32(MemoryLayout<UInt32>.size)), "Disabling audio output failed")
            var device = deviceID
            try Self.check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                                                &device, UInt32(MemoryLayout<AudioDeviceID>.size)), "Microphone binding failed")
            var hardware = AudioStreamBasicDescription()
            var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
            try Self.check(AudioUnitGetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 1,
                                                &hardware, &size), "Reading microphone format failed")
            guard hardware.mSampleRate > 0, hardware.mChannelsPerFrame > 0,
                  let format = AVAudioFormat(standardFormatWithSampleRate: hardware.mSampleRate,
                                             channels: hardware.mChannelsPerFrame) else {
                throw DeviceAudioSession.CaptureError.invalid(
                    "Unsettled format: \(hardware.mSampleRate) Hz / \(hardware.mChannelsPerFrame) ch")
            }
            self.format = format
            var client = format.streamDescription.pointee
            try Self.check(AudioUnitSetProperty(unit, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Output, 1,
                                                &client, size), "Setting capture format failed")
            var frames: UInt32 = 4096
            var framesSize = UInt32(MemoryLayout<UInt32>.size)
            _ = AudioUnitGetProperty(unit, kAudioUnitProperty_MaximumFramesPerSlice, kAudioUnitScope_Global, 0,
                                     &frames, &framesSize)
            maxFrames = max(frames, 4096)
        } catch {
            AudioComponentInstanceDispose(instance)
            throw error
        }
    }

    func start() throws {
        var callback = AURenderCallbackStruct(inputProc: { refCon, flags, timestamp, bus, frames, _ in
            Unmanaged<InputUnit>.fromOpaque(refCon).takeUnretainedValue().render(flags, timestamp, bus, frames)
        }, inputProcRefCon: Unmanaged.passUnretained(self).toOpaque())
        try Self.check(AudioUnitSetProperty(unit, kAudioOutputUnitProperty_SetInputCallback, kAudioUnitScope_Global, 0,
                                            &callback, UInt32(MemoryLayout<AURenderCallbackStruct>.size)),
                       "Installing microphone callback failed")
        try Self.check(AudioUnitInitialize(unit), "Microphone initialization failed")
        try Self.check(AudioOutputUnitStart(unit), "Microphone start failed")
    }

    /// Real-time I/O thread. Allocates one buffer per callback (as AVAudioEngine's
    /// tap delivery did) so ownership can move to the tap queue without a ring buffer.
    private func render(_ flags: UnsafeMutablePointer<AudioUnitRenderActionFlags>,
                        _ timestamp: UnsafePointer<AudioTimeStamp>, _ bus: UInt32, _ frames: UInt32) -> OSStatus {
        guard frames > 0, frames <= maxFrames,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else { return noErr }
        buffer.frameLength = frames
        let status = AudioUnitRender(unit, flags, timestamp, bus, frames, buffer.mutableAudioBufferList)
        guard status == noErr else { return status }
        guard timestamp.pointee.mFlags.contains(.hostTimeValid) else {
            if !reportedInvalidTimestamp { reportedInvalidTimestamp = true; onInvalidTimestamp?() }
            return noErr
        }
        onBuffer?(buffer, timestamp.pointee.mHostTime)
        return noErr
    }

    /// Stops callbacks before releasing the unit. Call once, off the main thread.
    func dispose() {
        guard !disposed else { return }
        disposed = true
        AudioOutputUnitStop(unit)
        AudioUnitUninitialize(unit)
        AudioComponentInstanceDispose(unit)
        onBuffer = nil
        onInvalidTimestamp = nil
    }

    deinit { dispose() }

    private static func check(_ status: OSStatus, _ message: String) throws {
        guard status == noErr else { throw DeviceAudioSession.CaptureError.invalid("\(message) (\(status))") }
    }
}
