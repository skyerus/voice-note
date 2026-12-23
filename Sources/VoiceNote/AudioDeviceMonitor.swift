import CoreAudio
import Foundation
import VoiceNoteCore

public struct AudioInputDevice: Equatable, Sendable {
    public let id: AudioDeviceID
    public let uid: String
    public let name: String
    public let shortName: String
    public let isBuiltIn: Bool
    public let isVirtual: Bool
    public let inputChannels: Int
    public let sampleRate: Double

    public var isExternal: Bool {
        !isBuiltIn && !isVirtual
    }
}

/// Live CoreAudio monitor for macOS audio input devices and default input changes.
/// Supports following macOS System Default or pinning a specific input device UID.
@MainActor
final class AudioDeviceMonitor {
    private static let pinnedUIDKey = "pinnedInputDeviceUID"

    private(set) var inputDevices: [AudioInputDevice] = []
    private(set) var defaultInputDevice: AudioInputDevice?

    /// Nil means "Follow System Default".
    var pinnedDeviceUID: String? {
        didSet {
            if let uid = pinnedDeviceUID {
                UserDefaults.standard.set(uid, forKey: Self.pinnedUIDKey)
            } else {
                UserDefaults.standard.removeObject(forKey: Self.pinnedUIDKey)
            }
            onDevicesChanged?()
        }
    }

    var onDevicesChanged: (() -> Void)?

    private var defaultListenerBlock: AudioObjectPropertyListenerBlock?
    private var devicesListenerBlock: AudioObjectPropertyListenerBlock?

    init() {
        self.pinnedDeviceUID = UserDefaults.standard.string(forKey: Self.pinnedUIDKey)
        refresh()
    }

    /// The device VoiceNote will actually record from (pinned device if connected, else nil if pinned is missing, or system default).
    var activeDevice: AudioInputDevice? {
        if let uid = pinnedDeviceUID {
            return inputDevices.first(where: { $0.uid == uid })
        }
        return defaultInputDevice
    }

    /// True if the user explicitly pinned an external mic that is currently unplugged.
    var isPinnedDeviceDisconnected: Bool {
        guard let uid = pinnedDeviceUID else { return false }
        return !inputDevices.contains(where: { $0.uid == uid })
    }

    /// Compact label for the Studio menu-bar badge.
    var menuBarMicLabel: String {
        if isPinnedDeviceDisconnected {
            return "Mic unplugged"
        }
        return activeDevice?.shortName ?? "No Mic"
    }

    var activeDeviceFullName: String {
        if isPinnedDeviceDisconnected {
            return "Pinned mic disconnected"
        }
        return activeDevice?.name ?? "No Input Device"
    }

    var activeDeviceIsExternal: Bool {
        guard !isPinnedDeviceDisconnected, let dev = activeDevice else { return false }
        return dev.isExternal
    }

    /// Returns an explicit AudioDeviceID only when a specific mic is pinned (nil = use macOS System Default).
    var explicitDeviceIDForCapture: AudioDeviceID? {
        guard let uid = pinnedDeviceUID else { return nil }
        return inputDevices.first(where: { $0.uid == uid })?.id
    }

    func start() {
        refresh()
        installListeners()
    }

    func stop() {
        removeListeners()
    }

    func refresh() {
        let devices = Self.enumerateInputDevices()
        let defaultID = Self.getDefaultInputDeviceID()
        let defaultDev = devices.first(where: { $0.id == defaultID })

        let changed = (devices != self.inputDevices) || (defaultDev != self.defaultInputDevice)
        self.inputDevices = devices
        self.defaultInputDevice = defaultDev
        if changed {
            onDevicesChanged?()
        }
    }

    // MARK: - CoreAudio Listeners

    private func installListeners() {
        let systemObj = AudioObjectID(kAudioObjectSystemObject)

        if defaultListenerBlock == nil {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyDefaultInputDevice,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                Task { @MainActor [weak self] in
                    self?.refresh()
                }
            }
            if AudioObjectAddPropertyListenerBlock(systemObj, &addr, DispatchQueue.main, block) == noErr {
                defaultListenerBlock = block
            }
        }

