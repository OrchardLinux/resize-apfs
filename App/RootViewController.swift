import UIKit
import ResizeCore

/// One scrolling page per workflow state, the header and error above it, and
/// the state's action pinned at the bottom (the SwiftUI RootView's structure).
final class RootViewController: UIViewController, UIScrollViewDelegate {
    let model: AppModel
    private let scroll = UIScrollView()
    private let page = UIStackView()
    private let footer = UIStackView()
    private let footerBar = UIView()
    /// The app name or back/cancel row stays put above the scrolling page.
    private let headerBar = UIView()
    private let headerSlot = UIStackView()
    private let headerRule = UIView()
    private var headerKey = ""
    private var pageIdentity = ""
    /// What the page and footer showed last; they are rebuilt only when it changes,
    /// so a poll that brings nothing new never replaces a view under the user's finger.
    private var pageKey = ""
    private var footerKey = ""
    private var editor: EditorPage?
    private var ticker: Timer?

    init(model: AppModel) {
        self.model = model
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }

    var metrics: Metrics { Metrics(traits: traitCollection, width: view.bounds.width) }
    override var preferredStatusBarStyle: UIStatusBarStyle { .lightContent }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = Theme.background
        scroll.keyboardDismissMode = .interactive
        scroll.alwaysBounceVertical = true
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.delegate = self
        view.addSubview(scroll)
        headerBar.backgroundColor = Theme.background
        headerBar.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(headerBar)
        headerSlot.axis = .vertical
        headerSlot.translatesAutoresizingMaskIntoConstraints = false
        headerBar.addSubview(headerSlot)
        headerRule.backgroundColor = Theme.line
        headerRule.alpha = 0
        headerRule.translatesAutoresizingMaskIntoConstraints = false
        headerBar.addSubview(headerRule)
        page.axis = .vertical
        page.translatesAutoresizingMaskIntoConstraints = false
        scroll.addSubview(page)
        footerBar.backgroundColor = Theme.background
        footerBar.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(footerBar)
        footer.axis = .vertical; footer.spacing = 12
        footer.translatesAutoresizingMaskIntoConstraints = false
        footerBar.addSubview(footer)
        let guide = view.safeAreaLayoutGuide
        // The page fills the width minus the margins, up to the content width. The
        // fill wins over labels' resistance to wrapping (999 > 750), the caps always hold.
        let width = page.widthAnchor.constraint(equalTo: scroll.widthAnchor, constant: -2 * metrics.side)
        width.priority = UILayoutPriority(999)
        let widthCap = page.widthAnchor.constraint(lessThanOrEqualTo: scroll.widthAnchor, constant: -2 * metrics.side)
        let footerWidth = footer.widthAnchor.constraint(equalTo: footerBar.widthAnchor, constant: -2 * metrics.side)
        footerWidth.priority = UILayoutPriority(999)
        let footerCap = footer.widthAnchor.constraint(lessThanOrEqualTo: footerBar.widthAnchor, constant: -2 * metrics.side)
        let headerWidth = headerSlot.widthAnchor.constraint(equalTo: headerBar.widthAnchor, constant: -2 * metrics.side)
        headerWidth.priority = UILayoutPriority(999)
        let headerCap = headerSlot.widthAnchor.constraint(lessThanOrEqualTo: headerBar.widthAnchor, constant: -2 * metrics.side)
        headerTop = headerSlot.topAnchor.constraint(equalTo: guide.topAnchor, constant: metrics.headerTop)
        sideConstraints = [width, widthCap, footerWidth, footerCap, headerWidth, headerCap]
        NSLayoutConstraint.activate([
            headerBar.topAnchor.constraint(equalTo: view.topAnchor),
            headerBar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            headerBar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            headerTop!,
            headerSlot.bottomAnchor.constraint(equalTo: headerBar.bottomAnchor, constant: -10),
            headerSlot.centerXAnchor.constraint(equalTo: headerBar.centerXAnchor),
            headerSlot.widthAnchor.constraint(lessThanOrEqualToConstant: metrics.contentWidth), headerWidth, headerCap,
            headerRule.leadingAnchor.constraint(equalTo: headerBar.leadingAnchor),
            headerRule.trailingAnchor.constraint(equalTo: headerBar.trailingAnchor),
            headerRule.bottomAnchor.constraint(equalTo: headerBar.bottomAnchor),
            headerRule.heightAnchor.constraint(equalToConstant: 1 / UIScreen.main.scale),
            scroll.topAnchor.constraint(equalTo: headerBar.bottomAnchor),
            scroll.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            scroll.bottomAnchor.constraint(equalTo: footerBar.topAnchor),
            page.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor, constant: 8),
            page.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor, constant: -16),
            page.centerXAnchor.constraint(equalTo: scroll.centerXAnchor),
            // Scrolls up and down only: the content is as wide as the screen.
            scroll.contentLayoutGuide.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor),
            page.widthAnchor.constraint(lessThanOrEqualToConstant: metrics.contentWidth), width, widthCap,
            footerBar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            footerBar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            footerBar.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            footerFilled[0], footerFilled[1],
            footer.centerXAnchor.constraint(equalTo: footerBar.centerXAnchor),
            footer.widthAnchor.constraint(lessThanOrEqualToConstant: metrics.contentWidth), footerWidth, footerCap,
        ])
        model.onChange = { [weak self] in self?.render() }
        model.onPreview = { [weak self] in self?.renderFooter() }
        NotificationCenter.default.addObserver(self, selector: #selector(keyboard(_:)), name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(keyboard(_:)), name: UIResponder.keyboardWillHideNotification, object: nil)
        render()
    }
    private var sideConstraints: [NSLayoutConstraint] = []
    private var headerTop: NSLayoutConstraint?
    /// The bar around the buttons; without buttons it takes no room at all, and the page
    /// scrolls to the bottom of the screen with its own padding under it.
    private lazy var footerFilled = [footer.topAnchor.constraint(equalTo: footerBar.topAnchor, constant: 12),
                                     footer.bottomAnchor.constraint(equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -16)]
    private lazy var footerEmpty = [footerBar.topAnchor.constraint(equalTo: view.bottomAnchor), footer.heightAnchor.constraint(equalToConstant: 0),
                                    footer.topAnchor.constraint(equalTo: footerBar.topAnchor)]

    /// A hairline under the header once the page scrolls beneath it.
    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        headerRule.alpha = scrollView.contentOffset.y > -scrollView.adjustedContentInset.top + 1 ? 1 : 0
    }

    override func traitCollectionDidChange(_ previous: UITraitCollection?) {
        super.traitCollectionDidChange(previous)
        pageIdentity = ""; editor = nil; headerKey = ""
        render()
    }
    override func viewWillTransition(to size: CGSize, with coordinator: UIViewControllerTransitionCoordinator) {
        super.viewWillTransition(to: size, with: coordinator)
        coordinator.animate(alongsideTransition: nil) { [weak self] _ in self?.pageIdentity = ""; self?.editor = nil; self?.headerKey = ""; self?.render() }
    }

    @objc private func keyboard(_ note: Notification) {
        let end = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect) ?? .zero
        let overlap = note.name == UIResponder.keyboardWillHideNotification ? 0 : max(0, view.bounds.maxY - view.convert(end, from: nil).minY - footerBar.bounds.height)
        scroll.contentInset.bottom = overlap
        scroll.scrollIndicatorInsets.bottom = overlap
    }

    /// Operation pages share one identity so progress and reconnecting keep their scroll position.
    private var identity: String {
        if model.accessPhase != .ready { return "access" }
        if model.restarting { return "restarting" }
        if model.showsProgress { return "operation" }
        return model.state.rawValue
    }

    /// Where a page sits in the flow, so moving to a later one slides forward and
    /// going back slides back. Progress and results fade: they are not navigation.
    private func rank(_ identity: String) -> Int {
        switch identity {
        case ScreenState.overview.rawValue: return 1
        case ScreenState.editor.rawValue: return 2
        case ScreenState.review.rawValue: return 3
        case "operation", ScreenState.completed.rawValue, ScreenState.stopped.rawValue: return 4
        default: return 0
        }
    }

    func render() {
        guard isViewLoaded else { return }
        let m = metrics
        // The screen stays on while the progress page is up: a device that goes to
        // sleep holds up the resize (four long stalls in an iPhone XR's shrink).
        UIApplication.shared.isIdleTimerDisabled = model.showsProgress || model.accessPhase == .getting
        // The page as it looks now, to animate away from when the state changes.
        let leaving = identity != pageIdentity && !pageIdentity.isEmpty && view.window != nil
        let previous = pageIdentity
        let snapshot = leaving ? view.snapshotView(afterScreenUpdates: false) : nil
        sideConstraints.forEach { $0.constant = -2 * m.side }
        headerTop?.constant = m.headerTop
        let header = "\(model.state == .editor || model.state == .review ? model.state.rawValue : "app")|\(m.regular)|\(m.narrow)"
        if header != headerKey {
            headerSlot.arrangedSubviews.forEach { $0.removeFromSuperview() }
            headerSlot.addArrangedSubview(Pages(self, m).header())
            headerKey = header
        }
        let changedPage = identity != pageIdentity
        if changedPage { pageIdentity = identity; editor = nil }
        let keys = renderKeys()
        if model.state == .editor, let editor, !changedPage {
            if keys.page != pageKey { editor.update() }
        } else if changedPage || keys.page != pageKey || identity == "operation" {
            page.arrangedSubviews.forEach { $0.removeFromSuperview() }
            page.spacing = m.sectionGap
            for view in Pages(self, m).build() { page.addArrangedSubview(view) }
        }
        pageKey = keys.page
        renderFooter(keys.footer, force: changedPage)
        if changedPage { scroll.layoutIfNeeded(); scroll.setContentOffset(CGPoint(x: 0, y: -scroll.adjustedContentInset.top), animated: false) }
        if let snapshot { transition(from: snapshot, previous: previous) }
        let ticking = identity == "operation"
        if ticking && ticker == nil {
            ticker = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.render() }
        } else if !ticking { ticker?.invalidate(); ticker = nil }
    }

    /// Rebuilds the footer when what it shows changed: on every render, and while
    /// the bar is dragged, so the Review button enables as soon as the size is valid
    /// rather than when the finger lifts (at most once per change of its state).
    func renderFooter(_ key: String? = nil, force: Bool = false) {
        guard isViewLoaded else { return }
        let key = key ?? renderKeys().footer
        guard force || key != footerKey else { return }
        footer.arrangedSubviews.forEach { $0.removeFromSuperview() }
        for view in Pages(self, metrics).footer() { footer.addArrangedSubview(view) }
        footerBar.isHidden = footer.arrangedSubviews.isEmpty
        let empty = footer.arrangedSubviews.isEmpty
        NSLayoutConstraint.deactivate(empty ? footerFilled : footerEmpty)
        NSLayoutConstraint.activate(empty ? footerEmpty : footerFilled)
        footerKey = key
    }

    /// Everything the page and footer are built from, except the snapshot's
    /// capture time, which changes on every poll.
    private func renderKeys() -> (page: String, footer: String) {
        let encoded = model.snapshotKey
        let editing = [model.targetText, model.freeText, model.targetBytes.map(String.init) ?? "-", "\(model.createLinux)", "\(model.eraseFollowing)", model.reviewedPlan?.id.uuidString ?? "-"]
        let page = (["\(model.accessPhase)", model.state.rawValue, model.error ?? "-", "\(model.busy)", "\(model.connectionOK)", model.connectionMessage ?? "-", encoded] + editing).joined(separator: "|")
        let footer = ["\(model.accessPhase)", model.state.rawValue, model.error ?? "-", "\(model.busy)", model.layout?.issue ?? "-", "\(model.unchanged)", "\(model.localPlan != nil)",
                      model.operation?.status.rawValue ?? "-", "\(model.restarting)", model.operation?.currentStep?.rawValue ?? "-",
                      "\(model.operation?.onLastShrinkStep == true)", "\(model.operation?.stopRequested == true)"].joined(separator: "|")
        return (page, footer)
    }

    /// Slides the new page in over the old one (a short parallax push), or fades
    /// for progress, results and Reduce Motion.
    private func transition(from snapshot: UIView, previous: String) {
        view.layoutIfNeeded()
        snapshot.frame = view.bounds
        view.addSubview(snapshot)
        let old = rank(previous), new = rank(identity)
        let slide = !UIAccessibility.isReduceMotionEnabled && old != new && max(old, new) < 4 && min(old, new) > 0
        let direction: CGFloat = new > old ? 1 : -1
        let distance = view.bounds.width * 0.3
        let moving: [UIView] = [headerSlot, scroll, footerBar]
        moving.forEach { $0.alpha = 0; if slide { $0.transform = CGAffineTransform(translationX: direction * distance, y: 0) } }
        view.isUserInteractionEnabled = false
        UIView.animate(withDuration: slide ? 0.34 : 0.22, delay: 0, options: [.curveEaseOut], animations: {
            snapshot.alpha = 0
            if slide { snapshot.transform = CGAffineTransform(translationX: -direction * distance * 0.5, y: 0) }
            moving.forEach { $0.alpha = 1; $0.transform = .identity }
        }, completion: { [weak self] _ in
            snapshot.removeFromSuperview()
            self?.view.isUserInteractionEnabled = true
        })
    }

    func makeEditor(_ m: Metrics) -> EditorPage {
        let page = EditorPage(model: model, metrics: m, toolbar: keyboardToolbar())
        page.snapshotOffer = { [weak self] layout in self.map { Pages($0, m).snapshotOffer(layout, editor: true) } ?? nil }
        page.update()
        editor = page
        return page
    }

    private func keyboardToolbar() -> UIToolbar {
        let bar = UIToolbar(frame: CGRect(x: 0, y: 0, width: 320, height: 44))
        bar.barStyle = .black
        bar.tintColor = Theme.blue
        bar.items = [UIBarButtonItem(barButtonSystemItem: .flexibleSpace, target: nil, action: nil),
                     UIBarButtonItem(barButtonSystemItem: .done, target: self, action: #selector(dismissKeyboard))]
        return bar
    }
    @objc private func dismissKeyboard() { view.endEditing(true) }

    // MARK: Actions that present

    func confirmApply() {
        let message = model.isSimulator
            ? "Apply the changes you reviewed? This simulator build changes mock storage only."
            : "Apply these changes to internal storage? Keep power connected and do not restart until the result is verified."
        present(DialogController(title: "Start resizing?", message: message, action: "Start resize") { [weak self] in self?.model.apply() }, animated: true)
    }
    func confirmStop() {
        guard let operation = model.operation, operation.canStop else { return }
        present(DialogController(title: "Stop resizing?",
                                 message: "The current step finishes first. APFS keeps the size it has then and the partition stays \(Capacity.gb(operation.plan.before.backingBytes)). You can continue or grow APFS back later.",
                                 action: "Stop", cancel: "Keep resizing") { [weak self] in self?.model.stop() }, animated: true)
    }
    func confirmRenameSnapshot() {
        guard model.layout?.systemSnapshot?.renamable == true else { return }
        present(DialogController(title: "Rename and restart?",
                                 message: "The snapshot becomes orig-fs, as checkra1n’s Install Cydia does, and the device restarts. Nothing else on it changes.",
                                 action: "Restart") { [weak self] in self?.model.renameSnapshot() }, animated: true)
    }
    func confirmRemoveSnapshot() {
        guard let system = model.layout?.systemSnapshot else { return }
        let name = system.name
        if system.isUpdate {
            let further = system.heldBytes.flatMap { $0 > 0 ? "\(Capacity.gb($0)) further" : nil } ?? "further"
            present(DialogController(title: "Remove system snapshot?",
                                     message: "iOS then starts without it, as after checkra1n’s Install Cydia, and can shrink \(further). It can’t be brought back.",
                                     action: "Remove") { [weak self] in self?.model.removeSnapshot() }, animated: true)
            return
        }
        present(DialogController(title: "Remove snapshot \(name)?",
                                 message: "checkra1n’s Restore System will no longer work until a new snapshot is taken. iOS can then shrink further.",
                                 action: "Remove") { [weak self] in self?.model.removeSnapshot() }, animated: true)
    }
    func showTechnical() {
        guard let layout = model.layout else { return }
        presentSheet(TechnicalViewController(layout: layout, isMock: model.isSimulator))
    }
    func showMockLab() { presentSheet(MockLabViewController(model: model)) }
    private func presentSheet(_ controller: UIViewController) {
        let navigation = UINavigationController(rootViewController: controller)
        navigation.modalPresentationStyle = .formSheet
        let bar = navigation.navigationBar
        bar.barStyle = .black
        bar.isTranslucent = false
        bar.barTintColor = Theme.background
        bar.tintColor = Theme.blue
        bar.titleTextAttributes = [.foregroundColor: Theme.ink, .font: Theme.font(15, .semibold)]
        navigation.view.backgroundColor = Theme.background
        present(navigation, animated: true)
    }
}
