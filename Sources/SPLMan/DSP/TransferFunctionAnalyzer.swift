import Foundation

struct TransferSignalFrame {
    let measurement: [Float]
    let reference: [Float]
    let sampleRate: Double
    let capturedAtUptime: TimeInterval
}

enum TransferFunctionValidity: Equatable {
    case valid
    case waitingForSignal
    case invalidReference
}

/// Band-summed auto- and cross-spectra of one analysis block. Summing them over
/// several blocks (and over the bins of a band) gives the magnitude-squared
/// coherence estimate |Gxy|^2 / (Gxx * Gyy).
struct TransferFunctionSpectralSums: Equatable {
    var referencePower = 0.0
    var measurementPower = 0.0
    var crossReal = 0.0
    var crossImaginary = 0.0

    var coherence: Double {
        let denominator = referencePower * measurementPower
        guard denominator > 1e-300, denominator.isFinite else { return 0 }
        let value = (crossReal * crossReal + crossImaginary * crossImaginary) / denominator
        return value.isFinite ? min(1, max(0, value)) : 0
    }
}

struct TransferFunctionPoint: Equatable {
    let frequency: Double
    let magnitudeDB: Double
    /// Magnitude-squared coherence in 0...1 (1 = fully coherent).
    let coherence: Double
    let spectralSums: TransferFunctionSpectralSums?

    init(
        frequency: Double,
        magnitudeDB: Double,
        coherence: Double = 1,
        spectralSums: TransferFunctionSpectralSums? = nil
    ) {
        self.frequency = frequency
        self.magnitudeDB = magnitudeDB
        self.coherence = coherence
        self.spectralSums = spectralSums
    }
}

struct TransferFunctionCurve: Equatable {
    let points: [TransferFunctionPoint]
    let frequencyScale: SpectrogramFrequencyScale
    let delaySeconds: Double
    let displayLowerDB: Double
    let displayUpperDB: Double
    let capturedAtUptime: TimeInterval
}

struct TransferFunctionAnalysis: Equatable {
    let validity: TransferFunctionValidity
    let curve: TransferFunctionCurve?
}

enum TransferFunctionDSP {
    static let minimumReferenceRMSDBFS = -70.0
    static let cyclesInWindow = 6.0
    static let minimumWindowDuration = 0.004
    static let automaticGainFrequencyRange = 500.0...4_000.0
    static let automaticGainSmoothingTimeConstant: TimeInterval = 1
    /// Analysis grid of the transfer function. It is at least as fine as the
    /// finest selectable smoothing, so the smoothing, not the grid, sets the
    /// displayed resolution.
    static let gridBandsPerOctave = 48
    private static let preferredMaximumWindowDuration = 0.120
    private static let preferredMaximumDelayDuration = 0.100
    private static let preWindowDuration = 0.002
    private static let delayPreferenceRadius: TimeInterval = 0.001
    private static let minimumPreferredPeakRatio = 0.5
    private static let minimumDelayPeakMagnitude = 0.04
    private static let minimumNormalizedCorrelation = 0.05

    // Tracking window ("FDW sledující maximum"). The per-band arrival time
    // t*(f) is the maximum of the band envelope of the impulse response.
    /// Bands per octave of the coarse grid on which t*(f) is estimated before
    /// it is interpolated onto the analysis grid.
    static let trackingBandsPerOctave = 12
    /// Minimum backward reach of the arrival search before the aligned IR
    /// peak. The backward search otherwise mirrors the forward one, so energy
    /// that arrives before the aligned (usually high-frequency) arrival, for
    /// example from a low-frequency box placed closer, can be tracked.
    /// Negative times cannot be room reflections.
    static let trackingPreSearchDuration: TimeInterval = 0.001
    /// The arrival search reaches this many periods of the band frequency on
    /// either side of the aligned IR peak, so at high frequencies it cannot
    /// jump onto room reflections that the short window is meant to exclude.
    static let trackingSearchCycles = 3.0
    /// Absolute limit of the arrival search on either side (subwoofer and
    /// crossover group delay, not room reflections).
    static let maximumTrackedDelay: TimeInterval = 0.030
    /// Coarse points in the median filter that rejects isolated outliers.
    static let trackingMedianWidth = 5
    /// Largest change of t*(f) between neighbouring coarse points, in periods
    /// of the lower of the two frequencies.
    static let trackingMaximumStepCycles = 1.0
    /// Bands whose mean power is below this fraction of the strongest band
    /// carry no usable energy (for example outside the reference band); their
    /// t*(f) is interpolated from the usable neighbours instead.
    static let trackingMinimumRelativeBandPower = 1e-6
    /// Band-envelope samples per window length L and per search interval;
    /// the finer of the two sets how far the envelope is decimated before
    /// its maximum is searched.
    private static let trackingEnvelopeSamplesPerWindow = 16.0
    private static let trackingEnvelopeSamplesPerSearch = 8.0
    /// Fewest cycles in the tracking window (and its estimator band).
    static let trackingMinimumWindowCycles = 3.0
    /// Shortest tracking window. The fixed window's 4 ms floor dominates
    /// above about 1.5 kHz, where it cannot keep early reflections out.
    static let trackingMinimumWindowDuration: TimeInterval = 0.001

    static func analysisFrameCount(sampleRate: Double) -> Int {
        guard sampleRate > 0 else { return SpectrogramAnalyzer.fftSize }
        let requiredDuration = max(
            preferredMaximumDelayDuration + preferredMaximumWindowDuration
                + preWindowDuration,
            2 * (preferredMaximumWindowDuration + preWindowDuration)
        )
        let requiredSamples = max(
            SpectrogramAnalyzer.fftSize,
            Int(ceil(sampleRate * requiredDuration))
        )
        var frameCount = 1
        while frameCount < requiredSamples { frameCount <<= 1 }
        return frameCount
    }

    static func gridFrequencies(for scale: SpectrogramFrequencyScale) -> [Double] {
        SpectrogramAnalyzer.bandCenterFrequencies(
            for: scale,
            bandsPerOctave: gridBandsPerOctave
        )
    }

    /// Cycles in the frequency-dependent impulse-response window. A finer
    /// smoothing needs a longer window to resolve its bands; coarser
    /// smoothings keep the original six-cycle window that suppresses late
    /// reflections.
    static func windowCycles(for smoothing: TransferFunctionSmoothing) -> Double {
        max(cyclesInWindow, Double(smoothing.bandsPerOctave))
    }

