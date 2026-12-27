import SwiftUI

// Live charts of the Monitoring screen, which change every second for every running container. Plain shapes
// are drawn by Core Animation; the same charts built with Swift Charts keep large Metal buffers per window
// and rebuild every mark on each update. Rarely redrawn charts (History & Alerts) still use Swift Charts.

/// A line through evenly spaced values, from 0 at the bottom to `top`; `filled` closes it down to the baseline.
struct SampleLine: Shape {
    let values: [Double]
    let top: Double
    var filled = false

    nonisolated func path(in rect: CGRect) -> Path {
        var path = Path()
        guard values.count > 1, top > 0 else { return path }
        let step = rect.width / CGFloat(values.count - 1)
        path.addLines(values.enumerated().map { index, value in
            CGPoint(x: rect.minX + CGFloat(index) * step,
                    y: rect.maxY - CGFloat(min(max(value / top, 0), 1)) * rect.height)
        })
        if filled {
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
            path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
            path.closeSubpath()
        }
        return path
    }
}

struct Sparkline: View {
    let samples: [StatSample]

    var body: some View {
        let values = samples.map(\.cpu)
        SampleLine(values: values, top: max(5, values.max() ?? 5))
            .stroke(.blue, style: StrokeStyle(lineWidth: 1.5, lineJoin: .round))
            .frame(height: 20)
            // VoiceOver reads the trend as its average; the CPU column already reads the latest value.
            .accessibilityElement()
            .accessibilityLabel(Text("CPU trend"))
            .accessibilityValue(values.isEmpty ? Text(verbatim: "…")
                                : Text("Average \(Format.percent(values.reduce(0, +) / Double(values.count)))"))
    }
}

/// Area chart with a value axis on the right and the first / last sample time below.
struct LiveChart: View {
    let samples: [StatSample]
    let value: (StatSample) -> Double
    let unit: String
    let color: Color

    private static let axisWidth: CGFloat = 44

    var body: some View {
        let values = samples.map(value)
        let ticks = Self.ticks(upTo: values.max() ?? 0)
        let top = ticks.last ?? 1
        VStack(spacing: 4) {
            HStack(spacing: 6) {
                ZStack {
                    VStack(spacing: 0) {
                        ForEach(ticks.indices, id: \.self) { index in
                            if index > 0 { Spacer(minLength: 0) }
                            Divider()
                        }
                    }
                    SampleLine(values: values, top: top, filled: true).fill(color.opacity(0.25))
                    SampleLine(values: values, top: top).stroke(color, style: StrokeStyle(lineWidth: 2, lineJoin: .round))
                }
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(ticks.indices.reversed(), id: \.self) { index in
                        // Zero height: the label is centered on its grid line.
                        Text(verbatim: ticks[index].formatted() + (index == ticks.count - 1 ? " \(unit)" : ""))
                            .fixedSize()
                            .frame(height: 0)
                        if index > 0 { Spacer(minLength: 0) }
                    }
                }
                .frame(width: Self.axisWidth, alignment: .leading)
            }
            HStack {
                if let first = samples.first, let last = samples.last {
                    Text(first.date, format: .dateTime.hour().minute().second())
                    Spacer()
                    Text(last.date, format: .dateTime.hour().minute().second())
                }
            }
            .frame(height: 12)
            .padding(.trailing, Self.axisWidth + 6)
        }
        .padding(.top, 6)
        .font(.caption2.monospacedDigit())
        .foregroundStyle(.secondary)
        .accessibilityHidden(true)
    }

    /// Round axis values from 0 to at least `maximum`, in 2 to 4 steps of 1, 2, 2.5 or 5 × 10ⁿ.
    static func ticks(upTo maximum: Double) -> [Double] {
        guard maximum > 0, maximum.isFinite else { return [0, 1] }
        let magnitude = pow(10, floor(log10(maximum / 4)))
        let step = [1, 2, 2.5, 5, 10].map { $0 * magnitude }.first { $0 * 4 >= maximum } ?? maximum
        return (0...max(1, Int((maximum / step).rounded(.up)))).map { Double($0) * step }
    }
}
