import AppKit

final class RecordingIndicator: NSView {
    private var levels = Array(repeating: CGFloat.zero, count: 12)
    private var bars: [CALayer] = []
    private var panel: NSPanel?
    private let wing = CALayer()
    private let lock = CAShapeLayer()
    private let lockWidth: CGFloat = 18
    private var locked = false
    private var transition = 0

    static func level(_ samples: UnsafeBufferPointer<Float>) -> CGFloat {
        guard !samples.isEmpty else { return 0 }
        let power = samples.reduce(Float.zero) { $0 + $1 * $1 } / Float(samples.count)
        let decibels = 10 * log10(max(power, 1e-10))
        return CGFloat(min(1, max(0, (decibels + 55) / 43)))
    }

    static let preferenceKey = "showRecordingWaveform"

    func start(statusButton: NSStatusBarButton?, locked: Bool) {
        self.locked = locked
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
        let width: CGFloat = (besideNotch ? 86 : 68) + lockWidth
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
        let path = CGMutablePath()
        path.addRoundedRect(in: CGRect(x: 0, y: 0, width: 10, height: 7.5), cornerWidth: 2, cornerHeight: 2)
        path.move(to: CGPoint(x: 1.5, y: 7))
        path.addLine(to: CGPoint(x: 1.5, y: 9.5))
        path.addArc(center: CGPoint(x: 5, y: 9.5), radius: 3.5, startAngle: .pi, endAngle: 0, clockwise: true)
        path.addLine(to: CGPoint(x: 8.5, y: 7))
        path.addLine(to: CGPoint(x: 7, y: 7))
        path.addArc(center: CGPoint(x: 5, y: 9.5), radius: 2, startAngle: 0, endAngle: .pi, clockwise: false)
        path.addLine(to: CGPoint(x: 3, y: 7))
        path.closeSubpath()
        lock.path = path
        lock.fillColor = NSColor(red: 0.79, green: 0.72, blue: 1, alpha: 1).cgColor
        lock.bounds = CGRect(x: 0, y: 0, width: 10, height: 13)
        lock.position = CGPoint(x: 74, y: height / 2)
        if layer?.isGeometryFlipped == true { lock.setAffineTransform(CGAffineTransform(scaleX: 1, y: -1)) }
        wing.addSublayer(lock)
        CATransaction.commit()
        panel = overlay
        overlay.orderFrontRegardless()
    }

    func setLocked(_ locked: Bool) {
        guard panel != nil, self.locked != locked else { return }
        self.locked = locked
        animate(opening: true)
    }