    /// Cycles of the window for `windowType`. The tracking window follows the
    /// band's arrival, so it can be half as long as the fixed one (at least
    /// `trackingMinimumWindowCycles`) and lets fewer reflections in. The same
    /// value sets the bandwidth of its arrival estimator.
    static func windowCycles(
        for smoothing: TransferFunctionSmoothing,
        windowType: TransferFunctionWindowType
    ) -> Double {
        switch windowType {
        case .fixed:
            windowCycles(for: smoothing)
        case .tracking:
            max(trackingMinimumWindowCycles, Double(smoothing.bandsPerOctave) / 2)
        }
    }

    /// Shortest window for `windowType`.
    static func shortestWindowDuration(
        for windowType: TransferFunctionWindowType
    ) -> TimeInterval {
        switch windowType {
        case .fixed: minimumWindowDuration
        case .tracking: trackingMinimumWindowDuration
        }
    }

    static func windowDuration(
        for frequency: Double,
        sampleRate: Double,
        frameCount: Int = SpectrogramAnalyzer.fftSize,
        cycles: Double = TransferFunctionDSP.cyclesInWindow,
        minimumDuration: TimeInterval = TransferFunctionDSP.minimumWindowDuration
    ) -> TimeInterval {
        guard frequency > 0, sampleRate > 0, frameCount > 2, cycles > 0 else { return 0 }
        let requestedDuration = min(
            preferredMaximumWindowDuration,
            max(minimumDuration, cycles / frequency)
        )
        let maximumRepresentableDuration = Double(frameCount / 2 - 1) / sampleRate
        return min(requestedDuration, maximumRepresentableDuration)
    }

    static func maximumDetectableDelay(
        sampleRate: Double,
        frameCount: Int = SpectrogramAnalyzer.fftSize
    ) -> TimeInterval {
        guard sampleRate > 0, frameCount > 2 else { return 0 }
        return min(
            preferredMaximumDelayDuration,
            Double(frameCount / 2 - 1) / sampleRate
        )
    }

    static func framesAreContinuous(
        expectedNextUptime: TimeInterval,
        nextUptime: TimeInterval,
        sampleRate: Double
    ) -> Bool {
        guard sampleRate > 0 else { return false }
        return abs(expectedNextUptime - nextUptime)
            <= max(2 / sampleRate, 0.000_001)
    }

