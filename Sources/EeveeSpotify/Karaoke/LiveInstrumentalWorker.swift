import EeveeSpotifyC
import Foundation
import UIKit

@available(iOS 16.0, *)
final class LiveInstrumentalWorker {
    private let queue = DispatchQueue(label: "com.eevee.instrumental", qos: .userInitiated)
    private var timer: DispatchSourceTimer?
    private var model: InstrumentalModel?
    private var stream: InstrumentalStreamBuffer?
    private var generation: UInt32 = 0
    private let activityLock = NSLock()
    private var foregroundEpoch: UInt?
    private var activityEpoch: UInt = 0
    private var activityObservers: [NSObjectProtocol] = []

    func start(url: URL, mode: InstrumentalMode, computeMode: InstrumentalComputeMode, completion: @escaping (Bool) -> Void) {
        observeAppActivity()
        queue.async {
            do {
                let model = try InstrumentalModel(url: url, mode: mode, computeMode: computeMode,
                                                  gpuEpoch: self.currentGPUEpoch())
                try model.prepareForPlayback(gpuEpoch: self.currentGPUEpoch)
                self.model = model
                self.generation = 0
                let enabled = mode == .melBand ? EeveeInstrumentalEnableMelBand() : EeveeInstrumentalEnable()
                if !enabled {
                    self.model = nil
                    completion(false)
                    return
                }
                let timer = DispatchSource.makeTimerSource(queue: self.queue)
                timer.schedule(deadline: .now(), repeating: .milliseconds(35), leeway: .milliseconds(5))
                timer.setEventHandler { [weak self] in
                    guard let self = self else { return }
                    autoreleasepool { self.process() }
                }
                self.timer = timer
                timer.resume()
                completion(true)
            } catch {
                self.stopOnQueue()
                completion(false)
            }
        }
    }

    private func observeAppActivity() {
        guard activityObservers.isEmpty else { return }
        let center = NotificationCenter.default
        activityObservers = [
            center.addObserver(forName: UIApplication.willResignActiveNotification,
                               object: nil, queue: .main) { [weak self] _ in
                self?.setForeground(false)
            },
            center.addObserver(forName: UIApplication.didEnterBackgroundNotification,
                               object: nil, queue: .main) { [weak self] _ in
                self?.setForeground(false)
            },
            center.addObserver(forName: UIApplication.didBecomeActiveNotification,
                               object: nil, queue: .main) { [weak self] _ in
                self?.setForeground(true)
            }
        ]
        setForeground(UIApplication.shared.applicationState == .active)
    }

    deinit {
        for observer in activityObservers { NotificationCenter.default.removeObserver(observer) }
    }

    private func setForeground(_ active: Bool) {
        activityLock.lock()
        activityEpoch &+= 1
        foregroundEpoch = active ? activityEpoch : nil
        activityLock.unlock()
        EeveeInstrumentalSetAppActive(active)
    }

    private func currentGPUEpoch() -> UInt? {
        activityLock.lock()
        defer { activityLock.unlock() }
        return foregroundEpoch
    }

    func stop() {
        EeveeInstrumentalDisable()
        queue.async { self.stopOnQueue() }
    }

    private func stopOnQueue() {
        timer?.cancel()
        timer = nil
        stream = nil
        model = nil
    }

    private func process() {
        let source = EeveeInstrumentalCurrentStream()
        guard source.generation != 0, let model = model else { return }
        if source.generation != generation {
            stream = InstrumentalStreamBuffer(sampleRate: Int(source.sampleRate), window: model.window, hop: model.hop)
            generation = source.generation
        }
        let thermal = ProcessInfo.processInfo.thermalState
        stream?.process(generation: generation, useModel: thermal != .serious && thermal != .critical) { audio in
            return try? model.separate(audio, gpuEpoch: self.currentGPUEpoch)
        }
    }
}

@available(iOS 16.0, *)
private final class InstrumentalStreamBuffer {
    private let modelWindow: Int
    private let frameCount: Int
    private let hop: Int
    private let toModel: InstrumentalResampler
    private let fromModel: InstrumentalResampler
    private var input: [EeveeStereoFrame]
    private var count = 0
    private var position: UInt64 = 0
    private var pending: [EeveeStereoFrame] = []
    private var output: [EeveeStereoFrame] = []
    private var written = 0

