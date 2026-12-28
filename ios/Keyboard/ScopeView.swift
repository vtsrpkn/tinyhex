import UIKit

/// The Mac scope in keyboard points. Blood advances both traces; UIKit draws the dots and the stop key.
final class ScopeView: UIView {
    private var scope: UInt64 = 0
    private var link: CADisplayLink?
    private var lastFrame = 0.0
    private var working = false
    private var rms: Float = 0
    private var samples = 0
    private var stalled = false
    private var dots = [Float](repeating: 0, count: 4 + 43 * 9 * 3 * 7)
    private var end = 0

    override init(frame: CGRect) {
        super.init(frame: frame)
        isOpaque = false
        isUserInteractionEnabled = false
        isAccessibilityElement = false
    }

    required init?(coder: NSCoder) { fatalError() }

    /// Count received 16 kHz audio, not wall time: a stalled microphone can't advance the clock.
    func add(_ level: Float, count: Int) -> String? {
        let old = samples / 16000
        samples += count
        rms = level.isFinite ? level : 0
        let seconds = samples / 16000
        guard seconds != old || stalled else { return nil }
        stalled = false
        return String(format: "Recording  ·  %d:%02d", seconds / 60, seconds % 60)
    }

    func stall() {
        stalled = true
        rms = 0
    }

    func reset() {
        stalled = false
        samples = 0
        rms = 0
    }

    func animate(working: Bool) -> Bool {
        if working != self.working { end = 0; setNeedsDisplay() }
        self.working = working
        if link != nil { return true }
        _ = blood_thread_enter()
        scope = thx_scope_new()
        guard scope != 0 else { blood_thread_leave(); return false }
        lastFrame = CACurrentMediaTime()
        let display = CADisplayLink(target: self, selector: #selector(tick))
        display.preferredFrameRateRange = CAFrameRateRange(minimum: 30, maximum: 60, preferred: 60)
        display.add(to: .main, forMode: .common)
        link = display
        return true
    }

    func stop() {
        link?.invalidate()
        link = nil
        end = 0
        if scope != 0 {
            thx_scope_drop(scope)
            scope = 0
            blood_thread_leave()
        }
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window == nil { stop() }
    }

    @objc private func tick(_ display: CADisplayLink) {
        let dt = max(0, display.targetTimestamp - lastFrame)
        lastFrame = display.targetTimestamp
        end = Int(thx_scope_frame(scope, Float(dt), rms, working ? 1 : 0, &dots, dots.count))
        setNeedsDisplay()
    }

    override func draw(_ rect: CGRect) {
        guard end >= 4, let c = UIGraphicsGetCurrentContext() else { return }
        let scale: CGFloat = 1.94
        // Leave room on the right for the stop symbol. The entire capsule stops recording.
        let extra: CGFloat = working ? 0 : 54
        let w = CGFloat(dots[0]) * scale + extra + 8
        let h = CGFloat(dots[1]) * scale + 12
        c.setAlpha(CGFloat(dots[2]))
        let pill = CGRect(x: bounds.midX - w / 2, y: bounds.midY - h / 2, width: w, height: h)
        let path = UIBezierPath(roundedRect: pill, cornerRadius: h / 2)
        UIColor(red: 0.067, green: 0.067, blue: 0.078, alpha: 1).setFill()
        path.fill()
        UIColor.white.withAlphaComponent(0.18 + 0.38 * CGFloat(dots[3])).setStroke()
        path.lineWidth = 1
        path.stroke()
        if !working {
            let x = pill.maxX - h / 2, y = pill.midY
            UIColor(red: 1, green: 0.29, blue: 0.27, alpha: 1).setFill()
            c.fillEllipse(in: CGRect(x: x - 23, y: y - 23, width: 46, height: 46))
            UIColor.white.setFill()
            UIBezierPath(roundedRect: CGRect(x: x - 8, y: y - 8, width: 16, height: 16), cornerRadius: 3.5).fill()
        }
        c.translateBy(x: bounds.midX - extra / 2, y: bounds.midY)
        c.scaleBy(x: scale, y: scale)
        for i in stride(from: 4, to: end, by: 7) {
            c.setFillColor(red: CGFloat(dots[i+3]), green: CGFloat(dots[i+4]), blue: CGFloat(dots[i+5]), alpha: CGFloat(dots[i+6]))
            let diameter = CGFloat(dots[i+2])
            c.fillEllipse(in: CGRect(x: CGFloat(dots[i]), y: CGFloat(dots[i+1]), width: diameter, height: diameter))
        }
    }
}