    static func analyze(
        frame: TransferSignalFrame,
        range: SpectrogramFrequencyRange,
        preferredDelaySamples: Double? = nil,
        smoothing: TransferFunctionSmoothing = .default,
        windowType: TransferFunctionWindowType = .default
    ) -> TransferFunctionAnalysis {
        let count = frame.measurement.count
        guard count >= SpectrogramAnalyzer.fftSize,
              count.nonzeroBitCount == 1,
              frame.reference.count == count,
              frame.sampleRate > 0,
              let scale = SpectrogramFrequencyScale(
                  sampleRate: frame.sampleRate,
                  frameCount: count,
                  range: range
              ) else {
            return TransferFunctionAnalysis(validity: .waitingForSignal, curve: nil)
        }

        var referenceEnergy = 0.0
        for sample in frame.reference {
            let value = Double(sample)
            referenceEnergy += value * value
        }
        let referenceRMS = sqrt(referenceEnergy / Double(count))
        let referenceRMSDBFS = 20 * log10(max(referenceRMS, 1e-20))
        guard referenceRMSDBFS >= minimumReferenceRMSDBFS else {
            return TransferFunctionAnalysis(validity: .invalidReference, curve: nil)
        }

        var referenceReal = [Double](repeating: 0, count: count)
        var referenceImaginary = [Double](repeating: 0, count: count)
        var measurementReal = [Double](repeating: 0, count: count)
        var measurementImaginary = [Double](repeating: 0, count: count)
        let denominator = Double(count - 1)
        for index in 0..<count {
            let window = 0.5 - 0.5 * cos(2 * .pi * Double(index) / denominator)
            referenceReal[index] = Double(frame.reference[index]) * window
            measurementReal[index] = Double(frame.measurement[index]) * window
        }
        fft(real: &referenceReal, imaginary: &referenceImaginary, inverse: false)
        fft(real: &measurementReal, imaginary: &measurementImaginary, inverse: false)

        var correlationReal = [Double](repeating: 0, count: count)
        var correlationImaginary = [Double](repeating: 0, count: count)
        for bin in 0..<count {
            let real = measurementReal[bin] * referenceReal[bin]
                + measurementImaginary[bin] * referenceImaginary[bin]
            let imaginary = measurementImaginary[bin] * referenceReal[bin]
                - measurementReal[bin] * referenceImaginary[bin]
            let magnitude = hypot(real, imaginary)
            if magnitude > 1e-20 {
                correlationReal[bin] = real / magnitude
                correlationImaginary[bin] = imaginary / magnitude
            }
        }
        fft(real: &correlationReal, imaginary: &correlationImaginary, inverse: true)

        let maximumLag = Int((maximumDetectableDelay(
            sampleRate: frame.sampleRate,
            frameCount: count
        ) * frame.sampleRate).rounded(.down))
        var peakIndex = 0
        var peakMagnitude = 0.0
        var selectedNormalizedCorrelation: Double?
        if maximumLag > 0 {
            for index in 0...maximumLag {
                let magnitude = abs(correlationReal[index])
                if magnitude > peakMagnitude {
                    peakMagnitude = magnitude
                    peakIndex = index
                }
            }
            for index in (count - maximumLag)..<count {
                let magnitude = abs(correlationReal[index])
                if magnitude > peakMagnitude {
                    peakMagnitude = magnitude
                    peakIndex = index
                }
            }
        }
        if let preferredDelaySamples,
           preferredDelaySamples.isFinite {
            let preferenceRadius = max(
                2,
                Int((frame.sampleRate * delayPreferenceRadius).rounded())
            )
            let preferredCenter = Int(preferredDelaySamples.rounded())
            let lowerPreferredLag = max(-maximumLag, preferredCenter - preferenceRadius)
            let upperPreferredLag = min(maximumLag, preferredCenter + preferenceRadius)
            var preferredPeakIndex: Int?
            var preferredPeakMagnitude = 0.0
            if lowerPreferredLag <= upperPreferredLag {
                for lag in lowerPreferredLag...upperPreferredLag {
                    let index = lag >= 0 ? lag : count + lag
                    let magnitude = abs(correlationReal[index])
                    if magnitude > preferredPeakMagnitude {
                        preferredPeakMagnitude = magnitude
                        preferredPeakIndex = index
                    }
                }
            }
            if let preferredPeakIndex,
               preferredPeakMagnitude >= minimumDelayPeakMagnitude,
               preferredPeakMagnitude >= minimumPreferredPeakRatio * peakMagnitude {
                let preferredDelay = preferredPeakIndex <= maximumLag
                    ? preferredPeakIndex
                    : preferredPeakIndex - count
                let preferredCorrelation = normalizedCorrelation(
                    measurement: frame.measurement,
                    reference: frame.reference,
                    delay: preferredDelay
                )
                if preferredCorrelation >= minimumNormalizedCorrelation {
                    peakIndex = preferredPeakIndex
                    peakMagnitude = preferredPeakMagnitude
                    selectedNormalizedCorrelation = preferredCorrelation
                }
            }
        }
        guard peakMagnitude >= minimumDelayPeakMagnitude else {
            return TransferFunctionAnalysis(validity: .invalidReference, curve: nil)
        }

        let detectedDelay = peakIndex <= maximumLag
            ? Double(peakIndex)
            : Double(peakIndex - count)
        let delayCorrelation = selectedNormalizedCorrelation ?? normalizedCorrelation(
            measurement: frame.measurement,
            reference: frame.reference,
            delay: Int(detectedDelay.rounded())
        )
        guard delayCorrelation >= minimumNormalizedCorrelation else {
            return TransferFunctionAnalysis(validity: .invalidReference, curve: nil)
        }
        let delaySamples = detectedDelay
        let integerDelay = Int(delaySamples.rounded())
        let measurementStart = max(0, integerDelay)
        let referenceStart = max(0, -integerDelay)
        let alignedCount = min(
            count - measurementStart,
            count - referenceStart
        )
        guard alignedCount >= SpectrogramAnalyzer.fftSize else {
            return TransferFunctionAnalysis(validity: .invalidReference, curve: nil)
        }

        for index in 0..<count {
            referenceReal[index] = 0
            referenceImaginary[index] = 0
            measurementReal[index] = 0
            measurementImaginary[index] = 0
        }
        let alignedWindowDenominator = Double(alignedCount - 1)
        for index in 0..<alignedCount {
            let window = 0.5
                - 0.5 * cos(2 * .pi * Double(index) / alignedWindowDenominator)
            referenceReal[index] = Double(frame.reference[referenceStart + index]) * window
            measurementReal[index] = Double(frame.measurement[measurementStart + index]) * window
        }
        fft(real: &referenceReal, imaginary: &referenceImaginary, inverse: false)
        fft(real: &measurementReal, imaginary: &measurementImaginary, inverse: false)

        var maximumReferencePower = 0.0
        for bin in 1..<(count / 2) {
            maximumReferencePower = max(
                maximumReferencePower,
                referenceReal[bin] * referenceReal[bin]
                    + referenceImaginary[bin] * referenceImaginary[bin]
            )
        }
        guard maximumReferencePower > 1e-16 else {
            return TransferFunctionAnalysis(validity: .invalidReference, curve: nil)
        }

        let regularization = maximumReferencePower * 1e-8
        let usableReferencePower = maximumReferencePower * 1e-5
        var transferReal = [Double](repeating: 0, count: count)
        var transferImaginary = [Double](repeating: 0, count: count)
        var validBins = [Bool](repeating: false, count: count / 2 + 1)
        for bin in 0...count / 2 {
            let referencePower = referenceReal[bin] * referenceReal[bin]
                + referenceImaginary[bin] * referenceImaginary[bin]
            guard referencePower >= usableReferencePower else { continue }
            let crossReal = measurementReal[bin] * referenceReal[bin]
                + measurementImaginary[bin] * referenceImaginary[bin]
            let crossImaginary = measurementImaginary[bin] * referenceReal[bin]
                - measurementReal[bin] * referenceImaginary[bin]
            let transferBinReal = crossReal / (referencePower + regularization)
            let transferBinImaginary = crossImaginary / (referencePower + regularization)
            transferReal[bin] = transferBinReal
            transferImaginary[bin] = transferBinImaginary
            validBins[bin] = true
            if bin > 0, bin < count / 2 {
                transferReal[count - bin] = transferBinReal
                transferImaginary[count - bin] = -transferBinImaginary
            }
        }
        fft(real: &transferReal, imaginary: &transferImaginary, inverse: true)

        let frequencies = gridFrequencies(for: scale)
        let cycles = windowCycles(for: smoothing, windowType: windowType)
        let minimumDuration = shortestWindowDuration(for: windowType)
        let trackedArrivals: [TimeInterval]? = windowType == .tracking
            ? trackedArrivalTimes(
                impulseResponse: transferReal,
                frequencies: frequencies,
                sampleRate: frame.sampleRate,
                cycles: cycles,
                validBins: validBins,
                minimumWindowDuration: minimumDuration
            )
            : nil
        let binWidth = frame.sampleRate / Double(count)
        var points: [TransferFunctionPoint] = []
        points.reserveCapacity(frequencies.count)
        for (frequencyIndex, frequency) in frequencies.enumerated() {
            let nearestBin = min(count / 2, max(1, Int((frequency / binWidth).rounded())))
            guard validBins[nearestBin] else { continue }
            let magnitude = gatedMagnitude(
                impulseResponse: transferReal,
                frequency: frequency,
                sampleRate: frame.sampleRate,
                cycles: cycles,
                trackedArrival: trackedArrivals?[frequencyIndex] ?? 0,
                minimumWindowDuration: minimumDuration
            )
            guard magnitude.isFinite, magnitude > 1e-12 else { continue }
            let sums = bandSpectralSums(
                frequency: frequency,
                binWidth: binWidth,
                nearestBin: nearestBin,
                count: count,
                referenceReal: referenceReal,
                referenceImaginary: referenceImaginary,
                measurementReal: measurementReal,
                measurementImaginary: measurementImaginary
            )
            points.append(TransferFunctionPoint(
                frequency: frequency,
                magnitudeDB: 20 * log10(magnitude),
                coherence: sums.coherence,
                spectralSums: sums
            ))
        }
        guard points.count >= max(6, frequencies.count / 3) else {
            return TransferFunctionAnalysis(validity: .invalidReference, curve: nil)
        }

        let displayRange = automaticDisplayRange(points)
        return TransferFunctionAnalysis(
            validity: .valid,
            curve: TransferFunctionCurve(
                points: points,
                frequencyScale: scale,
                delaySeconds: delaySamples / frame.sampleRate,
                displayLowerDB: displayRange.lower,
                displayUpperDB: displayRange.upper,
                capturedAtUptime: frame.capturedAtUptime
            )
        )
    }

