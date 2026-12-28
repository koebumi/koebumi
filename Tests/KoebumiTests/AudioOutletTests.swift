import CoreAudio
import Testing
@testable import Koebumi

@Suite struct AudioOutletTests {
    private static let speaker: UInt32 = 0x6973_706B
    private static func outlet(_ device: AudioObjectID = 1, _ transport: UInt32? = kAudioDeviceTransportTypeBluetooth, source: UInt32? = nil, isHeadphoneDevice: Bool = false,
                               latency: TimeInterval? = 0.03, volume: Float? = 0.5, isMuted: Bool = false) -> AudioOutlet {
        AudioOutlet(device: device, transport: transport, source: source, isHeadphoneDevice: isHeadphoneDevice, latency: latency, volume: volume, isMuted: isMuted)
    }

    @Test func onlyOutletsThatMayBeEarphonesAreAccepted() {
        let builtIn = kAudioDeviceTransportTypeBuiltIn
        #expect(Self.outlet(1, builtIn, source: AudioOutlet.headphones).mayBeEarphones)
        #expect(Self.outlet(1, builtIn, isHeadphoneDevice: true).mayBeEarphones, "別の装置として出る外付けのイヤホン")
        #expect(!Self.outlet(1, builtIn, source: Self.speaker).mayBeEarphones)
        #expect(!Self.outlet(1, builtIn).mayBeEarphones, "端子が読めない")
        for transport in [kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE, kAudioDeviceTransportTypeUSB] {
            #expect(Self.outlet(1, transport).mayBeEarphones)
        }
        for transport in [nil, kAudioDeviceTransportTypeUnknown, kAudioDeviceTransportTypeHDMI, kAudioDeviceTransportTypeDisplayPort, kAudioDeviceTransportTypeThunderbolt,
                          kAudioDeviceTransportTypeAirPlay, kAudioDeviceTransportTypeVirtual, kAudioDeviceTransportTypeAggregate] {
            #expect(!Self.outlet(1, transport).mayBeEarphones, "\(String(describing: transport))")
        }
        #expect(Self.outlet(latency: 0.5).mayBeEarphones)
        #expect(!Self.outlet(latency: 0.51).mayBeEarphones && !Self.outlet(latency: nil).mayBeEarphones)
    }

    @Test func whatWasMeasuredIsForgottenWhenMoreSoundMayReachTheMicrophone() {
        let old = [Self.outlet()]
        func hasChanged(_ new: AudioOutlet...) -> Bool { AudioOutlet.hasChanged(from: old, to: new) }
        #expect(!hasChanged(old[0]))
        #expect(!hasChanged(Self.outlet(volume: 0.4)) && !hasChanged(Self.outlet(isMuted: true)), "静かになった")
        #expect(hasChanged(Self.outlet(volume: 0.51)))
        #expect(hasChanged(Self.outlet(volume: nil)))
        #expect(AudioOutlet.hasChanged(from: [Self.outlet(isMuted: true)], to: old), "消音が外れた")
        #expect(hasChanged(Self.outlet(2)) && hasChanged(old[0], Self.outlet(2)) && hasChanged())
        #expect(hasChanged(Self.outlet(source: Self.speaker)))
        #expect(hasChanged(Self.outlet(latency: 0.6)))
        #expect(!hasChanged(Self.outlet(latency: 0.04)))
        #expect(!AudioOutlet.hasChanged(from: [Self.outlet(volume: nil)], to: [Self.outlet(volume: nil)]), "音量のない装置")
    }
}
