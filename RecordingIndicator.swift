import AppKit

final class RecordingIndicator: NSView {
    private var levels = Array(repeating: CGFloat.zero, count: 12)
    private var bars: [CALayer] = []
    private var panel: NSPanel?
    private let wing = CALayer()
    private var transition = 0

    static func level(_ samples: UnsafeBufferPointer<Float>) -> CGFloat {
        guard !samples.isEmpty else { return 0 }
        let power = samples.reduce(Float.zero) { $0 + $1 * $1 } / Float(samples.count)
        let decibels = 10 * log10(max(power, 1e-10))
        return CGFloat(min(1, max(0, (decibels + 55) / 43)))
    }

    static let preferenceKey = "showRecordingWaveform"

    func start(statusButton: NSStatusBarButton?) {
        let enabled = UserDefaults.standard.object(forKey: Self.preferenceKey) as? Bool ?? true
        transition += 1
        if enabled {
            if panel == nil { show() }
            if panel != nil { animate(opening: true) }
        } else { dismiss() }
        statusButton?.title = panel == nil ? "● ASR" : "ASR"
    }

    private func show() {
        guard panel == nil, let screen = NSScreen.screens.first(where: { $0.safeAreaInsets.top > 0 }) ?? NSScreen.main else { return }
        let left = screen.auxiliaryTopLeftArea
        let besideNotch = left != nil && screen.safeAreaInsets.top > 0
        let width: CGFloat = besideNotch ? 86 : 68
        let height = besideNotch ? screen.safeAreaInsets.top : 28
        let x = besideNotch ? left!.maxX + 18 - width : screen.frame.midX - width / 2
        let rect = NSRect(x: x, y: screen.frame.maxY - height, width: width, height: height)
        let overlay = NSPanel(contentRect: rect, styleMask: [.borderless, .nonactivatingPanel],
                              backing: .buffered, defer: false)
        overlay.animationBehavior = .none
        overlay.isOpaque = false
        overlay.backgroundColor = .clear
        overlay.hasShadow = false
        overlay.hidesOnDeactivate = false
        overlay.ignoresMouseEvents = true
        overlay.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
        overlay.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]
        overlay.contentView = self
        overlay.setFrame(rect, display: true)
        wantsLayer = true
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        wing.anchorPoint = CGPoint(x: besideNotch ? 1 : 0.5, y: 0.5)
        wing.position = CGPoint(x: besideNotch ? width : width / 2, y: height / 2)
        wing.bounds = CGRect(x: 0, y: 0, width: 0, height: height)
        wing.backgroundColor = NSColor.black.cgColor
        wing.cornerRadius = 14
        wing.maskedCorners = layer?.isGeometryFlipped == true ? [.layerMinXMaxYCorner, .layerMaxXMaxYCorner] : [.layerMinXMinYCorner, .layerMaxXMinYCorner]
        wing.masksToBounds = true
        layer?.addSublayer(wing)
        for index in levels.indices {
            let bar = CALayer()
            let t = CGFloat(index) / 11
            bar.backgroundColor = NSColor(deviceHue: (188 + 85 * t) / 360, saturation: 0.56, brightness: 1, alpha: 1).cgColor
            bar.cornerRadius = 1.25
            bar.bounds = CGRect(x: 0, y: 0, width: 2.5, height: 2.5)
            bar.position = CGPoint(x: 9.25 + 4.5 * CGFloat(index), y: height / 2)
            wing.addSublayer(bar)
            bars.append(bar)
        }
        CATransaction.commit()
        panel = overlay
        overlay.orderFrontRegardless()
    }

    private func animate(opening: Bool) {
        let target = opening ? bounds.width : 0
        let current = wing.presentation()?.bounds.width ?? wing.bounds.width
        let generation = transition
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if !opening {
            CATransaction.setCompletionBlock { [weak self] in
                guard let self, self.transition == generation else { return }
                self.dismiss()
            }
        }
        wing.bounds.size.width = target
        if !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let slide = CABasicAnimation(keyPath: "bounds.size.width")
            slide.fromValue = current
            slide.toValue = target
            slide.duration = opening ? 0.30 : 0.22
            slide.timingFunction = CAMediaTimingFunction(controlPoints: 0.32, 0, 0.16, 1)
            wing.add(slide, forKey: "slide")
        }
        CATransaction.commit()
    }

    func hide() {
        guard panel != nil else { return }
        transition += 1
        levels = Array(repeating: 0, count: levels.count)
        animate(opening: false)
    }

    private func dismiss() {
        wing.removeAllAnimations()
        wing.removeFromSuperlayer()
        bars.forEach { $0.removeFromSuperlayer() }
        bars.removeAll()
        panel?.orderOut(nil)
        panel?.contentView = nil
        panel = nil
        levels = Array(repeating: 0, count: levels.count)
    }

    func append(_ level: CGFloat) {
        guard panel != nil else { return }
        levels.removeFirst()
        levels.append(level)
        for (index, bar) in bars.enumerated() {
            let distance = abs(CGFloat(index) - 5.5)
            let taper = min(1, (6.5 - distance) / 5)
            let amplitude = 0.4 * level + 0.6 * levels[index]
            let height = 2.5 + 18.5 * taper * amplitude
            let current = (bar.presentation() ?? bar).bounds.height
            let animation = CABasicAnimation(keyPath: "bounds.size.height")
            animation.fromValue = current
            animation.toValue = height
            animation.duration = height > current ? 0.06 : 0.16
            animation.timingFunction = CAMediaTimingFunction(name: .easeOut)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            bar.bounds.size.height = height
            bar.add(animation, forKey: "level")
            CATransaction.commit()
        }
    }
}