    static func automaticDisplayRange(
        _ points: [TransferFunctionPoint]
    ) -> (lower: Double, upper: Double) {
        let automaticGainLevels = points.compactMap { point in
            automaticGainFrequencyRange.contains(point.frequency)
                && point.magnitudeDB.isFinite
                ? point.magnitudeDB
                : nil
        }
        guard let minimum = automaticGainLevels.min(),
              let maximum = automaticGainLevels.max() else {
            return (-12, 12)
        }
        let contentSpan = maximum - minimum
        let span = max(12, contentSpan + 6)
        let center = (minimum + maximum) / 2
        return (center - span / 2, center + span / 2)
    }

    static func smoothedAutomaticDisplayRange(
        current: (lower: Double, upper: Double),
        previous: (lower: Double, upper: Double)?,
        elapsedTime: TimeInterval?
    ) -> (lower: Double, upper: Double) {
        guard current.lower.isFinite,
              current.upper.isFinite,
              current.lower <= current.upper else { return (-12, 12) }
        guard let previous,
              previous.lower.isFinite,
              previous.upper.isFinite,
              previous.lower <= previous.upper,
              let elapsedTime,
              elapsedTime.isFinite,
              elapsedTime > 0 else { return current }

        let currentCenter = current.lower / 2 + current.upper / 2
        let previousCenter = previous.lower / 2 + previous.upper / 2
        let alpha = -expm1(-elapsedTime / automaticGainSmoothingTimeConstant)
        let center = previousCenter + alpha * (currentCenter - previousCenter)
        let halfSpan = (current.upper - current.lower) / 2
        return (center - halfSpan, center + halfSpan)
    }

    /// Fractional-octave smoothing on the analysis grid: each point becomes
    /// the power average of |H|² over a 1/N-octave band centred on it, and its
    /// coherence the average coherence over the same band. Every grid point
    /// covers one grid step, so a band edge falling halfway into a step gets
    /// half weight. Missing points simply drop out of the average.
    static func smoothed(
        _ points: [TransferFunctionPoint],
        smoothing: TransferFunctionSmoothing
    ) -> [TransferFunctionPoint] {
        let stepsPerOctave = Double(gridBandsPerOctave)
        let halfWidth = stepsPerOctave / (2 * Double(smoothing.bandsPerOctave))
        guard halfWidth > 0.5, points.count > 1 else { return points }

        let positions = points.map { log2($0.frequency) * stepsPerOctave }
        let powers = points.map { pow(10, $0.magnitudeDB / 10) }
        var lowerIndex = 0
        var upperIndex = 0
        return points.indices.map { index -> TransferFunctionPoint in
            let center = positions[index]
            while positions[lowerIndex] <= center - halfWidth - 0.5 {
                lowerIndex += 1
            }
            while upperIndex + 1 < points.count,
                  positions[upperIndex + 1] < center + halfWidth + 0.5 {
                upperIndex += 1
            }
            var weightSum = 0.0
            var power = 0.0
            var coherence = 0.0
            for neighbor in lowerIndex...upperIndex {
                let weight = min(
                    1,
                    max(0, halfWidth + 0.5 - abs(positions[neighbor] - center))
                )
                guard weight > 0 else { continue }
                weightSum += weight
                power += weight * powers[neighbor]
                coherence += weight * points[neighbor].coherence
            }
            let averagePower = power / weightSum
            guard weightSum > 0,
                  averagePower > 0,
                  averagePower.isFinite else { return points[index] }
            return TransferFunctionPoint(
                frequency: points[index].frequency,
                magnitudeDB: 10 * log10(averagePower),
                coherence: min(1, max(0, coherence / weightSum)),
                spectralSums: points[index].spectralSums
            )
        }
    }

    private static func bandSpectralSums(
        frequency: Double,
        binWidth: Double,
        nearestBin: Int,
        count: Int,
        referenceReal: [Double],
        referenceImaginary: [Double],
        measurementReal: [Double],
        measurementImaginary: [Double]
    ) -> TransferFunctionSpectralSums {
        let bounds = SpectrogramAnalyzer.nominalSmoothingFrequencyBounds(
            centerFrequency: frequency
        )
        var lowerBin = max(1, Int(ceil(bounds.lower / binWidth)))
        var upperBin = min(count / 2, Int(floor(bounds.upper / binWidth)))
        if lowerBin > upperBin {
            lowerBin = nearestBin
            upperBin = nearestBin
        }
        var sums = TransferFunctionSpectralSums()
        for bin in lowerBin...upperBin {
            let xr = referenceReal[bin]
            let xi = referenceImaginary[bin]
            let yr = measurementReal[bin]
            let yi = measurementImaginary[bin]
            sums.referencePower += xr * xr + xi * xi
            sums.measurementPower += yr * yr + yi * yi
            sums.crossReal += yr * xr + yi * xi
            sums.crossImaginary += yi * xr - yr * xi
        }
        return sums
    }

    private static func normalizedCorrelation(
        measurement: [Float],
        reference: [Float],
        delay: Int
    ) -> Double {
        let measurementStart = max(0, delay)
        let referenceStart = max(0, -delay)
        let pairCount = min(
            measurement.count - measurementStart,
            reference.count - referenceStart
        )
        guard pairCount > 0 else { return 0 }
        var cross = 0.0
        var measurementEnergy = 0.0
        var referenceEnergy = 0.0
        for offset in 0..<pairCount {
            let measured = Double(measurement[measurementStart + offset])
            let reference = Double(reference[referenceStart + offset])
            cross += measured * reference
            measurementEnergy += measured * measured
            referenceEnergy += reference * reference
        }
        let denominator = sqrt(measurementEnergy * referenceEnergy)
        guard denominator > 1e-20 else { return 0 }
        return abs(cross) / denominator
    }

