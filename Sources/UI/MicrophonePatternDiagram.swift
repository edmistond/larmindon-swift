import SwiftUI

/// An idealized polar response for the selected pickup pattern: a picture of what the
/// pattern means, not a measurement.
struct MicrophonePatternDiagram: View {
    let pattern: MicrophonePolarPattern
    let patternName: String
    let orientation: String?

    var body: some View {
        VStack(spacing: 8) {
            Canvas { context, size in
                let center = CGPoint(x: size.width / 2, y: size.height / 2)
                let radius = min(size.width, size.height) * 0.42

                var guides = Path()
                for scale in [0.33, 0.66, 1.0] {
                    guides.addEllipse(
                        in: CGRect(
                            x: center.x - radius * scale,
                            y: center.y - radius * scale,
                            width: radius * scale * 2,
                            height: radius * scale * 2
                        )
                    )
                }
                guides.move(to: CGPoint(x: center.x - radius, y: center.y))
                guides.addLine(to: CGPoint(x: center.x + radius, y: center.y))
                guides.move(to: CGPoint(x: center.x, y: center.y - radius))
                guides.addLine(to: CGPoint(x: center.x, y: center.y + radius))
                context.stroke(guides, with: .color(.secondary.opacity(0.22)), lineWidth: 1)

                for (index, rotation) in lobeRotations.enumerated() {
                    let path = responsePath(
                        center: center,
                        radius: radius,
                        rotation: rotation
                    )
                    let color = index == 0 ? Color.accentColor : Color.cyan
                    context.fill(path, with: .color(color.opacity(0.18)))
                    context.stroke(path, with: .color(color), lineWidth: 2.5)
                }
            }
            .frame(height: 180)
            .accessibilityHidden(true)

            VStack(spacing: 2) {
                Text(displayName)
                    .font(.subheadline.weight(.semibold))
                Text("Idealized response, not a measured sensitivity plot")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .multilineTextAlignment(.center)
        }
        .padding(12)
        .background(.secondary.opacity(0.08), in: .rect(cornerRadius: 12))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(displayName). Idealized microphone response.")
    }

    private var displayName: String {
        if let orientation, !orientation.isEmpty {
            return "\(patternName) · \(orientation)"
        }
        return patternName
    }

    private var lobeRotations: [Double] {
        pattern == .stereo ? [-Double.pi / 4, Double.pi / 4] : [0]
    }

    private func responsePath(center: CGPoint, radius: CGFloat, rotation: Double) -> Path {
        var path = Path()
        let samples = 180

        for index in 0...samples {
            let angle = (Double(index) / Double(samples)) * 2 * Double.pi
            let response = radialResponse(angle: angle)
            let plottedAngle = angle + rotation - Double.pi / 2
            let point = CGPoint(
                x: center.x + radius * response * cos(plottedAngle),
                y: center.y + radius * response * sin(plottedAngle)
            )
            if index == 0 {
                path.move(to: point)
            } else {
                path.addLine(to: point)
            }
        }
        path.closeSubpath()
        return path
    }

    private func radialResponse(angle: Double) -> CGFloat {
        switch pattern {
        case .omnidirectional:
            return 1
        case .cardioid, .stereo:
            return CGFloat(max(0, 0.5 + 0.5 * cos(angle)))
        case .subcardioid:
            return CGFloat(max(0, 0.7 + 0.3 * cos(angle)))
        case .unknown:
            return 0.8
        }
    }
}