        if devicesListenerBlock == nil {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyDevices,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                Task { @MainActor [weak self] in
                    self?.refresh()
                }
            }
            if AudioObjectAddPropertyListenerBlock(systemObj, &addr, DispatchQueue.main, block) == noErr {
                devicesListenerBlock = block
            }
        }
    }

    private func removeListeners() {
        let systemObj = AudioObjectID(kAudioObjectSystemObject)
        if let block = defaultListenerBlock {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyDefaultInputDevice,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(systemObj, &addr, DispatchQueue.main, block)
            defaultListenerBlock = nil
        }
        if let block = devicesListenerBlock {
            var addr = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyDevices,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(systemObj, &addr, DispatchQueue.main, block)
            devicesListenerBlock = nil
        }
    }

    // MARK: - CoreAudio Queries

    private static func getDefaultInputDeviceID() -> AudioDeviceID {
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &addr,
            0,
            nil,
            &size,
            &deviceID
        )
        return status == noErr ? deviceID : AudioDeviceID(kAudioObjectUnknown)
    }

    private static func enumerateInputDevices() -> [AudioInputDevice] {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(
            AudioObjectID(kAudioObjectSystemObject),
            &addr,
            0,
            nil,
            &dataSize
        ) == noErr, dataSize > 0 else {
            return []
        }

        let count = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
        var ids = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &addr,
            0,
            nil,
            &dataSize,
            &ids
        ) == noErr else {
            return []
        }

        var result: [AudioInputDevice] = []
        for id in ids {
            let channels = inputChannelCount(for: id)
            guard channels > 0 else { continue }
            guard let name = stringProperty(for: id, selector: kAudioDevicePropertyDeviceNameCFString),
                  let uid = stringProperty(for: id, selector: kAudioDevicePropertyDeviceUID) else {
                continue
            }
            let transport = uint32Property(for: id, selector: kAudioDevicePropertyTransportType) ?? 0
            let isBuiltIn = (transport == kAudioDeviceTransportTypeBuiltIn)
            let isVirtual = (transport == kAudioDeviceTransportTypeVirtual || transport == kAudioDeviceTransportTypeAggregate)
            let sampleRate = doubleProperty(for: id, selector: kAudioDevicePropertyNominalSampleRate) ?? 48_000
            let shortName = RecordingProfile.shortMicDisplayName(name, isBuiltIn: isBuiltIn)

            result.append(AudioInputDevice(
                id: id,
                uid: uid,
                name: name,
                shortName: shortName,
                isBuiltIn: isBuiltIn,
                isVirtual: isVirtual,
                inputChannels: channels,
                sampleRate: sampleRate
            ))
        }

        // Order external mics first, then built-in, then virtual devices.
        return result.sorted { a, b in
            let rankA = a.isExternal ? 0 : (a.isBuiltIn ? 1 : 2)
            let rankB = b.isExternal ? 0 : (b.isBuiltIn ? 1 : 2)
            if rankA != rankB { return rankA < rankB }
            return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }
    }

    private static func inputChannelCount(for deviceID: AudioDeviceID) -> Int {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioDevicePropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &addr, 0, nil, &dataSize) == noErr,
              dataSize > 0 else {
            return 0
        }
        let raw = UnsafeMutableRawPointer.allocate(
            byteCount: Int(dataSize),
            alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &dataSize, raw) == noErr else {
            return 0
        }
        let listPtr = raw.bindMemory(to: AudioBufferList.self, capacity: 1)
        let buffers = UnsafeMutableAudioBufferListPointer(listPtr)
        return buffers.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    private static func stringProperty(for deviceID: AudioDeviceID, selector: AudioObjectPropertySelector) -> String? {
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &value)
        guard status == noErr, let cf = value?.takeRetainedValue() else { return nil }
        return cf as String
    }

    private static func uint32Property(for deviceID: AudioDeviceID, selector: AudioObjectPropertySelector) -> UInt32? {
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &value)
        return status == noErr ? value : nil
    }

    private static func doubleProperty(for deviceID: AudioDeviceID, selector: AudioObjectPropertySelector) -> Double? {
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: Float64 = 0
        var size = UInt32(MemoryLayout<Float64>.size)
        let status = AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &value)
        return status == noErr ? value : nil
    }
}