    /// Magnitude of the impulse response at `frequency` through the
    /// frequency-dependent window: a rising half-Hann ending at
    /// min(0, trackedArrival), of length `pre` (or |trackedArrival| when that
    /// is longer and negative), weight 1 up to max(0, trackedArrival) and a
    /// falling half-Hann of length L after it. Index 0 is t = 0; negative
    /// times wrap at the end of the array. With `trackedArrival` = 0 this is
    /// the classic fixed window. The window is not normalised, so a unit
    /// impulse inside the flat part has magnitude 1.
    static func gatedMagnitude(
        impulseResponse: [Double],
        frequency: Double,
        sampleRate: Double,
        cycles: Double = TransferFunctionDSP.cyclesInWindow,
        trackedArrival: TimeInterval = 0,
        minimumWindowDuration minimumDuration: TimeInterval = TransferFunctionDSP.minimumWindowDuration
    ) -> Double {
        let count = impulseResponse.count
        let effectiveWindowDuration = windowDuration(
            for: frequency,
            sampleRate: sampleRate,
            frameCount: count,
            cycles: cycles,
            minimumDuration: minimumDuration
        )
        let postSamples = min(
            count / 2 - 1,
            max(1, Int((effectiveWindowDuration * sampleRate).rounded()))
        )
        let preSamples = min(
            count / 2 - 1,
            max(1, Int((min(preWindowDuration, effectiveWindowDuration / 4) * sampleRate).rounded()))
        )
        // The whole window must stay shorter than the circular IR.
        let maximumPlateauSamples = max(0, count - 1 - preSamples - postSamples)
        let requestedArrivalSamples = trackedArrival.isFinite
            ? (trackedArrival * sampleRate).rounded()
            : 0
        var arrivalSamples = Int(max(
            -Double(maximumPlateauSamples),
            min(Double(maximumPlateauSamples), requestedArrivalSamples)
        ))
        // Energy tracked before t = 0 gets a rising ramp at least as long as
        // its lead, mirroring the long falling ramp after a late arrival. The
        // ramp stays below half the IR and the whole window below its length.
        var rampSamples = preSamples
        if arrivalSamples < 0 {
            let leadSamples = -arrivalSamples
            rampSamples = min(count / 2 - 1, max(preSamples, leadSamples))
            arrivalSamples = -min(
                leadSamples,
                max(0, count - 1 - rampSamples - postSamples)
            )
        }
        let plateauStart = min(0, arrivalSamples)
        let plateauEnd = max(0, arrivalSamples)
        var real = 0.0
        var imaginary = 0.0
        let signalStep = -2 * Double.pi * frequency / sampleRate
        let signalStepReal = cos(signalStep)
        let signalStepImaginary = sin(signalStep)

        var signalReal = cos(signalStep * Double(plateauStart - rampSamples))
        var signalImaginary = sin(signalStep * Double(plateauStart - rampSamples))
        let preWindowStep = Double.pi / Double(rampSamples)
        let preWindowStepReal = cos(preWindowStep)
        let preWindowStepImaginary = sin(preWindowStep)
        var windowReal = 1.0
        var windowImaginary = 0.0
        for offset in (plateauStart - rampSamples)..<plateauStart {
            let weight = 0.5 - 0.5 * windowReal
            let value = impulseResponse[count + offset] * weight
            real += value * signalReal
            imaginary += value * signalImaginary
            advance(
                real: &signalReal,
                imaginary: &signalImaginary,
                stepReal: signalStepReal,
                stepImaginary: signalStepImaginary
            )
            advance(
                real: &windowReal,
                imaginary: &windowImaginary,
                stepReal: preWindowStepReal,
                stepImaginary: preWindowStepImaginary
            )
        }

        for offset in plateauStart..<plateauEnd {
            let value = impulseResponse[offset < 0 ? count + offset : offset]
            real += value * signalReal
            imaginary += value * signalImaginary
            advance(
                real: &signalReal,
                imaginary: &signalImaginary,
                stepReal: signalStepReal,
                stepImaginary: signalStepImaginary
            )
        }

        let postWindowStep = Double.pi / Double(postSamples)
        let postWindowStepReal = cos(postWindowStep)
        let postWindowStepImaginary = sin(postWindowStep)
        windowReal = 1
        windowImaginary = 0
        for offset in plateauEnd...(plateauEnd + postSamples) {
            let weight = 0.5 + 0.5 * windowReal
            let value = impulseResponse[offset] * weight
            real += value * signalReal
            imaginary += value * signalImaginary
            advance(
                real: &signalReal,
                imaginary: &signalImaginary,
                stepReal: signalStepReal,
                stepImaginary: signalStepImaginary
            )
            advance(
                real: &windowReal,
                imaginary: &windowImaginary,
                stepReal: postWindowStepReal,
                stepImaginary: postWindowStepImaginary
            )
        }
        return hypot(real, imaginary)
    }

