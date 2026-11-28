import AVFoundation
import Foundation
import ScreenCaptureKit

final class SystemAudioCapture: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    /// Called at most once per `start`, from any thread, when capture stops writing audio
    /// unexpectedly (the stream died, or the file writer failed).
    var onInterrupted: (@Sendable (Error) -> Void)?

    private let reporter = InterruptionReporter()
    private var stream: SCStream?
    private var writer: AVAssetWriter?
    private var input: AVAssetWriterInput?
    private var sessionStarted = false
    /// Presentation time of the first sample written: the system track's zero.
    private var firstSampleTime: CMTime?
    private let queue = DispatchQueue(label: "com.wcoetzee.hearsay.systemaudio")
    private let levels: AudioLevelSink

    init(levels: AudioLevelSink) {
        self.levels = levels
        super.init()
    }

    func start(writingTo url: URL, targetBundleID: String?) async throws {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        guard let display = content.displays.first else {
            throw CaptureError.noDisplay
        }

        let filter: SCContentFilter
        if let targetBundleID,
            let app = content.applications.first(where: { $0.bundleIdentifier == targetBundleID })
        {
            filter = SCContentFilter(display: display, including: [app], exceptingWindows: [])
        } else {
            filter = SCContentFilter(display: display, excludingApplications: [], exceptingWindows: [])
        }

        let config = SCStreamConfiguration()
        config.capturesAudio = true
        config.excludesCurrentProcessAudio = true
        config.sampleRate = 48_000
        config.channelCount = 2
        config.width = 2
        config.height = 2
        config.minimumFrameInterval = CMTime(value: 1, timescale: 1)

        let writer = try AVAssetWriter(outputURL: url, fileType: .m4a)
        // An unfragmented m4a has no index until `finishWriting`, so a crash mid-call
        // would leave it unreadable. Fragments keep everything up to the last one playable.
        writer.movieFragmentInterval = CMTime(seconds: 10, preferredTimescale: 600)
        let input = AVAssetWriterInput(
            mediaType: .audio,
            outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: 2,
                AVEncoderBitRateKey: 128_000,
            ])
        input.expectsMediaDataInRealTime = true
        guard writer.canAdd(input) else { throw CaptureError.writerSetupFailed }
        writer.add(input)
        self.writer = writer
        self.input = input
        self.sessionStarted = false
        self.firstSampleTime = nil
        reporter.arm(onInterrupted)

        let stream = SCStream(filter: filter, configuration: config, delegate: self)
        try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: queue)
        self.stream = stream
        try await stream.startCapture()
    }

    /// Stops capture and finalizes the file. Returns the host-clock time, in seconds, of
    /// the track's first sample, or `nil` when no audio was written.
    @discardableResult
    func stop() async -> TimeInterval? {
        reporter.arm(nil)
        if let stream {
            try? await stream.stopCapture()
            self.stream = nil
        }

        return await withCheckedContinuation { continuation in
            queue.async {
                // Hand the writer off before finishing it, so the next `start` never shares
                // state with a stop that is still finalizing.
                let writer = self.writer
                let firstSample = self.firstSampleTime.map(CMTimeGetSeconds)
                self.input?.markAsFinished()
                self.writer = nil
                self.input = nil
                self.sessionStarted = false
                self.firstSampleTime = nil

                guard let writer, writer.status == .writing else {
                    continuation.resume(returning: firstSample)
                    return
                }
                // Finishing and the timeout both call `finish`; whichever comes first resumes.
                let finalizing = Finalizing(writer)
                let finish: @Sendable () -> Void = {
                    guard !finalizing.resumed else { return }
                    finalizing.resumed = true
                    continuation.resume(returning: firstSample)
                }
                writer.finishWriting { self.queue.async(execute: finish) }
                self.queue.asyncAfter(deadline: .now() + 8, execute: finish)
            }
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .audio, CMSampleBufferDataIsReady(sampleBuffer) else { return }
        levels.submitSystem(AudioLevel.level(of: sampleBuffer))

        guard let writer, let input else { return }

        if writer.status == .unknown, writer.startWriting() {
            let start = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
            writer.startSession(atSourceTime: start)
            firstSampleTime = start
            sessionStarted = true
        }
        if writer.status == .failed {
            reporter.report(writer.error ?? CaptureError.writerFailed)
            return
        }

        guard sessionStarted, writer.status == .writing, input.isReadyForMoreMediaData else { return }
        input.append(sampleBuffer)
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        NSLog("SystemAudioCapture stopped with error: \(error.localizedDescription)")
        reporter.report(error)
    }

    /// One stop's finalization: keeps its writer alive until `finishWriting` calls back,
    /// and remembers whether that stop has resumed. Owned by one stop, so a timeout left
    /// over from an earlier stop can never resume or clear the next one. Only touched on
    /// `queue`.
    private final class Finalizing: @unchecked Sendable {
        let writer: AVAssetWriter
        var resumed = false

        init(_ writer: AVAssetWriter) {
            self.writer = writer
        }
    }

    enum CaptureError: LocalizedError {
        case noDisplay
        case writerSetupFailed
        case writerFailed

        var errorDescription: String? {
            switch self {
            case .noDisplay: return "No display available for system audio capture."
            case .writerSetupFailed: return "Could not set up the audio file writer."
            case .writerFailed: return "The audio file writer failed."
            }
        }
    }
}
