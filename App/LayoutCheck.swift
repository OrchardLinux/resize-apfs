// The layout check (scripts/check-layout.sh): every page at the size of every
// iPhone, iPod touch and iPad, upright and on its side. It fails on what went
// wrong on devices before: a width Auto Layout has to pick by itself (iOS 12
// picked about two letters for the companion's Storage access page), text broken
// inside a word or cut off, anything outside the screen. Simulator only. The same
// check as OrchardLinux/tools' companion/App/LayoutCheck.swift.
#if targetEnvironment(simulator)
import UIKit

enum LayoutCheck {
    /// Points: iPhone SE (1st) and iPod touch (6th), iPhone 8, iPhone XR, iPad mini
    /// and iPad 9.7", iPad 10.2", iPad Pro 12.9"; upright and on their side.
    static let sizes: [CGSize] = {
        let upright = [CGSize(width: 320, height: 568), CGSize(width: 375, height: 667),
                       CGSize(width: 414, height: 896), CGSize(width: 768, height: 1024),
                       CGSize(width: 810, height: 1080), CGSize(width: 1024, height: 1366)]
        return upright + upright.map { CGSize(width: $0.height, height: $0.width) }
    }()

    /// The status bar and home indicator of each size's device: the iPod touch, iPhone 8
    /// and the iPads with a Home button have a 20-point status bar (none on a phone on its
    /// side); the iPhone XR has its notch and home indicator, the iPad Pro its rounded corners.
    static func insets(_ size: CGSize) -> UIEdgeInsets {
        let upright = size.height > size.width
        switch (Int(min(size.width, size.height)), Int(max(size.width, size.height))) {
        case (414, 896): return upright ? UIEdgeInsets(top: 48, left: 0, bottom: 34, right: 0) : UIEdgeInsets(top: 0, left: 48, bottom: 21, right: 48)
        case (1024, 1366): return UIEdgeInsets(top: 24, left: 0, bottom: 20, right: 0)
        case (768, _), (810, _): return UIEdgeInsets(top: 20, left: 0, bottom: 0, right: 0)
        default: return upright ? UIEdgeInsets(top: 20, left: 0, bottom: 0, right: 0) : .zero
        }
    }

