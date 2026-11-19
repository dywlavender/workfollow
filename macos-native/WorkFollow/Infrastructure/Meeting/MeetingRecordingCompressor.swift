import AVFoundation
import AudioToolbox
import Foundation

/// 停录后把 PCM caf 转码为 AAC m4a（语音 64kbps/声道，体积约 1/20）。
/// 录音期间仍写 PCM：进程崩溃时已写部分可播，且当前分段可边写边读；
/// m4a 的 moov 要到关闭才落盘，不能承担会话中的存储。
enum MeetingRecordingCompressor {
    static func compress(source: URL, target: URL) throws {
        let reader = try AVAudioFile(forReading: source, commonFormat: .pcmFormatFloat32, interleaved: false)
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: reader.fileFormat.sampleRate,
            AVNumberOfChannelsKey: reader.fileFormat.channelCount,
            AVEncoderBitRatePerChannelKey: 64_000,
        ]
        let writer = try AVAudioFile(forWriting: target, settings: settings,
                                     commonFormat: .pcmFormatFloat32, interleaved: false)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: reader.processingFormat, frameCapacity: 4096) else {
            throw CocoaError(.coderInvalidValue)
        }
        // 处理格式与文件格式不一致时，EOF 处再 read 会抛 eofErr，用 length 守边界。
        while reader.framePosition < reader.length {
            try reader.read(into: buffer)
            if buffer.frameLength == 0 { break }
            try writer.write(from: buffer)
        }
    }
}