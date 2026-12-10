import SwiftUI

enum HUDStyle {
    static let amber = Color(red: 1.0, green: 0.75, blue: 0.0)
}

/// Draws detection boxes over an aspect-fill camera preview.
struct OverlayLayer: View {
    let detections: [Detection]
    /// Pixel size of the upright frame the normalized rects refer to.
    let frameSize: CGSize

    var body: some View {
        Canvas { context, size in
            guard frameSize.width > 0, frameSize.height > 0 else { return }

            // Aspect fill: scale so the frame covers the view, centre it, crop the overflow.
            let scale = max(size.width / frameSize.width, size.height / frameSize.height)
            let shown = CGSize(width: frameSize.width * scale, height: frameSize.height * scale)
            let origin = CGPoint(x: (size.width - shown.width) / 2, y: (size.height - shown.height) / 2)

            for det in detections {
                let rect = CGRect(
                    x: origin.x + det.rect.minX * shown.width,
                    y: origin.y + det.rect.minY * shown.height,
                    width: det.rect.width * shown.width,
                    height: det.rect.height * shown.height
                )
                drawBrackets(in: &context, rect: rect)
                drawLabel(in: &context, rect: rect, text: "\(det.label.uppercased()) \(String(format: "%.2f", det.confidence))")
            }
        }
        .allowsHitTesting(false)
    }

    private func drawBrackets(in context: inout GraphicsContext, rect: CGRect) {
        let len = max(6, min(rect.width, rect.height) * 0.25)
        var path = Path()
        // top-left
        path.move(to: CGPoint(x: rect.minX, y: rect.minY + len))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.minX + len, y: rect.minY))
        // top-right
        path.move(to: CGPoint(x: rect.maxX - len, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY + len))
        // bottom-right
        path.move(to: CGPoint(x: rect.maxX, y: rect.maxY - len))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.maxX - len, y: rect.maxY))
        // bottom-left
        path.move(to: CGPoint(x: rect.minX + len, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY - len))
        context.stroke(path, with: .color(HUDStyle.amber), lineWidth: 2)
    }

    private func drawLabel(in context: inout GraphicsContext, rect: CGRect, text: String) {
        let resolved = context.resolve(
            Text(text)
                .font(.system(size: 11, weight: .semibold, design: .monospaced))
                .foregroundColor(HUDStyle.amber)
        )
        let textSize = resolved.measure(in: CGSize(width: 400, height: 40))
        let pad: CGFloat = 3
        let bg = CGRect(
            x: rect.minX,
            y: max(0, rect.minY - textSize.height - pad * 2),
            width: textSize.width + pad * 2,
            height: textSize.height + pad * 2
        )
        context.fill(Path(bg), with: .color(.black.opacity(0.75)))
        context.draw(resolved, at: CGPoint(x: bg.minX + pad, y: bg.minY + pad), anchor: .topLeading)
    }
}