    /// The problems of one screen: `make` builds its controller for a size (it may
    /// word the screen for the device of that size), laid out first in a tiny window,
    /// as a window can be before it gets its size, then at each size in turn.
    static func problems(_ screen: String, sizes: [CGSize] = sizes, _ make: (CGSize) -> UIViewController) -> [String] {
        var problems: [String] = []
        for size in sizes {
            let controller = make(size)
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 100, height: 100))
            // The size classes of the device of that size (an iPad is regular both ways;
            // a phone is compact across, and compact high on its side).
            let host = UIViewController()
            host.addChild(controller)
            controller.view.frame = host.view.bounds
            controller.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            host.view.addSubview(controller.view)
            controller.didMove(toParent: host)
            let pad = min(size.width, size.height) >= 600
            host.setOverrideTraitCollection(UITraitCollection(traitsFrom: [
                UITraitCollection(horizontalSizeClass: pad ? .regular : .compact),
                UITraitCollection(verticalSizeClass: pad || size.height > size.width ? .regular : .compact),
                UITraitCollection(userInterfaceIdiom: pad ? .pad : .phone)]), forChild: controller)
            window.rootViewController = host
            window.isHidden = false
            window.layoutIfNeeded()
            window.frame = CGRect(origin: .zero, size: size)
            window.layoutIfNeeded()
            // The insets of the device of that size, not of the simulator the check runs in.
            // Measured on the screen and corrected, as the window may report its own late.
            let want = insets(size)
            for _ in 0..<3 where controller.view.safeAreaInsets != want {
                let have = controller.view.safeAreaInsets, extra = host.additionalSafeAreaInsets
                host.additionalSafeAreaInsets = UIEdgeInsets(top: extra.top + want.top - have.top, left: extra.left + want.left - have.left,
                                                             bottom: extra.bottom + want.bottom - have.bottom, right: extra.right + want.right - have.right)
                window.layoutIfNeeded()
            }
            if controller.view.safeAreaInsets != want { problems.append("\(screen) at \(Int(size.width))x\(Int(size.height)): the check could not set the device's insets (\(controller.view.safeAreaInsets))") }
            problems += check(controller.view, in: window).map { "\(screen) at \(Int(size.width))x\(Int(size.height)): \($0)" }
            // ORCHARD_LAYOUT_SHOTS=DIR: a picture of the screen, upright, at 2x, for review.
            if let dir = ProcessInfo.processInfo.environment["ORCHARD_LAYOUT_SHOTS"], size.height > size.width {
                let format = UIGraphicsImageRendererFormat()
                format.scale = 2
                let image = UIGraphicsImageRenderer(bounds: window.bounds, format: format).image { window.layer.render(in: $0.cgContext) }
                let name = screen.replacingOccurrences(of: " ", with: "_").replacingOccurrences(of: "(", with: "").replacingOccurrences(of: ")", with: "")
                try? image.pngData()?.write(to: URL(fileURLWithPath: "\(dir)/\(name)@\(Int(size.width))x\(Int(size.height)).png"))
            }
            window.isHidden = true
        }
        return problems
    }

    /// Runs `check` once the app has launched (iOS ends an app whose launch takes as long
    /// as the check does on a slow Mac), then prints its problems and ends the app.
    static func start(_ check: @escaping () -> [String]) {
        DispatchQueue.main.async { finish(check()) }
    }

    /// Prints the problems and ends the app: status 0 without any.
    static func finish(_ problems: [String]) -> Never {
        setvbuf(stdout, nil, _IOLBF, 0)
        problems.forEach { print("LAYOUT: \($0)") }
        print(problems.isEmpty ? "LAYOUT OK" : "LAYOUT FAILED: \(problems.count) problems")
        exit(problems.isEmpty ? 0 : 1)
    }

    private static func describe(_ view: UIView) -> String {
        if let label = view as? UILabel { return "label \"\(label.text ?? "")\"" }
        return String(describing: type(of: view))
    }

    private static func labels(_ view: UIView) -> [UILabel] {
        (view as? UILabel).map { [$0] } ?? view.subviews.flatMap(labels)
    }

    /// Text that wraps must get its width from the layout, never from its own wish
    /// to be narrow or wide: where that wish decides, iOS versions decide differently
    /// (iOS 12 made the Storage access page's text about two letters wide). So each
    /// such label is laid out wanting no width, then all it can get, and must not move.
    private static func undecided(_ root: UIView, in window: UIWindow) -> [String] {
        let wrapping = labels(root).filter { $0.numberOfLines != 1 && !($0.text ?? "").isEmpty }
        let saved = wrapping.map { ($0.contentHuggingPriority(for: .horizontal), $0.contentCompressionResistancePriority(for: .horizontal)) }
        func widths(hug: UILayoutPriority, resist: UILayoutPriority) -> [CGFloat] {
            for label in wrapping {
                label.setContentHuggingPriority(hug, for: .horizontal)
                label.setContentCompressionResistancePriority(resist, for: .horizontal)
                label.invalidateIntrinsicContentSize()
            }
            root.setNeedsLayout()
            window.layoutIfNeeded()
            return wrapping.map { $0.bounds.width }
        }
        // 990: far above the system's own 750 and 250, below the 999 a screen
        // decides a width with (StatusController's column, keepNote).
        let narrow = widths(hug: UILayoutPriority(990), resist: UILayoutPriority(1))
        let wide = widths(hug: UILayoutPriority(1), resist: UILayoutPriority(990))
        for (label, (hug, resist)) in zip(wrapping, saved) {
            label.setContentHuggingPriority(hug, for: .horizontal)
            label.setContentCompressionResistancePriority(resist, for: .horizontal)
        }
        root.setNeedsLayout()
        window.layoutIfNeeded()
        return zip(wrapping, zip(narrow, wide)).compactMap { label, w in
            abs(w.0 - w.1) > 0.5 ? "\(describe(label)) has no width of its own: \(Int(w.0)) to \(Int(w.1)), as the system picks" : nil
        }
    }

    private static func check(_ root: UIView, in window: UIWindow) -> [String] {
        var problems = undecided(root, in: window)
        func visit(_ view: UIView, clip: CGRect) {
            guard !view.isHidden, view.alpha > 0 else { return }
            let frame = view.convert(view.bounds, to: window)
            if view.hasAmbiguousLayout { problems.append("\(describe(view)) has no definite size or place") }
            if frame.minX < clip.minX - 0.5 || frame.maxX > clip.maxX + 0.5 || frame.minY < clip.minY - 0.5 || frame.maxY > clip.maxY + 0.5 {
                problems.append("\(describe(view)) at \(frame) is outside \(clip)")
            }
            if let label = view as? UILabel, let text = label.attributedText, text.length > 0 {
                // Each word as the label draws it: its own attributes, on one line.
                let string = text.string as NSString
                var at = 0
                while at < string.length {
                    let space = string.rangeOfCharacter(from: .whitespacesAndNewlines, options: [], range: NSRange(location: at, length: string.length - at))
                    let end = space.location == NSNotFound ? string.length : space.location
                    if end > at {
                        let word = text.attributedSubstring(from: NSRange(location: at, length: end - at))
                        let width = word.boundingRect(with: CGSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude),
                                                      options: [.usesLineFragmentOrigin], context: nil).width
                        if width > label.bounds.width + 0.5 {
                            problems.append("\(describe(view)) is \(Int(label.bounds.width)) wide, which breaks \"\(word.string)\" (\(Int(ceil(width))) wide)")
                            break
                        }
                    }
                    at = end + 1
                }
                let needed = label.sizeThatFits(CGSize(width: label.bounds.width, height: .greatestFiniteMagnitude)).height
                if needed > label.bounds.height + 1 { problems.append("\(describe(view)) is cut off (\(Int(label.bounds.height)) of \(Int(needed)) high)") }
            }
            // A scroll view's content may go past its frame, vertically only.
            var inner = clip
            if let scroll = view as? UIScrollView {
                if scroll.contentSize.width > scroll.bounds.width + 0.5 { problems.append("scrolls sideways (\(scroll.contentSize.width) in \(scroll.bounds.width))") }
                inner = CGRect(x: frame.minX, y: -.greatestFiniteMagnitude / 2, width: frame.width, height: .greatestFiniteMagnitude)
            }
            view.subviews.forEach { visit($0, clip: inner) }
        }
        visit(root, clip: window.bounds)
        return problems
    }
}
#endif