    init(sampleRate: Int, window: Int, hop: Int) {
        let modelRate = InstrumentalModel.sampleRate
        modelWindow = window
        frameCount = (window * sampleRate + modelRate - 1) / modelRate
        self.hop = hop * sampleRate / modelRate
        toModel = InstrumentalResampler(from: sampleRate, to: modelRate)
        fromModel = InstrumentalResampler(from: modelRate, to: sampleRate)
        input = Array(repeating: EeveeStereoFrame(left: 0, right: 0), count: frameCount)
    }

    func process(generation: UInt32, useModel: Bool, separate: ([[Float]]) -> [[Float]]?) {
        if written < output.count {
            flush(generation)
            return
        }

        let appended = input.withUnsafeMutableBufferPointer { buffer in
            EeveeInstrumentalRead(generation, buffer.baseAddress! + count, UInt32(frameCount - count))
        }
        count += Int(appended)
        guard count == frameCount else { return }

        let stems: [[Float]]?
        if useModel {
            let frames = toModel.convert(input, count: modelWindow)
            stems = separate([frames.map(\.left), frames.map(\.right)])
        } else {
            stems = nil
        }
        let overlap = frameCount - hop
        if let stems {
            let wet = zip(stems[0], stems[1]).map { EeveeStereoFrame(left: $0.0, right: $0.1) }
            output = fromModel.convert(wet, count: frameCount)
            for i in pending.indices {
                let mix = Float(i + 1) / Float(overlap + 1)
                output[i].left = pending[i].left * (1 - mix) + output[i].left * mix
                output[i].right = pending[i].right * (1 - mix) + output[i].right * mix
            }
            pending = Array(output[hop...])
            output.removeLast(overlap)
        } else {
            // Crossfades between model windows may only use separated audio.
            pending.removeAll(keepingCapacity: true)
            output.removeAll(keepingCapacity: true)
        }
        input.replaceSubrange(0..<overlap, with: Array(input[hop...]))
        count = overlap
        written = 0
        if stems != nil { flush(generation) }
        else { position += UInt64(hop) }
    }

    private func flush(_ generation: UInt32) {
        let sent = output.withUnsafeBufferPointer { buffer in
            EeveeInstrumentalWrite(generation, buffer.baseAddress! + written,
                                    UInt32(output.count - written), position)
        }
        position += UInt64(sent)
        written += Int(sent)
    }
}

// The two supported rates have a repeating rational phase. A windowed sinc
// filter avoids sending aliased high frequencies to the model at 48 kHz.
private struct InstrumentalResampler {
    private let numerator: Int
    private let denominator: Int
    private let kernels: [[Float]]
    private let radius = 16

    init(from: Int, to: Int) {
        let unit = from == to ? from : 300
        numerator = from / unit
        denominator = to / unit
        let radius = 16
        let cutoff = min(1, Double(to) / Double(from))
        kernels = from == to ? [] : (0..<(to / unit)).map { phase in
            let weights = (-radius + 1...radius).map { tap -> Double in
                let distance = Double(tap) - Double(phase) / Double(to / unit)
                let argument = Double.pi * distance * cutoff
                let sinc = argument == 0 ? 1 : sin(argument) / argument
                return abs(distance) < Double(radius)
                    ? sinc * (0.5 + 0.5 * cos(Double.pi * distance / Double(radius))) : 0
            }
            let sum = weights.reduce(0, +)
            return weights.map { Float($0 / sum) }
        }
    }

    func convert(_ input: [EeveeStereoFrame], count: Int) -> [EeveeStereoFrame] {
        guard !kernels.isEmpty else { return input }
        return (0..<count).map { index in
            let phase = index * numerator
            let start = phase / denominator - radius + 1
            let kernel = kernels[phase % denominator]
            var frame = EeveeStereoFrame(left: 0, right: 0)
            for tap in kernel.indices {
                let sample = input[min(input.count - 1, max(0, start + tap))]
                frame.left += sample.left * kernel[tap]
                frame.right += sample.right * kernel[tap]
            }
            return frame
        }
    }
}