    private func animate(opening: Bool) {
        let target = opening ? bounds.width - (locked ? 0 : lockWidth) : 0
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
        if opening { lock.isHidden = !locked }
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
        wing.sublayers = nil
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

enum TranscriptMode: String {
    case always, away, off
    static let key = "liveTranscriptMode"

    func shows(away: Bool) -> Bool {
        self == .always || (self == .away && away)
    }
}

final class TranscriptOverlay {
    private var panel: NSPanel?
    private var previous = ""
    private let label = NSTextField(labelWithString: "")
    private let viewport = NSView()
    private let fade = CAGradientLayer()
    private var lastOffset: CGFloat = 0
    private var mode = TranscriptMode.off

    func start() {
        hide()
        mode = TranscriptMode(rawValue: UserDefaults.standard.string(forKey: TranscriptMode.key) ?? "") ?? .away
    }

    func update(_ text: String, away: @autoclosure () -> Bool) {
        guard mode != .off else { return }
        guard mode.shows(away: mode == .away && away()), !text.isEmpty else {
            if panel != nil { dismiss() }
            return
        }
        guard text != previous,
              let screen = NSScreen.screens.first(where: { $0.safeAreaInsets.top > 0 }) ?? NSScreen.main else { return }
        let width = min(460, screen.frame.width - 40)
        let inset: CGFloat = 18
        let textWidth = width - 2 * inset
        let line = text.suffix(512).split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        guard !line.isEmpty else { dismiss(); return }
        let height: CGFloat = 42
        let top = screen.frame.maxY - max(28, screen.safeAreaInsets.top) - 8
        let rect = NSRect(x: floor(screen.frame.midX - width / 2), y: top - height, width: width, height: height)
        let overlay = panel ?? NSPanel(contentRect: rect, styleMask: [.borderless, .nonactivatingPanel],
                                       backing: .buffered, defer: false)
        if panel == nil {
            overlay.animationBehavior = .none
            overlay.isOpaque = false
            overlay.backgroundColor = .clear
            overlay.hidesOnDeactivate = false
            overlay.ignoresMouseEvents = true
            overlay.level = NSWindow.Level(rawValue: NSWindow.Level.statusBar.rawValue + 1)
            overlay.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle, .stationary]
            let card = NSVisualEffectView(frame: NSRect(origin: .zero, size: rect.size))
            card.material = .hudWindow
            card.blendingMode = .behindWindow
            card.state = .active
            card.appearance = NSAppearance(named: .darkAqua)
            card.wantsLayer = true
            card.layer?.cornerRadius = height / 2
            card.layer?.masksToBounds = true
            card.layer?.borderWidth = 0.8
            card.layer?.borderColor = NSColor.white.withAlphaComponent(0.23).cgColor
            viewport.wantsLayer = true
            viewport.layer?.masksToBounds = true
            viewport.layer?.mask = fade
            label.wantsLayer = true
            label.font = .systemFont(ofSize: 15, weight: .medium)
            label.textColor = .white
            label.maximumNumberOfLines = 1
            label.lineBreakMode = .byClipping
            label.cell?.usesSingleLineMode = true
            viewport.addSubview(label)
            card.addSubview(viewport)
            overlay.contentView = card
            panel = overlay
        }
        overlay.setFrame(rect, display: true)
        viewport.frame = NSRect(x: inset, y: 0, width: textWidth, height: height)
        let oldWidth = label.frame.width
        let moving = label.layer?.presentation()?.value(forKeyPath: "transform.translation.x") as? CGFloat ?? 0
        label.stringValue = line
        let size = label.fittingSize
        let overflow = max(0, ceil(size.width) - textWidth)
        // Keep the newest end visible for both English and Persian.
        let rtl = line.first(where: { $0.isLetter }).map { ("\u{0590}"..."\u{08FF}").contains($0) } ?? false
        let offset = rtl ? 0 : -overflow
        let x = overflow > 0 ? offset : floor((textWidth - size.width) / 2)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        fade.frame = viewport.bounds
        fade.startPoint = CGPoint(x: rtl ? 1 : 0, y: 0.5)
        fade.endPoint = CGPoint(x: rtl ? 0 : 1, y: 0.5)
        fade.colors = [overflow > 0 ? NSColor.clear.cgColor : NSColor.black.cgColor, NSColor.black.cgColor]
        fade.locations = [0, 0.12]
        label.frame = NSRect(x: x, y: floor((height - size.height) / 2), width: ceil(size.width), height: ceil(size.height))
        label.layer?.removeAnimation(forKey: "scroll")
        if !previous.isEmpty, overflow > 0, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion {
            let shift = rtl ? oldWidth - ceil(size.width) : lastOffset - x
            let slide = CABasicAnimation(keyPath: "transform.translation.x")
            slide.fromValue = max(-120, min(120, shift + moving))
            slide.toValue = 0
            slide.duration = 0.18
            slide.timingFunction = CAMediaTimingFunction(name: .easeOut)
            label.layer?.add(slide, forKey: "scroll")
        }
        CATransaction.commit()
        lastOffset = x
        if !overlay.isVisible { overlay.orderFrontRegardless() }
        previous = text
    }

    private func dismiss() {
        panel?.orderOut(nil)
        label.layer?.removeAnimation(forKey: "scroll")
        label.removeFromSuperview()
        viewport.removeFromSuperview()
        label.stringValue = ""
        previous = ""
        panel = nil
    }

    func hide() {
        mode = .off
        dismiss()
    }
}