    /// Per-band arrival time t*(f) for the tracking window, in seconds
    /// relative to the aligned IR peak at index 0 (negative times wrap at the
    /// end of the array), one value per entry of `frequencies`.
    ///
    /// On a coarse 1/`trackingBandsPerOctave`-octave grid spanning
    /// `frequencies`, t*(f) is the maximum of the band envelope (Gaussian
    /// band whose ±1σ spans 1/`cycles` octave) within [-p(f), s(f)], where
    /// s(f) = min(`maximumTrackedDelay`, `trackingSearchCycles` / f) and
    /// p(f) = max(`trackingPreSearchDuration`, s(f)), refined by parabolic
    /// interpolation.
    /// Bands below `trackingMinimumRelativeBandPower` of the strongest band,
    /// or whose centre bin is not in `validBins`, are unusable: they are left
    /// out of the median filter and filled by interpolation between the
    /// nearest usable bands (held constant beyond the outermost one). The
    /// curve is then step limited in both directions starting from the
    /// strongest band and interpolated in log frequency. Every value is
    /// clamped to its search interval. Returns all zeros when the input is
    /// invalid or no band carries energy.
    static func trackedArrivalTimes(
        impulseResponse: [Double],
        frequencies: [Double],
        sampleRate: Double,
        cycles: Double = TransferFunctionDSP.cyclesInWindow,
        validBins: [Bool]? = nil,
        minimumWindowDuration minimumDuration: TimeInterval = TransferFunctionDSP.minimumWindowDuration
    ) -> [TimeInterval] {
        let count = impulseResponse.count
        var arrivals = [TimeInterval](repeating: 0, count: frequencies.count)
        let usableFrequencies = frequencies.filter { $0.isFinite && $0 > 0 }
        guard count >= 16,
              count.nonzeroBitCount == 1,
              sampleRate.isFinite,
              sampleRate > 0,
              cycles.isFinite,
              cycles > 0,
              let lowest = usableFrequencies.min(),
              let highest = usableFrequencies.max() else { return arrivals }

        let octaveSpan = log2(highest / lowest)
        let stepCount = max(1, Int(ceil(octaveSpan * Double(trackingBandsPerOctave))))
        let coarseFrequencies = (0...stepCount).map { index in
            lowest * pow(2, octaveSpan * Double(index) / Double(stepCount))
        }

        var spectrumReal = impulseResponse
        var spectrumImaginary = [Double](repeating: 0, count: count)
        fft(real: &spectrumReal, imaginary: &spectrumImaginary, inverse: false)

        let bands = coarseFrequencies.map { frequency in
            bandEnvelopeArrival(
                spectrumReal: spectrumReal,
                spectrumImaginary: spectrumImaginary,
                frequency: frequency,
                sampleRate: sampleRate,
                cycles: cycles,
                validBins: validBins,
                minimumDuration: minimumDuration
            )
        }
        var maximumPower = 0.0
        for band in bands where band.power.isFinite {
            maximumPower = max(maximumPower, band.power)
        }
        guard maximumPower > 0 else { return arrivals }
        let minimumPower = maximumPower * trackingMinimumRelativeBandPower
        let validIndices = bands.indices.filter {
            bands[$0].power.isFinite && bands[$0].power >= minimumPower
        }
        guard let anchor = validIndices.max(by: { bands[$0].power < bands[$1].power }) else {
            return arrivals
        }
        var isValid = [Bool](repeating: false, count: bands.count)
        for index in validIndices { isValid[index] = true }

        // Median over the usable neighbours only.
        let medianRadius = trackingMedianWidth / 2
        var regularized = [TimeInterval](repeating: 0, count: bands.count)
        for index in validIndices {
            let neighbors = (max(0, index - medianRadius)...min(bands.count - 1, index + medianRadius))
                .filter { isValid[$0] }
                .map { bands[$0].arrival }
                .sorted()
            let middle = neighbors.count / 2
            let median = neighbors.count % 2 == 1
                ? neighbors[middle]
                : (neighbors[middle - 1] + neighbors[middle]) / 2
            regularized[index] = clampedArrival(median, frequency: coarseFrequencies[index])
        }
        // Unusable bands follow their usable neighbours.
        for index in bands.indices where !isValid[index] {
            let below = validIndices.last(where: { $0 < index })
            let above = validIndices.first(where: { $0 > index })
            let value: TimeInterval
            if let below, let above {
                let fraction = Double(index - below) / Double(above - below)
                value = regularized[below] + fraction * (regularized[above] - regularized[below])
            } else {
                value = regularized[below ?? above ?? index]
            }
            regularized[index] = clampedArrival(value, frequency: coarseFrequencies[index])
        }
        // Step limit outwards from the strongest band.
        for index in (anchor + 1)..<regularized.count {
            let step = trackingMaximumStepCycles / coarseFrequencies[index - 1]
            let previous = regularized[index - 1]
            regularized[index] = clampedArrival(
                min(previous + step, max(previous - step, regularized[index])),
                frequency: coarseFrequencies[index]
            )
        }
        for index in stride(from: anchor - 1, through: 0, by: -1) {
            let step = trackingMaximumStepCycles / coarseFrequencies[index]
            let next = regularized[index + 1]
            regularized[index] = clampedArrival(
                min(next + step, max(next - step, regularized[index])),
                frequency: coarseFrequencies[index]
            )
        }

        for (index, frequency) in frequencies.enumerated() {
            guard frequency.isFinite, frequency > 0 else { continue }
            let position = octaveSpan > 0
                ? min(
                    Double(stepCount),
                    max(0, log2(frequency / lowest) / octaveSpan * Double(stepCount))
                )
                : 0
            let lowerIndex = min(stepCount - 1, Int(position))
            let fraction = position - Double(lowerIndex)
            let value = regularized[lowerIndex]
                + fraction * (regularized[lowerIndex + 1] - regularized[lowerIndex])
            arrivals[index] = clampedArrival(value, frequency: frequency)
        }
        return arrivals
    }

    private static func trackingSearchEnd(for frequency: Double) -> TimeInterval {
        min(maximumTrackedDelay, trackingSearchCycles / frequency)
    }

    /// Backward reach of the arrival search (a positive duration).
    private static func trackingSearchStart(for frequency: Double) -> TimeInterval {
        max(trackingPreSearchDuration, trackingSearchEnd(for: frequency))
    }

    private static func clampedArrival(
        _ arrival: TimeInterval,
        frequency: Double
    ) -> TimeInterval {
        min(
            trackingSearchEnd(for: frequency),
            max(-trackingSearchStart(for: frequency), arrival)
        )
    }

    /// Time of the band-envelope maximum around `frequency` within the
    /// tracking search interval, and the band's weighted mean power per bin
    /// (0 when its centre bin is not in `validBins`). The band is taken from
    /// the one-sided IR spectrum, shifted to DC and inverse transformed with
    /// a small FFT, which yields the decimated complex envelope directly.
    private static func bandEnvelopeArrival(
        spectrumReal: [Double],
        spectrumImaginary: [Double],
        frequency: Double,
        sampleRate: Double,
        cycles: Double,
        validBins: [Bool]?,
        minimumDuration: TimeInterval
    ) -> (arrival: TimeInterval, power: Double) {
        let count = spectrumReal.count
        let binWidth = sampleRate / Double(count)
        let halfBandRatio = pow(2, 1 / (2 * cycles))
        let sigma = max(binWidth, frequency * (halfBandRatio - 1 / halfBandRatio) / 2)
        let centerBin = min(count / 2, max(1, Int((frequency / binWidth).rounded())))
        let halfSpan = Int(ceil(4 * sigma / binWidth))
        let lowerBin = max(1, centerBin - halfSpan)
        let upperBin = min(count / 2, centerBin + halfSpan)
        let window = windowDuration(
            for: frequency,
            sampleRate: sampleRate,
            frameCount: count,
            cycles: cycles,
            minimumDuration: minimumDuration
        )
        let searchEnd = trackingSearchEnd(for: frequency)
        let searchStart = trackingSearchStart(for: frequency)
        let maximumSpacing = max(
            1,
            Int(min(
                window / trackingEnvelopeSamplesPerWindow,
                (searchEnd + searchStart) / trackingEnvelopeSamplesPerSearch
            ) * sampleRate)
        )
        var size = 2
        while size < count
            && (size < upperBin - lowerBin + 1 || count / size > maximumSpacing) {
            size <<= 1
        }

        var bandReal = [Double](repeating: 0, count: size)
        var bandImaginary = [Double](repeating: 0, count: size)
        var weightedPower = 0.0
        var weightSum = 0.0
        for bin in lowerBin...upperBin {
            let offset = (Double(bin) * binWidth - frequency) / sigma
            let weight = exp(-0.5 * offset * offset)
            let index = ((bin - centerBin) % size + size) % size
            bandReal[index] = weight * spectrumReal[bin]
            bandImaginary[index] = weight * spectrumImaginary[bin]
            weightedPower += weight * weight * (
                spectrumReal[bin] * spectrumReal[bin]
                    + spectrumImaginary[bin] * spectrumImaginary[bin]
            )
            weightSum += weight * weight
        }
        var bandPower = weightSum > 0 ? weightedPower / weightSum : 0
        if let validBins, centerBin < validBins.count, !validBins[centerBin] {
            bandPower = 0
        }
        fft(real: &bandReal, imaginary: &bandImaginary, inverse: true)

        // Envelope sample m is IR sample m * count / size; negative lags wrap.
        func envelopePower(_ lag: Int) -> Double {
            let index = lag >= 0 ? lag : size + lag
            return bandReal[index] * bandReal[index]
                + bandImaginary[index] * bandImaginary[index]
        }
        let lagDuration = Double(count / size) / sampleRate
        let maximumLag = size / 2 - 1
        let lowerLag = -min(
            maximumLag,
            Int((searchStart / lagDuration).rounded(.up))
        )
        let upperLag = min(maximumLag, Int((searchEnd / lagDuration).rounded(.up)))
        // Ties and an empty band keep t* at the aligned IR peak.
        var bestLag = 0
        var bestPower = envelopePower(0)
        for lag in lowerLag...upperLag where lag != 0 {
            let power = envelopePower(lag)
            if power > bestPower {
                bestPower = power
                bestLag = lag
            }
        }
        // Parabolic interpolation of the log power (exact for a Gaussian
        // envelope) refines the decimated maximum.
        var position = Double(bestLag)
        if bestLag > lowerLag, bestLag < upperLag {
            let previousPower = envelopePower(bestLag - 1)
            let nextPower = envelopePower(bestLag + 1)
            if previousPower > 0, nextPower > 0, bestPower > 0 {
                let previousLog = log(previousPower)
                let bestLog = log(bestPower)
                let nextLog = log(nextPower)
                let curvature = previousLog - 2 * bestLog + nextLog
                if curvature < 0 {
                    position += max(-0.5, min(0.5, 0.5 * (previousLog - nextLog) / curvature))
                }
            }
        }
        return (position * lagDuration, bandPower)
    }

