import CoreGraphics

/// The surface's outline as one path: square along the top, where it meets
/// the menu bar, with a shoulder curving out into the menu bar either side,
/// rounded along the bottom. y runs down.
public enum SurfaceOutline {
    /// How far the shoulder reaches along the menu bar either side, drawn
    /// outside the shape; the panel leaves this much room either side.
    public static let shoulder: CGFloat = 36
    /// How far down the side the shoulder comes before the side runs straight.
    public static let shoulderDrop: CGFloat = 15
    /// How far each curve's handles reach towards its corner point. A circle
    /// is 0.552; more is a continuous curve, one that leaves the straight
    /// without a step in curvature.
    static let smoothing: CGFloat = 0.8
    /// A continuous corner starts this much further out than a circle of the
    /// same radius would, so its middle reads as that radius.
    static let cornerReach: CGFloat = 1.45

    /// - Parameters:
    ///   - size: the strip, or the whole surface when it is open.
    ///   - radius: the bottom corners of `size`.
    public static func path(in rect: CGRect, size: CGSize, radius: CGFloat) -> CGPath {
        let path = CGMutablePath()
        guard size.width > 0, size.height > 0 else { return path }
        let x0 = rect.midX - size.width / 2, x1 = x0 + size.width
        let top = rect.minY, bottom = top + size.height
        let w = min(shoulder, size.width / 2)
        // The shoulder and the corner share the side: on a strip too short for
        // both, the corner gives way and the side is one S-curve.
        let drop = min(shoulderDrop, size.height)
        let reach = max(0, min(radius * cornerReach, size.width / 2, size.height - drop))
        let s = smoothing

        path.move(to: CGPoint(x: x0 - w, y: top))
        path.addCurve(to: CGPoint(x: x0, y: top + drop),
                      control1: CGPoint(x: x0 - w * (1 - s), y: top),
                      control2: CGPoint(x: x0, y: top + drop * (1 - s)))
        path.addLine(to: CGPoint(x: x0, y: bottom - reach))
        path.addCurve(to: CGPoint(x: x0 + reach, y: bottom),
                      control1: CGPoint(x: x0, y: bottom - reach * (1 - s)),
                      control2: CGPoint(x: x0 + reach * (1 - s), y: bottom))

        path.addLine(to: CGPoint(x: x1 - reach, y: bottom))
        path.addCurve(to: CGPoint(x: x1, y: bottom - reach),
                      control1: CGPoint(x: x1 - reach * (1 - s), y: bottom),
                      control2: CGPoint(x: x1, y: bottom - reach * (1 - s)))
        path.addLine(to: CGPoint(x: x1, y: top + drop))
        path.addCurve(to: CGPoint(x: x1 + w, y: top),
                      control1: CGPoint(x: x1, y: top + drop * (1 - s)),
                      control2: CGPoint(x: x1 + w * (1 - s), y: top))
        path.closeSubpath()
        return path
    }
}
