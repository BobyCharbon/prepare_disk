import AppKit
import AudioToolbox

/// Son joué quand un Mac est restauré : par les haut-parleurs de ce Mac, au volume choisi (de 0 à 100 %) même si le sien est baissé ou
/// coupé. macOS ne joue jamais plus fort que son propre volume : on le règle le temps du son, puis tout est remis comme avant.
/// Un casque ou un écran garde son volume, et n'est pas utilisé.
@MainActor
enum Chime {
    private static var isPlaying = false

    /// `level` : de 0 à 1.
    static func play(level: Float32) {
        guard !isPlaying, let sound = NSSound(named: "Glass")?.copy() as? NSSound else { return }   // plusieurs Mac prêts ensemble : un seul son
        isPlaying = true
        let speakers = builtInSpeakers(), volume = speakers.flatMap { get($0, volumeKey, Float32(0)) }, mute = speakers.flatMap { get($0, muteKey, UInt32(0)) }
        if let speakers, let uid = get(speakers, kAudioDevicePropertyDeviceUID, "" as CFString, scope: kAudioObjectPropertyScopeGlobal) {
            sound.playbackDeviceIdentifier = uid as String
            set(speakers, volumeKey, level)
            set(speakers, muteKey, UInt32(0))
        }
        sound.play()
        Task {
            try? await Task.sleep(for: .seconds(sound.duration + 0.2))
            isPlaying = false
            // Changé entre-temps au clavier : on garde le nouveau réglage.
            guard let speakers, let volume, let now = get(speakers, volumeKey, Float32(0)), abs(now - level) < 0.02 else { return }
            set(speakers, volumeKey, volume)
            if let mute { set(speakers, muteKey, mute) }
        }
    }

    // MARK: Réglages des haut-parleurs (CoreAudio)

    private static let volumeKey = kAudioHardwareServiceDeviceProperty_VirtualMainVolume, muteKey = kAudioDevicePropertyMute
    private static let internalSpeaker: UInt32 = 0x6973_706B   // « ispk » ; un casque branché sur la prise est « hdpn »

    private static func builtInSpeakers() -> AudioObjectID? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        let system = AudioObjectID(kAudioObjectSystemObject)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(system, &address, 0, nil, &size) == noErr else { return nil }
        var devices = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &devices) == noErr else { return nil }
        return devices.first { get($0, kAudioDevicePropertyDataSource, UInt32(0)) == internalSpeaker }
    }

    private static func get<T>(_ device: AudioObjectID, _ key: AudioObjectPropertySelector, _ empty: T, scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeOutput) -> T? {
        var address = AudioObjectPropertyAddress(mSelector: key, mScope: scope, mElement: kAudioObjectPropertyElementMain)
        var value = empty, size = UInt32(MemoryLayout<T>.size)
        return AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value) == noErr ? value : nil
    }

    private static func set<T>(_ device: AudioObjectID, _ key: AudioObjectPropertySelector, _ value: T) {
        var address = AudioObjectPropertyAddress(mSelector: key, mScope: kAudioObjectPropertyScopeOutput, mElement: kAudioObjectPropertyElementMain)
        var value = value
        AudioObjectSetPropertyData(device, &address, 0, nil, UInt32(MemoryLayout<T>.size), &value)
    }
}
