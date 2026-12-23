import PDFKit
import ReadiumNavigator
import SwiftUI
import UIKit

/// Hosts a Readium navigator and wires up page-turning input.
final class ReaderHostViewController: UIViewController, UIGestureRecognizerDelegate {
    enum TapZone { case left, middle, right }
    enum ReadingMovement { case began, completed, cancelled }

    /// What the reader does in response to input.
    struct Actions {
        /// In scroll mode taps don't turn pages; they only show or hide the toolbars.
        var isScrolling: () -> Bool
        var onTapCenter: () -> Void
        var onPageTurn: () -> Void
        var onReadingMovement: (ReadingMovement) -> Void
        /// "Highlight" and "Note" in the text selection menu
        var onHighlightSelection: () -> Void
        var onNoteOnSelection: () -> Void
        /// "Read from here" in the text selection menu
        var onReadFromSelection: () -> Void
        /// PDF: opens the highlight under a tap (in navigator view coordinates), if any.
        var openPDFHighlight: (CGPoint) -> Bool
    }

    /// Custom items added to the text selection menu, next to Copy, Look Up and Share.
    static let editingActions = EditingAction.defaultActions + [
        EditingAction(title: "Highlight", action: #selector(highlightSelection)),
        EditingAction(title: "Note", action: #selector(addNoteToSelection)),
        EditingAction(title: "Read from here", action: #selector(readFromSelection)),
    ]

    let navigator: VisualNavigator & UIViewController
    private let actions: Actions
    /// Must be kept alive, or the navigator stops responding to edge taps.
    private var directionalAdapter: DirectionalNavigationAdapter?
    /// PDFKit clears the selection before a tap is recognized, so it's noted when the touch begins.
    private var tapStartedOnSelection = false

    init(navigator: VisualNavigator & UIViewController, actions: Actions) {
        self.navigator = navigator
        self.actions = actions
        super.init(nibName: nil, bundle: nil)
    }

    // The navigator passes its custom menu actions up the responder chain to here.
    @objc func highlightSelection() { actions.onHighlightSelection() }
    @objc func addNoteToSelection() { actions.onNoteOnSelection() }
    @objc func readFromSelection() { actions.onReadFromSelection() }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not supported") }

    override func viewDidLoad() {
        super.viewDidLoad()
        addChild(navigator)
        navigator.view.frame = view.bounds
        navigator.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(navigator.view)
        navigator.didMove(toParent: self)

        // Observe native swipes and scrolls alongside Readium's recognizers.
        let pan = UIPanGestureRecognizer(target: self, action: #selector(handleReadingPan(_:)))
        pan.maximumNumberOfTouches = 1
        pan.cancelsTouchesInView = false
        pan.delegate = self
        navigator.view.addGestureRecognizer(pan)

        if navigator is PDFNavigatorViewController {
            installPDFTapRecognizer()
        } else {
            installNavigatorInput()
        }
    }

    /// EPUB: Readium's input events. Edge taps and arrow/space keys turn
    /// pages; any other tap shows or hides the toolbars.
    private func installNavigatorInput() {
        let adapter = DirectionalNavigationAdapter(
            pointerPolicy: .init(types: [.mouse, .touch]),
            animatedTransition: true,
            onNavigation: { [weak self] in self?.directionalNavigationRequested() }
        )
        adapter.bind(to: navigator)
        directionalAdapter = adapter

        navigator.addObserver(.activate { [weak self] _ in
            self?.actions.onTapCenter()
            return true
        })
    }

    /// PDF: Readium's tap recognizer waits for PDFKit's own single-tap
    /// recognizers to fail, which on recent iOS versions never happens, so
    /// taps are recognized here instead, alongside PDFKit's.
    private func installPDFTapRecognizer() {
        let tap = UITapGestureRecognizer(target: self, action: #selector(handlePDFTap(_:)))
        tap.delegate = self
        tap.cancelsTouchesInView = false
        // Let double-tap-to-zoom win over a single tap.
        for case let doubleTap as UITapGestureRecognizer in allGestureRecognizers(in: navigator.view)
        where doubleTap.numberOfTapsRequired == 2 {
            tap.require(toFail: doubleTap)
        }
        navigator.view.addGestureRecognizer(tap)

        // Keyboard: arrows and space still go through Readium.
        let adapter = DirectionalNavigationAdapter(
            pointerPolicy: .init(types: []),
            animatedTransition: true,
            onNavigation: { [weak self] in self?.directionalNavigationRequested() }
        )
        adapter.bind(to: navigator)
        directionalAdapter = adapter
    }

    @objc private func handlePDFTap(_ gesture: UITapGestureRecognizer) {
        // With text selected, a tap belongs to the selection: it shows the menu or clears it.
        if tapStartedOnSelection { return }
        let point = gesture.location(in: navigator.view)
        if actions.openPDFHighlight(point) { return }
        if actions.isScrolling() { return actions.onTapCenter() }
        let zone = Self.zone(for: point.x, width: navigator.view.bounds.width)
        guard zone != .middle else { return actions.onTapCenter() }
        Task {
            actions.onReadingMovement(.began)
            let moved = zone == .left
                ? await navigator.goLeft(options: .animated)
                : await navigator.goRight(options: .animated)
            actions.onReadingMovement(moved ? .completed : .cancelled)
            if moved { actions.onPageTurn() }
        }
    }

    private func directionalNavigationRequested() {
        actions.onReadingMovement(.began)
        actions.onReadingMovement(.completed)
        actions.onPageTurn()
    }

    @objc private func handleReadingPan(_ gesture: UIPanGestureRecognizer) {
        switch gesture.state {
        case .began:
            actions.onReadingMovement(.began)
        case .ended:
            let distance = gesture.translation(in: navigator.view)
            actions.onReadingMovement(hypot(distance.x, distance.y) >= 32 ? .completed : .cancelled)
        case .cancelled, .failed:
            actions.onReadingMovement(.cancelled)
        default:
            break
        }
    }

    /// Left and right 30% (at least 80pt) turn pages, matching Readium's EPUB edges.
    static func zone(for x: CGFloat, width: CGFloat) -> TapZone {
        let edge = max(80, width * 0.3)
        if x <= edge { return .left }
        if x >= width - edge { return .right }
        return .middle
    }

    private func pdfView(in view: UIView) -> PDFView? {
        view as? PDFView ?? view.subviews.lazy.compactMap(pdfView(in:)).first
    }

    private func allGestureRecognizers(in view: UIView) -> [UIGestureRecognizer] {
        (view.gestureRecognizers ?? []) + view.subviews.flatMap(allGestureRecognizers(in:))
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard gestureRecognizer is UITapGestureRecognizer else { return true }
        // Readium only learns of PDF selections later, so ask PDFKit.
        tapStartedOnSelection = pdfView(in: navigator.view)?.currentSelection.map { !($0.string ?? "").isEmpty } ?? false
        return true
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        true
    }
}

/// Puts the host view controller into SwiftUI.
struct ReaderContainer: UIViewControllerRepresentable {
    let viewController: ReaderHostViewController

    func makeUIViewController(context: Context) -> ReaderHostViewController { viewController }
    func updateUIViewController(_ uiViewController: ReaderHostViewController, context: Context) {}
}