    private static func advance(
        real: inout Double,
        imaginary: inout Double,
        stepReal: Double,
        stepImaginary: Double
    ) {
        let nextReal = real * stepReal - imaginary * stepImaginary
        imaginary = real * stepImaginary + imaginary * stepReal
        real = nextReal
    }

    private static func fft(
        real: inout [Double],
        imaginary: inout [Double],
        inverse: Bool
    ) {
        let count = real.count
        guard count > 1, count.nonzeroBitCount == 1, imaginary.count == count else { return }
        var target = 0
        for index in 0..<count {
            if index < target {
                real.swapAt(index, target)
                imaginary.swapAt(index, target)
            }
            var bit = count >> 1
            while target & bit != 0 {
                target ^= bit
                bit >>= 1
            }
            target ^= bit
        }
        var length = 2
        while length <= count {
            let angle = (inverse ? 2 : -2) * Double.pi / Double(length)
            let stepReal = cos(angle)
            let stepImaginary = sin(angle)
            let halfLength = length >> 1
            var start = 0
            while start < count {
                var phaseReal = 1.0
                var phaseImaginary = 0.0
                for offset in 0..<halfLength {
                    let even = start + offset
                    let odd = even + halfLength
                    let oddReal = real[odd] * phaseReal - imaginary[odd] * phaseImaginary
                    let oddImaginary = real[odd] * phaseImaginary + imaginary[odd] * phaseReal
                    let evenReal = real[even]
                    let evenImaginary = imaginary[even]
                    real[even] = evenReal + oddReal
                    imaginary[even] = evenImaginary + oddImaginary
                    real[odd] = evenReal - oddReal
                    imaginary[odd] = evenImaginary - oddImaginary
                    let nextPhaseReal = phaseReal * stepReal - phaseImaginary * stepImaginary
                    phaseImaginary = phaseReal * stepImaginary + phaseImaginary * stepReal
                    phaseReal = nextPhaseReal
                }
                start += length
            }
            length <<= 1
        }
        if inverse {
            let scale = 1 / Double(count)
            for index in 0..<count {
                real[index] *= scale
                imaginary[index] *= scale
            }
        }
    }
}

final class TransferFunctionAnalyzer: @unchecked Sendable {
    private static let maximumPendingFrameCount = 16
    private let queue = DispatchQueue(label: "SPLMan.transfer-function", qos: .utility)
    private let stateLock = NSLock()
    private var generation: UInt64 = 0
    private var isWorkerRunning = false
    private var pendingFrames: [TransferSignalFrame] = []
    private var pendingRange: SpectrogramFrequencyRange = .full
    private var pendingSmoothing: TransferFunctionSmoothing = .default
    private var pendingWindowType: TransferFunctionWindowType = .default
    private var pendingCompletion: (@MainActor (TransferFunctionAnalysis) -> Void)?
    private var pendingReset = false

    // Accessed only by `queue`.
    private var processedGeneration: UInt64?
    private var assembledMeasurement: [Float] = []
    private var assembledReference: [Float] = []
    private var assemblySampleRate: Double?
    private var assemblyStartUptime: TimeInterval?
    private var expectedNextFrameUptime: TimeInterval?
    private var previousDelaySamples: Double?
    private var previousCurve: TransferFunctionCurve?
    private var processedSmoothing: TransferFunctionSmoothing?
    private var processedWindowType: TransferFunctionWindowType?
    private var curveAverager = TransferFunctionAverager()

    func invalidate() {
        stateLock.lock()
        generation &+= 1
        pendingFrames.removeAll(keepingCapacity: true)
        pendingReset = true
        stateLock.unlock()
    }

    func analyze(
        _ frames: [TransferSignalFrame],
        range: SpectrogramFrequencyRange,
        smoothing: TransferFunctionSmoothing = .default,
        windowType: TransferFunctionWindowType = .default,
        completion: @escaping @MainActor (TransferFunctionAnalysis) -> Void
    ) {
        guard !frames.isEmpty else { return }
        stateLock.lock()
        pendingFrames.append(contentsOf: frames)
        let latestFrame = frames[frames.count - 1]
        let framesPerBlock = max(
            1,
            Int(ceil(
                Double(TransferFunctionDSP.analysisFrameCount(
                    sampleRate: latestFrame.sampleRate
                )) / Double(max(1, latestFrame.measurement.count))
            ))
        )
        // Two blocks of backlog: a single main-thread hiccup that delivers a
        // few frames at once must not discard the partially assembled block.
        let pendingLimit = min(Self.maximumPendingFrameCount, max(4, 2 * framesPerBlock))
        if pendingFrames.count > pendingLimit {
            pendingFrames.removeFirst(
                pendingFrames.count - pendingLimit
            )
            pendingReset = true
        }
        pendingRange = range
        pendingSmoothing = smoothing
        pendingWindowType = windowType
        pendingCompletion = completion
        let shouldStartWorker = !isWorkerRunning
        if shouldStartWorker { isWorkerRunning = true }
        stateLock.unlock()
        if shouldStartWorker { queue.async { [weak self] in self?.processPendingFrames() } }
    }

