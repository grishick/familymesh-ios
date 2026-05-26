import AVFoundation
import Foundation

@MainActor
final class OutgoingCallRingback {
    static let shared = OutgoingCallRingback()

    private var engine: AVAudioEngine?
    private var player: AVAudioPlayerNode?

    private init() {}

    func start() {
        stop(deactivateAudioSession: false)
        do {
            try Self.configureAudioSession()

            let engine = AVAudioEngine()
            let player = AVAudioPlayerNode()
            let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 1)!
            let frameCount = AVAudioFrameCount(format.sampleRate * 6)
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount),
                  let channel = buffer.floatChannelData?[0]
            else { return }
            buffer.frameLength = frameCount

            let toneFrames = Int(format.sampleRate * 2)
            let gain: Float = 0.18
            for i in 0 ..< Int(frameCount) {
                if i < toneFrames {
                    let t = Double(i) / format.sampleRate
                    let sample = sin(2 * .pi * 440 * t) + sin(2 * .pi * 480 * t)
                    channel[i] = Float(sample) * gain
                } else {
                    channel[i] = 0
                }
            }

            engine.attach(player)
            engine.connect(player, to: engine.mainMixerNode, format: format)
            try engine.start()
            player.scheduleBuffer(buffer, at: nil, options: [.loops])
            player.play()
            self.engine = engine
            self.player = player
        } catch {
            stop(deactivateAudioSession: false)
        }
    }

    func stop(deactivateAudioSession: Bool = true) {
        player?.stop()
        engine?.stop()
        player = nil
        engine = nil
        if deactivateAudioSession {
            try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
        }
    }

    static func configureAudioSession() throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(
            .playAndRecord,
            mode: .voiceChat,
            options: [.allowBluetoothHFP, .allowBluetoothA2DP, .defaultToSpeaker]
        )
        try session.setActive(true)
    }
}