    private func processPendingFrames() {
        while true {
            stateLock.lock()
            guard !pendingFrames.isEmpty else {
                isWorkerRunning = false
                stateLock.unlock()
                return
            }
            let frames = pendingFrames
            pendingFrames.removeAll(keepingCapacity: true)
            let range = pendingRange
            let smoothing = pendingSmoothing
            let windowType = pendingWindowType
            let completion = pendingCompletion
            let requestedGeneration = generation
            let shouldReset = pendingReset
            pendingReset = false
            stateLock.unlock()

            if processedGeneration != requestedGeneration {
                resetAssembly(generation: requestedGeneration)
            } else if shouldReset {
                resetAssembly(
                    generation: requestedGeneration,
                    preservingCurveHistory: true
                )
            }
            if processedSmoothing != smoothing || processedWindowType != windowType {
                // The smoothing and the window type set the impulse-response
                // window, so blocks analysed with a different window must not
                // be averaged into the new curve. Delay tracking and AutoGain
                // are kept.
                processedSmoothing = smoothing
                processedWindowType = windowType
                curveAverager.reset()
            }
            for frame in frames {
                append(
                    frame,
                    range: range,
                    smoothing: smoothing,
                    windowType: windowType,
                    generation: requestedGeneration,
                    completion: completion
                )
            }
        }
    }

    private func append(
        _ frame: TransferSignalFrame,
        range: SpectrogramFrequencyRange,
        smoothing: TransferFunctionSmoothing,
        windowType: TransferFunctionWindowType,
        generation: UInt64,
        completion: (@MainActor (TransferFunctionAnalysis) -> Void)?
    ) {
        guard frame.measurement.count == frame.reference.count,
              !frame.measurement.isEmpty,
              frame.sampleRate > 0 else {
            resetAssembly(generation: generation)
            return
        }
        if assemblySampleRate != frame.sampleRate {
            resetAssembly(generation: generation)
        } else if expectedNextFrameUptime.map({
                !TransferFunctionDSP.framesAreContinuous(
                    expectedNextUptime: $0,
                    nextUptime: frame.capturedAtUptime,
                    sampleRate: frame.sampleRate
                )
            }) == true {
            resetAssembly(generation: generation, preservingCurveHistory: true)
        }
        if assembledMeasurement.isEmpty {
            assemblySampleRate = frame.sampleRate
            assemblyStartUptime = frame.capturedAtUptime
        }
        assembledMeasurement.append(contentsOf: frame.measurement)
        assembledReference.append(contentsOf: frame.reference)
        expectedNextFrameUptime = frame.capturedAtUptime
            + Double(frame.measurement.count) / frame.sampleRate

        let blockSize = TransferFunctionDSP.analysisFrameCount(sampleRate: frame.sampleRate)
        while assembledMeasurement.count >= blockSize {
            let blockStart = assemblyStartUptime ?? frame.capturedAtUptime
            let measurement = Array(assembledMeasurement.prefix(blockSize))
            let reference = Array(assembledReference.prefix(blockSize))
            assembledMeasurement.removeFirst(blockSize)
            assembledReference.removeFirst(blockSize)
            assemblyStartUptime = blockStart + Double(blockSize) / frame.sampleRate

            var analysis = TransferFunctionDSP.analyze(
                frame: TransferSignalFrame(
                    measurement: measurement,
                    reference: reference,
                    sampleRate: frame.sampleRate,
                    capturedAtUptime: blockStart
                ),
                range: range,
                preferredDelaySamples: previousDelaySamples,
                smoothing: smoothing,
                windowType: windowType
            )
            analysis = averaged(
                analysis,
                blockDuration: Double(blockSize) / frame.sampleRate,
                smoothing: smoothing
            )
            if let curve = analysis.curve {
                previousDelaySamples = curve.delaySeconds * frame.sampleRate
                previousCurve = curve
            }
            publish(analysis, generation: generation, completion: completion)
        }
    }

    private func averaged(
        _ analysis: TransferFunctionAnalysis,
        blockDuration: TimeInterval,
        smoothing: TransferFunctionSmoothing
    ) -> TransferFunctionAnalysis {
        guard let curve = analysis.curve else { return analysis }
        // Smooth after time averaging so the coherence still comes from the
        // averaged cross-spectra of each grid band.
        let averagedPoints = TransferFunctionDSP.smoothed(
            curveAverager.average(
                points: curve.points,
                frequencyScale: curve.frequencyScale,
                capturedAtUptime: curve.capturedAtUptime,
                blockDuration: blockDuration
            ),
            smoothing: smoothing
        )
        let automaticDisplayRange = TransferFunctionDSP.automaticDisplayRange(
            averagedPoints
        )
        let previousDisplayRange = previousCurve.flatMap { previous -> (
            lower: Double,
            upper: Double,
            elapsedTime: TimeInterval
        )? in
            guard previous.frequencyScale == curve.frequencyScale else { return nil }
            return (
                previous.displayLowerDB,
                previous.displayUpperDB,
                curve.capturedAtUptime - previous.capturedAtUptime
            )
        }
        let displayRange = TransferFunctionDSP.smoothedAutomaticDisplayRange(
            current: automaticDisplayRange,
            previous: previousDisplayRange.map { ($0.lower, $0.upper) },
            elapsedTime: previousDisplayRange?.elapsedTime
        )
        return TransferFunctionAnalysis(
            validity: .valid,
            curve: TransferFunctionCurve(
                points: averagedPoints,
                frequencyScale: curve.frequencyScale,
                delaySeconds: curve.delaySeconds,
                displayLowerDB: displayRange.lower,
                displayUpperDB: displayRange.upper,
                capturedAtUptime: curve.capturedAtUptime
            )
        )
    }

    private func publish(
        _ analysis: TransferFunctionAnalysis,
        generation: UInt64,
        completion: (@MainActor (TransferFunctionAnalysis) -> Void)?
    ) {
        guard let completion else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.stateLock.lock()
            let isCurrent = generation == self.generation
            self.stateLock.unlock()
            guard isCurrent else { return }
            completion(analysis)
        }
    }

    private func resetAssembly(
        generation: UInt64,
        preservingCurveHistory: Bool = false
    ) {
        processedGeneration = generation
        assembledMeasurement.removeAll(keepingCapacity: true)
        assembledReference.removeAll(keepingCapacity: true)
        assemblyStartUptime = nil
        expectedNextFrameUptime = nil
        if !preservingCurveHistory {
            assemblySampleRate = nil
            previousDelaySamples = nil
            previousCurve = nil
            curveAverager.reset()
        }
    }
}
