import SwiftUI
import UIKit
import PencilKit
import os

struct PageStack: UIViewControllerRepresentable {
    let session: EditorSession

    func makeUIViewController(context: Context) -> PageStackController {
        let controller = PageStackController(session: session)
        session.canvas = controller
        return controller
    }

    func updateUIViewController(_ controller: PageStackController, context: Context) {}
}

private extension UIView {
    var firstResponderInside: UIView? {
        if isFirstResponder { return self }
        for subview in subviews {
            if let found = subview.firstResponderInside { return found }
        }
        return nil
    }
}

@MainActor
final class PageStackController: UIViewController, UIScrollViewDelegate, PKCanvasViewDelegate,
                                 InkObserver, EditorCanvasControlling, UIGestureRecognizerDelegate, UIDropInteractionDelegate, UITextViewDelegate,
                                 UIPencilInteractionDelegate {
    private let session: EditorSession
    private var document: NotebookDocument { session.document }
    private let scrollView = PageScrollView()
    private let contentView = StackContentView()
    private lazy var addPageCard = AddPageCard { [weak self] in self?.addPageAtEnd() }
    /// The room under the last page the card takes, with the gap above the tools; kept while a pinch is under way.
    private var addPageRoom: CGFloat = 0
    /// A drag past the last page and what it shows, which follows the pages while it falls back once let go.
    private var endPull = PageEndPullGesture(reach: PageEndPull.reach)
    private let endPullView = PageEndPull()
    private var endPullFalls = false
    /// How fast the finger was moving along the pull as it lifted, in points a second.
    private var endPullLift: CGFloat = 0
    private let anchor = ResponderAnchor()
    private let toolbox: Toolbox
    private let undoProxy: CanvasUndoProxy
    private let signposter = OSSignposter(category: "editor")

    private var layout = PageStackLayout()
    private var pages: [NotebookPage] = []
    private var fitScale: CGFloat = 1
    private var bakedScale: CGFloat = 1
    private(set) var zoom: CGFloat = 1
    private(set) var minimumZoom: CGFloat = 1
    let maximumZoom: CGFloat = 5
    /// Set while a pinch let go near the page's width is carried the rest of the way to it.
    private var snapsToWidth = false

    private var slots: [UUID: PageSlotView] = [:]
    private var canvases: [UUID: PageCanvasView] = [:]
    private var pool: [PageCanvasView] = []
    /// Continuous stack ink surface (`layout.alone == nil`): 1 canvas for homogeneous pages, 2 when light and dark mix.
    private let stackInkView = StackInkCoordinator()
    /// Passthrough layer above `stackInkView` hosting each slot's paired `PageOverlaySlotView` (tape, handles, typing, find, tutor marks, board cards).
    private let overInkContainer = PassThroughContainerView()
    /// In-flight disk loads for pages entering the stack window.
    private var stackLoadTasks: [UUID: Task<Void, Never>] = [:]
    /// Suppresses redundant self-reload in `didReplaceInkOf` when committing multi-page edits directly from the stack canvas.
    private var isCommittingInk = false
    /// Whether the editor is currently using the continuous stack canvas (true for stacked pages, false for solo whiteboard or single flow).
    private var usesStackCanvas: Bool { layout.alone == nil }
    private var evensShown = EvenHighlights.isOn
    private var canvasWindow: ClosedRange<Int>?
    /// Whether light paper is being shown dark.
    private var night = false
    private var isApplyingDrawing = false
    private var isBaking = false
    private var paperLevel = 0
    private var lastBounds: CGRect = .zero
    private var isModalShowing = false
    private var keepsAnchor = false
    /// Handwriting to Text: the strokes written since the pen last rested, by page, each known by when it was begun.
    private var unreadWriting: [UUID: Set<Date>] = [:]
    /// The wait for the pen to rest and the reading after it. Writing that goes on cancels it.
    private var typingTimer: Task<Void, Never>?
    private var lastTyped: InkTyping.Last?
    private let laser = LaserTrailView()
    private lazy var laserGesture = UILongPressGestureRecognizer(target: self, action: #selector(pointLaser))
    private(set) var isPresenting = false
    /// The recording being replayed with its ink, and how far it has got.
    private var replay: (timeline: ReplayTimeline, time: TimeInterval)?
    /// The ink each live canvas shows for the replay.
    private var replayPages: [UUID: ReplayInk.Page] = [:]
    /// The overlay for selecting ink across pages, while that is on, and what has been caught.
    private var inkLasso: InkLassoOverlay?
    private var inkSelection: InkSelection = [:]
    /// Text boxes caught inside the lasso with the ink, such as the labels of a figure the assistant drew, by page. They
    /// move, turn and resize with the ink.
    private var caughtItems: [UUID: Set<UUID>] = [:]
    /// The caught ink's pages as the document held them when the ink was caught or last changed from here.
    private var caughtPages: [UUID: PKDrawing] = [:]
    /// A line or a colour being tried on what is caught. The pages show it, and nothing is saved until it is settled.
    private var inkTrial: InkTrial?
    private var inkTrialCount = 0
    /// A catch of more strokes than this has what is tried on it worked out off the main thread.
    var inkTrialAtOnce = 32
    /// Selecting ink as a mode of its own locks the pages. The tray's lasso lays the same overlay and locks nothing.
    private var isSelectingInk = false
    private var lassoMoveOrigin: CGPoint?
    private var isMovingInk = false
    private lazy var lassoPan = GripPan(target: self, action: #selector(lassoPanned))
    /// Where a finger scrolls, one that lands on what the lasso caught drags it.
    private lazy var lassoDrag = GripPan(target: self, action: #selector(lassoPanned))
    /// Whichever of the two is holding caught ink.
    private weak var lassoHolder: UIPanGestureRecognizer?
    /// Scrolls the pages under ink a finger holds. The scroll view's own drag is spent on that finger.
    private lazy var heldScroll = UIPanGestureRecognizer(target: self, action: #selector(scrolledUnderHeldInk))
    private lazy var lassoTap = UITapGestureRecognizer(target: self, action: #selector(lassoTapped))
    /// Whether the touch now tapping is one that lassos: the Pencil, or a finger where fingers draw.
    private var lassoTapDraws = false
    /// Scrolls the pages while ink is held near the top or the foot of them.
    private var lassoScroll: CADisplayLink?
    /// How far the box round caught ink stands turned, for as long as the same ink stays caught.
    private var inkTurn: CGFloat = 0
    /// Takes hold of a handle on the box round caught ink, with the Pencil or a finger.
    private lazy var inkGrip = GripPan(target: self, action: #selector(inkGripped))
    /// The handle a drag has hold of, the box as it stood when it was taken, where in the stack the touch came down,
    /// and the longest the drag may make a side.
    private var inkShaping: (handle: InkHandle, box: InkBox, start: CGPoint, most: CGFloat)?
    /// Whether the touch now on a handle is a finger, which could be a resting hand.
    private var inkGripIsFinger = false
    /// A shape a tap picked up whole: the page its record is kept on, and the record. Its strokes are what is caught,
    /// and the overlay lies over the pages for it even where the lasso isn't in hand, taking only touches on its box.
    private var pickedShape: (pageID: UUID, record: ShapeRecord)?
    /// A point of the picked shape being dragged: which, the shape and its stroke as the drag found them, where the
    /// stroke is, and where in the stack the touch came down.
    private var shapeShaping: (index: Int, shape: SnappedShape, stroke: PKStroke, pageID: UUID, place: Int, start: CGPoint)?
    /// The held loop that started the selection, while Keep Circle can still put it back as the circle it reads as.
    private var heldLoop: (pageID: UUID, stamp: Date, circle: PKStroke, name: String)? {
        didSet { if session.canKeepHeldLoop != (heldLoop != nil) { session.canKeepHeldLoop = heldLoop != nil } }
    }
    /// Find in the notebook: the marks on each page, and the match being shown.
    private var isFinding = false
    private var findRects: [UUID: [CGRect]] = [:]
    private var findCurrent: FindMatch?
    /// Selecting a PDF page's own text: the overlay that takes the drag, where the drag began and what is selected.
    private var textOverlay: TextSelectOverlay?
    private var textAnchor: (index: Int, point: CGPoint)?
    private var textSelection: (pageID: UUID, selection: TextSelection)?
    private var textRequest = 0
    private let pdfText = PDFTextReader()
    private lazy var textPan = UIPanGestureRecognizer(target: self, action: #selector(textPanned))
    private lazy var textTap = UITapGestureRecognizer(target: self, action: #selector(textTapped))
    /// A finger drag that starts on one of the assistant's marks moves it, before it is kept or dismissed.
    private lazy var markPan = UIPanGestureRecognizer(target: self, action: #selector(markPanned))
    private var markDrag: (pageID: UUID, id: String, last: CGPoint, before: [UUID: [AgentMark]])?
    /// While a shape is picked from the strip over the tray: the overlay that takes the drags, and where on which page one began.
    private var shapeOverlay: ShapeOverlay?
    /// Draw and Hold under way: the shape a stroke was straightened into while the pen is still down, shown over the
    /// pages in place of the ink, and put on the page when the pen lifts.
    private var heldShape: HeldShape?
    private var shapeDrag: (pageID: UUID, start: CGPoint)?
    private lazy var shapePan = GripPan(target: self, action: #selector(shapePanned))
    /// Nothing on the page can be changed by hand while it is presented or replayed, while ink or text is being
    /// selected, or while it is being searched.
    private var isLocked: Bool { isPresenting || replay != nil || isSelectingInk || isFinding || textOverlay != nil }
    /// The zoom window: what it covers, the strip it is written in, and the outline on the page of what it shows.
    private var zoomWindow: ZoomWindow?
    private var zoomPanel: ZoomWindowPanel?
    private var zoomCanvas: PageCanvasView?
    private var zoomPaper: PagePaperView?
    private var zoomTarget: ZoomTargetView?
    private var zoomLevel = 1
    private var zoomDragOrigin: CGPoint?
    private var zoomAdvance: DispatchWorkItem?
    private var zoomReachedBand = false
    private var selectionView: ItemSelectionView?
    /// The selected item's view, while it offers VoiceOver the selection's actions.
    private weak var arrangedItemView: PageItemView?
    private var cropView: ItemCropView?
    private var linkTitles = LinkTitles()
    private var textView: UITextView?
    private var typing: ItemSelection?
    /// What has been typed and the ticks that followed its lines; the box's style is read from the page.
    private var typed: TextBox?
    /// The width a box of formulas alone has while its source is typed. On the page it is as wide as the formulas are set,
    /// which is too narrow for their source, so the editor widens it and its tab sets this; the page never keeps it.
    private var typingWidth: CGFloat?
    /// The edit the text view asked to make: where, what goes in, and the text it should leave.
    private var pendingEdit: (range: NSRange, text: String, result: String)?
    /// The ticks of the last 200 texts typed, newest last, for when the text view's own undo brings one back.
    private var typedTicks: [(text: String, ticks: Set<Int>)] = []
    private lazy var checkTap = UITapGestureRecognizer(target: self, action: #selector(tappedTypedCheckbox))
    private var typingMarkers: TextMarkersView?
    private var keyboardOverlap: CGFloat = 0
    private var mirrored: String?
    private var fingersDraw = false
    let strokeHold = StrokeHoldRecognizer()
    private lazy var itemTap = UITapGestureRecognizer(target: self, action: #selector(tappedPage))
    private lazy var itemHold = UILongPressGestureRecognizer(target: self, action: #selector(heldPage))
    private var itemHoldIsFinger = false
    private lazy var tapeTap = UITapGestureRecognizer(target: self, action: #selector(tappedTape))
    private lazy var wolframTap = UITapGestureRecognizer(target: self, action: #selector(tappedWolframFlag))
    /// The Pencil set down on a Wolfram flag lifts its ink at once, so the tap that shows the code leaves no dot.
    private lazy var wolframFlagGuard: TouchDownGuard = {
        let guarded = TouchDownGuard()
        guarded.touchedDown = { [weak self] touch in
            guard let self, self.replay == nil, self.textOverlay == nil,
                  let source = self.wolframCode(at: touch.location(in: self.scrollView)), let page = source.item?.pageID else { return }
            self.dropDot(onPage: page)
        }
        return guarded
    }()
    private lazy var checkBadgeTap = UITapGestureRecognizer(target: self, action: #selector(tappedCheckBadge))
    /// The Pencil set down on a derivation check badge lifts its ink at once, so tapping it leaves no dot.
    private lazy var checkBadgeGuard: TouchDownGuard = {
        let guarded = TouchDownGuard()
        guarded.touchedDown = { [weak self] touch in
            guard let self, self.replay == nil, self.textOverlay == nil,
                  let hit = self.checkBadge(at: touch.location(in: self.scrollView)) else { return }
            self.dropDot(onPage: hit.pageID)
        }
        return guarded
    }()
    private lazy var fingerTaps: [(tap: FingerTap, recognizer: UITapGestureRecognizer)] = FingerTap.allCases.map { tap in
        let recognizer = UITapGestureRecognizer(target: self, action: #selector(fingersTapped))
        recognizer.numberOfTapsRequired = tap.taps
        recognizer.numberOfTouchesRequired = tap.touches
        return (tap, recognizer)
    }
    /// The whiteboard that is open on its own, the zoom the stack of pages was left at, and where each board was left.
    private var soloID: UUID? {
        didSet { if session.openBoard != soloID { session.openBoard = soloID } }
    }
    private var stackZoom: CGFloat = 1
    private var boardViews: [UUID: (center: CGPoint, zoom: CGFloat)] = [:]
    private var isSolo: Bool { layout.solo != nil }
    /// How the pages flow while writing, and the page shown on its own in single flow. The stack comes back
    /// while ink is selected across pages, which needs them all laid out.
    private var pageFlow = PageFlow.continuous
    private var singleID: UUID?
    private var isSingle: Bool { pageFlow == .single && !isSelectingInk }
    private var lastSafeTop: CGFloat = 0
    /// The view's top in its window at the last change of size, to tell a bar going above the pages from one below.
    private var lastTop: CGFloat?
    private var hasAppeared = false
    /// While the width keeps changing, as when a divider is dragged, the pages are magnified as they are and laid out
    /// at the new width once it rests.
    private var resizeSettle: DispatchWorkItem?
    private var lastWidthChange: CFTimeInterval = 0
    /// The place a drag of the width keeps from its first step, and where that left the scroll, so the steps don't drift.
    private var heldPlace: (place: ReadersPlace, offset: CGPoint)?
    private var firstInkPage: UUID?
    private var firstInkReported = false
    private let openedAt = CACurrentMediaTime()
    private var openInterval: OSSignpostIntervalState?

    /// Called once when the first visible page has its ink on screen (for tests and the open signpost).
    var onFirstInk: ((TimeInterval) -> Void)?

    init(session: EditorSession, toolbox: Toolbox = .shared) {
        self.session = session
        self.toolbox = toolbox
        undoProxy = CanvasUndoProxy(document: session.document.undoManager)
        super.init(nibName: nil, bundle: nil)
        openInterval = signposter.beginInterval("Open to first ink")
        document.inkObserver = self
        document.onStructureChange = { [weak self] in self?.pagesDidChange() }
        pages = document.pages
        linkTitles = LinkTitles(pages: pages, notebooks: session.notebookTitles)
        pageFlow = session.pageFlow
        rebuildLayout()
    }

    required init?(coder: NSCoder) { fatalError() }

    var liveCanvasCount: Int { usesStackCanvas ? stackInkView.activeCanvases.count : canvases.count }
    var liveSlotCount: Int { slots.count }
    /// The whiteboard that is open on its own, if one is.
    var openBoardID: UUID? { soloID }
    var paperPixelCount: Int { slots.values.reduce(0) { $0 + ($1.paper?.pixelCount ?? 0) } }
    var zoomWindowRect: CGRect? { zoomWindow?.rect }
    var isPaperDrawn: Bool { slots.values.allSatisfy { $0.paper?.isDrawn ?? false } }
    /// How many times the pages have been laid out at a new scale (for tests).
    private(set) var bakeCount = 0

    func canvas(forPage index: Int) -> PageCanvasView? {
        guard pages.indices.contains(index) else { return nil }
        let id = pages[index].id
        return usesStackCanvas ? stackInkView.canvas(containingPage: id) : canvases[id]
    }

    /// The `PageSlotView` for `index`, when that page is currently in the live window.
    func slotView(forPage index: Int) -> PageSlotView? {
        pages.indices.contains(index) ? slots[pages[index].id] : nil
    }

    /// The ink currently displayed on the canvas for page `index`, in that page's local points.
    func displayedInk(forPage index: Int) -> PKDrawing? {
        guard pages.indices.contains(index) else { return nil }
        let id = pages[index].id
        if !usesStackCanvas { return canvases[id]?.ink }
        guard let canvas = stackInkView.canvas(containingPage: id),
              let projection = stackInkView.projection(for: canvas) else { return nil }
        let live = canvas.ink.strokes
        let localDelta = projection.localOffset(for: id)
        // Map each live stroke back through its projected owner when counts match, else slice projectedPages.
        if live.count == projection.projectedFlat.count {
            let owned = zip(projection.projectedFlat, live).compactMap { entry, stroke in
                entry.owner == id ? StackInk.translated(stroke, by: localDelta) : nil
            }
            return PKDrawing(strokes: owned)
        }
        let strokes = (projection.projectedPages[id] ?? []).map { StackInk.translated($0, by: localDelta) }
        return PKDrawing(strokes: strokes)
    }

    /// The per-page VoiceOver element for `index`: the page's canvas in single/solo mode, or its accessibility proxy in stack mode.
    func pageAccessibilityElement(forPage index: Int) -> UIView? {
        guard pages.indices.contains(index) else { return nil }
        let id = pages[index].id
        return usesStackCanvas ? slots[id]?.inkAccessibility : canvases[id]
    }

    private func canvas(forPageID id: UUID) -> PageCanvasView? {
        usesStackCanvas ? stackInkView.canvas(containingPage: id) : canvases[id]
    }

    private func isPageInkLoaded(_ id: UUID) -> Bool {
        usesStackCanvas ? stackInkView.loadedPages.contains(id) : canvases[id]?.isLoaded == true
    }

    /// Translation from `pageID`'s page-local points into the coordinates of the canvas showing it.
    func canvasOffset(forPage index: Int) -> CGVector {
        guard pages.indices.contains(index) else { return .zero }
        let id = pages[index].id
        guard usesStackCanvas, let canvas = stackInkView.canvas(containingPage: id),
              let projection = stackInkView.projection(for: canvas) else { return .zero }
        return projection.canvasOffset(for: id)
    }

    // MARK: View

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .desk
        night = PaperNight.isOn(traitCollection)
        scrollView.frame = view.bounds
        scrollView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        scrollView.delegate = self
        scrollView.contentInsetAdjustmentBehavior = .never
        scrollView.delaysContentTouches = false
        scrollView.bouncesZoom = true
        scrollView.panGestureRecognizer.allowedTouchTypes = Self.scrollTouchTypes
        scrollView.scrollsToTop = false
        view.addSubview(scrollView)
        scrollView.addSubview(contentView)
        contentView.stackInk = stackInkView
        stackInkView.hostView = contentView
        stackInkView.overInkContainer = overInkContainer
        stackInkView.targetAtPoint = { [weak self] point in self?.stackInkTarget(at: point) }
        stackInkView.isOnBoardCard = { [weak self] point in self?.isPointOnBoardCard(point) ?? false }
        stackInkView.isErasing = { [weak self] in self?.toolbox.tool is PKEraserTool }
        overInkContainer.frame = contentView.bounds
        overInkContainer.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        contentView.addSubview(overInkContainer)
        addPageCard.isHidden = true
        scrollView.addSubview(addPageCard)
        endPullView.isHidden = true
        scrollView.addSubview(endPullView)
        anchor.undoProxy = undoProxy
        anchor.onResign = { [weak self] in DispatchQueue.main.async { self?.reclaimAnchor() } }
        anchor.frame = .zero
        view.addSubview(anchor)
        laser.frame = view.bounds
        laser.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(laser)
        laserGesture.minimumPressDuration = 0
        laserGesture.allowableMovement = .greatestFiniteMagnitude
        laserGesture.cancelsTouchesInView = false
        laserGesture.delegate = self
        laserGesture.isEnabled = false
        view.addGestureRecognizer(laserGesture)
        view.addInteraction(UIDropInteraction(delegate: self))
        view.addInteraction(UIPencilInteraction(delegate: self))
        if PencilGestures.squeezeIsScripted {
            let squeeze = UITapGestureRecognizer(target: self, action: #selector(scriptedSqueeze))
            squeeze.numberOfTouchesRequired = 2
            view.addGestureRecognizer(squeeze)
        }
        // Two and three fingers cancel the dot the first finger may have begun where fingers draw.
        for (tap, recognizer) in fingerTaps where !(tap == .twoFingers && PencilGestures.squeezeIsScripted) {
            recognizer.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
            recognizer.cancelsTouchesInView = tap != .doubleTap
            recognizer.delaysTouchesEnded = tap != .doubleTap
            recognizer.delegate = self
            view.addGestureRecognizer(recognizer)
        }
        itemTap.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue)]
        itemHold.minimumPressDuration = 0.45
        for recognizer in [itemTap, itemHold, strokeHold, tapeTap, wolframTap, checkBadgeTap] {
            recognizer.cancelsTouchesInView = false
            recognizer.delaysTouchesEnded = false
            recognizer.delegate = self
            scrollView.addGestureRecognizer(recognizer)
        }
        scrollView.addGestureRecognizer(wolframFlagGuard)
        scrollView.addGestureRecognizer(checkBadgeGuard)
        strokeHold.onTouchDown = { [weak self] in self?.session.onTouchDown?() }
        strokeHold.fingersDraw = { [weak self] in self?.effectivePolicy == .anyInput }
        strokeHold.onPencilDown = { FingerDrawHint.pencilTouched() }
        strokeHold.onFingerDrag = { [weak self] in self?.fingerDragged() }
        strokeHold.onPenHeld = { [weak self] points in self?.straightenHeldStroke(points) ?? false }
        strokeHold.onHeldPenMoved = { [weak self] point in self?.adjustHeldShape(to: point) }
        strokeHold.onHeldPenLifted = { [weak self] in self?.putDownHeldShape() }
        for pan in [lassoPan, textPan, inkGrip] {
            pan.maximumNumberOfTouches = 1
            pan.allowedTouchTypes = Self.scrollTouchTypes + [NSNumber(value: UITouch.TouchType.pencil.rawValue)]
        }
        lassoDrag.maximumNumberOfTouches = 1
        for pan in [lassoDrag, heldScroll] { pan.allowedTouchTypes = Self.scrollTouchTypes }
        for recognizer in [lassoPan, lassoDrag, heldScroll, lassoTap, inkGrip] { recognizer.delegate = self }
        scrollView.addGestureRecognizer(heldScroll)
        lassoTap.allowedTouchTypes = lassoPan.allowedTouchTypes
        markPan.maximumNumberOfTouches = 1
        markPan.allowedTouchTypes = Self.scrollTouchTypes
        markPan.delegate = self
        scrollView.addGestureRecognizer(markPan)
        scrollView.yieldsDrag = { [weak self] pan in
            guard let self else { return false }
            return self.fingerMovesInk(pan) || self.agentMark(at: self.stackPoint(pan)) != nil
        }
        scrollView.holdsZoom = { [weak self] in self?.inkShaping != nil || self?.shapeShaping != nil }
        shapePan.maximumNumberOfTouches = 1
        shapePan.delegate = self
        NotificationCenter.default.addObserver(self, selector: #selector(toolChanged), name: Toolbox.didChange, object: toolbox)
        NotificationCenter.default.addObserver(self, selector: #selector(agentMarksDidChange), name: AgentLayer.didChange, object: session.agentLayer)
        setDrawingPolicy(session.drawingInput.policy)
        registerForTraitChanges([UITraitUserInterfaceStyle.self, UITraitAccessibilityContrast.self]) { (self: Self, _) in
            self.updatePageEdges()
            self.updateNight()
        }
        NotificationCenter.default.addObserver(self, selector: #selector(settingsChanged), name: UserDefaults.didChangeNotification, object: nil)
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (self: Self, _) in
            self.layoutZoomPanel()
            self.updateInsets()
        }
        NotificationCenter.default.addObserver(self, selector: #selector(sceneDidActivate), name: UIScene.didActivateNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(keyboardChanged), name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
        watchTypeStrip()
        NotificationCenter.default.addObserver(self, selector: #selector(secondScreenChanged), name: .maniculeExternalDisplayChanged, object: nil)
        for name in [UIScene.willDeactivateNotification, Notification.Name.maniculeCloseEditor] {
            NotificationCenter.default.addObserver(self, selector: #selector(finishTyping), name: name, object: nil)
            NotificationCenter.default.addObserver(self, selector: #selector(settleTriedInk), name: name, object: nil)
        }
    }

    /// Fingers and the trackpad scroll and zoom; the Pencil never does.
    private static let scrollTouchTypes = [NSNumber(value: UITouch.TouchType.direct.rawValue),
                                           NSNumber(value: UITouch.TouchType.indirectPointer.rawValue)]

    /// The system's Only Draw with Apple Pencil switch may have been changed while the app was away.
    @objc private func sceneDidActivate() { setDrawingPolicy(drawingPolicy) }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        hasAppeared = true
        keepsAnchor = true
        toolTrayDidChange()
    }

    /// With a keyboard attached, a menu closing or Tab moves keyboard focus and the system has the anchor resign
    /// with nothing taking its place: the page keys and ⌘Z would go with it.
    private func reclaimAnchor() {
        guard keepsAnchor, textView == nil, !isModalShowing, !anchor.isFirstResponder, let window = view.window else { return }
        var presenter = window.rootViewController
        while let presented = presenter?.presentedViewController {
            if presented.isFirstResponder { return }
            presenter = presented
        }
        if window.firstResponderInside != nil { return }
        anchor.becomeFirstResponder()
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        keepsAnchor = false
        endTextEditing()
        dropInkTrial()
        typingTimer?.cancel()
        session.dish = nil
        ExternalDisplay.shared.end(for: self)
        anchor.resignFirstResponder()
        IdleTimer.shared.hold(false, by: self)
    }

    override func viewSafeAreaInsetsDidChange() {
        super.viewSafeAreaInsetsDidChange()
        let top = view.safeAreaInsets.top
        guard lastBounds != .zero, top != lastSafeTop else { return }
        lastSafeTop = top
        if isPresenting {
            present(page: pendingPage ?? currentPage)
        } else {
            updateInsets()
            scrollView.contentOffset = clamped(scrollView.contentOffset)
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let bounds = view.bounds
        guard bounds.width > 0, bounds.height > 0, bounds.size != lastBounds.size else { return }
        // A new widescreen page fills the width and the height the pages have in landscape, as in Notability.
        if bounds.width > bounds.height { PageSize.fitWidescreen(width: max(bounds.width - trayAside * 2, bounds.width / 2), height: pageArea.height) }
        let isFirst = lastBounds == .zero
        let top = windowTop
        defer { lastTop = top }
        // The pages keep the reader's place once they are on screen. Presenting, a replay, an open whiteboard and a
        // page shown on its own keep their own.
        if !isFirst, hasAppeared, layout.alone == nil, !isPresenting, replay == nil {
            let old = lastBounds.size
            lastBounds = bounds
            return old.width == bounds.width ? keepPlace(fromHeight: old.height, top: top) : keepPlace(from: old)
        }
        // While presenting or replaying, the page being shown is the session's: a panel comes in beside the pages,
        // and the scroll position is mid-change when the view resizes.
        let page = isFirst ? session.currentPage : isPresenting || replay != nil ? pendingPage ?? session.currentPage : currentPage
        let middle = isFirst || !isSolo ? nil : boardMiddle(of: lastBounds.size)
        lastBounds = bounds
        if isFirst {
            firstInkPage = pages.indices.contains(page) ? pages[page].id : nil
            lastSafeTop = view.safeAreaInsets.top
            if pages.indices.contains(page) {
                if pages[page].isBoard { soloID = pages[page].id }
                singleID = pages[page].id
            }
            rebuildLayout()
        }
        measure()
        layoutZoomPanel()
        bake(zoom: zoom)
        if let middle {
            center(on: middle)
        } else if isSolo {
            placeBoard()
        } else {
            scrollToPage(page, animated: false)
        }
        updateWindow(force: true)
        if isPresenting { present(page: page) }
        resizeZoomWindow()
    }

    private var windowTop: CGFloat? { view.window.map { view.convert(CGPoint.zero, to: $0).y } }

    /// Only the height changed, as when the tabs, a bar or a keyboard come or go: nothing moves and nothing is laid out again.
    private func keepPlace(fromHeight old: CGFloat, top: CGFloat?) {
        var offset = scrollView.contentOffset
        // When it was the top edge that moved, the pages stay where they were on the screen.
        if let top, let lastTop, abs(top - lastTop) <= abs(view.bounds.height - old) + 0.5 { offset.y += top - lastTop }
        if resizeSettle == nil {
            minimumZoom = min(smallestZoom, zoom)
            scrollView.minimumZoomScale = minimumZoom / zoom
        }
        layoutZoomPanel()
        updateInsets()
        scrollView.contentOffset = clamped(offset)
        updateWindow()
        resizeZoomWindow()
    }

    /// The width changed, as when the iPad turns or a divider is dragged: the same point of the page stays at the same
    /// spot of the view, at the same zoom. While the width keeps changing the pages are magnified as they are, and laid
    /// out again once it rests or they have grown or shrunk too far.
    private func keepPlace(from old: CGSize) {
        scrollView.setContentOffset(scrollView.contentOffset, animated: false)
        let now = CACurrentMediaTime(), ratio = fitScale(forWidth: view.bounds.width) / fitScale
        let dragging = now - lastWidthChange < 0.3, magnifies = dragging && abs(log2(ratio)) < 0.5
        let place = dragging ? held ?? readersPlace(in: old) : readersPlace(in: old)
        lastWidthChange = now
        layoutZoomPanel()
        if magnifies {
            isBaking = true
            scrollView.minimumZoomScale = min(scrollView.minimumZoomScale, ratio)
            scrollView.maximumZoomScale = max(scrollView.maximumZoomScale, ratio)
            scrollView.zoomScale = ratio
            isBaking = false
            updateInsets()
            resizeSettle?.cancel()
            let settle = DispatchWorkItem { [weak self] in self?.settleResize() }
            resizeSettle = settle
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3, execute: settle)
        } else {
            measure()
            bake(zoom: zoom)
        }
        restore(place)
        heldPlace = (place, scrollView.contentOffset)
        updateWindow(force: !magnifies)
        resizeZoomWindow()
    }

    /// The width has rested: the pages are laid out at the scale they are already shown at.
    private func settleResize() {
        guard resizeSettle != nil, !scrollView.isZooming else { return }
        let place = held ?? readersPlace(in: view.bounds.size)
        bake(zoom: zoom)
        restore(place)
        heldPlace = nil
        updateWindow(force: true)
    }

    /// The held place, unless something has scrolled since.
    private var held: ReadersPlace? {
        heldPlace.flatMap { $0.offset == scrollView.contentOffset ? $0.place : nil }
    }

    /// Measures the view again if the pages are still magnified from a change of width.
    private func catchUpWithWidth() {
        guard let settle = resizeSettle else { return }
        settle.cancel()
        resizeSettle = nil
        measure()
    }

    /// A point of the stack and where it was in the view, as a share of the view's size; or the top of a page, when
    /// that is where the reader went.
    private struct ReadersPlace {
        let point: CGPoint
        let share: CGPoint
        let pageTop: Int?
    }

    /// What is being worked on, if it shows, else the page being gone to, else the middle of the view.
    private func readersPlace(in size: CGSize) -> ReadersPlace {
        let scale = max(effectiveScale, 0.001), offset = scrollView.contentOffset
        var spot = CGPoint(x: size.width / 2, y: size.height / 2)
        var pageTop: Int?
        if let focus = focusRect.map({ CGPoint(x: $0.midX, y: $0.midY) }), CGRect(origin: .zero, size: size).contains(focus) {
            spot = focus
        } else if let pendingPage, layout.frames.indices.contains(pendingPage) {
            pageTop = pendingPage
        } else if !pages.isEmpty {
            let index = layout.pageIndex(atY: (offset.y + scrollView.contentInset.top) / scale + PageStackLayout.margin / 2)
            if abs(offset.y - pageTopOffset(index)) < 1 { pageTop = index }
        }
        return ReadersPlace(point: CGPoint(x: (offset.x + spot.x) / scale, y: (offset.y + spot.y) / scale),
                            share: CGPoint(x: spot.x / size.width, y: spot.y / size.height), pageTop: pageTop)
    }

    private func restore(_ place: ReadersPlace) {
        let scale = effectiveScale, size = view.bounds.size
        var offset = CGPoint(x: place.point.x * scale - place.share.x * size.width, y: place.point.y * scale - place.share.y * size.height)
        if let page = place.pageTop, layout.frames.indices.contains(page) { offset.y = pageTopOffset(page) }
        scrollView.contentOffset = clamped(offset)
    }

    /// A text box being typed in, a selection, Find's match or the zoom window's outline, in the view's points.
    private var focusRect: CGRect? {
        let item: UIView? = textView ?? cropView ?? selectionView
        if let item, let slot = item.superview { return view.convert(item.frame, from: slot) }
        if let match = findCurrent, let index = index(of: match.pageID), layout.isLaidOut(index, in: pages) {
            let frame = layout.frames[index]
            return view.convert(match.rect.offsetBy(dx: frame.minX, dy: frame.minY).scaled(by: bakedScale), from: contentView)
        }
        if let zoomTarget, !zoomTarget.isHidden { return view.convert(zoomTarget.frame, from: contentView) }
        if let bounds = inkLasso?.selectionBounds { return view.convert(bounds.scaled(by: bakedScale), from: contentView) }
        return nil
    }

    override var keyCommands: [UIKeyCommand]? {
        guard !isModalShowing else { return [] }
        // While typing, every key belongs to the text box.
        guard textView == nil else { return [UIKeyCommand(title: String(localized: "Done"), action: #selector(finishTyping), input: UIKeyCommand.inputEscape)] }
        var commands = [
            UIKeyCommand(title: String(localized: "Next Page"), action: #selector(nextPage), input: UIKeyCommand.inputPageDown),
            UIKeyCommand(title: String(localized: "Previous Page"), action: #selector(previousPage), input: UIKeyCommand.inputPageUp),
            UIKeyCommand(title: String(localized: "Scroll Down"), action: #selector(lineDown), input: UIKeyCommand.inputDownArrow),
            UIKeyCommand(title: String(localized: "Scroll Up"), action: #selector(lineUp), input: UIKeyCommand.inputUpArrow),
            UIKeyCommand(title: String(localized: "Scroll Down a Screen"), action: #selector(screenDown), input: " "),
            UIKeyCommand(title: String(localized: "Scroll Up a Screen"), action: #selector(screenUp), input: " ", modifierFlags: .shift),
            UIKeyCommand(title: String(localized: "First Page"), action: #selector(firstPage), input: UIKeyCommand.inputUpArrow, modifierFlags: .command),
            UIKeyCommand(title: String(localized: "Last Page"), action: #selector(lastPage), input: UIKeyCommand.inputDownArrow, modifierFlags: .command),
            UIKeyCommand(title: String(localized: "First Page"), action: #selector(firstPage), input: UIKeyCommand.inputHome),
            UIKeyCommand(title: String(localized: "Last Page"), action: #selector(lastPage), input: UIKeyCommand.inputEnd),
            UIKeyCommand(title: isSolo ? String(localized: "Actual Size") : String(localized: "Fit Width"), action: #selector(fitWidth), input: "0", modifierFlags: .command),
            UIKeyCommand(title: isSolo ? String(localized: "Show Everything") : String(localized: "Fit Page"), action: #selector(fitWholePage), input: "9", modifierFlags: .command),
        ]
        // While something is selected the arrows move it, a point or ten with Shift, instead of the page.
        let arrows = [(UIKeyCommand.inputUpArrow, String(localized: "Move Up")), (UIKeyCommand.inputDownArrow, String(localized: "Move Down")),
                      (UIKeyCommand.inputLeftArrow, String(localized: "Move Left")), (UIKeyCommand.inputRightArrow, String(localized: "Move Right"))]
        let nudges = !canNudge ? [] : arrows.flatMap { input, title in
            [UIKeyCommand(title: title, action: #selector(nudge), input: input),
             UIKeyCommand(title: title, action: #selector(nudge), input: input, modifierFlags: .shift)]
        }
        if canNudge { commands.removeAll { $0.action == #selector(lineDown) || $0.action == #selector(lineUp) } }
        // Presenting, and in single flow, the side arrows turn the page too.
        let presenting = !(isPresenting || layout.single != nil) || canNudge ? [] : [
            UIKeyCommand(title: String(localized: "Next Page"), action: #selector(nextPage), input: UIKeyCommand.inputRightArrow),
            UIKeyCommand(title: String(localized: "Previous Page"), action: #selector(previousPage), input: UIKeyCommand.inputLeftArrow),
        ]
        // Ink the lasso caught is deleted and let go the same way. In Select Ink, Escape is the bar's Done.
        let hasInk = session.selection == nil && canNudge
        let selected = session.selection == nil && !hasInk ? [] : cropView != nil ? [
            UIKeyCommand(title: String(localized: "Cancel"), action: #selector(cancelCrop), input: UIKeyCommand.inputEscape),
            UIKeyCommand(title: String(localized: "Done"), action: #selector(keepCrop), input: "\r"),
        ] : [
            UIKeyCommand(title: String(localized: "Delete"), action: #selector(deleteSelectedItem), input: UIKeyCommand.inputDelete),
            UIKeyCommand(action: #selector(deleteSelectedItem), input: "\u{8}"),
        ] + (hasInk && isSelectingInk ? [] : [UIKeyCommand(title: String(localized: "Done"), action: #selector(clearSelection), input: UIKeyCommand.inputEscape)])
        for command in commands + nudges + presenting + selected { command.wantsPriorityOverSystemBehavior = true }
        return commands + nudges + presenting + selected
    }

    /// Something the arrows can move: a selected item that isn't being cropped, or ink the lasso caught.
    private var canNudge: Bool {
        !isPresenting && !document.isReadOnly && (session.selection != nil && cropView == nil || inkLasso != nil && !inkSelection.isEmpty)
    }

    /// One undo step per press.
    @objc private func nudge(_ command: UIKeyCommand) {
        guard let input = command.input, let offset = ItemStep.nudge(input, shift: command.modifierFlags.contains(.shift)) else { return }
        if session.selection != nil {
            selectionView?.apply(.move(offset))
        } else {
            moveInkSelection(by: offset, copying: false)
        }
    }

    @objc private func nextPage() { session.step(1) }
    @objc private func previousPage() { session.step(-1) }
    @objc private func lineDown() { scrollBy(viewportFraction: 0.12, animated: true) }
    @objc private func lineUp() { scrollBy(viewportFraction: -0.12, animated: true) }
    @objc private func screenDown() { scrollBy(viewportFraction: 0.9, animated: true) }
    @objc private func screenUp() { scrollBy(viewportFraction: -0.9, animated: true) }
    @objc private func firstPage() { session.go(to: 0) }
    @objc private func lastPage() { session.go(to: pages.count - 1) }
    @objc private func fitWidth() { fit(.width) }
    @objc private func fitWholePage() { fit(.page) }

    // MARK: Layout and zoom

    private var effectiveScale: CGFloat { bakedScale * scrollView.zoomScale }

    /// What a slot is drawn from. Ink hashes change on every save and never need a slot rebuilt.
    private struct SlotKey: Equatable {
        let id: UUID
        let background: PageBackground
        let paperColorRaw: String
        let size: CGSize
        let day: String?
        let spacing: CGFloat

        init(_ page: NotebookPage) {
            id = page.id
            background = page.background
            paperColorRaw = page.paperColorRaw
            size = page.size
            day = page.day
            spacing = page.spacingFactor
        }
    }

    private func bake(zoom newZoom: CGFloat) {
        catchUpWithWidth()
        bakeCount += 1
        zoom = min(max(newZoom, minimumZoom), maximumZoom)
        bakedScale = zoom * fitScale
        paperLevel = 0
        isBaking = true
        scrollView.minimumZoomScale = min(scrollView.minimumZoomScale, 1)
        scrollView.maximumZoomScale = max(scrollView.maximumZoomScale, 1)
        scrollView.zoomScale = 1
        contentView.transform = .identity
        contentView.frame = CGRect(x: 0, y: 0, width: layout.size.width * bakedScale, height: layout.size.height * bakedScale)
        overInkContainer.frame = contentView.bounds
        scrollView.contentSize = contentView.frame.size
        scrollView.minimumZoomScale = minimumZoom / zoom
        scrollView.maximumZoomScale = maximumZoom / zoom
        scrollView.pinchGestureRecognizer?.allowedTouchTypes = Self.scrollTouchTypes
        for (id, slot) in slots {
            guard let index = index(of: id) else { continue }
            position(slot, at: index)
            slot.paper?.fit(unit: fitScale, zoom: zoom)
            if let canvas = slot.canvas { place(canvas, in: slot) }
            slot.layoutItems(scale: bakedScale)
            showFind(in: slot)
            showAgentMarks(in: slot)
        }
        if usesStackCanvas { placeStackCanvases() }
        showSelection()
        inkLasso?.scale = bakedScale
        textOverlay?.scale = bakedScale
        layoutZoomTarget()
        updateInsets()
        isBaking = false
    }

    private func position(_ slot: PageSlotView, at index: Int) {
        let frame = layout.frames[index].scaled(by: bakedScale)
        slot.frame = frame
        slot.overInk?.frame = frame
    }

    private func updateInsets() {
        // The stack's own margins either side of the pages are never scrolled into: the pages sit in the middle while
        // they fit, and once wider than the view a drag sideways stops at their edges. Negative insets take the
        // margins off the scrollable width.
        let margin = layout.solo == nil ? PageStackLayout.margin * scrollView.contentSize.width / max(layout.size.width, 1) : 0
        let horizontal = max(0, (scrollView.bounds.width - scrollView.contentSize.width + margin * 2) / 2) - margin
        // On an iPhone a page shorter than the screen sits under the bar rather than in the middle of it.
        let vertical = Device.isPhone && !isPresenting ? 0 : max(0, (scrollView.bounds.height - scrollView.contentSize.height) / 2)
        // Room to centre the first and last page while presenting.
        let slack = isPresenting ? scrollView.bounds.height / 2 : 0
        let panel = zoomPanel.map { view.bounds.maxY - $0.frame.minY } ?? 0
        if !scrollView.isZooming && !scrollView.isZoomBouncing {
            let free = scrollView.bounds.height - view.safeAreaInsets.top - scrollView.contentSize.height - toolsObscured - toolsObscuredTop
            addPageRoom = showsAddPage ? max(free, Self.addPageHeight + Space.x3) : 0
        }
        // A tray down a side covers the page's edge only while the page is wider than the room beside it.
        let side = toolsObscuredSide
        scrollView.contentInset = UIEdgeInsets(top: max(vertical + view.safeAreaInsets.top + toolsObscuredTop, slack),
                                               left: max(horizontal, side.left - margin),
                                               bottom: max(vertical, toolsObscured + addPageRoom, slack, panel,
                                                           textView != nil ? typingObscured : isFinding ? keyboardOverlap : 0),
                                               right: max(horizontal, side.right - margin))
        layoutAddPage()
    }

    private static let addPageHeight: CGFloat = 72

    /// Under the last page, which in single flow is there only while it is the page shown.
    private var showsAddPage: Bool {
        Device.isPhone && !isSolo && !isPresenting && !document.isReadOnly && !pages.isEmpty && (layout.single.map { $0 == pages.count - 1 } ?? true)
    }

    /// The card fills the room under the last page down to the tools; it sits out a pinch, which doesn't scale it.
    private func layoutAddPage() {
        guard showsAddPage, addPageRoom > 0, !scrollView.isZooming, let last = layout.frames.last else {
            addPageCard.isHidden = true
            return
        }
        addPageCard.isHidden = false
        addPageCard.frame = CGRect(x: last.minX * bakedScale, y: scrollView.contentSize.height,
                                   width: last.width * bakedScale, height: addPageRoom - Space.x3)
    }

    private func clamped(_ offset: CGPoint) -> CGPoint {
        let inset = scrollView.contentInset
        let minX = -inset.left, minY = -inset.top
        let maxX = max(minX, scrollView.contentSize.width + inset.right - scrollView.bounds.width)
        let maxY = max(minY, scrollView.contentSize.height + inset.bottom - scrollView.bounds.height)
        return CGPoint(x: min(max(offset.x, minX), maxX), y: min(max(offset.y, minY), maxY))
    }

    private func index(of id: UUID) -> Int? { pages.firstIndex { $0.id == id } }

    /// The page under a line 30% down the viewport, or the last page once the scroll can't go further,
    /// so a short last page can still become current.
    var currentPage: Int {
        if let alone = layout.alone { return alone }
        guard effectiveScale > 0, !pages.isEmpty else { return 0 }
        let inset = scrollView.adjustedContentInset
        let maxY = scrollView.contentSize.height + inset.bottom - scrollView.bounds.height
        if maxY > -inset.top + 1, scrollView.contentOffset.y >= maxY - 1 { return pages.count - 1 }
        return layout.pageIndex(atY: (scrollView.contentOffset.y + scrollView.adjustedContentInset.top + scrollView.bounds.height * 0.3) / effectiveScale)
    }

    func setZoom(_ newZoom: CGFloat) {
        guard !pages.isEmpty else { return }
        let page = currentPage
        if isSolo {
            let middle = boardMiddle()
            bake(zoom: newZoom)
            center(on: middle)
            return updateWindow(force: true)
        }
        bake(zoom: newZoom)
        let frame = layout.frames[page]
        scrollView.contentOffset = clamped(CGPoint(x: (frame.minX + 40) * bakedScale - scrollView.contentInset.left,
                                                   y: (frame.minY + 40) * bakedScale - scrollView.contentInset.top))
        updateWindow(force: true)
    }

    /// The part of the view the pages show in: below the bar, above the zoom window. A whiteboard is kept by the
    /// middle of this, so it stays where it is when the tool tray comes and goes.
    private var pageArea: CGRect {
        var area = view.bounds.inset(by: UIEdgeInsets(top: view.safeAreaInsets.top, left: 0, bottom: 0, right: 0))
        if let zoomPanel { area.size.height = max(min(area.height, zoomPanel.frame.minY - area.minY), 80) }
        return area
    }

    /// The part of it pages can be read in: clear of the tool tray as well, at the top or the foot. A page is fitted into this.
    private var readableArea: CGRect {
        var area = pageArea
        let top = min(toolsObscuredTop, max(area.height - 80, 0))
        area.origin.y += top
        area.size.height -= top
        area.size.height = max(min(area.height, view.bounds.maxY - toolsObscured - area.minY), 80)
        return area
    }

    /// How far below the app's bar the bar for a selected item and the page ribbons reach over the pages.
    private static let barsDepth: CGFloat = 62

    /// How far a tray along the top pushes those bars down: they keep below it, as the editor lays them out.
    private var barsTrayClearance: CGFloat { toolsObscuredTop > 0 ? ToolTray.height + ToolTray.gap : 0 }

    /// Under a tray along the top.
    var toolsObscuredTop: CGFloat {
        guard session.showsToolTray, !session.toolsInRail, TrayEdge.current == .top else { return 0 }
        return ToolTray.height + ToolTray.gap * 2
    }

    /// Beside a tray down the left or the right.
    private var toolsObscuredSide: (left: CGFloat, right: CGFloat) {
        guard session.showsToolTray, !session.toolsInRail, TrayEdge.current.isVertical else { return (0, 0) }
        let width = ToolTray.height + ToolTray.gap * 2
        return TrayEdge.current == .leading ? (width, 0) : (0, width)
    }

    /// What the tool tray takes of the foot of the view while it shows: itself, the gap under it and what it stands on,
    /// the home indicator's margin or the zoom window.
    private var toolsObscured: CGFloat {
        guard session.showsToolTray, !session.toolsInRail, TrayEdge.current == .bottom else { return 0 }
        return ToolTray.height + ToolTray.gap + max(view.safeAreaInsets.bottom, zoomPanel.map { view.bounds.maxY - $0.frame.minY } ?? 0)
    }

    /// The zoom that fits the current page, not the widest one, so a small page can fill the screen.
    func fitZoom(_ fit: PageFit, page index: Int) -> CGFloat {
        guard layout.frames.indices.contains(index), fitScale > 0 else { return 1 }
        if layout.solo == index {
            guard fit == .page else { return 1 }
            let frame = boardFrame(index), area = readableArea
            return max(min(area.width / (frame.width * fitScale), area.height / (frame.height * fitScale)), minimumZoom)
        }
        let frame = layout.frames[index], area = readableArea, margin = PageStackLayout.margin
        let width = area.width / ((frame.width + margin * 2) * fitScale)
        return fit == .width ? width : min(width, area.height / ((frame.height + margin * 2) * fitScale))
    }

    func fit(_ fit: PageFit) {
        catchUpWithWidth()
        guard !pages.isEmpty, fitScale > 0 else { return }
        let index = pendingPage.flatMap { layout.frames.indices.contains($0) ? $0 : nil } ?? currentPage, frame = layout.frames[index], area = readableArea
        if layout.solo == index {
            // A whiteboard has no width to fit: it goes to its actual size about the same middle, or shows all that is on it.
            let shown = boardFrame(index), middle = fit == .page ? CGPoint(x: shown.midX, y: shown.midY) : boardMiddle()
            pendingPage = nil
            bake(zoom: min(fitZoom(fit, page: index), maximumZoom))
            center(on: middle, in: fit == .page ? area : nil)
            updateWindow(force: true)
            return session.pageDidChange(index)
        }
        let line = scrollView.bounds.height * 0.3
        let anchor = (scrollView.contentOffset.y + scrollView.adjustedContentInset.top + line) / effectiveScale
        let target = min(fitZoom(fit, page: index), maximumZoom)
        minimumZoom = min(minimumZoom, target)
        pendingPage = nil
        bake(zoom: target)
        let y: CGFloat = if fit == .page {
            frame.midY * bakedScale - area.midY
        } else if (frame.minY...frame.maxY).contains(anchor) {
            anchor * bakedScale - scrollView.adjustedContentInset.top - line
        } else {
            (frame.minY - PageStackLayout.gap / 2) * bakedScale - area.minY
        }
        scrollView.contentOffset = clamped(CGPoint(x: frame.midX * bakedScale - area.midX, y: y))
        // A short page centred by Fit Page can sit below the line that picks the current page; it stays current until the next scroll.
        if currentPage != index { pendingPage = index }
        updateWindow(force: true)
        session.pageDidChange(index)
    }

    /// The page an animated scroll is heading for. While it's set, the pages passed on the way don't become current.
    private var pendingPage: Int?

    func scrollToPage(_ index: Int, animated: Bool = false) {
        guard layout.frames.indices.contains(index), pages.indices.contains(index) else { return }
        if pages[index].isBoard { return openBoard(index) }
        let animated = animated && !isSolo
        closeBoard()
        if layout.single != nil { return turn(to: index, animated: animated) }
        let target = clamped(CGPoint(x: scrollView.contentOffset.x, y: pageTopOffset(index)))
        let moves = Motion.slides(animated && abs(target.y - scrollView.contentOffset.y) > 0.5, fading: scrollView.layer)
        pendingPage = moves ? index : nil
        scrollView.setContentOffset(target, animated: moves)
        if !moves { updateWindow() }
    }

    /// Where the scroll puts a page's top just under the bar.
    private func pageTopOffset(_ index: Int) -> CGFloat {
        (layout.frames[index].minY - PageStackLayout.gap / 2) * effectiveScale - scrollView.contentInset.top
    }

    func scrollBy(viewportFraction: CGFloat, animated: Bool = false) {
        let offset = scrollView.contentOffset
        let visible = scrollView.bounds.inset(by: scrollView.adjustedContentInset).height
        let target = clamped(CGPoint(x: offset.x, y: offset.y + viewportFraction * visible))
        let animated = Motion.slides(animated && target != offset, fading: scrollView.layer)
        scrollView.setContentOffset(target, animated: animated)
        if !animated { updateWindow() }
    }

    // MARK: Window of live pages

    private func visibleRange() -> ClosedRange<Int>? {
        guard effectiveScale > 0 else { return nil }
        return layout.range(from: scrollView.bounds.minY / effectiveScale, to: scrollView.bounds.maxY / effectiveScale)
    }

    /// Nothing is built before the first layout, which goes to the page the editor opens at and lays a board out alone.
    private func updateWindow(force: Bool = false) {
        guard isViewLoaded, lastBounds != .zero, !isBaking, let visible = visibleRange() else { return }
        let count = pages.count
        let window = layout.alone.map { $0...$0 } ?? max(0, visible.lowerBound - 1)...min(count - 1, visible.upperBound + 1)
        let stackMode = usesStackCanvas
        stackInkView.isEnabled = stackMode
        overInkContainer.isHidden = !stackMode
        if !stackMode, !stackInkView.activeCanvases.isEmpty { tearDownStackCanvases() }
        if force || window != canvasWindow {
            canvasWindow = window
            let keep = Set(pages[window].map(\.id))
            for id in Array(slots.keys) where !keep.contains(id) { removeSlot(id) }
            for index in window {
                let page = pages[index]
                let slot = slots[page.id] ?? makeSlot(page, at: index)
                if !stackMode, slot.canvas == nil, slot.card == nil { attachCanvas(page, to: slot) }
            }
            if stackMode { syncStackCanvases(for: window, force: force) }
            offerPageActions()
            pinInk()
            let prefetch = isSolo ? window : max(0, visible.lowerBound - 3)...min(count - 1, visible.upperBound + 3)
            document.prefetchInk(pages[prefetch].map(\.id))
        }
        let density = paperDensity()
        for index in canvasWindow ?? window {
            guard let slot = slots[pages[index].id] else { continue }
            if !stackMode, let canvas = slot.canvas { place(canvas, in: slot) }
            if slot.card == nil { updatePaper(in: slot, density: density) }
        }
        if stackMode { placeStackCanvases() }
        let page = currentPage
        if pendingPage == nil, page != session.currentPage { session.pageDidChange(page) }
        updateInkAppearance()
        dimOtherPages()
        mirrorPresentation()
    }

    /// While presenting, the pages either side of the one being shown step back.
    private func dimOtherPages() {
        let shown = pendingPage ?? session.currentPage
        let shownID = isPresenting && pages.indices.contains(shown) ? pages[shown].id : nil
        for (id, slot) in slots {
            let dimmed = shownID != nil && id != shownID
            let alpha: CGFloat = dimmed ? 0.25 : 1
            if slot.alpha != alpha { slot.alpha = alpha }
            slot.overInk?.setDimmed(dimmed)
        }
    }

    /// The tray's pens show ink as the current page will: light on Chalkboard, and on paper that is shown dark.
    private func updateInkAppearance() {
        let index = pendingPage ?? session.currentPage
        guard pages.indices.contains(index) else { return }
        let dark = pages[index].effectivePaperColor.inkAppearance == .dark, turned = pages[index].turnsDark(night)
        if session.inkIsLight != dark { session.inkIsLight = dark }
        if session.paperIsNight != turned { session.paperIsNight = turned }
    }

    @objc private nonisolated func settingsChanged() {
        Task { @MainActor [weak self] in
            self?.updateNight()
            self?.zoomPanel?.isLeftHanded = UserDefaults.standard.bool(forKey: SettingsKey.leftHanded)
            self?.updateTopTap()
            self?.updateEvenHighlights()
        }
    }

    /// Even Colour was switched: every canvas changes over at once, and no page counts as written on. The pictures of
    /// whiteboards on their cards and of the page on a second screen are drawn again.
    private func updateEvenHighlights() {
        let evens = EvenHighlights.isOn
        guard evens != evensShown else { return }
        evensShown = evens
        for canvas in allCanvases + pool where canvas.evens != evens { applyingDrawing { canvas.evens = evens } }
        for slot in slots.values where slot.card != nil { drawCard(in: slot) }
        mirrorPresentation()
    }

    /// A tap aimed at the bar often lands on the status bar, so that tap scrolls to the first page only where Settings asks.
    private func updateTopTap() {
        scrollView.scrollsToTop = !isSolo && UserDefaults.standard.bool(forKey: SettingsKey.topTapScrolls)
    }

    /// Light paper goes dark with the app, and comes back with it: its pages are made again.
    private func updateNight() {
        let now = PaperNight.isOn(traitCollection)
        guard now != night else { return }
        night = now
        guard isViewLoaded else { return }
        if session.isEditingText { finishTyping() }
        clearInkSelection()
        for (id, slot) in slots where slot.page.turnsDark(true) { removeSlot(id) }
        if usesStackCanvas { tearDownStackCanvases() }
        updateWindow(force: true)
        refreshZoomWindow()
        updateInkAppearance()
    }

    private func makeSlot(_ page: NotebookPage, at index: Int) -> PageSlotView {
        let slot = PageSlotView(page: page, night: night)
        // Half a point round each page: where two pages meet, on a grid line of each, the two make one clear line.
        slot.layer.borderWidth = isSolo ? 0 : 0.5
        slot.layer.borderColor = Self.pageEdge.resolvedColor(with: traitCollection).cgColor
        position(slot, at: index)
        if let below = stackInkView.lowestInkView ?? (overInkContainer.superview === contentView ? overInkContainer : nil) {
            contentView.insertSubview(slot, belowSubview: below)
        } else {
            contentView.addSubview(slot)
        }
        if usesStackCanvas {
            let overInk = PageOverlaySlotView(slot: slot)
            overInk.frame = slot.frame
            overInkContainer.addSubview(overInk)
            slot.overInk = overInk
        }
        if let inkLasso { contentView.bringSubviewToFront(inkLasso) }
        if let textOverlay { contentView.bringSubviewToFront(textOverlay) }
        if let shapeOverlay { contentView.bringSubviewToFront(shapeOverlay) }
        if let zoomTarget { contentView.bringSubviewToFront(zoomTarget) }
        slots[page.id] = slot
        if page.isBoard, !isSolo {
            let card = BoardCardView(frame: slot.bounds)
            card.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            card.onOpen = { [weak self] in
                guard let self, let index = self.index(of: page.id) else { return }
                self.session.go(to: index)
            }
            slot.overlayHost.addSubview(card)
            slot.card = card
            nameCard(in: slot, at: index)
            drawCard(in: slot)
        } else {
            if usesStackCanvas {
                let proxy = PageInkAccessibilityView(pageID: page.id, frame: slot.bounds)
                let id = page.id
                proxy.pasteAction = { [weak self] in self?.pasteAction(forPage: id) }
                proxy.strokeCountProvider = { [weak self] in self?.document.loadedInk(id)?.strokes.count ?? 0 }
                slot.addSubview(proxy)
                slot.inkAccessibility = proxy
                namePageAccessibility(slot, for: page, at: index)
            }
            if page.hasItems { syncItems(in: slot) }
            syncVisitors(in: slot, at: index)
        }
        showFind(in: slot)
        showAgentMarks(in: slot)
        return slot
    }

    private func removeSlot(_ id: UUID) {
        if session.selection?.pageID == id { select(nil) }
        stackLoadTasks.removeValue(forKey: id)?.cancel()
        recycleCanvas(id)
        guard let slot = slots.removeValue(forKey: id) else { return }
        slot.overInk?.removeFromSuperview()
        slot.overInk = nil
        slot.paper?.clear()
        slot.removeFromSuperview()
    }

    private func updatePageEdges() {
        for slot in slots.values { slot.layer.borderColor = Self.pageEdge.resolvedColor(with: traitCollection).cgColor }
    }

    /// Pixels per point of paper: exact for the zoom at rest, a power of two off it once a pinch has gone far enough.
    private func paperDensity() -> CGFloat {
        let pinch = log2(max(scrollView.zoomScale, 0.01))
        if abs(pinch - CGFloat(paperLevel)) > 0.6 { paperLevel = Int(pinch.rounded()) }
        return zoom * max(traitCollection.displayScale, 1) * pow(2, CGFloat(paperLevel))
    }

    /// Paper is kept a quarter of the viewport beyond what shows, so a 5× page costs no more than a 1× one.
    private func updatePaper(in slot: PageSlotView, density: CGFloat) {
        let paper = slot.paper ?? PagePaperView(page: slot.page, assets: document.package.assetsDirectory, night: night)
        if slot.paper == nil {
            slot.insertSubview(paper, at: 0)
            slot.paper = paper
        }
        paper.fit(unit: fitScale, zoom: zoom)
        let viewport = slot.convert(scrollView.bounds, from: scrollView)
        let keep = viewport.insetBy(dx: -viewport.width / 4, dy: -viewport.height / 4).intersection(slot.bounds)
        paper.show(near: keep.isNull ? .null : paper.convert(keep, from: slot), density: density)
    }

    // MARK: Canvases

    private func makeCanvas() -> PageCanvasView {
        let canvas = PageCanvasView()
        canvas.layGround()
        canvas.shapeTapGuard.isOnShape = { [weak self] touch in self?.tapPicksShape(touch) ?? false }
        for canvas in canvas.both {
            canvas.undoProxy = undoProxy
            canvas.delegate = self
            canvas.isScrollEnabled = false
            canvas.bounces = false
            canvas.bouncesZoom = false
            canvas.showsVerticalScrollIndicator = false
            canvas.showsHorizontalScrollIndicator = false
            canvas.contentInsetAdjustmentBehavior = .never
            canvas.backgroundColor = .clear
            canvas.isOpaque = false
            canvas.clipsToBounds = true
            canvas.scrollsToTop = false
            canvas.maximumSupportedContentVersion = .latest
        }
        canvas.overrideUserInterfaceStyle = .light
        canvas.evens = EvenHighlights.isOn
        canvas.drawingPolicy = effectivePolicy
        canvas.isAccessibilityElement = true
        canvas.accessibilityTraits = .allowsDirectInteraction
        canvas.pasteAction = { [weak self, weak canvas] in
            guard let id = canvas?.pageID, canvas !== self?.zoomCanvas else { return nil }
            return self?.pasteAction(forPage: id)
        }
        return canvas
    }

    // MARK: Continuous stack canvases

    private func stackInkTarget(at pointInContentView: CGPoint) -> (pageID: UUID, appearance: UIUserInterfaceStyle)? {
        guard bakedScale > 0 else { return nil }
        let stack = CGPoint(x: pointInContentView.x / bakedScale, y: pointInContentView.y / bakedScale)
        guard let id = InkLasso.page(at: stack, frames: stackFrames),
              let idx = index(of: id), !pages[idx].isBoard else { return nil }
        return (id, pages[idx].inkAppearance(night: night))
    }

    private func isPointOnBoardCard(_ pointInContentView: CGPoint) -> Bool {
        slots.values.contains { $0.card != nil && $0.frame.contains(pointInContentView) }
    }

    private func takeStackCanvas(for appearance: UIUserInterfaceStyle) -> PageCanvasView {
        let canvas = pool.popLast() ?? makeCanvas()
        canvas.evens = EvenHighlights.isOn
        canvas.drawingPolicy = effectivePolicy
        syncTool(canvas)
        stackInkView.setCanvas(canvas, for: appearance)
        return canvas
    }

    private func recycleStackCanvas(for appearance: UIUserInterfaceStyle) {
        guard let canvas = stackInkView.canvas(for: appearance) else { return }
        if canvas.both.contains(where: \.isFirstResponder) { anchor.becomeFirstResponder() }
        stackInkView.setCanvas(nil, for: appearance)
        canvas.isStackCanvas = false
        canvas.pageID = nil
        canvas.isLoaded = false
        canvas.isAccessibilityElement = true
        canvas.accessibilityElementsHidden = false
        canvas.overrideUserInterfaceStyle = .light
        canvas.pageActions = nil
        applyingDrawing { canvas.ink = PKDrawing() }
        if pool.count < 3 { pool.append(canvas) }
    }

    private func tearDownStackCanvases() {
        for task in stackLoadTasks.values { task.cancel() }
        stackLoadTasks.removeAll()
        stackInkView.loadedPages.removeAll()
        recycleStackCanvas(for: .light)
        recycleStackCanvas(for: .dark)
    }

    private var isAutoAppendingPage = false

    private func syncStackCanvases(for window: ClosedRange<Int>, force: Bool = false) {
        let liveIndices = window.filter { pages.indices.contains($0) && !pages[$0].isBoard }
        let liveIDs = Set(liveIndices.map { pages[$0].id })
        for (id, task) in stackLoadTasks where !liveIDs.contains(id) {
            task.cancel()
            stackLoadTasks[id] = nil
        }
        stackInkView.loadedPages.formIntersection(liveIDs)

        let windowTop = layout.frames[window.lowerBound].minY
        let windowBottom = layout.frames[window.upperBound].maxY
        let groups: [(UIUserInterfaceStyle, [Int])] = [
            (.light, liveIndices.filter { pages[$0].inkAppearance(night: night) == .light }),
            (.dark, liveIndices.filter { pages[$0].inkAppearance(night: night) == .dark }),
        ]

        for (appearance, indices) in groups {
            if indices.isEmpty {
                if let existing = stackInkView.canvas(for: appearance) {
                    if existing.isInUse {
                        existing.canvasRest.whenAtRest { [weak self] in
                            guard let self, let window = self.canvasWindow else { return }
                            self.syncStackCanvases(for: window, force: true)
                        }
                    } else {
                        recycleStackCanvas(for: appearance)
                    }
                }
                continue
            }

            let canvas = stackInkView.canvas(for: appearance) ?? takeStackCanvas(for: appearance)
            let currentProjection = stackInkView.projection(for: appearance)
            var seenIDs: Set<UUID> = []
            var order: [UUID] = []
            var frames: [UUID: CGRect] = [:]
            for idx in indices {
                let id = pages[idx].id
                if seenIDs.insert(id).inserted {
                    order.append(id)
                    frames[id] = layout.frames[idx]
                }
            }
            let nextOriginY = StackInk.chunkOrigin(current: currentProjection.originY, windowTop: windowTop, windowBottom: windowBottom)

            for id in order {
                if document.loadedInk(id) != nil {
                    stackInkView.loadedPages.insert(id)
                } else if stackLoadTasks[id] == nil {
                    stackLoadTasks[id] = Task { [weak self] in
                        guard let self else { return }
                        _ = await self.document.ink(id)
                        guard !Task.isCancelled else { return }
                        self.stackLoadTasks[id] = nil
                        guard self.usesStackCanvas, let currentWindow = self.canvasWindow,
                              currentWindow.contains(where: { self.pages.indices.contains($0) && self.pages[$0].id == id }) else { return }
                        self.stackInkView.loadedPages.insert(id)
                        self.deliverLoadedStackPage(id)
                    }
                }
            }

            // Silent auto-append adds a blank page at the end: extend geometry without touching `canvas.ink` so PencilKit never blinks.
            if isAutoAppendingPage,
               nextOriginY == currentProjection.originY,
               !currentProjection.pageOrder.isEmpty,
               currentProjection.pageOrder.allSatisfy({ frames[$0] == currentProjection.pageFrames[$0] }),
               order.allSatisfy({ currentProjection.pageFrames[$0] != nil || document.loadedInk($0)?.strokes.isEmpty == true }) {
                _ = stackInkView.withProjection(for: canvas) { $0.updateGeometry(order: order, frames: frames, originY: nextOriginY) }
                placeStackCanvas(canvas, originY: nextOriginY)
                updateStackCanvasReadiness(canvas)
                continue
            }

            let needsProject = force
                || order != currentProjection.pageOrder
                || frames != currentProjection.pageFrames
                || nextOriginY != currentProjection.originY
            if needsProject {
                if canvas.isInUse {
                    canvas.canvasRest.whenAtRest { [weak self] in
                        guard let self, let window = self.canvasWindow else { return }
                        self.syncStackCanvases(for: window, force: true)
                    }
                } else {
                    projectStackCanvas(canvas, order: order, frames: frames, originY: nextOriginY)
                }
            } else {
                placeStackCanvas(canvas, originY: nextOriginY)
                updateStackCanvasReadiness(canvas)
            }
        }
    }

    private func deliverLoadedStackPage(_ id: UUID) {
        guard let canvas = stackInkView.canvas(containingPage: id),
              let ink = document.loadedInk(id) else {
            if let window = canvasWindow { syncStackCanvases(for: window, force: true) }
            return
        }
        let apply = { [weak self, weak canvas] in
            guard let self, let canvas, self.usesStackCanvas else { return }
            let latest = self.document.loadedInk(id) ?? ink
            let displayed = self.replayed(self.asTried(self.withoutHeldInk(latest, on: id), on: id), on: id)
            guard let combined = self.stackInkView.withProjection(for: canvas, { $0.replacePage(id, with: displayed) }) ?? nil else { return }
            self.applyingDrawing {
                canvas.ink = combined
                canvas.strokeCount = nil
            }
            for layer in canvas.both { layer.tileChecks = 2 }
            self.updateStackCanvasReadiness(canvas)
            if !self.firstInkReported, id == self.firstInkPage, latest.strokes.isEmpty {
                DispatchQueue.main.async { [weak self] in self?.reportFirstInk() }
            }
        }
        if canvas.isInUse || canvas.canvasRest.isTouched {
            canvas.canvasRest.whenAtRest(apply)
        } else {
            apply()
        }
    }

    private func projectStackCanvas(_ canvas: PageCanvasView, order: [UUID], frames: [UUID: CGRect], originY: CGFloat) {
        var drawings: [UUID: PKDrawing] = [:]
        for id in order {
            if let ink = document.loadedInk(id) {
                stackInkView.loadedPages.insert(id)
                drawings[id] = replayed(asTried(withoutHeldInk(ink, on: id), on: id), on: id)
            } else {
                drawings[id] = PKDrawing()
            }
        }
        let combined = stackInkView.withProjection(for: canvas) { $0.project(drawings, order: order, frames: frames, originY: originY) } ?? PKDrawing()
        placeStackCanvas(canvas, originY: originY)
        applyingDrawing {
            canvas.ink = combined
            canvas.strokeCount = nil
        }
        for layer in canvas.both { layer.tileChecks = 2 }
        updateStackCanvasReadiness(canvas)
        if !firstInkReported, let first = firstInkPage, order.contains(first), stackInkView.loadedPages.contains(first),
           document.loadedInk(first)?.strokes.isEmpty == true {
            DispatchQueue.main.async { [weak self] in self?.reportFirstInk() }
        }
    }

    private func updateStackCanvasReadiness(_ canvas: PageCanvasView) {
        guard let projection = stackInkView.projection(for: canvas) else { return }
        let allLoaded = !projection.pageOrder.isEmpty && projection.pageOrder.allSatisfy { stackInkView.loadedPages.contains($0) }
        let anyLoaded = projection.pageOrder.contains { stackInkView.loadedPages.contains($0) }
        canvas.isLoaded = allLoaded
        setDrawingEnabled(canDraw && anyLoaded, canvas)
    }

    private func placeStackCanvases() {
        for canvas in stackInkView.activeCanvases {
            let originY = stackInkView.projection(for: canvas)?.originY ?? 0
            placeStackCanvas(canvas, originY: originY)
        }
    }

    private func placeStackCanvas(_ canvas: PageCanvasView, originY: CGFloat) {
        let viewport = contentView.convert(scrollView.bounds, from: scrollView)
        let placed = StackInk.windowPlacement(viewport: viewport, stackSize: layout.size, originY: originY,
                                              scale: bakedScale, displayScale: traitCollection.displayScale)
        canvas.place(frame: placed.frame, content: placed.contentSize, offset: placed.offset, scale: bakedScale)
    }

    /// Re-projects stack canvas(es) that contain any page in `ids` (e.g. after lasso lift/drop, ink trial, or replay step).
    private func refreshStackCanvases(forPages ids: Set<UUID>) {
        guard usesStackCanvas, !ids.isEmpty else { return }
        for canvas in stackInkView.activeCanvases {
            guard let projection = stackInkView.projection(for: canvas),
                  projection.pageOrder.contains(where: ids.contains) else { continue }
            projectStackCanvas(canvas, order: projection.pageOrder, frames: projection.pageFrames, originY: projection.originY)
        }
    }

    /// A new or reused canvas takes the tool in hand.
    private func syncTool(_ canvas: PageCanvasView) {
        canvas.take(toolbox.tool, ruler: toolbox.isRulerActive, highlighterOnly: toolbox.eraser.highlighterOnly)
    }

    private func attachCanvas(_ page: NotebookPage, to slot: PageSlotView) {
        let canvas = pool.popLast() ?? makeCanvas()
        canvas.evens = EvenHighlights.isOn
        syncTool(canvas)
        canvas.pageID = page.id
        canvas.overrideUserInterfaceStyle = page.inkAppearance(night: night)
        nameCanvas(canvas, for: page, at: index(of: page.id) ?? 0)
        place(canvas, in: slot)
        slot.addSubview(canvas)
        slot.canvas = canvas
        canvases[page.id] = canvas
        slot.raiseTape()
        if let selectionView, selectionView.superview === slot { slot.bringSubviewToFront(selectionView) }
        if let cropView, cropView.superview === slot { slot.bringSubviewToFront(cropView) }
        if let textView, textView.superview === slot { slot.bringSubviewToFront(textView) }
        if let findView = slot.findView { slot.bringSubviewToFront(findView) }
        if let ink = document.loadedInk(page.id) {
            show(ink, in: canvas)
        } else {
            setDrawingEnabled(false, canvas)
            let id = page.id
            Task { [weak self] in
                guard let self else { return }
                let ink = await document.ink(id)
                // Ink put on the page since it loaded is on the canvas already.
                if canvas.pageID == id, !canvas.isLoaded { show(document.loadedInk(id) ?? ink, in: canvas) }
            }
        }
    }

    private func show(_ ink: PKDrawing, in canvas: PageCanvasView) {
        applyingDrawing {
            canvas.ink = replayed(asTried(withoutHeldInk(ink, on: canvas.pageID), on: canvas.pageID), on: canvas.pageID)
            canvas.strokeCount = nil
        }
        canvas.isLoaded = true
        for canvas in canvas.both { canvas.tileChecks = 2 }
        setDrawingEnabled(canDraw, canvas)
        if !firstInkReported, canvas.pageID == firstInkPage, ink.strokes.isEmpty {
            DispatchQueue.main.async { [weak self] in self?.reportFirstInk() }
        }
    }

    private func setDrawingEnabled(_ enabled: Bool, _ canvas: PageCanvasView) {
        for canvas in canvas.both { canvas.drawingGestureRecognizer.isEnabled = enabled }
    }

    /// Puts ink on a canvas without it being taken for writing.
    private func applyingDrawing(_ body: () -> Void) {
        isApplyingDrawing = true
        defer { isApplyingDrawing = false }
        body()
    }

    private func recycleCanvas(_ id: UUID) {
        guard let canvas = canvases.removeValue(forKey: id) else { return }
        if canvas.both.contains(where: \.isFirstResponder) { anchor.becomeFirstResponder() }
        canvas.removeFromSuperview()
        canvas.pageID = nil
        replayPages[id] = nil
        canvas.isLoaded = false
        canvas.overrideUserInterfaceStyle = .light
        slots[id]?.canvas = nil
        canvas.pageActions = nil
        applyingDrawing { canvas.ink = PKDrawing() }
        if pool.count < 3 { pool.append(canvas) }
    }

    override func didReceiveMemoryWarning() {
        super.didReceiveMemoryWarning()
        pool.removeAll()
        document.releaseCleanInk()
    }

    /// Canvases are a viewport-sized window onto their page: PencilKit only backs what can be seen, even at 5×.
    private func place(_ canvas: PageCanvasView, in slot: PageSlotView) {
        let s = bakedScale
        let full = slot.bounds
        let pixel = 1 / max(traitCollection.displayScale, 1)
        let viewport = slot.convert(scrollView.bounds, from: scrollView)
        let width = min(full.width, (viewport.width / pixel).rounded(.up) * pixel)
        let height = min(full.height, (viewport.height / pixel).rounded(.up) * pixel)
        let x = min(max((viewport.minX / pixel).rounded(.down) * pixel, 0), full.width - width)
        let y = min(max((viewport.minY / pixel).rounded(.down) * pixel, 0), full.height - height)
        let target = CGRect(x: x, y: y, width: width, height: height)
        let size = CGSize(width: slot.page.size.width * s, height: slot.page.size.height * s)
        canvas.place(frame: target, content: size, offset: target.origin, scale: s)
    }

    // MARK: PKCanvasViewDelegate

    /// The stroke-end path. Ink past the page edge is kept but never shown: the slot clips it, and every
    /// renderer draws only the page rectangle.
    func canvasViewDrawingDidChange(_ canvasView: PKCanvasView) {
        guard let canvas = (canvasView as? PageCanvasView)?.owner, canvas.inkDidChange(), !isApplyingDrawing else { return }
        if canvas.isStackCanvas {
            stackCanvasDrawingDidChange(canvas, changedView: canvasView)
            return
        }
        guard canvas.isLoaded, let id = canvas.pageID else { return }
        canvas.strokeCount = nil
        // Ink written in the zoom window renumbers the strokes the lasso holds on that page.
        if inkSelection[id] != nil { setInkSelection([:]) }
        let before = document.loadedInk(id)
        let rest = canvas === zoomCanvas ? nil : strokeHold.takeHold(for: canvasView.drawing.strokes.last)
        let drawn = addedStroke(on: canvas, since: before)
        if pencilGesture(on: canvas, pageID: id, before: before, rest: rest) {
            // What a scribble left of handwriting that was waiting to be read still is.
            if !unreadWriting.isEmpty { readWritingAfterARest() }
            return
        }
        // Writing that is to become type isn't straightened into shapes on the way, and is read as it was written.
        let typing = noteWriting(on: canvas, pageID: id, before: before)
        let snapped = typing || canvas === zoomCanvas ? nil : shape(of: drawn, on: canvas, rest: rest)
        if !typing, snapped == nil { smooth(drawn, on: canvas) }
        document.canvasDidChangeInk(id, to: canvas.ink)
        refreshCheckBadges(on: [id])
        mirrorInk(from: canvas, pageID: id)
        tidyAtRest(canvas)
        let straighten = { [weak self, weak canvas] in
            guard let self, let canvas, let drawn, let snapped else { return }
            replaceLastStroke(drawn, with: snapped.stroke, on: canvas, pageID: id, actionName: String(localized: "Straighten Shape"),
                              announcement: String(localized: "Straightened: \(snapped.shape.displayName)")) { [weak self] in
                self?.recordShape(ShapeRecord(snapped.shape, stroke: snapped.stroke), onPage: id)
            }
        }
        let readingText = snapHighlighter(on: canvas, pageID: id, before: before, otherwise: straighten)
        if canvas === zoomCanvas { return zoomStrokeEnded(canvas, before: before) }
        if !readingText { straighten() }
    }

    /// Stroke-end path for the continuous stack canvas: routes a new stroke to the page it began on (preserving
    /// per-page saving) and commits cross-page erases as one atomic undo step.
    private func stackCanvasDrawingDidChange(_ canvas: PageCanvasView, changedView: PKCanvasView) {
        guard let beforeProjection = stackInkView.projection(for: canvas) else { return }
        canvas.strokeCount = nil
        let preEditFlat = beforeProjection.projectedFlat
        let preEditOriginY = beforeProjection.originY
        var loaded: [UUID: PKDrawing] = [:]
        for id in beforeProjection.pageOrder {
            if let ink = document.loadedInk(id) { loaded[id] = ink }
        }
        let current = canvas.ink
        guard let commit = stackInkView.withProjection(for: canvas, { $0.commit(current, loadedPages: loaded) }),
              !commit.changedPages.isEmpty else { return }

        if commit.changedPages.keys.contains(where: { inkSelection[$0] != nil }) { setInkSelection([:]) }

        if let added = commit.addedStroke {
            let id = added.pageID
            guard stackInkView.loadedPages.contains(id), var pageDrawing = commit.changedPages[id] else { return }
            let rest = strokeHold.takeHold(for: changedView.drawing.strokes.last)
            if stackPencilGesture(on: canvas, added: added, preEditFlat: preEditFlat, originY: preEditOriginY, loaded: loaded, rest: rest) {
                if !unreadWriting.isEmpty { readWritingAfterARest() }
                return
            }
            let typing = noteStackWriting(drawn: added.localStroke, on: canvas, pageID: id)
            let snapped = typing ? nil : shape(of: added.localStroke, on: canvas, rest: rest)
            if !typing, snapped == nil,
               let reshapedLocal = smoothStackStroke(added.canvasStroke, on: canvas, pageID: id) {
                var strokes = pageDrawing.strokes
                if !strokes.isEmpty {
                    strokes[strokes.count - 1] = reshapedLocal
                    pageDrawing = PKDrawing(strokes: strokes)
                }
            }
            document.canvasDidChangeInk(id, to: pageDrawing)
            refreshCheckBadges(on: [id])
            mirrorInkToZoom(pageID: id, drawing: pageDrawing)
            tidyAtRest(canvas)
            // Notability-style continuous flow: append a blank page silently when writing nears the foot of the last page.
            if canvas.tool is PKInkingTool, !document.isReadOnly, !isLocked,
               let lastPage = pages.last, let lastFrame = layout.frames.last {
                let strokeStackBounds = added.canvasStroke.renderBounds.offsetBy(dx: 0, dy: preEditOriginY)
                if StackInk.shouldAutoAppend(strokeStackBounds: strokeStackBounds, lastPageFrame: lastFrame, lastPageIsBoard: lastPage.isBoard) {
                    autoAppendPageSilently()
                }
            }
            let straighten = { [weak self, weak canvas] in
                guard let self, let canvas, let snapped else { return }
                replaceStackLastStroke(added.localStroke, with: snapped.stroke, on: canvas, pageID: id,
                                       actionName: String(localized: "Straighten Shape"),
                                       announcement: String(localized: "Straightened: \(snapped.shape.displayName)")) { [weak self] in
                    self?.recordShape(ShapeRecord(snapped.shape, stroke: snapped.stroke), onPage: id)
                }
            }
            let readingText = snapStackHighlighter(drawn: added.localStroke, on: canvas, pageID: id, otherwise: straighten)
            if !readingText { straighten() }
            return
        }

        // General / multi-page edit (cross-page erase, pixel-eraser split, etc.).
        let validChanges = commit.changedPages.filter { stackInkView.loadedPages.contains($0.key) }
        guard !validChanges.isEmpty else { return }
        if validChanges.count == 1, let (id, drawing) = validChanges.first {
            document.canvasDidChangeInk(id, to: drawing)
            refreshCheckBadges(on: [id])
            mirrorInkToZoom(pageID: id, drawing: drawing)
        } else {
            isCommittingInk = true
            let actionName = canvas.tool is PKEraserTool ? String(localized: "Erase") : String(localized: "Ink")
            document.updateInk(validChanges, actionName: actionName)
            isCommittingInk = false
            refreshCheckBadges(on: validChanges.keys)
            for (id, drawing) in validChanges { mirrorInkToZoom(pageID: id, drawing: drawing) }
        }
        tidyAtRest(canvas)
    }

    /// Appends a new blank page like the last one without scrolling, inside the current stroke's undo group.
    private func autoAppendPageSilently() {
        guard !document.isReadOnly, usesStackCanvas else { return }
        let newPage = document.newPageAtEnd()
        isAutoAppendingPage = true
        document.insertPages([newPage], at: pages.count, ink: [newPage.id: PKDrawing()], actionName: String(localized: "Ink"))
        isAutoAppendingPage = false
    }

    // MARK: Line smoothness

    /// The stroke that landed is held for the page as Line Smoothness reshapes it, while its canvas goes on showing it as drawn. One drawn along the ruler is left.
    private func smooth(_ drawn: PKStroke?, on canvas: PageCanvasView) {
        let level = LineSmoothness.current
        guard level != .standard, let drawn, canvas.tool is PKInkingTool, !canvas.rulerIsOut, !document.isReadOnly,
              let reshaped = LineSmoothing.reshaped(drawn, level, zoom: canvas.zoomScale) else { return }
        canvas.hold(reshaped, for: drawn)
    }

    /// Stack-canvas counterpart of `smooth(_:on:)`: holds the reshaped stroke in canvas coordinates and returns it in `pageID`'s local coordinates.
    private func smoothStackStroke(_ drawnCanvas: PKStroke, on canvas: PageCanvasView, pageID: UUID) -> PKStroke? {
        let level = LineSmoothness.current
        guard level != .standard, canvas.tool is PKInkingTool, !canvas.rulerIsOut, !document.isReadOnly,
              let reshaped = LineSmoothing.reshaped(drawnCanvas, level, zoom: canvas.zoomScale),
              let projection = stackInkView.projection(for: canvas) else { return nil }
        canvas.hold(reshaped, for: drawnCanvas)
        _ = stackInkView.withProjection(for: canvas) { $0.replaceProjectedStroke(on: pageID, matching: drawnCanvas.path.creationDate, with: reshaped) }
        return StackInk.translated(reshaped, by: projection.localOffset(for: pageID))
    }

    /// Once the page's canvases can be given a drawing, a moment after a landing or when the touches on them have lifted, they are given the strokes held reshaped, and one that lost a tile is drawn again.
    private func tidyAtRest(_ canvas: PageCanvasView) {
        guard canvas.isHolding || canvas.both.contains(where: \.awaitsRedraw) else { return }
        canvas.canvasRest.whenAtRest { [weak self, weak canvas] in
            guard let self, let canvas else { return }
            guard !canvas.isInUse else { return tidyAtRest(canvas) }
            if canvas.isHolding {
                // Not before PencilKit has drawn the stroke as it landed; then each canvas given a drawing has its next render looked over for a lost tile.
                guard canvas.isReadyToShowHeld() else { return tidyAtRest(canvas) }
                applyingDrawing { for shown in canvas.showHeld() { shown.tileChecks = max(shown.tileChecks, 1) } }
            }
            for layer in canvas.both where layer.awaitsRedraw {
                layer.awaitsRedraw = false
                if layer.hasBlankInkTile { applyingDrawing { layer.redrawTiles() } }
            }
        }
    }

    // MARK: Handwriting to Text

    /// With Handwriting to Text on, a stroke of a pen waits to be read once the pen has rested. Returns whether it does.
    private func noteWriting(on canvas: PageCanvasView, pageID: UUID, before: PKDrawing?) -> Bool {
        guard toolbox.typesHandwriting, PencilGestures.writes(canvas.tool), !canvas.rulerIsOut, !document.isReadOnly,
              let drawn = addedStroke(on: canvas, since: before) else { return false }
        unreadWriting[pageID, default: []].insert(drawn.path.creationDate)
        readWritingAfterARest()
        return true
    }

    private func noteStackWriting(drawn: PKStroke, on canvas: PageCanvasView, pageID: UUID) -> Bool {
        guard toolbox.typesHandwriting, PencilGestures.writes(canvas.tool), !canvas.rulerIsOut, !document.isReadOnly else { return false }
        unreadWriting[pageID, default: []].insert(drawn.path.creationDate)
        readWritingAfterARest()
        return true
    }

    private func readWritingAfterARest() {
        typingTimer?.cancel()
        typingTimer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(InkTyping.lookAhead))
            guard !Task.isCancelled else { return }
            self?.typeUnreadWriting(after: InkTyping.pause - InkTyping.lookAhead)
        }
    }

    /// Reads the handwriting written since the pen last rested, and sets it as type `rest` seconds on. If writing
    /// goes on meanwhile, the reading is dropped and what was written waits for the next rest.
    private func typeUnreadWriting(after rest: TimeInterval = 0) {
        typingTimer?.cancel()
        typingTimer = nil
        var pieces: [(pageID: UUID, stamps: Set<Date>, ink: PKDrawing)] = []
        for (pageID, stamps) in unreadWriting {
            let written = document.loadedInk(pageID)?.strokes.filter { stamps.contains($0.path.creationDate) } ?? []
            if written.isEmpty { unreadWriting[pageID] = nil } else { pieces.append((pageID, stamps, PKDrawing(strokes: written))) }
        }
        guard !pieces.isEmpty else { return }
        typingTimer = Task { [weak self] in
            let texts = await InkTyping.read(pieces.map(\.ink), handingBackAfter: rest) { InkText.recognize([$0]) }
            guard !Task.isCancelled, let self else { return }
            for (piece, text) in zip(pieces, texts) { setType(text, inPlaceOf: piece.stamps, onPage: piece.pageID) }
        }
    }

    /// Takes the handwriting off the page and types what it read as where it stood, as one undo step: Undo gives the
    /// handwriting back, and it then stays ink. Writing that carries on the text made just before is added to that.
    /// Ink that reads as nothing is left as it is.
    private func setType(_ text: String?, inPlaceOf stamps: Set<Date>, onPage pageID: UUID) {
        unreadWriting[pageID]?.subtract(stamps)
        if unreadWriting[pageID]?.isEmpty == true { unreadWriting[pageID] = nil }
        let trimmed = (text ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !document.isReadOnly, let ink = document.loadedInk(pageID), let page = pages.first(where: { $0.id == pageID }) else { return }
        let written = ink.strokes.filter { stamps.contains($0.path.creationDate) }
        guard !written.isEmpty else { return }
        let bounds = PKDrawing(strokes: written).bounds, action = String(localized: "Handwriting to Text")
        guard document.updateInk([pageID: PKDrawing(strokes: ink.strokes.filter { !stamps.contains($0.path.creationDate) })], actionName: action) else { return }
        let lineHeight = bounds.height / CGFloat(max(trimmed.split(separator: "\n").count, 1))
        var typed = InkTyping.Last(pageID: pageID, itemID: UUID(), written: bounds, lineHeight: lineHeight)
        document.updateItems(onPage: pageID, actionName: action) { items in
            if let last = lastTyped, last.pageID == pageID, let index = items.firstIndex(where: { $0.id == last.itemID }),
               let join = InkTyping.join(bounds, after: last.written, lineHeight: last.lineHeight),
               let grown = InkTyping.extended(items[index], with: trimmed, join, pageSize: page.size) {
                items[index] = grown
                typed = InkTyping.Last(pageID: pageID, itemID: grown.id, written: last.written.union(bounds), lineHeight: last.lineHeight)
            } else {
                var item = InkText.box(for: trimmed, replacing: bounds, pageSize: page.size)
                if case .text(var box) = item.content, let colour = written.first?.ink.color {
                    box.tint = InkTyping.tint(for: colour)
                    item.content = .text(box)
                }
                items.append(item)
                typed.itemID = item.id
            }
        }
        lastTyped = typed
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        AccessibilityNotification.Announcement(String(localized: "Set as text: \(trimmed)")).post()
    }

    /// Circle and hold to select, and scribble to erase. The loop is ink and then a step that takes it off as the
    /// selection starts, so Undo gives it back; a box or triangle round ink is left to Draw and Hold. The scribble
    /// never reaches the document: the erasing is one undo step that brings the ink back without it.
    private func pencilGesture(on canvas: PageCanvasView, pageID: UUID, before: PKDrawing?, rest: TimeInterval?) -> Bool {
        guard let before, !before.strokes.isEmpty, let drawn = addedStroke(on: canvas, since: before),
              PencilGestures.writes(canvas.tool), !canvas.rulerIsOut, !document.isReadOnly else { return false }
        if let rest, rest >= ShapeSnap.holdDuration, PencilGestures.circleSelects, let frame = stackFrames[pageID],
           let outline = PencilGestures.outline(of: drawn, roundInkIn: before) {
            let snapped = ShapeSnap.isEnabled ? ShapeSnap.snapped(drawn) : nil
            // Writing that is to become type isn't straightened, so then a box selects too.
            if !toolbox.typesHandwriting, PencilGestures.keepsFigure(snapped?.shape) { return false }
            document.canvasDidChangeInk(pageID, to: canvas.ink)
            mirrorInk(from: canvas, pageID: pageID)
            let stack = outline.map { CGPoint(x: $0.x + frame.minX, y: $0.y + frame.minY) }
            replaceLastStroke(drawn, with: nil, on: canvas, pageID: pageID, actionName: String(localized: "Circle to Select")) { [weak self] in
                guard let self else { return }
                let mode = session.mode
                session.selectInk(inside: stack)
                guard session.mode == .selecting else { return }
                registerSelection(inside: stack, from: mode)
                if let snapped, case .ellipse = snapped.shape {
                    heldLoop = (pageID, drawn.path.creationDate, snapped.stroke, snapped.shape.displayName)
                }
            }
            return true
        }
        guard PencilGestures.scribbleErases, let erased = PencilGestures.erasing(drawn, from: before) else { return false }
        document.canvasDidChangeInk(pageID, to: erased.drawing)
        document.undoManager.setActionName(String(localized: "Scribble Erase"))
        applyingDrawing { canvas.ink = erased.drawing }
        mirrorInk(from: canvas, pageID: pageID)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        AccessibilityNotification.Announcement(String(localized: "\(erased.count) strokes erased")).post()
        return true
    }

    /// Circle-and-hold and scribble-to-erase on the continuous stack canvas: both reach across page boundaries.
    private func stackPencilGesture(on canvas: PageCanvasView, added: StackInkProjection.AddedStroke,
                                    preEditFlat: [(owner: UUID, stroke: PKStroke)], originY: CGFloat,
                                    loaded: [UUID: PKDrawing], rest: TimeInterval?) -> Bool {
        guard !preEditFlat.isEmpty, PencilGestures.writes(canvas.tool), !canvas.rulerIsOut, !document.isReadOnly else { return false }
        let beforeCanvas = PKDrawing(strokes: preEditFlat.map(\.stroke))
        if let rest, rest >= ShapeSnap.holdDuration, PencilGestures.circleSelects,
           let outline = PencilGestures.outline(of: added.canvasStroke, roundInkIn: beforeCanvas) {
            let snapped = ShapeSnap.isEnabled ? ShapeSnap.snapped(added.localStroke) : nil
            if !toolbox.typesHandwriting, PencilGestures.keepsFigure(snapped?.shape) { return false }
            let id = added.pageID
            let pageDrawing = PKDrawing(strokes: (loaded[id]?.strokes ?? []) + [added.localStroke])
            document.canvasDidChangeInk(id, to: pageDrawing)
            refreshCheckBadges(on: [id])
            mirrorInkToZoom(pageID: id, drawing: pageDrawing)
            let stack = outline.map { CGPoint(x: $0.x, y: $0.y + originY) }
            replaceStackLastStroke(added.localStroke, with: nil, on: canvas, pageID: id, actionName: String(localized: "Circle to Select")) { [weak self] in
                guard let self else { return }
                let mode = session.mode
                session.selectInk(inside: stack)
                guard session.mode == .selecting else { return }
                registerSelection(inside: stack, from: mode)
                if let snapped, case .ellipse = snapped.shape {
                    heldLoop = (id, added.localStroke.path.creationDate, snapped.stroke, snapped.shape.displayName)
                }
            }
            return true
        }
        guard PencilGestures.scribbleErases, let erased = PencilGestures.erasing(added.canvasStroke, from: beforeCanvas) else { return false }
        // Commit the erased drawing through `projection` so every affected page updates in one atomic undo step.
        guard let commit = stackInkView.withProjection(for: canvas, { $0.commit(erased.drawing, loadedPages: loaded) }) else { return false }
        let validChanges = commit.changedPages.filter { stackInkView.loadedPages.contains($0.key) }
        if validChanges.count == 1, let (id, drawing) = validChanges.first {
            document.canvasDidChangeInk(id, to: drawing)
            document.undoManager.setActionName(String(localized: "Scribble Erase"))
            mirrorInkToZoom(pageID: id, drawing: drawing)
        } else if validChanges.count > 1 {
            isCommittingInk = true
            document.updateInk(validChanges, actionName: String(localized: "Scribble Erase"))
            isCommittingInk = false
            for (id, drawing) in validChanges { mirrorInkToZoom(pageID: id, drawing: drawing) }
        }
        applyingDrawing { canvas.ink = erased.drawing }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        AccessibilityNotification.Announcement(String(localized: "\(erased.count) strokes erased")).post()
        return true
    }

    /// A page being written in the zoom window has two canvases: whichever was written in, the other shows the same ink.
    private func mirrorInk(from canvas: PageCanvasView, pageID: UUID) {
        if canvas === zoomCanvas {
            if usesStackCanvas, let stackCanvas = stackInkView.canvas(containingPage: pageID),
               let combined = stackInkView.withProjection(for: stackCanvas, { $0.replacePage(pageID, with: canvas.ink) }) ?? nil {
                applyingDrawing {
                    stackCanvas.ink = combined
                    stackCanvas.strokeCount = nil
                }
            } else if let other = canvases[pageID], other.isLoaded {
                applyingDrawing {
                    other.ink = canvas.ink
                    other.strokeCount = nil
                }
            }
            return
        }
        mirrorInkToZoom(pageID: pageID, drawing: canvas.ink)
    }

    private func mirrorInkToZoom(pageID: UUID, drawing: PKDrawing) {
        guard zoomWindow?.pageID == pageID, let zoomCanvas, zoomCanvas.isLoaded else { return }
        applyingDrawing {
            zoomCanvas.ink = drawing
            zoomCanvas.strokeCount = nil
        }
    }

    /// The stroke just drawn, when the canvas holds exactly one more than `before`.
    private func addedStroke(on canvas: PageCanvasView, since before: PKDrawing?) -> PKStroke? {
        let strokes = canvas.ink.strokes
        guard let before, strokes.count == before.strokes.count + 1 else { return nil }
        return strokes.last
    }

    /// Draw and hold: the line, circle or figure a stroke that ended with the pen at rest looks like, judged as it was drawn.
    private func shape(of drawn: PKStroke?, on canvas: PageCanvasView, rest: TimeInterval?) -> (stroke: PKStroke, shape: SnappedShape)? {
        guard let rest, rest >= ShapeSnap.holdDuration, ShapeSnap.isEnabled, canvas.tool is PKInkingTool, !canvas.rulerIsOut, let drawn else { return nil }
        return ShapeSnap.snapped(drawn)
    }

    /// A highlighter stroke drawn along a line of a PDF page's own text is laid over that line: straight, and as tall
    /// as the line. The text is read off the main thread. Returns whether it is being read; `otherwise` runs if there
    /// turns out to be no text under the stroke.
    private func snapHighlighter(on canvas: PageCanvasView, pageID: UUID, before: PKDrawing?, otherwise: @escaping () -> Void) -> Bool {
        guard PDFText.snapsHighlighter, (canvas.tool as? PKInkingTool)?.inkType == .marker, !canvas.rulerIsOut,
              let index = index(of: pageID), case .pdf(let file, let pdfIndex) = pages[index].background,
              let drawn = addedStroke(on: canvas, since: before) else { return false }
        let points = PencilGestures.points(of: drawn)
        guard PDFText.runsAlongALine(points) else { return false }
        let url = document.package.assetURL(file), size = pages[index].size
        Task { [weak self, weak canvas] in
            guard let self else { return }
            let line = await pdfText.line(under: points, file: url, index: pdfIndex, pageSize: size)
            guard let canvas, let line else { return otherwise() }
            replaceLastStroke(drawn, with: TextHighlight.stroke(over: line, ink: drawn.ink, replacing: drawn), on: canvas, pageID: pageID,
                              actionName: String(localized: "Snap Highlighter"), announcement: String(localized: "Highlight laid over the text"))
        }
        return true
    }

    private func snapStackHighlighter(drawn: PKStroke, on canvas: PageCanvasView, pageID: UUID, otherwise: @escaping () -> Void) -> Bool {
        guard PDFText.snapsHighlighter, (canvas.tool as? PKInkingTool)?.inkType == .marker, !canvas.rulerIsOut,
              let index = index(of: pageID), case .pdf(let file, let pdfIndex) = pages[index].background else { return false }
        let points = PencilGestures.points(of: drawn)
        guard PDFText.runsAlongALine(points) else { return false }
        let url = document.package.assetURL(file), size = pages[index].size
        Task { [weak self, weak canvas] in
            guard let self else { return }
            let line = await pdfText.line(under: points, file: url, index: pdfIndex, pageSize: size)
            guard let canvas, let line else { return otherwise() }
            replaceStackLastStroke(drawn, with: TextHighlight.stroke(over: line, ink: drawn.ink, replacing: drawn), on: canvas, pageID: pageID,
                                   actionName: String(localized: "Snap Highlighter"), announcement: String(localized: "Highlight laid over the text"))
        }
        return true
    }

    /// Stack-canvas counterpart of `replaceLastStroke`: replaces or removes the stroke just drawn on `pageID` as its own undo step.
    private func replaceStackLastStroke(_ drawnLocal: PKStroke, with tidiedLocal: PKStroke?, on canvas: PageCanvasView, pageID: UUID,
                                        actionName: String, announcement: String? = nil, then: (() -> Void)? = nil) {
        let expectedCount = document.loadedInk(pageID)?.strokes.count ?? 0
        let stamp = drawnLocal.path.creationDate
        func apply(tries: Int) {
            guard var strokes = document.loadedInk(pageID)?.strokes,
                  strokes.count == expectedCount,
                  strokes.last?.path.creationDate == stamp else { return }
            guard document.undoManager.groupingLevel == 0 || tries == 0 else {
                return DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { apply(tries: tries - 1) }
            }
            if let tidiedLocal { strokes[expectedCount - 1] = tidiedLocal } else { strokes.removeLast() }
            let drawing = PKDrawing(strokes: strokes)
            if let combined = stackInkView.withProjection(for: canvas, { $0.replacePage(pageID, with: drawing) }) ?? nil {
                applyingDrawing { canvas.ink = combined }
            }
            document.canvasDidChangeInk(pageID, to: drawing)
            mirrorInkToZoom(pageID: pageID, drawing: drawing)
            document.undoManager.setActionName(actionName)
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            if let announcement { AccessibilityNotification.Announcement(announcement).post() }
            then?()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { apply(tries: 5) }
    }

    /// Puts a tidied stroke in place of the one just drawn, or takes it off, as an undo step of its own, so Undo gives
    /// the hand-drawn one back. For that it has to wait until the stroke's own undo group has closed, which happens at
    /// the end of this pass of the run loop. Nothing is done if the page has been written on since. `then` runs inside
    /// the step.
    private func replaceLastStroke(_ drawn: PKStroke, with tidied: PKStroke?, on canvas: PageCanvasView, pageID: UUID, actionName: String,
                                   announcement: String? = nil, then: (() -> Void)? = nil) {
        let count = canvas.ink.strokes.count, stamp = drawn.path.creationDate
        func apply(tries: Int) {
            var strokes = canvas.ink.strokes
            guard canvas.pageID == pageID, strokes.count == count, strokes.last?.path.creationDate == stamp else { return }
            guard document.undoManager.groupingLevel == 0 || tries == 0 else {
                return DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { apply(tries: tries - 1) }
            }
            if let tidied { strokes[count - 1] = tidied } else { strokes.removeLast() }
            let drawing = PKDrawing(strokes: strokes)
            applyingDrawing { canvas.ink = drawing }
            document.canvasDidChangeInk(pageID, to: drawing)
            mirrorInk(from: canvas, pageID: pageID)
            document.undoManager.setActionName(actionName)
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            if let announcement { AccessibilityNotification.Announcement(announcement).post() }
            then?()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { apply(tries: 5) }
    }

    /// Undoing the selection a held loop started goes back to writing, and redoing it selects again.
    private func registerSelection(inside outline: [CGPoint], from mode: EditorMode) {
        document.undoManager.registerUndo(withTarget: document) { [weak self] document in
            guard let self else { return }
            if session.mode == .selecting { session.enter(mode) }
            document.undoManager.registerUndo(withTarget: document) { [weak self] _ in
                guard let self else { return }
                session.selectInk(inside: outline)
                if session.mode == .selecting { registerSelection(inside: outline, from: mode) }
            }
        }
    }

    /// Keep Circle: the selection is let go and the loop that started it is straightened, as Draw and Hold would have
    /// done. Undo then gives the loop back as it was drawn.
    func keepHeldLoop() {
        guard let held = heldLoop else { return }
        heldLoop = nil
        guard document.undoManager.undoActionName == String(localized: "Circle to Select") else { return }
        document.undoManager.undo()
        if usesStackCanvas {
            guard let canvas = stackInkView.canvas(containingPage: held.pageID), stackInkView.loadedPages.contains(held.pageID),
                  let loop = document.loadedInk(held.pageID)?.strokes.last, loop.path.creationDate == held.stamp else { return }
            replaceStackLastStroke(loop, with: held.circle, on: canvas, pageID: held.pageID, actionName: String(localized: "Straighten Shape"),
                                   announcement: String(localized: "Straightened: \(held.name)")) { [weak self] in
                self?.recordShape(ShapeRecord(kind: .ellipse, strokes: [held.circle.path.creationDate]), onPage: held.pageID)
            }
            return
        }
        guard let canvas = canvases[held.pageID], canvas.isLoaded, let loop = canvas.ink.strokes.last, loop.path.creationDate == held.stamp else { return }
        replaceLastStroke(loop, with: held.circle, on: canvas, pageID: held.pageID, actionName: String(localized: "Straighten Shape"),
                          announcement: String(localized: "Straightened: \(held.name)")) { [weak self] in
            self?.recordShape(ShapeRecord(kind: .ellipse, strokes: [held.circle.path.creationDate]), onPage: held.pageID)
        }
    }

    /// Writing anywhere puts a selected picture down.
    func canvasViewDidBeginUsingTool(_ canvasView: PKCanvasView) {
        // Erasing during a squeeze makes it a hold, never a quick squeeze that undoes.
        squeezeHold?.touched = true
        let canvas = (canvasView as? PageCanvasView)?.owner
        for canvas in canvas?.both ?? [] { canvas.tileChecks = 0 }
        if session.selection != nil { select(nil) }
        // So does a picked shape, as a picture is.
        if pickedShape != nil, !lassoDraws { clearInkSelection() }
        if !unreadWriting.isEmpty { typingTimer?.cancel() }
        guard let canvas, canvas === zoomCanvas else { return }
        zoomAdvance?.cancel()
        session.onTouchDown?()
    }

    func canvasViewDidFinishRendering(_ canvasView: PKCanvasView) {
        guard let drawn = canvasView as? PageCanvasView else { return }
        let canvas = drawn.owner
        canvas.didFinishRendering(drawn)
        // The next try is put on once PencilKit is done with this callback: one put on from inside it is never reported drawn.
        if inkTrial?.rendering.remove(ObjectIdentifier(drawn)) != nil { DispatchQueue.main.async { [weak self] in self?.showTriedInk() } }
        if drawn.tileChecks > 0 {
            drawn.tileChecks -= 1
            if drawn.hasBlankInkTile { redrawTilesAtRest(of: drawn) } else { drawn.tileChecks = 0 }
        }
        let hasFirstPage: Bool
        if canvas.isStackCanvas {
            hasFirstPage = firstInkPage.map { stackInkView.projection(for: canvas)?.pageFrames[$0] != nil && stackInkView.loadedPages.contains($0) } ?? false
        } else {
            hasFirstPage = canvas.pageID == firstInkPage && canvas.isLoaded
        }
        guard !firstInkReported, hasFirstPage, !drawn.drawing.strokes.isEmpty else { return }
        reportFirstInk()
    }

    /// A lost tile is drawn again once the page is at rest: that gives the canvas two drawings, and with a touch down the first would cost the stroke being drawn.
    private func redrawTilesAtRest(of drawn: PageCanvasView) {
        drawn.awaitsRedraw = true
        tidyAtRest(drawn.owner)
    }

    private func reportFirstInk() {
        guard !firstInkReported else { return }
        firstInkReported = true
        if let openInterval { signposter.endInterval("Open to first ink", openInterval) }
        onFirstInk?(CACurrentMediaTime() - openedAt)
    }

    // MARK: InkObserver

    func document(_ document: NotebookDocument, didReplaceInkOf pageID: UUID) {
        if !isMovingInk, !inkSelection.isEmpty { inkWasReplaced(onPage: pageID) }
        refreshCheckBadges(on: [pageID])
        guard let ink = document.loadedInk(pageID) else { return }
        replayPages[pageID] = nil
        if zoomWindow?.pageID == pageID, let zoomCanvas { showZoomInk(ink, in: zoomCanvas) }
        if let slot = slots[pageID], slot.card != nil { drawCard(in: slot) }
        if isCommittingInk { return }
        if usesStackCanvas {
            guard let canvas = stackInkView.canvas(containingPage: pageID) else { return }
            stackInkView.loadedPages.insert(pageID)
            let displayed = replayed(asTried(withoutHeldInk(ink, on: pageID), on: pageID), on: pageID)
            guard let combined = stackInkView.withProjection(for: canvas, { $0.replacePage(pageID, with: displayed) }) ?? nil else { return }
            applyingDrawing {
                canvas.ink = combined
                canvas.strokeCount = nil
            }
            for layer in canvas.both { layer.tileChecks = 2 }
            updateStackCanvasReadiness(canvas)
            return
        }
        guard let canvas = canvases[pageID] else { return }
        show(ink, in: canvas)
    }

    // MARK: Structure

    private func pagesDidChange() {
        let updated = document.pages
        let updatedKeys = updated.map(SlotKey.init), currentKeys = pages.map(SlotKey.init)
        let titles = LinkTitles(pages: updated, notebooks: session.notebookTitles)
        let renamed = titles != linkTitles
        linkTitles = titles
        guard updatedKeys == currentKeys else {
            if textSelection != nil { setTextSelection(nil) }
            relayout(updated, changed: Self.changedIDs(updatedKeys, currentKeys))
            refreshItems(all: renamed)
            refreshZoomWindow()
            return
        }
        pages = updated
        refreshItems(all: renamed)
        refreshZoomWindow()
    }

    // MARK: Pictures, stickers, text and links

    /// A linked notebook was renamed, deleted or brought back.
    func linksDidChange() {
        let titles = LinkTitles(pages: pages, notebooks: session.notebookTitles)
        guard titles != linkTitles else { return }
        linkTitles = titles
        mirrored = nil
        refreshItems(all: true)
        mirrorPresentation()
    }

    private func syncItems(in slot: PageSlotView) {
        slot.syncItems(assets: document.package.assetsDirectory, scale: bakedScale, links: linkTitles, lifted: session.liftedTapes,
                       drawing: document.loadedInk(slot.page.id)) { [weak self, weak slot] itemID in
            guard let self, let slot else { return }
            self.activate(ItemSelection(pageID: slot.page.id, itemID: itemID))
        }
        for view in slot.itemViews.values where view.item.text?.list == .check {
            view.onTick = { [weak self, weak slot] itemID, line in
                guard let self, let slot else { return false }
                return self.toggleCheck(ItemSelection(pageID: slot.page.id, itemID: itemID), line: line)
            }
        }
        if let typing, typing.pageID == slot.page.id { slot.itemViews[typing.itemID]?.isHidden = true }
    }

    /// After any change to the pages: slots pick up their page's current items, and the selection follows its item.
    /// A page that moved or was renamed changes what the links to it say, so then every slot is gone over.
    private func refreshItems(all: Bool = false) {
        let frames = PageReach.frames(pages)
        for (id, slot) in slots {
            guard let index = index(of: id) else { continue }
            let page = pages[index]
            let changed = slot.page.extra["items"] != page.extra["items"]
            slot.page = page
            if let card = slot.card {
                if all { card.shownKey = nil }
                drawCard(in: slot)
                continue
            } else if changed || (all && page.hasItems) {
                syncItems(in: slot)
            }
            syncVisitors(in: slot, at: index, frames: frames, force: all)
        }
        showSelection()
    }

    /// The items of the pages beside a page that reach onto it are drawn on it too, under its own, so the pages read as
    /// one sheet (see `PageReach`).
    private func syncVisitors(in slot: PageSlotView, at index: Int, frames: [CGRect]? = nil, force: Bool = false) {
        guard slot.card == nil else { return }
        let visitors = PageReach.visitors(onto: index, in: pages, frames: frames)
        slot.syncVisitors(visitors, assets: document.package.assetsDirectory, scale: bakedScale, links: linkTitles, lifted: session.liftedTapes, force: force)
    }

    private func item(_ selection: ItemSelection) -> PageItem? {
        slots[selection.pageID]?.page.items.first { $0.id == selection.itemID }
    }

    /// What VoiceOver's double tap does: a link opens its page, tape lifts, a check badge opens its sheet, anything else is picked up.
    private func activate(_ selection: ItemSelection) {
        if let link = item(selection)?.link {
            session.follow(link, from: selection.pageID)
        } else if item(selection)?.tape != nil {
            if replay == nil, !isSelectingInk { session.toggleTape(selection.itemID) }
        } else if item(selection)?.check != nil {
            if replay == nil, !isSelectingInk { session.checkToShow = selection }
        } else if !isLocked, !document.isReadOnly {
            select(selection)
        }
    }

    private func selectedItem() -> (slot: PageSlotView, item: PageItem)? {
        guard let selection = session.selection, let slot = slots[selection.pageID],
              let item = slot.page.items.first(where: { $0.id == selection.itemID }) else { return nil }
        return (slot, item)
    }

    func select(_ selection: ItemSelection?) {
        if selection != nil, !inkSelection.isEmpty {
            settleInkTrial()
            setInkSelection([:])
        }
        if textView != nil, selection != typing { endTextEditing() }
        if cropView != nil, selection != session.selection { endCrop(keeping: true) }
        if session.selection != selection { session.selection = selection }
        showSelection()
    }

    /// Puts the stitched outline round the selected item, or takes it away when the item or its page is gone.
    private func showSelection() {
        guard !isLocked, !document.isReadOnly, let (slot, item) = selectedItem() else {
            discardTextEditor()
            endCrop(keeping: true)
            offerArrangeActions(on: nil)
            liftSlot(nil)
            selectionView?.removeFromSuperview()
            selectionView = nil
            if session.selection != nil { session.selection = nil }
            return
        }
        let view = selectionView ?? ItemSelectionView(item: item, pageSize: slot.page.size)
        let host = slot.overlayHost
        if view.superview !== host {
            view.removeFromSuperview()
            host.addSubview(view)
        }
        host.bringSubviewToFront(view)
        view.pageSize = slot.page.size
        view.scale = bakedScale
        view.covered = max(0, self.view.safeAreaInsets.top + barsTrayClearance + Self.barsDepth - scrollView.contentInset.top - slot.frame.minY)
        view.naturalAspect = { [weak slot, id = item.id] in slot?.itemViews[id]?.naturalAspect }
        if !view.isChanging { view.show(item) }
        view.onChange = { [weak self] item, final in self?.selectedItemChanged(item, final: final) }
        view.onTap = { [weak self] point in self?.tappedSelection(at: point) }
        view.onLayer = { [weak self] forward in self?.layer(forward: forward) ?? false }
        selectionView = view
        offerArrangeActions(on: slot.itemViews[item.id])
        if let cropView, cropView.item != item || cropView.superview !== host { endCrop(keeping: false) }
        view.isHidden = cropView != nil
        if let cropView {
            cropView.scale = bakedScale
            host.bringSubviewToFront(cropView)
        }
        // In the stack, an item reaching past its page shows whole while it is selected, with its outline and handles, so
        // it can be taken from the page it reaches as well as from its own. A page laid out alone has nothing beside it.
        if !view.isChanging { liftSlot(item.overhangs(slot.page.size) && layout.alone == nil ? slot : nil) }
        layoutTextEditor()
    }

    /// The selected item offers VoiceOver the selection's actions, and the one selected before gives them up.
    private func offerArrangeActions(on itemView: PageItemView?) {
        guard itemView !== arrangedItemView else { return }
        arrangedItemView?.arrangeActions = []
        itemView?.arrangeActions = selectionView?.arrangeActions ?? []
        arrangedItemView = itemView
    }

    /// Bring Forward or Send Backward from VoiceOver; false when the item is already in front or at the back.
    private func layer(forward: Bool) -> Bool {
        guard let (slot, item) = selectedItem(), let index = slot.page.items.firstIndex(where: { $0.id == item.id }),
              slot.page.items.indices.contains(index + (forward ? 1 : -1)) else { return false }
        session.moveSelection(forward: forward)
        return true
    }

    // MARK: Cropping a picture

    func beginCrop() {
        guard cropView == nil, textView == nil, !isLocked, !document.isReadOnly, let (slot, item) = selectedItem(), item.assetFile != nil else { return }
        let view = ItemCropView(item: item, picture: slot.itemViews[item.id]?.shownPicture, assets: document.package.assetsDirectory, scale: bakedScale)
        view.onChange = { [weak self] crop in self?.session.crop = crop }
        slot.overlayHost.addSubview(view)
        slot.itemViews[item.id]?.isHidden = true
        selectionView?.isHidden = true
        cropView = view
        session.crop = view.crop
        UIAccessibility.post(notification: .layoutChanged, argument: view.accessibilityElements?.first)
    }

    /// Keeping the crop is one undo step, and is only made while the picture is as it was when cropping began.
    func endCrop(keeping: Bool) {
        guard let cropView else { return }
        let slot = (cropView.superview as? PageOverlaySlotView)?.slot ?? (cropView.superview as? PageSlotView), item = cropView.item, crop = cropView.crop
        self.cropView = nil
        cropView.removeFromSuperview()
        if session.crop != nil { session.crop = nil }
        slot?.itemViews[item.id]?.isHidden = false
        selectionView?.isHidden = false
        guard keeping, !document.isReadOnly, let slot, slot.page.items.contains(item), crop != (item.crop ?? PageItem.wholePicture) else { return }
        document.updateItems(onPage: slot.page.id, actionName: String(localized: "Crop")) { items in
            if let index = items.firstIndex(where: { $0.id == item.id }) { items[index] = items[index].cropped(to: crop) }
        }
    }

    func resetCrop() { cropView?.reset() }

    @objc private func cancelCrop() { endCrop(keeping: false) }
    @objc private func keepCrop() { endCrop(keeping: true) }

    private func selectedItemChanged(_ item: PageItem, final: Bool) {
        guard let selection = session.selection, let slot = slots[selection.pageID] else { return }
        // While a box of formulas alone is typed in, its tab only sets the width its source wraps to.
        if textView != nil, typingWidth != nil {
            typingWidth = item.size.width
            return layoutTextEditor()
        }
        slot.itemViews[item.id]?.update(item, onDark: slot.page.isDark(night: night), links: linkTitles, lifted: session.liftedTapes.contains(item.id))
        slot.itemViews[item.id]?.layout(scale: bakedScale)
        selectionView?.show(item)
        // While it is being changed the item may be dragged past its page's edge: its page draws it whole over the pages
        // beside it, which put away the part of it they showed until it is let go.
        liftSlot(final ? nil : slot)
        for other in slots.values { other.hiddenVisitor = final ? nil : item.id }
        guard final else { return }
        let landed = Self.landing(of: item, from: selection.pageID, frames: stackFrames)
        if let (target, moved) = landed, target != selection.pageID {
            document.moveItem(item.id, from: selection.pageID, to: target, as: moved)
            session.selection = ItemSelection(pageID: target, itemID: item.id)
            return
        }
        let kept = landed?.1 ?? item
        document.updateItems(onPage: selection.pageID, actionName: String(localized: "Arrange")) { items in
            if let index = items.firstIndex(where: { $0.id == item.id }) { items[index] = kept }
        }
        if kept != item { selectionView?.show(kept) }
    }

    /// The page an item dragged to `item.center` lands on, and the item placed on it: the page its middle is over, or
    /// the nearest one, with its middle kept on that page (dragged past the last page, it stays at its foot). Nil when
    /// the page it came from isn't laid out.
    nonisolated static func landing(of item: PageItem, from pageID: UUID, frames: [UUID: CGRect]) -> (UUID, PageItem)? {
        guard let from = frames[pageID] else { return nil }
        if CGRect(origin: .zero, size: from.size).contains(item.center) { return (pageID, item) }
        let middle = CGPoint(x: item.center.x + from.minX, y: item.center.y + from.minY)
        guard let target = InkLasso.page(at: middle, frames: frames), let onto = frames[target] else { return nil }
        var moved = item
        moved.center = CGPoint(x: min(max(middle.x - onto.minX, 0), onto.width), y: min(max(middle.y - onto.minY, 0), onto.height))
        return (target, moved)
    }

    /// The page whose item is being dragged draws over its neighbours and past its edge until the drag ends.
    private weak var liftedSlot: PageSlotView?
    private func liftSlot(_ slot: PageSlotView?) {
        guard slot !== liftedSlot else { return }
        liftedSlot?.clipsToBounds = true
        liftedSlot?.overInk?.clipsToBounds = true
        liftedSlot = slot
        guard let slot else { return }
        slot.clipsToBounds = false
        slot.overInk?.clipsToBounds = false
        if let top = contentView.subviews.last(where: { $0 is PageSlotView }), top !== slot {
            contentView.insertSubview(slot, aboveSubview: top)
        }
        if let overInk = slot.overInk, overInk.superview === overInkContainer {
            overInkContainer.bringSubviewToFront(overInk)
        }
    }

    /// The topmost thing under a point in the scroll view: tape first, since it lies over the rest.
    private func item(at point: CGPoint, tapeOnly: Bool = false) -> ItemSelection? {
        guard bakedScale > 0 else { return nil }
        for slot in slots.values where slot.card == nil {
            let local = contentView.convert(point, from: scrollView)
            guard slot.frame.contains(local) else { continue }
            let onPage = CGPoint(x: (local.x - slot.frame.minX) / bakedScale, y: (local.y - slot.frame.minY) / bakedScale)
            let items = shownItems(in: slot)
            let hit = items.last { $0.item.isOverInk && $0.item.contains(onPage, slop: tapeOnly ? 0 : 6) }
                ?? (tapeOnly ? nil : items.last { $0.item.content != .unknown && $0.item.contains(onPage, slop: 6) })
            if let hit { return hit.selection }
        }
        return nil
    }

    /// Everything a page shows, back to front, as it lies on that page: the parts of other pages' items that reach onto
    /// it, then its own; each with the selection that picks it up on the page that holds it. A part whose page isn't
    /// laid out, as in One Page at a Time, is only shown: the item is picked up on its own page.
    private func shownItems(in slot: PageSlotView) -> [(item: PageItem, selection: ItemSelection)] {
        let visiting = slot.visitors.filter { slots[$0.owner] != nil }.map { ($0.item, ItemSelection(pageID: $0.owner, itemID: $0.item.id)) }
        guard slot.page.hasItems else { return visiting }
        return visiting + slot.page.items.map { ($0, ItemSelection(pageID: slot.page.id, itemID: $0.id)) }
    }

    // MARK: Wolfram results

    /// The code behind the Wolfram flag under a point in the scroll view: each flag sits just outside its text box's top
    /// right corner, turning with the box.
    private func wolframCode(at point: CGPoint) -> WolframSource? {
        guard bakedScale > 0 else { return nil }
        let local = contentView.convert(point, from: scrollView)
        for slot in slots.values where slot.card == nil && slot.frame.insetBy(dx: -30, dy: -30).contains(local) {
            let onPage = CGPoint(x: (local.x - slot.frame.minX) / bakedScale, y: (local.y - slot.frame.minY) / bakedScale)
            for (item, selection) in shownItems(in: slot).reversed() {
                guard let code = item.wolframCode else { continue }
                let source = WolframSource(code: code, lhs: item.text?.wolframLHS, finishesLine: item.text?.wolframFinishesLine == true,
                                           isPlot: item.isWolframPlot, item: selection,
                                           suggestedAssumptions: item.wolframAssumptions,
                                           disabledAssumptions: item.wolframDisabledAssumptions)
                let dx = onPage.x - item.center.x, dy = onPage.y - item.center.y
                let x = dx * cos(-item.rotation) - dy * sin(-item.rotation) + item.size.width / 2
                let y = dx * sin(-item.rotation) + dy * cos(-item.rotation) + item.size.height / 2
                let flag = WolframFlagArt.rect(itemSize: item.size)
                let pad = max(10, (36 / max(bakedScale, 0.25) - flag.width) / 2)
                let hit = CGRect(
                    x: flag.minX - min(pad, 6),
                    y: flag.minY - pad,
                    width: flag.width + min(pad, 6) + pad,
                    height: flag.height + pad * 2
                )
                if hit.contains(CGPoint(x: x, y: y)) { return source }
            }
        }
        return nil
    }

    /// A tap on a Wolfram result's flag, with a finger or the Pencil, shows the code that produced it.
    @objc private func tappedWolframFlag(_ gesture: UITapGestureRecognizer) {
        guard let source = wolframCode(at: gesture.location(in: scrollView)) else { return }
        session.wolframCodeToShow = source
    }

    // MARK: Derivation checks

    private func checkBadge(at point: CGPoint) -> ItemSelection? {
        guard bakedScale > 0 else { return nil }
        let local = contentView.convert(point, from: scrollView)
        for slot in slots.values where slot.card == nil && slot.frame.insetBy(dx: -12, dy: -12).contains(local) {
            let onPage = CGPoint(x: (local.x - slot.frame.minX) / bakedScale, y: (local.y - slot.frame.minY) / bakedScale)
            for (item, selection) in shownItems(in: slot).reversed() where item.check != nil {
                let slop = max(10, (36 / max(bakedScale, 0.25) - item.size.height) / 2)
                if item.contains(onPage, slop: slop) { return selection }
            }
        }
        return nil
    }

    @objc private func tappedCheckBadge(_ gesture: UITapGestureRecognizer) {
        guard let selection = checkBadge(at: gesture.location(in: scrollView)) else { return }
        session.checkToShow = selection
    }

    private func refreshCheckBadges(on pageIDs: some Sequence<UUID>) {
        for id in pageIDs {
            guard let slot = slots[id], slot.card == nil,
                  let page = document.pages.first(where: { $0.id == id }),
                  page.items.contains(where: { $0.check != nil }) else { continue }
            slot.refreshCheckStaleness(items: page.items, drawing: document.loadedInk(id),
                                       links: linkTitles, lifted: session.liftedTapes, scale: bakedScale)
        }
    }

    // MARK: Study tape

    /// A tap on tape, with a finger or the Pencil, lifts it or puts it back. Nothing is saved: lifting is for looking.
    @objc private func tappedTape(_ gesture: UITapGestureRecognizer) {
        guard let hit = item(at: gesture.location(in: scrollView), tapeOnly: true) else { return }
        session.toggleTape(hit.itemID)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        if gestureRecognizer === markPan, let pan = gestureRecognizer as? UIPanGestureRecognizer {
            let moved = pan.translation(in: contentView), now = stackPoint(pan)
            let start = CGPoint(x: now.x - moved.x / bakedScale, y: now.y - moved.y / bakedScale)
            return !isPresenting && replay == nil && agentMark(at: start) != nil
        }
        if gestureRecognizer === shapePan { return !isLocked && !document.isReadOnly && toolbox.pen != nil }
        if gestureRecognizer === lassoPan { return !holdsInk }
        if gestureRecognizer === heldScroll { return lassoMoveOrigin != nil }
        // A hand that rests on the caught ink while the Pencil works is not a finger come to move it, or to shape it.
        if gestureRecognizer === lassoDrag { return !holdsInk && !strokeHold.pencilIsNear() }
        if gestureRecognizer === inkGrip { return !holdsInk && !scrollView.isZooming && !(inkGripIsFinger && !fingersDraw && strokeHold.pencilIsNear()) }
        if gestureRecognizer === checkTap { return typedCheckbox(at: gestureRecognizer.location(in: textView)) != nil }
        if let tap = fingerTaps.first(where: { $0.recognizer === gestureRecognizer })?.tap { return allowsFingerTap(tap, gestureRecognizer) }
        if gestureRecognizer === wolframTap {
            return replay == nil && !isSelectingInk && textOverlay == nil && wolframCode(at: gestureRecognizer.location(in: scrollView)) != nil
        }
        if gestureRecognizer === checkBadgeTap {
            return replay == nil && !isSelectingInk && textOverlay == nil && checkBadge(at: gestureRecognizer.location(in: scrollView)) != nil
        }
        guard gestureRecognizer === tapeTap else { return true }
        return replay == nil && !isSelectingInk && textOverlay == nil && !isOnSelection(gestureRecognizer) && !isOnCaughtInk(gestureRecognizer)
            && item(at: gestureRecognizer.location(in: scrollView), tapeOnly: true) != nil
    }

    func tapesDidChange() {
        for slot in slots.values where slot.page.hasItems || !slot.visitors.isEmpty { slot.showLifted(session.liftedTapes, links: linkTitles) }
        mirrored = nil
        mirrorPresentation()
    }

    private func isOnSelection(_ gesture: UIGestureRecognizer) -> Bool {
        guard let selectionView else { return false }
        return selectionView.point(inside: gesture.location(in: selectionView), with: nil)
    }

    /// A finger tap opens a link or picks up a picture when fingers don't draw; any tap elsewhere puts the selected one down.
    /// While presenting nothing is drawn, so a tap on a link always opens it.
    @objc private func tappedPage(_ gesture: UITapGestureRecognizer) {
        guard !isOnSelection(gesture), !isFinding, cropView == nil else { return }
        if replay != nil { return seekReplay(to: gesture.location(in: scrollView)) }
        if isSelectingInk || textOverlay != nil || isOnCaughtInk(gesture) { return }
        let hit = isPresenting || !fingersDraw ? item(at: gesture.location(in: scrollView)) : nil
        if let hit, item(hit)?.tape != nil { return }
        if let hit, item(hit)?.check != nil { return }
        if let hit, let link = item(hit)?.link { return session.follow(link, from: hit.pageID) }
        if let hit, let line = checklistLine(hit, at: gesture.location(in: scrollView)) { toggleCheck(hit, line: line); return }
        guard !isPresenting, !document.isReadOnly else { return }
        // A finger tap on a shape picks it up alone; one anywhere else puts it down. With the lasso in hand, its own tap does.
        let putsDown = pickedShape != nil || session.selection != nil
        if hit == nil, !lassoDraws {
            if !fingersDraw, pickShape(at: stackPoint(gesture)) { return }
            if pickedShape != nil { clearInkSelection() }
        }
        if hit != nil || session.selection != nil { return select(hit) }
        // On bare paper, with nothing to put down, it opens the page's card. Not on a Wolfram flag or check badge.
        if !putsDown, !fingersDraw, !lassoDraws, !strokeHold.pencilIsNear(),
           wolframCode(at: gesture.location(in: scrollView)) == nil,
           checkBadge(at: gesture.location(in: scrollView)) == nil {
            schedulePageCard(at: gesture.location(in: view), point: stackPoint(gesture))
        }
    }

    // MARK: The page's card

    private var pendingPageCard: DispatchWorkItem?

    /// Opens the page's card after a tap, once it is clear the tap isn't the first of a double tap chosen in Settings.
    private func schedulePageCard(at finger: CGPoint, point: CGPoint) {
        pendingPageCard?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            pendingPageCard = nil
            if openPageCard(at: finger, point: point) { UIImpactFeedbackGenerator(style: .light).impactOccurred() }
        }
        pendingPageCard = work
        DispatchQueue.main.asyncAfter(deadline: .now() + (FingerTap.doubleTap.action() == .off ? 0 : 0.3), execute: work)
    }

    /// The one card a finger opens on bare paper, by a tap or a hold: it pastes what the clipboard holds there, and
    /// selects everything on the page. It opens over the fingertip, clear of the finger and the hand under it, and
    /// not where it would offer nothing.
    @discardableResult
    private func openPageCard(at finger: CGPoint, point: CGPoint) -> Bool {
        guard textView == nil, bakedScale > 0, !isLocked, !document.isReadOnly, !isModalShowing, session.inkMenu == nil,
              let id = stackFrames.first(where: { $0.value.contains(point) })?.key, let page = pages.first(where: { $0.id == id }) else { return false }
        let object = ItemClipboard.hasItem, ink = !object && InkClipboard.hasInk, picture = !object && !ink && InkClipboard.pasteboard.hasImages
        let pastes = object || ink ? pasteTarget(at: point)?.pageID == id : picture && canDraw
        let selects = !(document.loadedInk(id)?.strokes.isEmpty ?? true) || page.items.count == 1
        guard pastes || selects else { return false }
        session.inkMenu = InkMenu(rect: CGRect(x: finger.x - 44, y: finger.y - 44, width: 88, height: 88), pastePoint: pastes ? point : nil,
                                  picture: pastes && picture, object: pastes && object, page: id, selectsAll: selects)
        return true
    }

    /// Selects everything on a page, its ink and the things on it, to move, copy or delete together, and opens their
    /// card. A page with no ink and one thing on it picks that thing up.
    func selectAll(onPage id: UUID) {
        guard !document.isReadOnly, let page = pages.first(where: { $0.id == id }) else { return }
        guard let ink = document.loadedInk(id), !ink.strokes.isEmpty else {
            if page.items.count == 1 { select(ItemSelection(pageID: id, itemID: page.items[0].id)) }
            return
        }
        if session.mode != .selecting { session.enter(.selecting) }
        updateInkLasso()
        guard inkLasso != nil else { return }
        settleInkTrial()
        pickedShape = nil
        caughtItems = page.items.isEmpty ? [:] : [id: Set(page.items.map(\.id))]
        setInkSelection([id: Array(ink.strokes.indices)])
        AccessibilityNotification.Announcement(String(localized: "Everything on the page selected")).post()
        showInkMenu()
    }

    /// The line of a checklist whose box is under a point in the scroll view.
    private func checklistLine(_ selection: ItemSelection, at point: CGPoint) -> Int? {
        guard !isLocked, !document.isReadOnly, bakedScale > 0, let slot = slots[selection.pageID], let item = item(selection),
              let box = item.text, box.list == .check else { return nil }
        let local = contentView.convert(point, from: scrollView)
        let dx = (local.x - slot.frame.minX) / bakedScale - item.center.x, dy = (local.y - slot.frame.minY) / bakedScale - item.center.y
        let x = dx * cos(-item.rotation) - dy * sin(-item.rotation), y = dx * sin(-item.rotation) + dy * cos(-item.rotation)
        return box.checkbox(at: CGPoint(x: x + item.size.width / 2, y: y + item.size.height / 2), width: item.size.width)
    }

    /// Ticks a line of a checklist, or takes its tick off, as one undo step. A box ticked by hand is no longer a printed agenda.
    @discardableResult
    private func toggleCheck(_ selection: ItemSelection, line: Int) -> Bool {
        guard !isLocked, !document.isReadOnly, let box = item(selection)?.text else { return false }
        let ticking = !box.checked.contains(line)
        document.updateItems(onPage: selection.pageID, actionName: ticking ? String(localized: "Tick") : String(localized: "Untick")) { items in
            guard let index = items.firstIndex(where: { $0.id == selection.itemID }), var box = items[index].text else { return }
            box.toggleCheck(line: line)
            items[index].content = .text(box)
            items[index].raw["agenda"] = nil
        }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        return true
    }

    /// A tap on the box that is picked up ticks a line of its checklist, or starts typing in it.
    private func tappedSelection(at point: CGPoint) {
        if let selection = session.selection, let item = item(selection), item.text?.list == .check,
           let line = item.text?.checkbox(at: point, width: item.size.width) {
            toggleCheck(selection, line: line)
            return
        }
        // A tap on a picked graph opens the sheet it was made with, holding its functions and ranges.
        if let graph = selectedItem()?.1.graph {
            if !isLocked, !document.isReadOnly { session.graphToEdit = graph }
            return
        }
        editText()
    }

    /// Touch and hold picks one up with a finger or the Pencil, and drops the dot the hold would have drawn.
    @objc private func heldPage(_ gesture: UILongPressGestureRecognizer) {
        guard gesture.state == .began, !isLocked, !document.isReadOnly, !isOnSelection(gesture), !isOnCaughtInk(gesture), cropView == nil else { return }
        guard let hit = item(at: gesture.location(in: scrollView)) else {
            // A shape is picked up the same way, also where fingers draw.
            let point = stackPoint(gesture)
            guard let id = stackFrames.first(where: { $0.value.contains(point) })?.key, pickShape(at: point) else { return offerPaste(gesture) }
            dropDot(onPage: id)
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            return
        }
        dropDot(onPage: hit.pageID)
        select(hit)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    /// Lets go of the touches the named recognisers in `view` and under it were following.
    private static func cancel(_ names: Set<String>, in view: UIView) {
        for recognizer in view.gestureRecognizers ?? [] where recognizer.isEnabled && recognizer.name.map(names.contains) == true {
            recognizer.isEnabled = false
            recognizer.isEnabled = true
        }
        for subview in view.subviews { cancel(names, in: subview) }
    }

    private func dropDot(onPage id: UUID) {
        for canvas in canvas(forPageID: id)?.both ?? [] where canvas.drawingGestureRecognizer.isEnabled {
            canvas.drawingGestureRecognizer.isEnabled = false
            canvas.drawingGestureRecognizer.isEnabled = true
        }
    }

    /// A finger held on bare paper opens the page's card, as a tap does. The Pencil and a pointer, which write, don't.
    private func offerPaste(_ gesture: UILongPressGestureRecognizer) {
        guard itemHoldIsFinger, textView == nil, bakedScale > 0 else { return }
        let point = stackPoint(gesture)
        guard let id = stackFrames.first(where: { $0.value.contains(point) })?.key,
              openPageCard(at: gesture.location(in: view), point: point) else { return }
        dropDot(onPage: id)
        for canvas in canvas(forPageID: id)?.both ?? [] {
            LoneFingerHoldGuard.cancelHolds(in: canvas)
            // Nor does lifting the finger open PencilKit's Select All and Insert Space over the card.
            Self.cancel(ShapeTapGuard.guardedNames, in: canvas)
        }
        if lassoTap.isEnabled {
            lassoTap.isEnabled = false
            lassoTap.isEnabled = true
        }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    // MARK: Typing in a text box

    /// Puts a text view over the selected text box. The page keeps the old text until typing ends.
    func editText() {
        guard textView == nil, !isLocked, !document.isReadOnly, let selection = session.selection,
              let (slot, item) = selectedItem(), let box = item.text else { return }
        let view = UITextView()
        view.backgroundColor = .clear
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = 0
        view.isScrollEnabled = false
        view.text = box.string
        view.delegate = self
        view.accessibilityIdentifier = "page.text.editor"
        view.accessibilityLabel = String(localized: "Text box")
        checkTap.delegate = self
        checkTap.cancelsTouchesInView = false
        checkTap.delaysTouchesEnded = false
        view.addGestureRecognizer(checkTap)
        let host = slot.overlayHost
        host.addSubview(view)
        textView = view
        typing = selection
        typed = box
        typedTicks = [(box.string, box.checked)]
        if box.isFormulaOnly {
            // Wide enough for the source to read without breaking at every brace, as far as the page has room to the right.
            let page = slot.page.size.width, left = item.center.x - item.size.width / 2
            let room = max(item.size.width, min(page - left - 24, page * 0.8))
            typingWidth = max(item.size.width, box.typedWidth(limit: room))
        }
        selectionView?.widensWhileEditing = typingWidth != nil
        let markers = TextMarkersView()
        host.insertSubview(markers, belowSubview: view)
        typingMarkers = markers
        slot.itemViews[item.id]?.isHidden = true
        // The words being typed show over the page beside it too; the part it showed there waits until typing ends.
        for other in slots.values { other.hiddenVisitor = item.id }
        selectionView?.isEditing = true
        session.isEditingText = true
        layoutTextEditor()
        view.becomeFirstResponder()
        view.selectedRange = NSRange(location: (view.text as NSString).length, length: 0)
    }

    /// The box as it would be saved now: what has been typed, as tall as that needs.
    private func liveTextItem() -> (slot: PageSlotView, item: PageItem)? {
        guard let textView, let (slot, item) = selectedItem(), var box = item.text else { return nil }
        box.string = textView.text
        box.checked = typed?.checked ?? box.checked
        var live = item
        live.content = .text(box)
        if let typingWidth { live = live.resized(to: CGSize(width: typingWidth, height: live.size.height)) }
        return (slot, live.fittedToText(typed: true))
    }

    private func layoutTextEditor() {
        guard let textView, let (slot, item) = liveTextItem(), let box = item.text else { return }
        let onDark = slot.page.isDark(night: night)
        styleTextEditor(textView, box: box, onDark: onDark)
        textView.placeTurned(bounds: CGRect(x: 0, y: 0, width: item.size.width * bakedScale, height: item.size.height * bakedScale),
                             center: CGPoint(x: item.center.x * bakedScale, y: item.center.y * bakedScale),
                             transform: CGAffineTransform(rotationAngle: item.rotation))
        selectionView?.show(item)
        let host = slot.overlayHost
        host.bringSubviewToFront(textView)
        // The tab that sets the source's width lies half over the words; the selection passes every other touch on to them.
        if typingWidth != nil, let selectionView, selectionView.superview === host { host.bringSubviewToFront(selectionView) }
        textView.accessibilityCustomActions = box.list == .check ? typedTickActions(box) : nil
        if let typingMarkers {
            typingMarkers.placeTurned(bounds: textView.bounds, center: textView.center, transform: textView.transform)
            typingMarkers.show(box.list == nil ? nil : box, onDark: onDark, scale: bakedScale)
            host.insertSubview(typingMarkers, belowSubview: textView)
        }
    }

    /// Sets the words being typed as they are drawn on the page. Not while a word is still being composed, which a
    /// change of style would end.
    private func styleTextEditor(_ textView: UITextView, box: TextBox, onDark: Bool) {
        guard textView.markedTextRange == nil else { return }
        let styled = box.editingText(scale: bakedScale, onDark: onDark), storage = textView.textStorage
        guard storage.string == styled.string, !storage.isEqual(to: styled) || storage.length == 0 else { return }
        storage.beginEditing()
        styled.enumerateAttributes(in: NSRange(location: 0, length: styled.length)) { attributes, range, _ in
            storage.setAttributes(attributes, range: range)
        }
        storage.endEditing()
        let caret = textView.selectedRange.location, text = storage.string as NSString
        textView.typingAttributes = caret > 0 && caret <= text.length && text.character(at: caret - 1) != 10
            ? storage.attributes(at: caret - 1, effectiveRange: nil) : box.typingAttributes(scale: bakedScale, onDark: onDark)
    }

    /// An edit across several ranges is left to the text view; its ticks are worked out from before and after.
    func textView(_ textView: UITextView, shouldChangeTextInRanges ranges: [NSValue], replacementText text: String) -> Bool {
        guard ranges.count == 1, let range = ranges.first?.rangeValue else {
            pendingEdit = nil
            return true
        }
        return self.textView(textView, shouldChangeTextIn: range, replacementText: text)
    }

    /// Notes each edit so ticks follow their lines exactly. Pasted line breaks of any kind come in as returns.
    func textView(_ textView: UITextView, shouldChangeTextIn range: NSRange, replacementText text: String) -> Bool {
        let current = (textView.text ?? "") as NSString
        let undoing = textView.undoManager?.isUndoing == true || textView.undoManager?.isRedoing == true
        let breaks = !undoing && textView.markedTextRange == nil && text.unicodeScalars.contains { $0 == "\r" || $0 == "\u{2029}" }
        let clean = breaks ? text.replacingOccurrences(of: "\\r\\n?|\\u2029", with: "\n", options: .regularExpression) : text
        let known = NSMaxRange(range) <= current.length && typed.map { current.isEqual(to: $0.string) } == true
        pendingEdit = known ? (range: range, text: clean, result: current.replacingCharacters(in: range, with: clean)) : nil
        guard breaks, let start = textView.position(from: textView.beginningOfDocument, offset: range.location),
              let end = textView.position(from: start, offset: range.length), let span = textView.textRange(from: start, to: end) else { return true }
        textView.replace(span, withText: clean)
        if let typed, !((textView.text ?? "") as NSString).isEqual(to: typed.string) { textViewDidChange(textView) }
        pendingEdit = nil
        return false
    }

    func textViewDidChange(_ textView: UITextView) {
        let text = textView.text ?? ""
        let undoing = textView.undoManager?.isUndoing == true || textView.undoManager?.isRedoing == true
        if undoing, let ticks = typedTicks.last(where: { $0.text == text })?.ticks {
            typed?.string = text
            typed?.checked = ticks
        } else if let edit = pendingEdit, (text as NSString).isEqual(to: edit.result) {
            typed?.replaceCharacters(in: edit.range, with: edit.text)
        } else {
            typed?.carryChecks(to: text)
        }
        pendingEdit = nil
        if let typed {
            typedTicks.append((typed.string, typed.checked))
            if typedTicks.count > 200 { typedTicks.removeFirst() }
        }
        layoutTextEditor()
        revealTextEditor()
    }

    /// The line of the checklist being typed in whose box is at a point in its text view. Its words start where the box's
    /// room ends, so a tap on them only places the caret.
    private func typedCheckbox(at point: CGPoint) -> Int? {
        guard bakedScale > 0, let (_, item) = liveTextItem(), let box = item.text, box.list == .check else { return nil }
        return box.checkbox(at: CGPoint(x: point.x / bakedScale, y: point.y / bakedScale), width: item.size.width, reach: 0, typed: true)
    }

    /// Only a touch on a box of the checklist being typed in is a tick; every other touch is the text view's.
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        if gestureRecognizer === lassoPan || gestureRecognizer === lassoDrag { return lassoTakes(touch, for: gestureRecognizer) }
        if gestureRecognizer === inkGrip || gestureRecognizer === lassoTap {
            // A touch on a handle is the handle's alone, and a tap there does nothing.
            let onHandle = !holdsInk && !scrollView.isZooming && isOnGrip(touch)
            if gestureRecognizer === inkGrip { inkGripIsFinger = touch.type != .pencil }
            if onHandle != (gestureRecognizer === inkGrip) { return false }
        }
        if gestureRecognizer === lassoTap { lassoTapDraws = touch.type == .pencil || fingersDraw }
        if gestureRecognizer === itemHold { itemHoldIsFinger = touch.type == .direct }
        // Only fingers that land while ink is held, and only once the scroll view can no longer scroll for them.
        if gestureRecognizer === heldScroll { return lassoMoveOrigin != nil && scrollView.panGestureRecognizer.state == .failed }
        return gestureRecognizer !== checkTap || typedCheckbox(at: touch.location(in: textView)) != nil
    }

    @objc private func tappedTypedCheckbox(_ gesture: UITapGestureRecognizer) {
        guard let line = typedCheckbox(at: gesture.location(in: textView)) else { return }
        tickTyped(line: line)
    }

    /// Ticks a line of the checklist being typed in, or takes its tick off. It is saved with what was typed.
    @discardableResult
    private func tickTyped(line: Int) -> Bool {
        guard textView != nil, !isLocked, !document.isReadOnly, liveTextItem()?.item.text?.list == .check, var box = typed else { return false }
        box.toggleCheck(line: line)
        typed = box
        typedTicks = [(box.string, box.checked)]
        layoutTextEditor()
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        return true
    }

    /// VoiceOver's Tick and Untick for each item of the checklist being typed in, as the box offers them on the page.
    private func typedTickActions(_ box: TextBox) -> [UIAccessibilityCustomAction] {
        box.lines.enumerated().filter { TextBox.isItem($0.element) }.map { line, text in
            let name = box.checked.contains(line) ? String(localized: "Untick \(text)") : String(localized: "Tick \(text)")
            return UIAccessibilityCustomAction(name: name) { [weak self] _ in self?.tickTyped(line: line) ?? false }
        }
    }

    func textViewDidEndEditing(_ textView: UITextView) {
        endTextEditing()
    }

    @objc private func finishTyping() { endTextEditing() }

    /// Saves what was typed as one undo step, a new box's Add included. A box left empty is taken off the page.
    private func endTextEditing() {
        guard let textView, let typing else { return }
        let string = textView.text ?? "", checked = typed?.checked, kept = session.selection
        discardTextEditor()
        if !isModalShowing { anchor.becomeFirstResponder() }
        let isNew = document.undoManager.canUndo && document.undoManager.undoActionName == EditorSession.addTextAction && item(typing)?.text?.string.isEmpty == true
        let added = isNew ? document.pages.first(where: { $0.id == typing.pageID })?.items : nil
        if isNew { document.undoManager.undo() }
        if string.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if !isNew {
                document.updateItems(onPage: typing.pageID, actionName: String(localized: "Delete")) { $0.removeAll { $0.id == typing.itemID } }
            }
        } else {
            let pageWidth = document.pages.first(where: { $0.id == typing.pageID })?.size.width ?? 600
            document.updateItems(onPage: typing.pageID, actionName: isNew ? EditorSession.addTextAction : String(localized: "Edit Text")) { items in
                if let added { items = added }
                guard let index = items.firstIndex(where: { $0.id == typing.itemID }), var box = items[index].text else { return }
                let before = box
                box.string = string
                box.checked = checked ?? box.checked
                items[index].content = .text(box)
                if box != before { items[index].raw["agenda"] = nil }
                items[index] = items[index].fittedToText().fittedToFormulas(limit: pageWidth * 1.5)
            }
            if isNew, kept == typing, session.selection != kept { select(kept) }
        }
    }

    private func discardTextEditor() {
        guard let textView else { return }
        self.textView = nil
        textView.delegate = nil
        textView.removeGestureRecognizer(checkTap)
        textView.removeFromSuperview()
        typingMarkers?.removeFromSuperview()
        typingMarkers = nil
        if let typing { slots[typing.pageID]?.itemViews[typing.itemID]?.isHidden = false }
        for other in slots.values where other.hiddenVisitor == typing?.itemID { other.hiddenVisitor = nil }
        typing = nil
        typed = nil
        pendingEdit = nil
        typedTicks = []
        typingWidth = nil
        selectionView?.widensWhileEditing = false
        selectionView?.isEditing = false
        // The outline was round the box as the editor held it, and a formula is typed taller or shorter than it is set.
        if let item = selectedItem()?.item { selectionView?.show(item) }
        if session.isEditingText { session.isEditingText = false }
        updateInsets()
    }

    @objc private func keyboardChanged(_ note: Notification) {
        guard let frame = (note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? NSValue)?.cgRectValue, let window = view.window else { return }
        let covered = view.convert(frame, from: window.screen.coordinateSpace).intersection(view.bounds)
        keyboardOverlap = covered.isNull ? 0 : max(0, view.bounds.maxY - covered.minY)
        if isFinding { updateInsets() }
        guard textView != nil else { return }
        updateInsets()
        revealTextEditor()
    }

    /// What the keyboard and the type strip on it take of the view's foot while a box is typed in.
    private var typingObscured: CGFloat {
        let strip = session.typeStripHeight
        return strip > 0 ? max(strip, keyboardOverlap + TypeStrip.height) : keyboardOverlap
    }

    /// The type strip came, went or moved: the words being typed keep clear of it.
    private func watchTypeStrip() {
        withObservationTracking { _ = session.typeStripHeight } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.watchTypeStrip()
                guard self.textView != nil else { return }
                self.updateInsets()
                self.revealTextEditor()
            }
        }
    }

    /// Shows the box being typed in, or the line the caret is on where the box is too tall to show whole.
    private func revealTextEditor() {
        guard let textView, let slot = textView.superview else { return }
        var rect = scrollView.convert(textView.frame, from: slot)
        let inset = scrollView.contentInset, margin: CGFloat = 24
        if rect.height + margin * 2 > scrollView.bounds.height - inset.top - inset.bottom, let caret = textView.selectedTextRange?.end {
            rect = scrollView.convert(textView.caretRect(for: caret), from: textView)
        }
        scrollView.scrollRectToVisible(rect.insetBy(dx: 0, dy: -margin), animated: !UIAccessibility.isReduceMotionEnabled)
    }

    // MARK: Dropping and pasting pictures

    /// Whether the pages take ink and pictures now: not while the notebook is read-only or the pages are locked.
    private var canDraw: Bool { !document.isReadOnly && !isLocked }

    func dropInteraction(_ interaction: UIDropInteraction, canHandle session: UIDropSession) -> Bool {
        canDraw && session.canLoadObjects(ofClass: UIImage.self)
    }

    func dropInteraction(_ interaction: UIDropInteraction, sessionDidUpdate session: UIDropSession) -> UIDropProposal {
        UIDropProposal(operation: canDraw ? .copy : .forbidden)
    }

    func dropInteraction(_ interaction: UIDropInteraction, performDrop session: UIDropSession) {
        let local = contentView.convert(session.location(in: view), from: view)
        guard effectiveScale > 0, let index = layout.frames.indices.first(where: {
            !layout.frames[$0].isEmpty && layout.frames[$0].insetBy(dx: -PageStackLayout.margin, dy: -PageStackLayout.margin / 2).contains(CGPoint(x: local.x / bakedScale, y: local.y / bakedScale))
        }) else { return }
        let frame = layout.frames[index]
        // Dropped on a whiteboard's card, a picture goes to the middle of what the board shows once it opens.
        let point = layout.isLaidOut(index, in: pages)
            ? CGPoint(x: min(max(local.x / bakedScale - frame.minX, 0), frame.width), y: min(max(local.y / bakedScale - frame.minY, 0), frame.height)) : nil
        session.loadObjects(ofClass: UIImage.self) { [weak self] objects in
            self?.place(objects.compactMap { $0 as? UIImage }, onPage: index, at: point)
        }
    }

    private func place(_ images: [UIImage], onPage index: Int?, at point: CGPoint?) {
        let editor = session
        document.perform {
            for image in images { try? await editor.addPicture(image, onPage: index, at: point) }
        }
    }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        if action == #selector(paste(_:)) { return !isModalShowing && (canPasteItem || canPasteInk || canDraw && UIPasteboard.general.hasImages) }
        if action == #selector(copy(_:)) { return (textSelection != nil || !inkSelection.isEmpty || copyableSelection != nil) && !isModalShowing }
        if action == #selector(cut(_:)) { return !inkSelection.isEmpty && !document.isReadOnly && !isModalShowing }
        return super.canPerformAction(action, withSender: sender)
    }

    override func copy(_ sender: Any?) {
        if !inkSelection.isEmpty { return copyInkSelection() }
        if copySelectedItem() { return }
        guard let text = textSelection?.selection.text else { return }
        UIPasteboard.general.string = text
        AccessibilityNotification.Announcement(String(localized: "Copied")).post()
    }

    override func cut(_ sender: Any?) { cutInkSelection() }

    /// Copied ink comes with a picture of itself for other apps; here it is pasted as ink.
    override func paste(_ sender: Any?) {
        if pasteItem() { return }
        if pasteInk() { return }
        guard canDraw, let images = UIPasteboard.general.images, !images.isEmpty else { return }
        place(images, onPage: nil, at: nil)
    }

    @objc private func deleteSelectedItem() {
        if session.selection != nil { session.deleteSelection() } else { deleteInkSelection() }
    }

    @objc private func clearSelection() {
        if session.selection != nil { select(nil) } else { clearInkSelection() }
    }

    /// What is currently showing in `readableArea`, in stack coordinates (page points), together with every laid-out page
    /// intersecting it in top-to-bottom order.
    struct VisibleViewport: Equatable {
        struct Slice: Equatable {
            let index: Int
            let pageID: UUID
            /// Page frame in stack coordinates (page points).
            let frame: CGRect
            /// Visible intersection in page-local points.
            let rect: CGRect
        }

        /// Tight union of the visible page intersections in stack coordinates (excluding outer margins).
        let rect: CGRect
        /// Non-empty slices intersecting `readableArea`, in top-to-bottom page order.
        let slices: [Slice]
        /// Index into `slices` with the largest visible area (tie-breaking toward the viewport's vertical midpoint).
        let dominantIndex: Int

        var dominant: Slice { slices[dominantIndex] }
    }

    /// Every laid-out page intersecting `readableArea`, in top-to-bottom order, or the current whole page if off-sheet.
    func visibleViewport() -> VisibleViewport? {
        guard !pages.isEmpty, effectiveScale > 0 else { return nil }
        let area = readableArea
        let viewport = CGRect(
            x: (scrollView.contentOffset.x + area.minX) / effectiveScale,
            y: (scrollView.contentOffset.y + area.minY) / effectiveScale,
            width: area.width / effectiveScale,
            height: area.height / effectiveScale
        )
        var raw: [VisibleViewport.Slice] = []
        for index in layout.frames.indices where layout.isLaidOut(index, in: pages) {
            let frame = layout.frames[index]
            let overlap = viewport.intersection(frame)
            guard !overlap.isNull, overlap.width >= 0.5, overlap.height >= 0.5 else { continue }
            raw.append(VisibleViewport.Slice(
                index: index,
                pageID: pages[index].id,
                frame: frame,
                rect: overlap.offsetBy(dx: -frame.minX, dy: -frame.minY)
            ))
        }
        let substantial = raw.filter { $0.rect.width >= 4 && $0.rect.height >= 4 }
        var slices = substantial.isEmpty ? raw : substantial
        if slices.isEmpty {
            let fallbackIndex = pages.indices.contains(currentPage) && layout.isLaidOut(currentPage, in: pages)
                ? currentPage
                : layout.frames.indices.first { layout.isLaidOut($0, in: pages) }
            guard let index = fallbackIndex else { return nil }
            let frame = layout.frames[index]
            let whole = CGRect(origin: .zero, size: frame.size)
            slices = [VisibleViewport.Slice(index: index, pageID: pages[index].id, frame: frame, rect: whole)]
        }
        let unionRect = slices.reduce(CGRect.null) { acc, slice in
            acc.union(slice.rect.offsetBy(dx: slice.frame.minX, dy: slice.frame.minY))
        }
        var dominantIndex = 0
        var bestArea: CGFloat = -1
        var bestDistance = CGFloat.greatestFiniteMagnitude
        for (i, slice) in slices.enumerated() {
            let area = slice.rect.width * slice.rect.height
            let midY = slice.frame.minY + slice.rect.midY
            let distance = abs(midY - viewport.midY)
            if area > bestArea + 0.5 || (abs(area - bestArea) <= 0.5 && distance < bestDistance) {
                bestArea = area
                bestDistance = distance
                dominantIndex = i
            }
        }
        return VisibleViewport(rect: unionRect, slices: slices, dominantIndex: dominantIndex)
    }

    /// What's showing of a page, in page points; the whole page when none of it is.
    func visibleRect(ofPage index: Int) -> CGRect? {
        guard layout.isLaidOut(index, in: pages), effectiveScale > 0 else { return nil }
        let frame = layout.frames[index]
        let area = readableArea
        let visible = CGRect(x: (scrollView.contentOffset.x + area.minX) / effectiveScale, y: (scrollView.contentOffset.y + area.minY) / effectiveScale,
                             width: area.width / effectiveScale, height: area.height / effectiveScale).intersection(frame)
        guard !visible.isNull, !visible.isEmpty else { return CGRect(origin: .zero, size: frame.size) }
        return visible.offsetBy(dx: -frame.minX, dy: -frame.minY)
    }

    func pageRegion(fromWindow rect: CGRect) -> (index: Int, rect: CGRect)? {
        guard effectiveScale > 0, scrollView.window != nil else { return nil }
        let local = scrollView.convert(rect, from: nil)
        let content = CGRect(x: local.minX / effectiveScale, y: local.minY / effectiveScale,
                             width: local.width / effectiveScale, height: local.height / effectiveScale)
        var best: (index: Int, rect: CGRect, area: CGFloat)?
        for index in layout.frames.indices where layout.isLaidOut(index, in: pages) {
            let frame = layout.frames[index]
            let overlap = content.intersection(frame)
            guard !overlap.isNull, !overlap.isEmpty else { continue }
            let area = overlap.width * overlap.height
            if area > (best?.area ?? 0) { best = (index, overlap.offsetBy(dx: -frame.minX, dy: -frame.minY), area) }
        }
        return best.map { ($0.index, $0.rect) }
    }

    /// The middle of what's showing of a page, in page points: where a new picture or sticker lands.
    func visibleCenter(ofPage index: Int) -> CGPoint? {
        visibleRect(ofPage: index).map { CGPoint(x: $0.midX, y: $0.midY) }
    }

    private static func changedIDs(_ updated: [SlotKey], _ current: [SlotKey]) -> Set<UUID> {
        let before = Dictionary(current.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var changed = Set(current.map(\.id)).subtracting(updated.map(\.id))
        for key in updated where before[key.id] != key { changed.insert(key.id) }
        return changed
    }

    /// What takes a deleted page's place: the nearest page after it that stays, else the nearest before it.
    private func survivor(replacing id: UUID, in updated: [NotebookPage]) -> UUID? {
        let kept = Set(updated.map(\.id))
        guard !kept.contains(id), let old = index(of: id) else { return nil }
        return pages[(old + 1)...].first { kept.contains($0.id) }?.id ?? pages[..<old].last { kept.contains($0.id) }?.id ?? updated.first?.id
    }

    private func relayout(_ updated: [NotebookPage], changed: Set<UUID>) {
        cancelEndPull()
        let anchorID = pages.indices.contains(currentPage) ? pages[currentPage].id : nil
        let successorID = anchorID.flatMap { survivor(replacing: $0, in: updated) }
        let anchorOffset = anchorID.flatMap { id in index(of: id).map { scrollView.contentOffset.y - layout.frames[$0].minY * effectiveScale } }
        let pendingID = pendingPage.flatMap { pages.indices.contains($0) ? pages[$0].id : nil }
        let wasSolo = layout.solo
        pages = updated
        // A page held current follows itself to its new place, and is let go if it was deleted.
        pendingPage = pendingID.flatMap(index(of:))
        if let wasSolo, soloID.flatMap(index(of:)) == nil {
            // The open whiteboard was deleted: the page that took its place is shown.
            arrange(solo: nil)
            bake(zoom: stackZoom)
            if pages.isEmpty { return updateWindow(force: true) }
            return session.go(to: successorID.flatMap(index(of:)) ?? min(wasSolo, pages.count - 1), animated: false)
        }
        // The page shown on its own that was deleted gives way to the one that takes its place.
        if let wasSingle = layout.single, singleID.flatMap(index(of:)) == nil, !pages.isEmpty { singleID = successorID ?? pages[min(wasSingle, pages.count - 1)].id }
        rebuildLayout()
        for id in changed where slots[id] != nil { removeSlot(id) }
        for (id, slot) in slots {
            guard let index = index(of: id) else { removeSlot(id); continue }
            position(slot, at: index)
            nameCanvas(slot.canvas, for: pages[index], at: index)
            namePageAccessibility(slot, for: pages[index], at: index)
            nameCard(in: slot, at: index)
        }
        if layout.single != nil {
            // The page shown alone sets the width it is fitted to.
            measure()
            bake(zoom: zoom)
        } else {
            contentView.frame = CGRect(x: 0, y: 0, width: layout.size.width * effectiveScale, height: layout.size.height * effectiveScale)
            overInkContainer.frame = contentView.bounds
            scrollView.contentSize = contentView.frame.size
        }
        if let anchorID, let index = index(of: anchorID), let anchorOffset {
            scrollView.contentOffset = clamped(CGPoint(x: scrollView.contentOffset.x, y: layout.frames[index].minY * effectiveScale + anchorOffset))
        } else {
            scrollView.contentOffset = clamped(scrollView.contentOffset)
        }
        updateInsets()
        updateWindow(force: true)
        if !inkSelection.isEmpty { setInkSelection(inkSelection.filter { index(of: $0.key) != nil }, turn: inkTurn) }
        if layout.single == nil, let target = successorID.flatMap(index(of:)) {
            // Not scrollToPage, which opens a whiteboard: one that takes a deleted page's place stays a card.
            pendingPage = nil
            scrollView.setContentOffset(clamped(CGPoint(x: scrollView.contentOffset.x, y: pageTopOffset(target))), animated: false)
            updateWindow()
            session.pageDidChange(target)
        }
        if let pendingPage { session.pageDidChange(pendingPage) }
    }

    // MARK: Whiteboards

    private func measure() {
        let bounds = view.bounds
        // A tap on the status bar would send a board to its far corner, and its scroll bars would say nothing.
        updateTopTap()
        scrollView.showsVerticalScrollIndicator = !isSolo
        scrollView.showsHorizontalScrollIndicator = !isSolo
        // A page on its own gives sideways, so a swipe past its edge can turn it. The stack gives at its foot, so a
        // pull past the last page can add one even when every page fits.
        scrollView.alwaysBounceHorizontal = layout.single != nil
        // In the stack a drag sideways stops dead at a page's edge rather than giving past it.
        scrollView.bouncesHorizontally = layout.single != nil || isSolo
        scrollView.alwaysBounceVertical = layout.alone == nil && !Device.isMac
        fitScale = fitScale(forWidth: bounds.width)
        measuredAside = trayAside
        minimumZoom = isSolo ? Whiteboard.minimumZoom : smallestZoom
    }

    private func fitScale(forWidth width: CGFloat) -> CGFloat {
        // A tray down a side takes its width off both sides, so a page fitted to the width sits clear of it, centred.
        let width = max(width - trayAside * 2, width / 2)
        return width / (isSolo ? PageStackLayout.sheetWidth(pages) + PageStackLayout.margin * 2 : layout.size.width)
    }

    /// The room a tray down the left or the right keeps, whether or not it is put away for a moment, as it is while
    /// a text box is typed in: the pages don't change size for that.
    private var trayAside: CGFloat {
        guard session.showsTools, !session.toolsInRail, TrayEdge.current.isVertical else { return 0 }
        return ToolTray.height + ToolTray.gap * 2
    }
    /// `trayAside` when the pages were last measured.
    private var measuredAside: CGFloat = 0

    /// The line round each page, and where two meet: a little stronger than a grid line, as in Notability.
    static let pageEdge = UIColor { $0.userInterfaceStyle == .dark ? UIColor(white: 1, alpha: 0.3) : UIColor(white: 0, alpha: 0.28) }

    /// How far the pages zoom out: to a quarter of the width they fit, so several pages show at once, or further if the
    /// tallest page needs it to fit the view's height.
    private var smallestZoom: CGFloat {
        let tallest = layout.frames.map(\.height).max() ?? 1
        return min(0.25, view.bounds.height / (tallest + PageStackLayout.margin * 2) / fitScale)
    }

    /// The point of the open whiteboard in the middle of what can be read.
    private func boardMiddle(of size: CGSize? = nil) -> CGPoint {
        var area = pageArea
        if let size {
            area.size.width += size.width - view.bounds.width
            area.size.height += size.height - view.bounds.height
        }
        guard effectiveScale > 0 else { return Whiteboard.center }
        return CGPoint(x: (scrollView.contentOffset.x + area.midX) / effectiveScale, y: (scrollView.contentOffset.y + area.midY) / effectiveScale)
    }

    private func center(on point: CGPoint, in area: CGRect? = nil) {
        let area = area ?? pageArea
        scrollView.contentOffset = clamped(CGPoint(x: point.x * bakedScale - area.midX, y: point.y * bakedScale - area.midY))
    }

    /// What stands in for the whole of a whiteboard: its ink and what is placed on it, with room round them.
    private func boardFrame(_ index: Int) -> CGRect {
        Whiteboard.frame(of: pages[index], ink: document.loadedInk(pages[index].id) ?? PKDrawing())
    }

    /// The part of the stack a presented page takes up.
    private func presentedFrame(_ index: Int) -> CGRect {
        layout.solo == index ? boardFrame(index) : layout.frames[index]
    }

    /// Keeps where the open whiteboard was left, or the zoom the pages were at, for coming back to.
    private func rememberView(evenPresenting: Bool = false) {
        guard lastBounds != .zero, effectiveScale > 0, evenPresenting || !isPresenting else { return }
        if let soloID { boardViews[soloID] = (boardMiddle(), zoom) } else { stackZoom = zoom }
    }

    /// Lays out one whiteboard alone, or the stack of pages again. Whatever was on show is built afresh.
    private func arrange(solo id: UUID?) {
        cancelEndPull()
        rememberView()
        if zoomPanel != nil {
            closeZoomWindow()
            session.zoomWindowDidClose()
        }
        select(nil)
        clearInkSelection()
        scrollView.setContentOffset(scrollView.contentOffset, animated: false)
        if lastBounds != .zero, view.window != nil {
            Motion.crossFade(scrollView.layer)
        }
        for slot in Array(slots.keys) { removeSlot(slot) }
        tearDownStackCanvases()
        soloID = id
        rebuildLayout()
        canvasWindow = nil
        pendingPage = nil
        if lastBounds != .zero { measure() }
    }

    private func openBoard(_ index: Int) {
        pendingPage = nil
        guard soloID != pages[index].id else { return }
        arrange(solo: pages[index].id)
        guard lastBounds != .zero else { return }
        placeBoard()
        updateWindow(force: true)
        UIAccessibility.post(notification: .screenChanged, argument: nil)
    }

    private func closeBoard() {
        guard soloID != nil else { return }
        arrange(solo: nil)
        if lastBounds != .zero { bake(zoom: stackZoom) }
    }

    /// Shows a page among the others, or on its own if it is a whiteboard or the flow is single, without choosing where in it to look.
    private func bring(_ index: Int) {
        guard pages.indices.contains(index) else { return }
        if pages[index].isBoard {
            openBoard(index)
        } else if isSolo || layout.single.map({ $0 != index }) ?? false {
            scrollToPage(index, animated: false)
        }
    }

    /// Where an opened whiteboard starts: where it was left, or on everything that is on it, or its middle while it is empty.
    private func placeBoard() {
        guard let id = soloID, let index = layout.solo else { return }
        if let left = boardViews[id] {
            bake(zoom: left.zoom)
            return center(on: left.center)
        }
        bake(zoom: 1)
        if let ink = document.loadedInk(id) { return showContent(of: index, ink: ink) }
        // A board opened for the first time shows what is on it, or its middle, clear of the tool tray.
        center(on: Whiteboard.contentBounds(of: pages[index], ink: PKDrawing()).map { CGPoint(x: $0.midX, y: $0.midY) } ?? Whiteboard.center, in: readableArea)
        let placed = scrollView.contentOffset
        Task { [weak self] in
            guard let self else { return }
            let ink = await document.ink(id)
            guard soloID == id, zoom == 1, scrollView.contentOffset == placed, !isPresenting, let index = self.index(of: id) else { return }
            showContent(of: index, ink: ink)
            updateWindow(force: true)
        }
    }

    private func showContent(of index: Int, ink: PKDrawing) {
        let area = readableArea
        guard Whiteboard.contentBounds(of: pages[index], ink: ink) != nil else { return center(on: Whiteboard.center, in: area) }
        let frame = Whiteboard.frame(of: pages[index], ink: ink)
        let fits = min(area.width / (frame.width * fitScale), area.height / (frame.height * fitScale))
        bake(zoom: min(max(fits, minimumZoom), 1))
        center(on: CGPoint(x: frame.midX, y: frame.midY), in: area)
    }

    private func canvasLabel(_ page: NotebookPage, number: Int) -> String {
        page.isBoard ? String(localized: "Whiteboard, page \(number), handwriting") : DailyJournal.canvasLabel(page: number, day: page.day)
    }

    private func nameCanvas(_ canvas: PageCanvasView?, for page: NotebookPage, at index: Int) {
        canvas?.accessibilityLabel = canvasLabel(page, number: index + 1)
        canvas?.accessibilityIdentifier = "page.canvas.\(index + 1)"
    }

    private func namePageAccessibility(_ slot: PageSlotView, for page: NotebookPage, at index: Int) {
        slot.inkAccessibility?.accessibilityLabel = canvasLabel(page, number: index + 1)
        slot.inkAccessibility?.accessibilityIdentifier = "page.canvas.\(index + 1)"
    }

    private func nameCard(in slot: PageSlotView, at index: Int) {
        slot.card?.accessibilityLabel = String(localized: "Whiteboard, page \(index + 1)")
        slot.card?.accessibilityIdentifier = "page.board.\(index + 1)"
    }

    /// Draws what is on a whiteboard onto its card, off the main thread, when it has changed.
    private func drawCard(in slot: PageSlotView) {
        guard let card = slot.card else { return }
        let page = slot.page, id = page.id, assets = document.package.assetsDirectory, titles = linkTitles
        let width = min(max(slot.bounds.width, 320), 1100), scale = max(traitCollection.displayScale, 1), night = slot.night
        Task { [weak self, weak card] in
            guard let self else { return }
            let ink = await document.ink(id), even = EvenHighlights.isOn
            let key = "\(page.appearanceKey)-\(NotebookFind.fingerprint(ink))-\(even)"
            guard let card, card.shownKey != key else { return }
            card.shownKey = key
            let image = await Task.detached(priority: .userInitiated) {
                PageRenderer.image(of: page, ink: ink, assets: assets, width: width, scale: scale, links: titles, night: night, evenHighlights: even)
            }.value
            if card.shownKey == key { card.image = image }
        }
    }

    // MARK: EditorCanvasControlling

    /// The tool tray came or went: the pages make room for it, and "System Setting" is read again.
    func toolTrayDidChange() {
        // Pages scrolled to the top stay at the top when a tray comes to or leaves the top.
        let atTop = scrollView.contentOffset.y <= -scrollView.contentInset.top + 1
        // A tray moved to or from a side changes the width pages fit: they keep the reader's place, as when the iPad turns.
        if trayAside != measuredAside, lastBounds != .zero, hasAppeared, layout.alone == nil, !isPresenting, replay == nil {
            keepPlace(from: view.bounds.size)
        }
        defer {
            if atTop, !scrollView.isDragging, !scrollView.isZooming {
                scrollView.contentOffset.y = -scrollView.contentInset.top
            }
        }
        setDrawingPolicy(drawingPolicy)
        updateShapeOverlay()
        updateInkLasso()
        layoutZoomPanel()
        updateInsets()
        if !isModalShowing, textView == nil { anchor.becomeFirstResponder() }
    }

    func setModalShowing(_ showing: Bool) {
        guard showing != isModalShowing else { return }
        isModalShowing = showing
        if showing { session.dish = nil }
        if !showing, textView == nil { anchor.becomeFirstResponder() }
    }

    func reclaimKeys() {
        guard textView == nil, view.window?.firstResponderInside == nil else { return }
        anchor.becomeFirstResponder()
    }

    func setDrawingPolicy(_ policy: PKCanvasViewDrawingPolicy) {
        drawingPolicy = policy
        let effective = effectivePolicy
        for canvas in allCanvases + pool where canvas.drawingPolicy != effective { canvas.drawingPolicy = effective }
        updateScrollTouches()
    }

    private var drawingPolicy: PKCanvasViewDrawingPolicy = .default

    /// "System Setting" follows the system's Only Draw with Apple Pencil switch while the tools are out, and leaves
    /// drawing to the Pencil while they are put away. PencilKit only does this for its own tool picker.
    private var effectivePolicy: PKCanvasViewDrawingPolicy {
        switch drawingPolicy {
        case .anyInput, .pencilOnly: drawingPolicy
        default: session.showsToolTray && !UIPencilInteraction.prefersPencilOnlyDrawing ? .anyInput : .pencilOnly
        }
    }

    /// When a finger can draw, scrolling takes two.
    private func updateScrollTouches() {
        let fingersDraw = switch effectivePolicy {
        case _ where isPresenting: fingersPoint
        case _ where isSelectingInk || textOverlay != nil: true
        case _ where document.isReadOnly || replay != nil || isFinding: false
        case .anyInput: true
        default: false
        }
        self.fingersDraw = fingersDraw
        scrollView.panGestureRecognizer.minimumNumberOfTouches = fingersDraw ? 2 : 1
        heldScroll.minimumNumberOfTouches = fingersDraw ? 2 : 1
        // A shape is drawn by whatever draws.
        shapePan.allowedTouchTypes = [NSNumber(value: UITouch.TouchType.pencil.rawValue)] + (effectivePolicy == .anyInput ? Self.scrollTouchTypes : [])
        let pencil = NSNumber(value: UITouch.TouchType.pencil.rawValue)
        laserGesture.allowedTouchTypes = fingersPoint ? Self.scrollTouchTypes + [pencil] : [pencil]
    }

    /// A finger dragged with a pen in hand: the first time, the editor says why nothing was drawn where only the Pencil
    /// draws, or on an iPhone, where it drew, how to scroll.
    private func fingerDragged() {
        guard session.mode == .writing || session.mode == .focus, !isLocked, !document.isReadOnly, session.selection == nil, cropView == nil,
              textView == nil, zoomTarget == nil, !toolbox.isRulerActive, FingerDrawHint.isAllowed else { return }
        if FingerDrawHint.take(input: session.drawingInput, penInHand: toolbox.pen != nil) {
            document.noteOnlyPencilDraws()
        } else if FingerDrawHint.takeScroll(fingersDraw: fingersDraw, isPhone: Device.isPhone, penInHand: toolbox.pen != nil) {
            document.noteTwoFingersScroll()
        }
    }

    /// This editor's pane was touched while another had the keyboard: key commands and undo come here now.
    func paneBecameActive() {
        if textView == nil, !isModalShowing { anchor.becomeFirstResponder() }
    }

    // MARK: Draw and Hold

    /// The pen has kept still at the end of a stroke it is still drawing: if the stroke looks like a shape, the ink is
    /// taken off the canvas and the shape shown in its place, to follow the pen until it lifts. A loop round ink that
    /// selects, writing that is to become type and a highlighter along a PDF's text are left for the pen to lift, as is
    /// anything that looks like no shape. Returns whether the stroke was taken.
    private func straightenHeldStroke(_ points: [CGPoint]) -> Bool {
        guard heldShape == nil, ShapeSnap.isEnabled, !document.isReadOnly, bakedScale > 0, points.count >= 4 else { return false }
        let stack = points.map { stackPoint(fromScroll: $0) }
        guard let (id, frame) = stackFrames.first(where: { $0.value.contains(stack[0]) }), let canvas = canvas(forPageID: id), isPageInkLoaded(id),
              canvas.isInUse, let tool = canvas.tool as? PKInkingTool, !canvas.rulerIsOut, let before = document.loadedInk(id) else { return false }
        if toolbox.typesHandwriting, PencilGestures.writes(tool) { return false }
        let page = stack.map { CGPoint(x: $0.x - frame.minX, y: $0.y - frame.minY) }
        let drawn = ShapeSnap.stroke(through: page, tool: tool)
        guard let snapped = ShapeSnap.snapped(drawn) else { return false }
        if PencilGestures.circleSelects, PencilGestures.writes(tool), !before.strokes.isEmpty, !PencilGestures.keepsFigure(snapped.shape),
           PencilGestures.outline(of: drawn, roundInkIn: before) != nil { return false }
        if PDFText.snapsHighlighter, tool.inkType == .marker, let index = index(of: id), case .pdf = pages[index].background,
           PDFText.runsAlongALine(PencilGestures.points(of: drawn)) { return false }
        // Stopping the canvas's drawing drops the stroke under way, as it never reached the page.
        for canvas in canvas.both where canvas.drawingGestureRecognizer.isEnabled {
            canvas.drawingGestureRecognizer.isEnabled = false
            canvas.drawingGestureRecognizer.isEnabled = true
        }
        let preview = ShapeOverlay(frame: contentView.bounds)
        preview.isUserInteractionEnabled = false
        preview.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        contentView.addSubview(preview)
        let color = inkColor(tool, onPage: id)
        heldShape = HeldShape(pageID: id, frame: frame, tool: tool, color: color, outline: snapped.shape.controlPoints(startingNear: page[0]),
                              grip: page[page.count - 1], name: snapped.shape.displayName, isClosed: snapped.shape.isClosed, preview: preview)
        showHeldShape()
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        AccessibilityNotification.Announcement(String(localized: "Straightened: \(snapped.shape.displayName)")).post()
        return true
    }

    /// After it has snapped, the pen still drags the shape's end: an open one turns and stretches about its start, a
    /// closed one grows and shrinks about its middle.
    private func adjustHeldShape(to point: CGPoint) {
        guard var held = heldShape, bakedScale > 0 else { return }
        let stack = stackPoint(fromScroll: point)
        held.pen = CGPoint(x: stack.x - held.frame.minX, y: stack.y - held.frame.minY)
        heldShape = held
        showHeldShape()
    }

    /// The pen lifted: the shape is put on the page as one undo step, which Undo takes off again.
    private func putDownHeldShape() {
        guard let held = heldShape else { return }
        heldShape = nil
        held.preview.removeFromSuperview()
        guard !document.isReadOnly, let ink = document.loadedInk(held.pageID) else { return }
        let stroke = ShapeSnap.stroke(through: held.adjusted, tool: held.tool)
        guard document.updateInk([held.pageID: PKDrawing(strokes: ink.strokes + [stroke])], actionName: String(localized: "Straighten Shape")),
              let kind = ShapeObjects.kind(of: stroke) else { return }
        recordShape(ShapeRecord(kind: kind, strokes: [stroke.path.creationDate]), onPage: held.pageID)
    }

    private func showHeldShape() {
        guard let held = heldShape else { return }
        let points = held.adjusted.map { CGPoint(x: ($0.x + held.frame.minX) * bakedScale, y: ($0.y + held.frame.minY) * bakedScale) }
        held.preview.show(points, color: held.color, width: ShapeSnap.drawnWidth(for: held.tool) * bakedScale)
    }

    /// A point in the scroll view, in the stack's points.
    private func stackPoint(fromScroll point: CGPoint) -> CGPoint {
        let point = scrollView.convert(point, to: contentView)
        return CGPoint(x: point.x / bakedScale, y: point.y / bakedScale)
    }

    // MARK: Drawing shapes

    /// The overlay lies over the pages while a shape is picked and the tray is out; the canvases under it see no drags.
    private func updateShapeOverlay() {
        let wanted = toolbox.shape != nil && session.showsToolTray && !document.isReadOnly
        guard isViewLoaded, wanted != (shapeOverlay != nil) else { return }
        shapeDrag = nil
        guard wanted else {
            shapeOverlay?.removeFromSuperview()
            shapeOverlay = nil
            return
        }
        select(nil)
        let overlay = ShapeOverlay(frame: contentView.bounds)
        overlay.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        overlay.passesThrough = { [weak self, weak overlay] point in
            guard let self, let overlay else { return false }
            return ([selectionView, cropView] as [UIView?]).contains { view in view.map { $0.point(inside: overlay.convert(point, to: $0), with: nil) } ?? false }
        }
        overlay.addGestureRecognizer(shapePan)
        contentView.addSubview(overlay)
        for above in [inkLasso, textOverlay, zoomTarget] as [UIView?] { if let above { contentView.bringSubviewToFront(above) } }
        shapeOverlay = overlay
    }

    /// A drag on a page draws the picked shape there in the pen's ink, from where the pen came down to where it is,
    /// kept to the page. Letting go puts it on the page as one undo step.
    @objc private func shapePanned(_ gesture: GripPan) {
        guard let overlay = shapeOverlay, let kind = toolbox.shape, let tool = toolbox.pen?.tool, bakedScale > 0 else { return }
        let point = stackPoint(gesture)
        switch gesture.state {
        case .began:
            let down = gesture.start(in: contentView), start = CGPoint(x: down.x / bakedScale, y: down.y / bakedScale)
            guard let (id, frame) = stackFrames.first(where: { $0.value.contains(start) }), document.loadedInk(id) != nil else {
                shapeDrag = nil
                return
            }
            shapeDrag = (id, CGPoint(x: start.x - frame.minX, y: start.y - frame.minY))
            // As writing does, drawing puts a selected picture down.
            if session.selection != nil { select(nil) }
            fallthrough
        case .changed:
            guard let (shape, frame, _) = draggedShape(kind, to: point, width: tool.width) else { return }
            let points = shape.controlPoints(startingNear: .zero).map { CGPoint(x: ($0.x + frame.minX) * bakedScale, y: ($0.y + frame.minY) * bakedScale) }
            overlay.show(points, color: shapeColor(tool), width: ShapeSnap.drawnWidth(for: tool) * bakedScale)
        case .ended:
            overlay.clear()
            defer { shapeDrag = nil }
            guard let (shape, _, id) = draggedShape(kind, to: point, width: tool.width), let start = shapeDrag?.start, let ink = document.loadedInk(id) else { return }
            let stroke = ShapeSnap.stroke(shape, tool: tool, startingNear: start)
            guard document.updateInk([id: PKDrawing(strokes: ink.strokes + [stroke])], actionName: String(localized: "Draw Shape")) else { return }
            recordShape(ShapeRecord(shape, stroke: stroke), onPage: id)
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            AccessibilityNotification.Announcement(String(localized: "\(kind.title) drawn")).post()
        default:
            overlay.clear()
            shapeDrag = nil
        }
    }

    /// The shape from where the drag began to `point`, in its page's points, with the page's frame in the stack.
    /// Nothing smaller than a tap.
    private func draggedShape(_ kind: ShapeKind, to point: CGPoint, width: CGFloat) -> (SnappedShape, CGRect, UUID)? {
        guard let drag = shapeDrag, let frame = stackFrames[drag.pageID] else { return nil }
        let end = CGPoint(x: min(max(point.x - frame.minX, 0), frame.width), y: min(max(point.y - frame.minY, 0), frame.height))
        guard hypot(end.x - drag.start.x, end.y - drag.start.y) >= 4 else { return nil }
        return (kind.shape(from: drag.start, to: end, width: width), frame, drag.pageID)
    }

    /// The pen's ink as the page shows it: lighter where the page is dark.
    private func shapeColor(_ tool: PKInkingTool) -> UIColor {
        guard let id = shapeDrag?.pageID else { return tool.color }
        return inkColor(tool, onPage: id)
    }

    private func inkColor(_ tool: PKInkingTool, onPage id: UUID) -> UIColor {
        guard let page = pages.first(where: { $0.id == id }), page.inkAppearance(night: night) == .dark else { return tool.color }
        return PKInkingTool.convertColor(tool.color, from: .light, to: .dark)
    }

    // MARK: Selecting ink across pages

    private var stackFrames: [UUID: CGRect] {
        var frames: [UUID: CGRect] = [:]
        for (index, page) in pages.enumerated() where layout.isLaidOut(index, in: pages) { frames[page.id] = layout.frames[index] }
        return frames
    }

    /// The ink a lasso can reach and a drag can land on: the pages in the live window, and those holding what is caught.
    private var liveInk: [UUID: PKDrawing] {
        var result: [UUID: PKDrawing] = [:]
        let liveIDs = usesStackCanvas ? Set(slots.compactMap { $0.value.card == nil ? $0.key : nil }) : Set(canvases.keys)
        for id in liveIDs.union(inkSelection.keys) { result[id] = document.loadedInk(id) }
        return result
    }

    /// The ink kept in memory: the pages on show, the zoom window's, and those holding what is caught, however far they scroll.
    private func pinInk() {
        document.pinInk(Set(slots.keys).union(zoomWindow.map { [$0.pageID] } ?? []).union(inkSelection.keys))
    }

    func setSelectingInk(_ selecting: Bool) {
        guard selecting != isSelectingInk, isViewLoaded else { return }
        isSelectingInk = selecting
        if selecting { select(nil) } else { clearInkSelection() }
        if pageFlow == .single { reflow() }
        lockDidChange()
    }

    /// The overlay lies over the pages while ink is selected as a mode, or while the tray's lasso is in hand and the
    /// pages can be changed. It takes the touches itself: a canvas underneath would hold a drag back for half a second.
    private func updateInkLasso() {
        let wanted = lassoDraws || pickedShape != nil && !isLocked && !document.isReadOnly
        guard isViewLoaded, wanted != (inkLasso != nil) else { return }
        guard wanted else {
            clearInkSelection()
            inkLasso?.removeFromSuperview()
            inkLasso = nil
            return
        }
        let overlay = InkLassoOverlay(frame: contentView.bounds)
        overlay.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        overlay.scale = bakedScale
        overlay.passesThrough = { [weak self, weak overlay] point in
            guard let self, let overlay else { return false }
            let above = [selectionView, cropView, textView] as [UIView?] + slots.values.map { $0.card as UIView? }
            if above.contains(where: { view in view.map { $0.point(inside: overlay.convert(point, to: $0), with: nil) } ?? false }) { return true }
            // Laid only for a picked shape, it leaves every touch off the shape to the pages.
            return !lassoDraws && bakedScale > 0 && !isOnPickedShape(CGPoint(x: point.x / bakedScale, y: point.y / bakedScale))
        }
        overlay.hasHandles = !document.isReadOnly
        overlay.onStep = { [weak self] handle, up in self?.stepInk(handle, up: up) }
        for recognizer in [lassoPan, lassoDrag, lassoTap, inkGrip] { overlay.addGestureRecognizer(recognizer) }
        contentView.addSubview(overlay)
        for above in [textOverlay, zoomTarget] as [UIView?] { if let above { contentView.bringSubviewToFront(above) } }
        inkLasso = overlay
    }

    /// The pages were locked or let go: each canvas takes writing again or stops, and the tray and touches follow.
    private func lockDidChange() {
        for canvas in canvases.values where canvas.isLoaded { setDrawingEnabled(canDraw, canvas) }
        for canvas in stackInkView.activeCanvases { updateStackCanvasReadiness(canvas) }
        toolTrayDidChange()
        cancelEndPull()
        offerPageActions()
    }

    /// The box round newly caught ink stands upright; ink still caught keeps its box at that `turn`. A trial is
    /// let go. `sameLook` spares working the look out again for ink whose lines and colours are as they were.
    private func setInkSelection(_ selection: InkSelection, turn: CGFloat = 0, sameLook: Bool = false) {
        dropInkTrial()
        heldLoop = nil
        inkSelection = selection.filter { !$0.value.isEmpty }
        if inkSelection.isEmpty { caughtItems = [:] }
        if inkSelection.isEmpty, pickedShape != nil {
            pickedShape = nil
            // The overlay laid for the shape alone goes with it.
            if !lassoDraws, shapeShaping == nil {
                inkLasso?.removeFromSuperview()
                inkLasso = nil
            }
        }
        inkTurn = inkSelection.isEmpty || abs(turn) < 1e-6 ? 0 : turn
        inkLasso?.showSelection(caughtBox(drawings: liveInk))
        showPickedShape()
        let count = inkSelection.values.reduce(0) { $0 + $1.count }
        if session.inkSelectionCount != count { session.inkSelectionCount = count }
        noteCaughtInk(sameLook: sameLook && session.inkLook != nil && !inkSelection.isEmpty)
        pinInk()
    }

    /// Ink was replaced under what is caught, by an undo or a redo. One that only gave it another colour or line
    /// leaves it caught, its box drawn round it again; one that moved strokes about lets it go.
    private func inkWasReplaced(onPage pageID: UUID) {
        dropInkTrial()
        guard let before = caughtPages[pageID] else { return }
        guard !holdsInk, let ink = document.loadedInk(pageID), InkLasso.sameStrokes(before, ink) else { return clearInkSelection() }
        setInkSelection(inkSelection, turn: inkTurn)
    }

    /// Lets go of what the lasso caught, putting back any of it that was being held. What was being tried on it is settled.
    func clearInkSelection() {
        settleInkTrial()
        if lassoMoveOrigin != nil {
            let holder = lassoHolder
            endInkDrag()
            restoreLiftedInk()
            holder?.isEnabled = false
            holder?.isEnabled = true
        }
        if inkShaping != nil || shapeShaping != nil {
            inkShaping = nil
            shapeShaping = nil
            restoreLiftedInk()
            inkGrip.isEnabled = false
            inkGrip.isEnabled = true
        }
        setInkSelection([:])
    }

    /// Whether caught ink is off its pages just now: a drag is carrying it, a handle is shaping it, or a point of a
    /// picked shape is being dragged.
    private var holdsInk: Bool { lassoMoveOrigin != nil || inkShaping != nil || shapeShaping != nil }

    /// Whether the overlay over the pages draws lassos: while ink is selected as a mode, or while the tray's lasso is in
    /// hand. A shape picked up by a tap lays it too, and then it takes only the touches on the shape's box and points.
    private var lassoDraws: Bool { isSelectingInk || toolbox.choice == .lasso && !isLocked && !document.isReadOnly }

    private func stackPoint(_ gesture: UIGestureRecognizer) -> CGPoint {
        let point = gesture.location(in: contentView)
        return CGPoint(x: point.x / bakedScale, y: point.y / bakedScale)
    }

    /// Whether a point of the stack is on what the lasso caught, with a fingertip's margin on the screen, and not
    /// on one of the box's handles.
    private func isOnInkSelection(_ point: CGPoint) -> Bool {
        guard let overlay = inkLasso, let box = overlay.selectionBox, overlay.handle(at: point) == nil else { return false }
        let scale = max(effectiveScale, 0.01)
        return box.grown(toAtLeast: InkBoxLayout.leastSide / scale).contains(point, margin: 14 / scale)
    }

    /// Whether a touch is on what the lasso caught or on a handle of its box, and so the lasso's and not the page's.
    private func isOnCaughtInk(_ gesture: UIGestureRecognizer) -> Bool {
        guard let overlay = inkLasso, bakedScale > 0 else { return false }
        let point = stackPoint(gesture)
        return isOnInkSelection(point) || overlay.handle(at: point) != nil || overlay.shapePoint(at: point) != nil
    }

    /// Whether a touch lands on a handle of the box round caught ink, or on a point of a picked shape.
    private func isOnGrip(_ touch: UITouch) -> Bool {
        guard bakedScale > 0, let overlay = inkLasso else { return false }
        let point = touch.location(in: contentView), stack = CGPoint(x: point.x / bakedScale, y: point.y / bakedScale)
        return overlay.handle(at: stack) != nil || overlay.shapePoint(at: stack) != nil
    }

    /// The Pencil lassos, and so does a finger where fingers draw. Where they scroll, a finger only drags what is
    /// caught. A drag under way takes no more touches: they are left to scroll and zoom.
    private func lassoTakes(_ touch: UITouch, for recognizer: UIGestureRecognizer) -> Bool {
        if recognizer.state == .began || recognizer.state == .changed { return false }
        if !holdsInk, isOnGrip(touch) { return false }
        if recognizer === lassoPan { return touch.type == .pencil || fingersDraw }
        let point = touch.location(in: contentView)
        return !fingersDraw && bakedScale > 0 && isOnInkSelection(CGPoint(x: point.x / bakedScale, y: point.y / bakedScale))
    }

    /// Where a finger scrolls, one that came down alone on what is caught or on a handle of its box moves or shapes
    /// it, and the pages stay put, as they do while a handle is held. Those drags only take a touch that landed there.
    private func fingerMovesInk(_ pan: UIPanGestureRecognizer) -> Bool {
        if inkShaping != nil || shapeShaping != nil { return true }
        guard inkLasso != nil, !fingersDraw, lassoMoveOrigin == nil, !strokeHold.pencilIsNear(), pan.numberOfTouches == 1 else { return false }
        return lassoDrag.numberOfTouches == 1 || inkGrip.numberOfTouches == 1
    }

    /// A drag that starts on what is selected moves it; one that starts anywhere else draws a new lasso.
    @objc private func lassoPanned(_ gesture: GripPan) {
        guard let overlay = inkLasso, bakedScale > 0 else { return }
        let point = stackPoint(gesture), holds = lassoMoveOrigin != nil && gesture === lassoHolder
        // Only the lasso's own drag draws a lasso, and not while ink is held.
        let draws = lassoMoveOrigin == nil && gesture === lassoPan && lassoDraws
        switch gesture.state {
        case .began:
            settleInkTrial()
            // Where the touch came down decides what it does, not where it had got to when the drag was recognised.
            let down = gesture.start(in: contentView), start = CGPoint(x: down.x / bakedScale, y: down.y / bakedScale)
            // As writing does, the lasso puts a selected picture down.
            if session.selection != nil { select(nil) }
            if lassoMoveOrigin == nil, isOnInkSelection(start) {
                lassoMoveOrigin = start
                lassoHolder = gesture
                liftInk()
                beginInkDrag()
                trackInkDrag()
            } else if draws {
                setInkSelection([:])
                overlay.begin(at: start, boxed: toolbox.lassoShape == .boxed)
                overlay.add(point)
            }
        case .changed:
            if holds { trackInkDrag() } else if draws { overlay.add(point) }
        case .ended:
            if holds, let origin = lassoMoveOrigin {
                endInkDrag()
                moveInkSelection(by: CGSize(width: point.x - origin.x, height: point.y - origin.y), copying: false)
            } else if draws {
                catchInk(inside: InkLasso.outline(from: overlay.end()))
            }
        default:
            if holds {
                endInkDrag()
                restoreLiftedInk()
            } else if draws {
                _ = overlay.end()
            }
        }
    }

    /// A tap on what is caught opens its card, and a tap away from it lets it go. With nothing caught, a tap of
    /// whatever lassos offers to paste the clipboard's ink there.
    @objc private func lassoTapped(_ gesture: UITapGestureRecognizer) {
        guard bakedScale > 0 else { return }
        let point = stackPoint(gesture), spot = CGRect(origin: gesture.location(in: view), size: .zero)
        // A tap on a shape, away from what is caught, picks the shape up alone.
        if !isOnInkSelection(point), pickShape(at: point) { return }
        if inkSelection.isEmpty {
            guard lassoTapDraws, pasteTarget(at: point) != nil, InkClipboard.hasInk else { return }
            session.inkMenu = InkMenu(rect: spot, pastePoint: point)
        } else if isOnInkSelection(point), let box = inkMenuRect() {
            session.inkMenu = InkMenu(rect: box.isNull ? spot : box)
        } else {
            clearInkSelection()
        }
    }

    /// Where the card on caught ink opens: round as much of the ink's box as shows, in the view's points. Null when none does.
    private func inkMenuRect() -> CGRect? {
        guard bakedScale > 0, let bounds = inkLasso?.selectionBounds else { return nil }
        return view.convert(bounds.scaled(by: bakedScale), from: contentView).insetBy(dx: -8, dy: -8).intersection(view.bounds)
    }

    /// Opens the card on what is caught as a tap on it does, for whoever can't tap the ink itself. With the ink
    /// scrolled out of sight, the card opens in the middle of the pages.
    func showInkMenu() {
        guard !inkSelection.isEmpty, !holdsInk, let box = inkMenuRect() else { return }
        let area = readableArea
        session.inkMenu = InkMenu(rect: box.isNull ? CGRect(x: area.midX, y: area.midY, width: 0, height: 0) : box)
    }

    /// Held near the top or the foot of the pages, ink scrolls them.
    private func beginInkDrag() {
        let link = CADisplayLink(target: self, selector: #selector(scrollHeldInk))
        link.add(to: .main, forMode: .common)
        lassoScroll = link
    }

    private func endInkDrag() {
        lassoMoveOrigin = nil
        lassoHolder = nil
        lassoScroll?.invalidate()
        lassoScroll = nil
    }

    /// Keeps the held ink under the touch that holds it, or as a handle has shaped it, also while the pages scroll or
    /// zoom under it.
    private func trackInkDrag() {
        guard let origin = lassoMoveOrigin, let holder = lassoHolder, let overlay = inkLasso, bakedScale > 0 else { return trackInkShape() }
        let point = stackPoint(holder)
        overlay.follow(CGAffineTransform(translationX: point.x - origin.x, y: point.y - origin.y))
    }

    // MARK: Shaping caught ink by its handles

    /// A handle of the box is dragged: the ink is lifted, follows the drag, and is put down changed as one undo step.
    @objc private func inkGripped(_ gesture: GripPan) {
        guard let overlay = inkLasso, bakedScale > 0 else { return }
        switch gesture.state {
        case .began:
            settleInkTrial()
            let down = gesture.start(in: contentView), start = CGPoint(x: down.x / bakedScale, y: down.y / bakedScale)
            guard !holdsInk else { return }
            if let index = overlay.shapePoint(at: start) { return beginShapeShaping(index, at: start) }
            guard let handle = overlay.handle(at: start), let box = overlay.selectionBox else { return }
            // As writing does, shaping ink puts a selected picture down.
            if session.selection != nil { select(nil) }
            inkShaping = (handle, box, start, longestInkSide(for: box))
            liftInk()
            trackInkShape()
        case .changed:
            trackInkShape()
        case .ended:
            if shapeShaping != nil { return endShapeShaping(at: stackPoint(gesture)) }
            guard let shaping = inkShaping else { return }
            let change = shaping.box.change(dragging: shaping.handle, from: shaping.start, to: stackPoint(gesture), most: shaping.most)
            inkShaping = nil
            guard !shaping.box.isLeftAlone(by: change) else { return restoreLiftedInk() }
            changeInkSelection(by: change, actionName: Self.actionName(for: shaping.handle))
        default:
            guard inkShaping != nil || shapeShaping != nil else { return }
            inkShaping = nil
            shapeShaping = nil
            restoreLiftedInk()
        }
    }

    /// Keeps the lifted ink as the handle's drag has shaped it so far, also while the pages move under it.
    private func trackInkShape() {
        if shapeShaping != nil { return trackShapeShaping() }
        guard let shaping = inkShaping, let overlay = inkLasso, bakedScale > 0 else { return }
        overlay.follow(shaping.box.change(dragging: shaping.handle, from: shaping.start, to: stackPoint(inkGrip), most: shaping.most))
    }

    /// A handle makes ink no longer than half as long again as the longer side of the page its middle is on.
    private func longestInkSide(for box: InkBox) -> CGFloat {
        let size = InkLasso.page(at: box.center, frames: stackFrames).flatMap(index(of:)).map { pages[$0].size } ?? .zero
        return max(size.width, size.height, 1) * 1.5
    }

    private static func actionName(for handle: InkHandle) -> String {
        handle == .knob ? String(localized: "Rotate Ink") : String(localized: "Resize Ink")
    }

    /// A step on one of the box's handles from an assistive technology, as one undo step.
    private func stepInk(_ handle: InkHandle, up: Bool) {
        settleInkTrial()
        guard !holdsInk, !document.isReadOnly, let box = inkLasso?.selectionBox else { return }
        let change = box.change(stepping: handle, up: up, most: longestInkSide(for: box))
        guard !box.isLeftAlone(by: change) else { return }
        changeInkSelection(by: change, actionName: Self.actionName(for: handle))
    }

    /// The pages follow the fingers. A pinch moves them itself.
    @objc private func scrolledUnderHeldInk(_ gesture: UIPanGestureRecognizer) {
        let moved = gesture.translation(in: view)
        gesture.setTranslation(.zero, in: view)
        guard gesture.state == .changed, lassoMoveOrigin != nil, !scrollView.isZooming, !isBaking else { return }
        let target = clamped(CGPoint(x: scrollView.contentOffset.x - moved.x, y: scrollView.contentOffset.y - moved.y))
        if target != scrollView.contentOffset { scrollView.contentOffset = target }
    }

    /// How near the top or the foot of the pages held ink starts to scroll them, and how fast at the very edge, in points a second.
    private static let heldInkReach: CGFloat = 56
    private static let heldInkSpeed: CGFloat = 900

    /// Not until the ink has been carried some way, so that picking it up beside an edge scrolls nothing.
    @objc private func scrollHeldInk(_ link: CADisplayLink) {
        guard lassoMoveOrigin != nil, let holder = lassoHolder, !scrollView.isDragging, !scrollView.isZooming, !isBaking else { return }
        let travel = holder.translation(in: view), touch = holder.location(in: view), area = readableArea, reach = Self.heldInkReach
        guard hypot(travel.x, travel.y) >= 24 else { return }
        let depth = touch.y < area.minY + reach ? touch.y - area.minY - reach : touch.y > area.maxY - reach ? touch.y - area.maxY + reach : 0
        guard depth != 0 else { return }
        let step = max(-1, min(1, depth / reach)) * Self.heldInkSpeed * CGFloat(link.targetTimestamp - link.timestamp)
        let target = clamped(CGPoint(x: scrollView.contentOffset.x, y: scrollView.contentOffset.y + step))
        if target != scrollView.contentOffset { scrollView.contentOffset = target }
    }

    /// Selects the ink inside an outline given in the page stack's points, as if a lasso had been drawn there.
    func catchInk(inside outline: [CGPoint]) {
        guard inkLasso != nil, outline.count >= 3 else { return }
        settleInkTrial()
        pickedShape = nil
        caughtItems = [:]
        var caught: InkSelection = [:]
        let box = ShapeRecognizer.bounds(of: outline)
        for (id, frame) in stackFrames where frame.intersects(box) {
            guard let ink = document.loadedInk(id), !ink.strokes.isEmpty else { continue }
            let local = outline.map { CGPoint(x: $0.x - frame.minX, y: $0.y - frame.minY) }
            caught[id] = InkLasso.strokes(in: ink, inside: local)
        }
        setInkSelection(caught)
        guard !inkSelection.isEmpty else { return }
        for (id, frame) in stackFrames where frame.intersects(box) {
            guard let page = pages.first(where: { $0.id == id }) else { continue }
            let local = outline.map { CGPoint(x: $0.x - frame.minX, y: $0.y - frame.minY) }
            let texts = page.items.filter { $0.text != nil && InkLasso.contains(local, $0.center) }.map(\.id)
            if !texts.isEmpty { caughtItems[id] = Set(texts) }
        }
        let count = session.inkSelectionCount
        AccessibilityNotification.Announcement(count == 0 ? String(localized: "No ink selected") : String(localized: "\(count) strokes selected")).post()
    }

    /// While it is dragged the selected ink is drawn by the overlay, and the canvases draw their pages without it.
    private func liftInk() {
        guard let overlay = inkLasso else { return }
        var images: [(image: UIImage, rect: CGRect)] = []
        let frames = stackFrames, screen = traitCollection.displayScale
        for (id, indices) in inkSelection {
            guard let ink = document.loadedInk(id), let frame = frames[id], let page = pages.first(where: { $0.id == id }) else { continue }
            let picked = ink.keepingStrokes(at: Set(indices))
            let bounds = picked.bounds.insetBy(dx: -2, dy: -2)
            guard !bounds.isNull, !bounds.isEmpty else { continue }
            var image: UIImage?
            let appearance = page.inkAppearance(night: night)
            UITraitCollection(userInterfaceStyle: appearance).performAsCurrent {
                image = Self.picture(of: picked, in: bounds, scale: min(screen * bakedScale, 6), appearance: appearance)
            }
            if let image { images.append((image, bounds.offsetBy(dx: frame.minX, dy: frame.minY))) }
            if !usesStackCanvas, let canvas = canvases[id] {
                applyingDrawing { canvas.ink = ink.removingStrokes(at: Set(indices)) }
            }
        }
        if usesStackCanvas {
            for canvas in stackInkView.activeCanvases {
                guard let projection = stackInkView.projection(for: canvas),
                      projection.pageOrder.contains(where: { inkSelection[$0] != nil }) else { continue }
                var drawings: [UUID: PKDrawing] = [:]
                for id in projection.pageOrder {
                    let ink = document.loadedInk(id) ?? PKDrawing()
                    if let indices = inkSelection[id] {
                        drawings[id] = ink.removingStrokes(at: Set(indices))
                    } else {
                        drawings[id] = replayed(asTried(ink, on: id), on: id)
                    }
                }
                let combined = stackInkView.withProjection(for: canvas) { $0.project(drawings, order: projection.pageOrder, frames: projection.pageFrames, originY: projection.originY) } ?? PKDrawing()
                applyingDrawing {
                    canvas.ink = combined
                    canvas.strokeCount = nil
                }
            }
        }
        overlay.lift(images)
    }

    /// The picture of ink the lasso has lifted. Highlights kept even are laid as they are on the page, each over the
    /// ones before it and all at their strength, with the rest of the ink over them.
    static func picture(of ink: PKDrawing, in bounds: CGRect, scale: CGFloat, appearance: UIUserInterfaceStyle) -> UIImage {
        let strokes = ink.strokes
        guard EvenHighlights.isOn, strokes.contains(where: { $0.ink.inkType == .marker }) else { return ink.image(from: bounds, scale: scale) }
        let marks = EvenHighlights.marks(of: strokes, onDark: true, appearance: appearance)
        let rest = PKDrawing(strokes: strokes.filter { $0.ink.inkType != .marker })
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        format.opaque = false
        return UIGraphicsImageRenderer(bounds: bounds, format: format).image { context in
            EvenHighlights.draw(marks, in: context.cgContext, onDark: true)
            if !rest.strokes.isEmpty { rest.image(from: bounds, scale: scale).draw(in: bounds) }
        }
    }

    private func restoreLiftedInk() {
        inkLasso?.drop()
        if usesStackCanvas {
            refreshStackCanvases(forPages: Set(inkSelection.keys))
            return
        }
        for id in inkSelection.keys {
            if let canvas = canvases[id], let ink = document.loadedInk(id) { show(ink, in: canvas) }
        }
    }

    /// While caught ink is held the overlay draws it, so a canvas made meanwhile shows its page without it.
    private func withoutHeldInk(_ ink: PKDrawing, on pageID: UUID?) -> PKDrawing {
        guard holdsInk, let pageID, let indices = inkSelection[pageID] else { return ink }
        return ink.removingStrokes(at: Set(indices))
    }

    /// Commits a drag, or a copy, as one undo step across every page it touched.
    private func moveInkSelection(by delta: CGSize, copying: Bool) {
        guard copying || abs(delta.width) + abs(delta.height) >= 1 else { return restoreLiftedInk() }
        changeInkSelection(by: CGAffineTransform(translationX: delta.width, y: delta.height), copying: copying,
                           actionName: copying ? String(localized: "Duplicate Ink") : String(localized: "Move Ink"))
    }

    /// Puts caught ink down changed, or a copy of it, as one undo step across every page it touched. Its box keeps
    /// whatever turn the ink has been given.
    private func changeInkSelection(by change: CGAffineTransform, copying: Bool = false, actionName: String) {
        guard !inkSelection.isEmpty else { return restoreLiftedInk() }
        let frames = stackFrames
        var changed = InkLasso.changed(inkSelection, by: change, copying: copying, drawings: liveInk, frames: frames)
        let following = followingRecords(of: inkSelection, into: changed, copying: copying)
        if let following { changed.drawings = following.drawings }
        let turn = InkBox(center: .zero, size: CGSize(width: 1, height: 1), turn: inkTurn).applying(change).turn
        let moved = change.a == 1 && change.b == 0 && change.c == 0 && change.d == 1
        struct MovedCheck {
            let fromPage: UUID
            let itemID: UUID
            let toPage: UUID
            let localDelta: CGSize
            let wasFresh: Bool
        }
        var movedChecks: [MovedCheck] = []
        if moved, !copying {
            for (pageID, indices) in inkSelection {
                guard changed.selection[pageID] != nil,
                      let beforeDrawing = liveInk[pageID],
                      let page = document.pages.first(where: { $0.id == pageID }),
                      let fromFrame = frames[pageID] else { continue }
                let movedSet = Set(indices)
                let movedStrokes = beforeDrawing.keepingStrokes(at: movedSet)
                let remainingStrokes = beforeDrawing.removingStrokes(at: movedSet)
                for item in page.items {
                    guard let check = item.check,
                          !DerivationCheck.strokes(of: movedStrokes, in: check.inkRegion).strokes.isEmpty,
                          DerivationCheck.strokes(of: remainingStrokes, in: check.inkRegion).strokes.isEmpty else { continue }
                    let newRegionMid = CGPoint(x: check.inkRegion.midX + fromFrame.minX + change.tx,
                                               y: check.inkRegion.midY + fromFrame.minY + change.ty)
                    let toPage = InkLasso.page(at: newRegionMid, frames: frames) ?? pageID
                    let toFrame = frames[toPage] ?? fromFrame
                    let localDelta = CGSize(width: change.tx + fromFrame.minX - toFrame.minX,
                                            height: change.ty + fromFrame.minY - toFrame.minY)
                    movedChecks.append(MovedCheck(
                        fromPage: pageID,
                        itemID: item.id,
                        toPage: toPage,
                        localDelta: localDelta,
                        wasFresh: !check.isStale(for: beforeDrawing)
                    ))
                }
            }
        }
        let undo = document.undoManager
        let withItems = !caughtItems.isEmpty, grouped = withItems || following != nil || !movedChecks.isEmpty
        if grouped { undo.beginUndoGrouping() }
        isMovingInk = true
        let done = document.updateInk(changed.drawings, actionName: actionName)
        isMovingInk = false
        var items: [UUID: UUID] = [:]
        if done, withItems { items = changeCaughtItems(by: change, copying: copying, actionName: actionName) }
        if done, let following {
            for (pageID, shapes) in following.records(items) { document.updatePage(pageID, actionName: actionName) { $0.shapes = shapes } }
        }
        if done, !movedChecks.isEmpty {
            func clampedCenter(_ center: CGPoint, itemSize: CGSize, pageSize: CGSize) -> CGPoint {
                let halfW = itemSize.width / 2 + 6
                let halfH = itemSize.height / 2 + 6
                return CGPoint(
                    x: min(max(center.x, halfW), max(halfW, pageSize.width - halfW)),
                    y: min(max(center.y, halfH), max(halfH, pageSize.height - halfH))
                )
            }
            var leaving: [UUID: Set<UUID>] = [:]
            var arriving: [UUID: [PageItem]] = [:]
            var samePage: [UUID: [MovedCheck]] = [:]
            for move in movedChecks {
                if move.toPage == move.fromPage {
                    samePage[move.fromPage, default: []].append(move)
                } else if let sourcePage = document.pages.first(where: { $0.id == move.fromPage }),
                          let targetPage = document.pages.first(where: { $0.id == move.toPage }),
                          var item = sourcePage.items.first(where: { $0.id == move.itemID }),
                          var check = item.check {
                    check.inkRegion = check.inkRegion.offsetBy(dx: move.localDelta.width, dy: move.localDelta.height)
                    if move.wasFresh {
                        let targetInk = document.loadedInk(move.toPage) ?? PKDrawing()
                        check.inkFingerprint = DerivationCheck.fingerprint(of: targetInk, in: check.inkRegion)
                    }
                    item.content = .check(check)
                    if caughtItems[move.fromPage]?.contains(item.id) != true {
                        item.center = clampedCenter(
                            CGPoint(x: item.center.x + move.localDelta.width, y: item.center.y + move.localDelta.height),
                            itemSize: item.size,
                            pageSize: targetPage.size
                        )
                    }
                    leaving[move.fromPage, default: []].insert(item.id)
                    arriving[move.toPage, default: []].append(item)
                }
            }
            for (pageID, moves) in samePage {
                let updatedInk = document.loadedInk(pageID) ?? PKDrawing()
                let pageSize = document.pages.first(where: { $0.id == pageID })?.size ?? .zero
                document.updateItems(onPage: pageID, actionName: actionName) { pageItems in
                    for move in moves {
                        guard let idx = pageItems.firstIndex(where: { $0.id == move.itemID }),
                              var check = pageItems[idx].check else { continue }
                        check.inkRegion = check.inkRegion.offsetBy(dx: move.localDelta.width, dy: move.localDelta.height)
                        if move.wasFresh {
                            check.inkFingerprint = DerivationCheck.fingerprint(of: updatedInk, in: check.inkRegion)
                        }
                        pageItems[idx].content = .check(check)
                        if caughtItems[pageID]?.contains(pageItems[idx].id) != true, pageSize != .zero {
                            pageItems[idx].center = clampedCenter(
                                CGPoint(x: pageItems[idx].center.x + move.localDelta.width,
                                        y: pageItems[idx].center.y + move.localDelta.height),
                                itemSize: pageItems[idx].size,
                                pageSize: pageSize
                            )
                        }
                    }
                }
            }
            for pageID in Set(leaving.keys).union(arriving.keys) {
                let gone = leaving[pageID] ?? []
                let added = arriving[pageID] ?? []
                document.updateItems(onPage: pageID, actionName: actionName) { pageItems in
                    pageItems = pageItems.filter { !gone.contains($0.id) } + added
                }
            }
        }
        if grouped {
            undo.endUndoGrouping()
            undo.setActionName(actionName)
        }
        if done { refreshCheckBadges(on: Set(changed.drawings.keys).union(movedChecks.map(\.toPage))) }
        // A picked shape is still picked where it went, or, copied, its copy is.
        if done, pickedShape != nil, let (pageID, places) = changed.selection.first, let place = places.first,
           let strokes = document.loadedInk(pageID)?.strokes, strokes.indices.contains(place), case let stroke = strokes[place],
           let record = document.pages.first(where: { $0.id == pageID })?.shapes.first(where: { $0.strokes.contains(stroke.path.creationDate) }) {
            pickedShape = (pageID, record)
        }
        inkLasso?.drop()
        // Ink that was only moved, or copied as it is, looks as it did.
        if done { setInkSelection(changed.selection, turn: turn, sameLook: moved) } else { restoreLiftedInk() }
    }

    /// Moves, turns and resizes the text boxes caught with the ink as the ink was changed, or copies them so. `change` is
    /// in stack points; a box whose middle lands on another page goes to that page. Words grow and shrink with the box.
    /// Returns what each box caught became: itself, or its copy.
    @discardableResult
    private func changeCaughtItems(by change: CGAffineTransform, copying: Bool, actionName: String) -> [UUID: UUID] {
        let frames = stackFrames
        let scale = sqrt(abs(change.a * change.d - change.b * change.c))
        let mirrors = change.a * change.d - change.b * change.c < 0
        let twist = atan2(change.b, change.a)
        var leaving: [UUID: Set<UUID>] = [:]
        var arriving: [UUID: [PageItem]] = [:]
        var changedHere: [UUID: [UUID: PageItem]] = [:]
        var nowCaught: [UUID: Set<UUID>] = [:]
        var became: [UUID: UUID] = [:]
        for (pageID, ids) in caughtItems {
            guard let page = pages.first(where: { $0.id == pageID }), let frame = frames[pageID] else { continue }
            for item in page.items where ids.contains(item.id) {
                let middle = CGPoint(x: item.center.x + frame.minX, y: item.center.y + frame.minY).applying(change)
                let target = InkLasso.page(at: middle, frames: frames) ?? pageID
                let origin = frames[target] ?? frame
                var moved = item
                if copying { moved.id = UUID() }
                moved.center = CGPoint(x: middle.x - origin.minX, y: middle.y - origin.minY)
                moved.size = CGSize(width: item.size.width * scale, height: item.size.height * scale)
                // Turned over, a box goes to its mirrored place but its words still read the right way round.
                moved.rotation = mirrors ? -item.rotation : item.rotation + twist
                if abs(scale - 1) > 1e-6, var box = moved.text {
                    box.fontSize = min(max(box.fontSize * scale, TextBox.fontSizes.lowerBound), TextBox.fontSizes.upperBound)
                    moved.content = .text(box)
                }
                if copying || target != pageID {
                    if !copying { leaving[pageID, default: []].insert(item.id) }
                    arriving[target, default: []].append(moved)
                } else {
                    changedHere[pageID, default: [:]][item.id] = moved
                }
                nowCaught[target, default: []].insert(moved.id)
                became[item.id] = moved.id
            }
        }
        for pageID in Set(leaving.keys).union(arriving.keys).union(changedHere.keys) {
            let gone = leaving[pageID] ?? [], updated = changedHere[pageID] ?? [:], added = arriving[pageID] ?? []
            document.updateItems(onPage: pageID, actionName: actionName) { items in
                items = items.compactMap { gone.contains($0.id) ? nil : (updated[$0.id] ?? $0) } + added
            }
        }
        caughtItems = nowCaught
        return became
    }

    func duplicateInkSelection() {
        settleInkTrial()
        moveInkSelection(by: CGSize(width: 18, height: 18), copying: true)
    }

    func deleteInkSelection() {
        settleInkTrial()
        removeInkSelection(actionName: String(localized: "Delete Ink"))
    }

    func mirrorInkSelection(horizontally: Bool) {
        settleInkTrial()
        guard !document.isReadOnly, !holdsInk,
              let middle = caughtBox(drawings: liveInk)?.center else { return }
        let flip = CGAffineTransform(translationX: -middle.x, y: -middle.y)
            .concatenating(CGAffineTransform(scaleX: horizontally ? -1 : 1, y: horizontally ? 1 : -1))
            .concatenating(CGAffineTransform(translationX: middle.x, y: middle.y))
        changeInkSelection(by: flip, actionName: horizontally ? String(localized: "Mirror Horizontally") : String(localized: "Mirror Vertically"))
    }

    func pictureOfInkSelection() -> UIImage? {
        settleInkTrial()
        guard let ink = caughtInk() else { return nil }
        let bounds = ink.bounds.insetBy(dx: -4, dy: -4)
        guard !bounds.isNull, !bounds.isEmpty else { return nil }
        // Kept as the ink is on light paper, whatever the page shows it as now.
        var image: UIImage?
        UITraitCollection(userInterfaceStyle: .light).performAsCurrent {
            image = Self.picture(of: ink, in: bounds, scale: min(max(600 / max(bounds.width, bounds.height), 1), 4), appearance: .light)
        }
        return image
    }

    // MARK: Shapes picked up by a tap

    func restylePickedShape(_ style: ShapeChoice) {
        settleInkTrial()
        guard !document.isReadOnly, let picked = pickedStroke(), let record = pickedShape?.record,
              let ink = document.loadedInk(picked.pageID), ink.strokes.indices.contains(picked.place) else { return }
        let box = ShapeObjects.box(of: picked.shape)
        let shape = style.shape(center: box.center, size: box.size, turn: box.turn)
        guard let stroke = ShapeObjects.stroke(picked.stroke, reshapedAs: shape) else { return }
        var strokes = ink.strokes
        strokes[picked.place] = stroke
        let action = String(localized: "Change Shape"), undo = document.undoManager
        undo.beginUndoGrouping()
        isMovingInk = true
        let done = document.updateInk([picked.pageID: PKDrawing(strokes: strokes)], actionName: action)
        isMovingInk = false
        if done, record.kind != style.recordKind {
            var changed = record
            changed.kind = style.recordKind
            document.updatePage(picked.pageID, actionName: action) { page in page.shapes = page.shapes.map { $0 == record ? changed : $0 } }
            pickedShape = (picked.pageID, changed)
        }
        undo.endUndoGrouping()
        undo.setActionName(action)
        inkLasso?.drop()
        setInkSelection(inkSelection, turn: ShapeObjects.turn(of: shape))
        if done { AccessibilityNotification.Announcement(String(localized: "Changed to \(style.displayName)")).post() }
    }

    func addTextToPickedShape() {
        settleInkTrial()
        guard !document.isReadOnly, let picked = pickedShape, let places = inkSelection[picked.pageID],
              let page = document.pages.first(where: { $0.id == picked.pageID }), let ink = document.loadedInk(picked.pageID) else { return }
        let bounds = ink.keepingStrokes(at: Set(places)).bounds
        guard !bounds.isNull, !bounds.isEmpty else { return }
        var box = TextBox(string: "")
        box.alignment = .center
        let width = min(max(bounds.width * 0.8, 60), max(page.size.width - 24, 60))
        let item = PageItem(content: .text(box), center: CGPoint(x: bounds.midX, y: bounds.midY), size: CGSize(width: width, height: box.height(width: width)))
        let action = String(localized: "Add Text Box"), undo = document.undoManager, record = picked.record
        var joined = record
        joined.items.append(item.id)
        undo.beginUndoGrouping()
        document.updateItems(onPage: picked.pageID, actionName: action) { $0.append(item) }
        document.updatePage(picked.pageID, actionName: action) { page in page.shapes = page.shapes.map { $0 == record ? joined : $0 } }
        undo.endUndoGrouping()
        undo.setActionName(action)
        clearInkSelection()
        select(ItemSelection(pageID: picked.pageID, itemID: item.id))
        editText()
    }

    /// A tap on a shape, one Draw and Hold or the shape strip made or a figure the assistant drew that was kept, picks
    /// it up whole, as one object, with the labels that go with it and nothing written over or beside it. It is then
    /// caught as the lasso catches ink, so it moves, turns and resizes as caught ink does, and its corners or ends can
    /// be dragged. Shapes drawn before shapes were recorded have no record and stay plain ink. Returns whether one was
    /// picked up.
    @discardableResult
    func pickShape(at point: CGPoint) -> Bool {
        guard let (id, page, ink, hit) = shape(at: point) else { return false }
        settleInkTrial()
        if session.selection != nil { select(nil) }
        if holdsInk { clearInkSelection() }
        let shape = hit.record.isSingle ? ShapeObjects.shape(of: ink.strokes[hit.strokes[0]], kind: hit.record.kind) : nil
        pickedShape = (id, hit.record)
        updateInkLasso()
        setInkSelection([id: hit.strokes], turn: ShapeObjects.turn(of: shape))
        let labels = Set(page.items.map(\.id)).intersection(hit.record.items)
        caughtItems = labels.isEmpty ? [:] : [id: labels]
        let name = shape?.displayName ?? String(localized: "figure")
        AccessibilityNotification.Announcement(String(localized: "Selected \(name)")).post()
        return true
    }

    /// The shape a tap at a point of the stack would pick up: on which page, and which strokes draw it.
    private func shape(at point: CGPoint) -> (UUID, NotebookPage, PKDrawing, (record: ShapeRecord, strokes: [Int]))? {
        guard !document.isReadOnly, !isPresenting, replay == nil, !isFinding, textOverlay == nil, bakedScale > 0,
              let (id, frame) = stackFrames.first(where: { $0.value.insetBy(dx: -8, dy: -8).contains(point) }),
              let page = document.pages.first(where: { $0.id == id }), case let records = page.shapes, !records.isEmpty,
              let ink = document.loadedInk(id) else { return nil }
        let local = CGPoint(x: point.x - frame.minX, y: point.y - frame.minY)
        return ShapeObjects.hit(at: local, in: ink, records: records, reach: 14 / max(effectiveScale, 0.01)).map { (id, page, ink, $0) }
    }

    /// Whether PencilKit's own tap menu (Select All, Insert Space) is kept shut for a fingertip landing here: always,
    /// where fingers don't draw, since the page's own card stands in for it.
    private func tapPicksShape(_ touch: UITouch) -> Bool {
        !lassoDraws && !fingersDraw && !isLocked && bakedScale > 0
    }

    /// Whether a point of the stack is on the picked shape's box, a handle of it, or one of the shape's points.
    private func isOnPickedShape(_ point: CGPoint) -> Bool {
        guard let overlay = inkLasso else { return false }
        return isOnInkSelection(point) || overlay.handle(at: point) != nil || overlay.shapePoint(at: point) != nil
    }

    /// The picked shape's one stroke: on which page, at which place, and the shape it draws now. Nil for a figure.
    private func pickedStroke() -> (pageID: UUID, place: Int, stroke: PKStroke, shape: SnappedShape)? {
        guard let picked = pickedShape, picked.record.isSingle, inkSelection.count == 1, let (pageID, places) = inkSelection.first,
              places.count == 1, let ink = document.loadedInk(pageID), ink.strokes.indices.contains(places[0]) else { return nil }
        let stroke = ink.strokes[places[0]]
        guard stroke.path.creationDate == picked.record.strokes[0], let shape = ShapeObjects.shape(of: stroke, kind: picked.record.kind) else { return nil }
        return (pageID, places[0], stroke, shape)
    }

    /// The box round a picked shape keeps the handles that suit it, and wears its points; caught ink has every handle.
    private func showPickedShape() {
        let info = pickedShape.map { picked -> PickedShapeInfo in
            let shape = pickedStroke()?.shape
            let closed = shape.map { if case .polygon = $0 { true } else if case .ellipse = $0 { true } else { false } } ?? false
            return PickedShapeInfo(style: shape.flatMap(ShapeChoice.init), canRestyle: closed && picked.record.isSingle)
        }
        if session.pickedShape != info { session.pickedShape = info }
        guard let overlay = inkLasso else { return }
        guard pickedShape != nil else {
            overlay.shownHandles = Set(InkHandle.allCases)
            overlay.showShapePoints([])
            return
        }
        let picked = pickedStroke(), frame = picked.flatMap { stackFrames[$0.pageID] } ?? .zero
        overlay.shownHandles = ShapeObjects.handles(for: picked?.shape)
        overlay.showShapePoints(picked.map { ShapeObjects.grips(of: $0.shape).map { CGPoint(x: $0.x + frame.minX, y: $0.y + frame.minY) } } ?? [])
    }

    /// A point of the picked shape is taken hold of: the shape is lifted and drawn reshaped as the drag goes.
    private func beginShapeShaping(_ index: Int, at start: CGPoint) {
        guard let picked = pickedStroke(), ShapeObjects.grips(of: picked.shape).indices.contains(index) else { return }
        if session.selection != nil { select(nil) }
        shapeShaping = (index, picked.shape, picked.stroke, picked.pageID, picked.place, start)
        liftInk()
        trackShapeShaping()
    }

    /// The shape and its stroke as a drag of one of its points to `point`, in stack points, makes them. The point keeps
    /// the distance from the touch it was taken hold at.
    private func reshapedStroke(to point: CGPoint) -> (stroke: PKStroke, shape: SnappedShape)? {
        guard let shaping = shapeShaping else { return nil }
        let grips = ShapeObjects.grips(of: shaping.shape)
        guard grips.indices.contains(shaping.index) else { return nil }
        let grip = grips[shaping.index], target = CGPoint(x: grip.x + point.x - shaping.start.x, y: grip.y + point.y - shaping.start.y)
        let shape = ShapeObjects.reshaped(shaping.shape, dragging: shaping.index, to: target)
        return ShapeObjects.stroke(shaping.stroke, reshapedAs: shape).map { ($0, shape) }
    }

    /// Shows the shape as the drag has reshaped it so far, with its box and points round it.
    private func trackShapeShaping() {
        guard let shaping = shapeShaping, let overlay = inkLasso, bakedScale > 0, let frame = stackFrames[shaping.pageID],
              let page = pages.first(where: { $0.id == shaping.pageID }), let (stroke, shape) = reshapedStroke(to: stackPoint(inkGrip)) else { return }
        let drawing = PKDrawing(strokes: [stroke]), bounds = drawing.bounds.insetBy(dx: -2, dy: -2)
        guard !bounds.isNull, !bounds.isEmpty else { return }
        var image: UIImage?
        let appearance = page.inkAppearance(night: night), screen = traitCollection.displayScale
        UITraitCollection(userInterfaceStyle: appearance).performAsCurrent {
            image = Self.picture(of: drawing, in: bounds, scale: min(screen * bakedScale, 6), appearance: appearance)
        }
        overlay.lift(image.map { [($0, bounds.offsetBy(dx: frame.minX, dy: frame.minY))] } ?? [])
        overlay.showSelection(InkLasso.box(of: [shaping.pageID: [0]], turn: ShapeObjects.turn(of: shape), drawings: [shaping.pageID: drawing], frames: stackFrames))
        overlay.shownHandles = ShapeObjects.handles(for: shape)
        overlay.showShapePoints(ShapeObjects.grips(of: shape).map { CGPoint(x: $0.x + frame.minX, y: $0.y + frame.minY) })
    }

    /// The point is let go: the shape is put down reshaped as one undo step. It is still the same stroke, so it stays
    /// picked up, and its record still knows it.
    private func endShapeShaping(at point: CGPoint) {
        guard let shaping = shapeShaping else { return }
        let result = reshapedStroke(to: point)
        shapeShaping = nil
        guard let result, hypot(point.x - shaping.start.x, point.y - shaping.start.y) * bakedScale >= 1, let ink = document.loadedInk(shaping.pageID),
              ink.strokes.indices.contains(shaping.place), ink.strokes[shaping.place].path.creationDate == shaping.stroke.path.creationDate else {
            restoreLiftedInk()
            return setInkSelection(inkSelection, turn: inkTurn)
        }
        var strokes = ink.strokes
        strokes[shaping.place] = result.stroke
        isMovingInk = true
        let done = document.updateInk([shaping.pageID: PKDrawing(strokes: strokes)], actionName: String(localized: "Reshape"))
        isMovingInk = false
        inkLasso?.drop()
        guard done else {
            restoreLiftedInk()
            return setInkSelection(inkSelection, turn: inkTurn)
        }
        setInkSelection(inkSelection, turn: ShapeObjects.turn(of: result.shape))
        AccessibilityNotification.Announcement(String(localized: "Reshaped \(result.shape.displayName)")).post()
    }

    /// Keeps a record of a shape just put on a page, in the same undo step as its ink: a later tap picks it up whole.
    private func recordShape(_ record: ShapeRecord, onPage pageID: UUID) {
        guard !document.isReadOnly else { return }
        document.updatePage(pageID, actionName: document.undoManager.undoActionName) { $0.shapes.append(record) }
    }

    /// The records of shapes the lasso changed go where their strokes went: to the page a drag carried them onto, or,
    /// for copies, to new records of their own. Copies of a recorded shape's strokes are given new stamps for that, so
    /// they are strokes of their own. Returns the drawings to put down, with any copies stamped anew, and what the
    /// records will be once `items` says what each caught text box became.
    private func followingRecords(of selection: InkSelection, into changed: (drawings: [UUID: PKDrawing], selection: InkSelection), copying: Bool)
        -> (drawings: [UUID: PKDrawing], records: @MainActor (_ items: [UUID: UUID]) -> [UUID: [ShapeRecord]])? {
        let live = liveInk
        var caught: [(pageID: UUID, record: ShapeRecord)] = []
        for (pageID, places) in selection {
            guard let page = document.pages.first(where: { $0.id == pageID }), case let records = page.shapes, !records.isEmpty,
                  let strokes = live[pageID]?.strokes else { continue }
            let stamps = Set(places.filter(strokes.indices.contains).map { strokes[$0].path.creationDate })
            caught += records.filter { $0.strokes.allSatisfy(stamps.contains) }.map { (pageID, $0) }
        }
        guard !caught.isEmpty else { return nil }
        var drawings = changed.drawings
        // Where each stamp is now, and the new stamps of copies.
        var landed: [Date: UUID] = [:], restamped: [Date: Date] = [:]
        let wanted = Set(caught.flatMap(\.record.strokes))
        var next = Date()
        for (pageID, places) in changed.selection {
            guard var strokes = (drawings[pageID] ?? live[pageID])?.strokes else { continue }
            var touched = false
            for place in places where strokes.indices.contains(place) && wanted.contains(strokes[place].path.creationDate) {
                let stamp = strokes[place].path.creationDate
                if copying {
                    let stroke = strokes[place]
                    strokes[place] = PKStroke(ink: stroke.ink, path: PKStrokePath(controlPoints: Array(stroke.path), creationDate: next),
                                              transform: stroke.transform, mask: stroke.mask, randomSeed: stroke.randomSeed)
                    restamped[stamp] = next
                    next = next.addingTimeInterval(0.001)
                    touched = true
                }
                landed[stamp] = pageID
            }
            if touched { drawings[pageID] = PKDrawing(strokes: strokes) }
        }
        let records: @MainActor ([UUID: UUID]) -> [UUID: [ShapeRecord]] = { [document] items in
            var result: [UUID: [ShapeRecord]] = [:]
            @MainActor func shapes(_ pageID: UUID) -> [ShapeRecord] {
                if let shapes = result[pageID] { return shapes }
                return document.pages.first { $0.id == pageID }?.shapes ?? []
            }
            for (pageID, record) in caught {
                guard let first = record.strokes.first, let target = landed[first] else { continue }
                if copying {
                    let stamps = record.strokes.compactMap { restamped[$0] }
                    guard stamps.count == record.strokes.count else { continue }
                    result[target] = shapes(target) + [ShapeRecord(kind: record.kind, strokes: stamps, items: record.items.compactMap { items[$0] })]
                } else if target != pageID {
                    result[pageID] = shapes(pageID).filter { $0 != record }
                    result[target] = shapes(target) + [record]
                }
            }
            return result
        }
        return (drawings, records)
    }

    // MARK: The look of caught ink

    /// What is shown on caught ink without being saved: a line, or a colour.
    private enum InkTry: Equatable {
        case line(InkLine)
        case tint(UInt32)

        var isLine: Bool {
            if case .line = self { true } else { false }
        }
    }

    /// A trial: the newest line or colour asked for, the one the pages show with their ink as it then is, and what
    /// is still being worked out or drawn.
    private struct InkTrial {
        let id: Int
        var tried: InkTry
        var shown: InkTry?
        var pages: [UUID: PKDrawing] = [:]
        var isWorking = false
        /// The canvases still drawing what they were last given. The next try waits for them.
        var rendering: Set<ObjectIdentifier> = []
        /// Whether highlighter, and whether other ink, is caught on each page: which of its two canvases will draw.
        var marks: [UUID: Set<Bool>] = [:]
    }

    /// How long a canvas is waited for before the next try is put on it regardless, in seconds.
    private static let inkTrialPatience = 0.25

    /// Whether what is caught can be given another colour or line just now.
    private var canRestyleInk: Bool { !document.isReadOnly && !inkSelection.isEmpty && !holdsInk }

    /// The pages holding what is caught, as the document has them.
    private func inkUnderSelection() -> [UUID: PKDrawing] {
        var result: [UUID: PKDrawing] = [:]
        for id in inkSelection.keys { result[id] = document.loadedInk(id) }
        return result
    }

    /// Keeps the caught pages as the document now has them, and tells the editor how what is caught looks.
    private func noteCaughtInk(sameLook: Bool = false) {
        caughtPages = inkUnderSelection()
        guard !sameLook else { return }
        let strokes = pages.flatMap { page -> [PKStroke] in
            guard let indices = inkSelection[page.id], let all = caughtPages[page.id]?.strokes else { return [] }
            return indices.compactMap { all.indices.contains($0) ? all[$0] : nil }
        }
        let look = InkRestyle.look(of: strokes)
        if session.inkLook != look { session.inkLook = look }
    }

    /// All of what is caught has one colour now; its lines are as they were.
    private func noteTint(_ tint: UInt32) {
        guard var look = session.inkLook, look.tints != [tint] else { return }
        look.tints = [tint]
        session.inkLook = look
    }

    /// Puts caught ink down looking different, as one undo step. No stroke changes its place.
    private func restyleInk(_ restyled: [UUID: PKDrawing], actionName: String) -> Bool {
        guard !restyled.isEmpty else { return false }
        isMovingInk = true
        let done = document.updateInk(restyled, actionName: actionName)
        isMovingInk = false
        return done
    }

    /// The pages on which a colour changes a caught stroke.
    private nonisolated static func tinted(_ selection: InkSelection, _ tint: UInt32, in ink: [UUID: PKDrawing]) -> [UUID: PKDrawing] {
        InkRestyle.tinted(selection, tint, in: ink).filter { page, _ in
            guard let was = ink[page]?.strokes else { return false }
            return (selection[page] ?? []).contains { was.indices.contains($0) && ToolPreset.bytes(of: was[$0].ink.color) | 0xFF != tint }
        }
    }

    /// The caught ink's pages as a trial shows them, every one of them, reckoned from the ink as the document has it.
    private nonisolated static func pages(trying tried: InkTry, on selection: InkSelection, in ink: [UUID: PKDrawing]) -> [UUID: PKDrawing] {
        switch tried {
        case .line(let line): InkRestyle.lined(selection, line, in: ink)
        case .tint(let tint): ink.merging(tinted(selection, tint, in: ink)) { $1 }
        }
    }

    /// A colour being tried is settled first; a line being tried goes on over the new colour.
    func tintInkSelection(_ tint: UInt32) {
        guard canRestyleInk else { return }
        settleInkTint()
        let tint = tint | 0xFF
        guard restyleInk(Self.tinted(inkSelection, tint, in: inkUnderSelection()), actionName: String(localized: "Change Ink Colour")) else { return }
        heldLoop = nil
        noteCaughtInk(sameLook: true)
        noteTint(tint)
        if let tried = inkTrial?.tried {
            inkTrial = nil
            tryInk(tried)
        }
        AccessibilityNotification.Announcement(String(localized: "Ink colour changed")).post()
    }

    func tryInkLine(_ line: InkLine) { tryInk(.line(line)) }

    func tryInkTint(_ tint: UInt32) { tryInk(.tint(tint | 0xFF)) }

    func settleInkLine() {
        if inkTrial?.tried.isLine == true { settleInkTrial() }
    }

    func settleInkTint() {
        if inkTrial?.tried.isLine == false { settleInkTrial() }
    }

    /// A line and a colour are not tried together: the one that was showing is settled before the other is tried.
    private func tryInk(_ tried: InkTry) {
        guard canRestyleInk else { return }
        if let trial = inkTrial, trial.tried.isLine != tried.isLine { settleInkTrial() }
        if inkTrial == nil {
            inkTrialCount += 1
            inkTrial = InkTrial(id: inkTrialCount, tried: tried)
        }
        inkTrial?.tried = tried
        showTriedInk()
    }

    /// Puts the newest try on the pages once they have drawn the last: PencilKit draws every drawing it is given,
    /// one after another. A large catch is worked out off the main thread, so what slides stays smooth.
    private func showTriedInk() {
        guard let trial = inkTrial, !trial.isWorking, trial.rendering.isEmpty, trial.shown != trial.tried else { return }
        let tried = trial.tried, id = trial.id, selection = inkSelection, ink = inkUnderSelection(), turn = inkTurn, frames = stackFrames
        guard session.inkSelectionCount > inkTrialAtOnce else {
            let pages = Self.pages(trying: tried, on: selection, in: ink)
            return show(pages, in: InkLasso.box(of: selection, turn: turn, drawings: pages, frames: frames), trying: tried, for: id)
        }
        inkTrial?.isWorking = true
        Task.detached(priority: .userInitiated) { [weak self] in
            let pages = PageStackController.pages(trying: tried, on: selection, in: ink)
            let box = InkLasso.box(of: selection, turn: turn, drawings: pages, frames: frames)
            await self?.show(pages, in: box, trying: tried, for: id)
        }
    }

    /// Shows the caught ink as worked out for a trial, in the box that goes round it, unless that trial is over.
    private func show(_ pages: [UUID: PKDrawing], in box: InkBox?, trying tried: InkTry, for id: Int) {
        guard var trial = inkTrial, trial.id == id else { return }
        trial.isWorking = false
        trial.shown = tried
        trial.pages = pages
        if usesStackCanvas {
            for canvas in stackInkView.activeCanvases {
                guard let projection = stackInkView.projection(for: canvas) else { continue }
                var changedMarks: Set<Bool> = []
                var canvasChanged = false
                for (page, ink) in pages where projection.pageFrames[page] != nil && stackInkView.loadedPages.contains(page) {
                    guard let indices = inkSelection[page] else { continue }
                    let localDelta = projection.localOffset(for: page)
                    let shownLocal = PKDrawing(strokes: (projection.projectedPages[page] ?? []).map { StackInk.translated($0, by: localDelta) })
                    guard Self.inkDiffers(shownLocal, ink, at: indices) else { continue }
                    canvasChanged = true
                    let strokes = ink.strokes
                    let marks = trial.marks[page] ?? Set(indices.compactMap { strokes.indices.contains($0) ? strokes[$0].ink.inkType == .marker : nil })
                    trial.marks[page] = marks
                    changedMarks.formUnion(marks)
                }
                guard canvasChanged else { continue }
                var drawings: [UUID: PKDrawing] = [:]
                for page in projection.pageOrder {
                    let base = pages[page] ?? document.loadedInk(page) ?? PKDrawing()
                    drawings[page] = replayed(withoutHeldInk(base, on: page), on: page)
                }
                let combined = stackInkView.withProjection(for: canvas) { $0.project(drawings, order: projection.pageOrder, frames: projection.pageFrames, originY: projection.originY) } ?? PKDrawing()
                applyingDrawing {
                    canvas.ink = combined
                    canvas.strokeCount = nil
                }
                for layer in canvas.both where layer.window != nil && layer.drawing.strokes.contains(where: { changedMarks.contains($0.ink.inkType == .marker) }) {
                    trial.rendering.insert(ObjectIdentifier(layer))
                }
            }
        } else {
            for (page, ink) in pages {
                // A canvas that shows this already is given nothing to draw, so there is nothing of its to wait for.
                guard let canvas = canvases[page], canvas.isLoaded, let indices = inkSelection[page], Self.inkDiffers(canvas.ink, ink, at: indices) else { continue }
                applyingDrawing {
                    canvas.ink = ink
                    canvas.strokeCount = nil
                }
                // The highlighter's canvas draws only if highlighter was caught, and the page's own only if other ink was.
                let strokes = ink.strokes
                let marks = trial.marks[page] ?? Set(indices.compactMap { strokes.indices.contains($0) ? strokes[$0].ink.inkType == .marker : nil })
                trial.marks[page] = marks
                for layer in canvas.both where layer.window != nil && layer.drawing.strokes.contains(where: { marks.contains($0.ink.inkType == .marker) }) {
                    trial.rendering.insert(ObjectIdentifier(layer))
                }
            }
        }
        inkTrial = trial
        inkLasso?.showSelection(box)
        guard !trial.rendering.isEmpty else { return showTriedInk() }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.inkTrialPatience) { [weak self] in
            guard let self, inkTrial?.id == id, inkTrial?.shown == tried, inkTrial?.rendering.isEmpty == false else { return }
            inkTrial?.rendering = []
            showTriedInk()
        }
    }

    /// A page's ink as a trial shows it, for a canvas made or shown again meanwhile. The zoom window shows what is saved.
    private func asTried(_ ink: PKDrawing, on pageID: UUID?) -> PKDrawing {
        guard let trial = inkTrial, trial.shown != nil, let pageID else { return ink }
        return trial.pages[pageID] ?? ink
    }

    /// Puts what is being tried down as one undo step, if it changes anything. No step is taken on while an undo
    /// is being carried out: the trial is let go instead.
    private func settleInkTrial() {
        guard let trial = inkTrial else { return }
        guard canRestyleInk, !document.undoManager.isUndoing, !document.undoManager.isRedoing else { return dropInkTrial() }
        let ink = inkUnderSelection(), tried = trial.tried
        let pages = (trial.shown == tried ? trial.pages : Self.pages(trying: tried, on: inkSelection, in: ink)).filter { page, shown in
            ink[page].map { Self.inkDiffers($0, shown, at: inkSelection[page] ?? []) } ?? false
        }
        guard !pages.isEmpty else { return dropInkTrial() }
        inkTrial = nil
        let done = restyleInk(pages, actionName: tried.isLine ? String(localized: "Change Ink Width") : String(localized: "Change Ink Colour"))
        // A page the try left as it was may still show an earlier one.
        showSavedInk(onPages: inkSelection.keys.filter { !done || pages[$0] == nil })
        setInkSelection(inkSelection, turn: inkTurn, sameLook: done && !tried.isLine)
        guard done else { return }
        if case .tint(let tint) = tried { noteTint(tint) }
        AccessibilityNotification.Announcement(tried.isLine ? String(localized: "Ink width changed") : String(localized: "Ink colour changed")).post()
    }

    @objc private func settleTriedInk() { settleInkTrial() }

    /// Ends a trial with nothing saved: the pages show their ink as the document holds it.
    private func dropInkTrial() {
        guard inkTrial != nil else { return }
        inkTrial = nil
        showSavedInk(onPages: Array(inkSelection.keys))
        inkLasso?.showSelection(caughtBox(drawings: inkUnderSelection()))
    }

    /// The box round what is caught, in stack points: its ink, and, while it stands upright, the things caught with
    /// it, so a page selected whole has everything on it inside the box.
    private func caughtBox(drawings: [UUID: PKDrawing]) -> InkBox? {
        let frames = stackFrames
        guard let box = InkLasso.box(of: inkSelection, turn: inkTurn, drawings: drawings, frames: frames) else { return nil }
        guard inkTurn == 0, !caughtItems.isEmpty else { return box }
        var rect = CGRect(x: box.center.x - box.size.width / 2, y: box.center.y - box.size.height / 2, width: box.size.width, height: box.size.height)
        for (pageID, ids) in caughtItems {
            guard let frame = frames[pageID], let page = pages.first(where: { $0.id == pageID }) else { continue }
            for item in page.items where ids.contains(item.id) {
                let turned = CGRect(x: -item.size.width / 2, y: -item.size.height / 2, width: item.size.width, height: item.size.height)
                    .applying(CGAffineTransform(rotationAngle: item.rotation))
                rect = rect.union(turned.offsetBy(dx: item.center.x + frame.minX, dy: item.center.y + frame.minY))
            }
        }
        return InkBox(center: CGPoint(x: rect.midX, y: rect.midY), size: rect.size)
    }

    private func showSavedInk(onPages ids: [UUID]) {
        if usesStackCanvas {
            refreshStackCanvases(forPages: Set(ids))
            return
        }
        for id in ids {
            if let canvas = canvases[id], canvas.isLoaded, let ink = document.loadedInk(id) { show(ink, in: canvas) }
        }
    }

    /// Whether any of the strokes at `indices` looks different in the two drawings: a restyle changes a stroke's
    /// colour or the sizes of its points, and nothing else of it.
    private static func inkDiffers(_ one: PKDrawing, _ other: PKDrawing, at indices: [Int]) -> Bool {
        let was = one.strokes, now = other.strokes
        guard was.count == now.count else { return true }
        return indices.contains { index in
            guard was.indices.contains(index) else { return false }
            let before = was[index].path, after = now[index].path
            return was[index].ink.color != now[index].ink.color || before.count != after.count || zip(before, after).contains { $0.size != $1.size }
        }
    }

    private func removeInkSelection(actionName: String) {
        guard !inkSelection.isEmpty else { return }
        let removed = InkLasso.removing(inkSelection, from: liveInk)
        let items = caughtItems, undo = document.undoManager
        if !items.isEmpty { undo.beginUndoGrouping() }
        isMovingInk = true
        document.updateInk(removed, actionName: actionName)
        isMovingInk = false
        if !items.isEmpty {
            // The text boxes caught with the ink, such as a figure's labels, go with it.
            for (pageID, ids) in items {
                document.updateItems(onPage: pageID, actionName: actionName) { $0.removeAll { ids.contains($0.id) } }
            }
            undo.endUndoGrouping()
            undo.setActionName(actionName)
        }
        setInkSelection([:])
    }

    // MARK: Ink on the clipboard

    /// What the lasso caught as one drawing, in the stack's points, so ink from two pages keeps its distance.
    private func caughtInk() -> PKDrawing? {
        let frames = stackFrames
        let strokes = selectedInkByPage().flatMap { piece in
            let origin = frames[piece.pageID]?.origin ?? .zero
            return piece.ink.strokes.map { stroke in
                var moved = stroke
                moved.transform = stroke.transform.concatenating(CGAffineTransform(translationX: origin.x, y: origin.y))
                return moved
            }
        }
        return strokes.isEmpty ? nil : PKDrawing(strokes: strokes)
    }

    func copyInkSelection() {
        settleInkTrial()
        guard let ink = caughtInk() else { return }
        InkClipboard.copy(ink)
        AccessibilityNotification.Announcement(String(localized: "Copied")).post()
    }

    func cutInkSelection() {
        settleInkTrial()
        guard !document.isReadOnly, let ink = caughtInk() else { return }
        InkClipboard.copy(ink)
        removeInkSelection(actionName: String(localized: "Cut Ink"))
        AccessibilityNotification.Announcement(String(localized: "Cut")).post()
    }

    /// The page the clipboard's ink would go on: the one under `point` in the stack, or the one being written on.
    private func pasteTarget(at point: CGPoint?) -> (pageID: UUID, index: Int)? {
        guard !document.isReadOnly, inkLasso != nil || !isLocked else { return nil }
        let index = point.flatMap { InkLasso.page(at: $0, frames: stackFrames) }.flatMap(index(of:)) ?? pendingPage ?? currentPage
        guard layout.isLaidOut(index, in: pages), document.loadedInk(pages[index].id) != nil else { return nil }
        return (pages[index].id, index)
    }

    var canPasteInk: Bool { pasteTarget(at: nil) != nil && InkClipboard.hasInk }
    var canPasteItem: Bool { pasteTarget(at: nil) != nil && ItemClipboard.hasItem }

    /// The selected thing, when it can go on the clipboard.
    private var copyableSelection: PageItem? {
        selectedItem().map(\.item).flatMap { ItemClipboard.canCopy($0) ? $0 : nil }
    }

    /// Puts the selected thing on the clipboard; false when nothing that can be copied is selected.
    @discardableResult
    func copySelectedItem() -> Bool {
        guard let item = copyableSelection, ItemClipboard.copy(item) else { return false }
        AccessibilityNotification.Announcement(String(localized: "Copied")).post()
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        return true
    }

    /// Pastes a copied thing with its middle at a point of the stack, or in the middle of what shows of the page, and
    /// selects it, as one undo step.
    @discardableResult
    func pasteItem(at point: CGPoint? = nil) -> Bool {
        guard let target = pasteTarget(at: point), var item = ItemClipboard.item() else { return false }
        let frame = layout.frames[target.index]
        let center = point.map { CGPoint(x: $0.x - frame.minX, y: $0.y - frame.minY) } ?? visibleCenter(ofPage: target.index)
            ?? CGPoint(x: frame.width / 2, y: frame.height / 2)
        let size = pages[target.index].size
        item.center = CGPoint(x: min(max(center.x, 0), size.width), y: min(max(center.y, 0), size.height))
        document.updateItems(onPage: target.pageID, actionName: String(localized: "Paste")) { $0.append(item) }
        select(ItemSelection(pageID: target.pageID, itemID: item.id))
        return true
    }

    /// VoiceOver's Paste on a page, in place of a touch on its bare paper: the ink or the picture goes in the middle of what shows of it.
    private func pasteAction(forPage id: UUID) -> UIAccessibilityCustomAction? {
        guard let index = index(of: id), let middle = visibleCenter(ofPage: index) else { return nil }
        let frame = layout.frames[index], point = CGPoint(x: frame.minX + middle.x, y: frame.minY + middle.y)
        if InkClipboard.hasInk {
            guard pasteTarget(at: point)?.pageID == id else { return nil }
            return UIAccessibilityCustomAction(name: String(localized: "Paste")) { [weak self] _ in self?.pasteInk(at: point) ?? false }
        }
        guard canDraw, InkClipboard.pasteboard.hasImages else { return nil }
        return UIAccessibilityCustomAction(name: String(localized: "Paste Picture")) { [weak self] _ in self?.pastePicture(at: point) ?? false }
    }

    /// Puts the clipboard's pictures on the page under `point` in the stack, about that point, or makes each a page
    /// of its own before or after that one.
    @discardableResult
    func pastePicture(at point: CGPoint, placing: PicturePlacing = .here) -> Bool {
        guard canDraw, let index = InkLasso.page(at: point, frames: stackFrames).flatMap(index(of:)),
              let images = InkClipboard.pasteboard.images, !images.isEmpty else { return false }
        switch placing {
        case .here:
            let frame = layout.frames[index]
            place(images, onPage: index, at: CGPoint(x: min(max(point.x - frame.minX, 0), frame.width), y: min(max(point.y - frame.minY, 0), frame.height)))
        case .pageBefore, .pageAfter:
            let editor = session, position = placing == .pageBefore ? index : index + 1
            document.perform { try? await editor.addPicturePages(images, at: position) }
        }
        return true
    }

    /// Puts the clipboard's ink on the page, about `point` in the stack or the middle of what shows, as one undo
    /// step. It is caught at once, with the lasso taken up if it wasn't in hand, so it can be moved to its place.
    @discardableResult
    func pasteInk(at point: CGPoint? = nil) -> Bool {
        guard let target = pasteTarget(at: point), let pasted = InkClipboard.ink() else { return false }
        settleInkTrial()
        guard let ink = document.loadedInk(target.pageID) else { return false }
        let frame = layout.frames[target.index]
        let center = point.map { CGPoint(x: $0.x - frame.minX, y: $0.y - frame.minY) } ?? visibleCenter(ofPage: target.index) ?? CGPoint(x: frame.width / 2, y: frame.height / 2)
        let strokes = ink.strokes + InkClipboard.placed(pasted, at: center, onPageOf: frame.size)
        isMovingInk = true
        let done = document.updateInk([target.pageID: PKDrawing(strokes: strokes)], actionName: String(localized: "Paste Ink"))
        isMovingInk = false
        guard done else { return false }
        if inkLasso == nil { toolbox.take(.lasso) }
        setInkSelection([target.pageID: Array(ink.strokes.count..<strokes.count)])
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        AccessibilityNotification.Announcement(String(localized: "\(session.inkSelectionCount) strokes selected")).post()
        return true
    }

    /// The ink that is selected, page by page from the top, for reading as text.
    func selectedInk() -> [PKDrawing] {
        selectedInkByPage().map(\.ink)
    }

    /// The same ink with the page each piece is on, for cutting a clipping out of the page.
    func selectedInkByPage() -> [(pageID: UUID, ink: PKDrawing)] {
        pages.compactMap { page in
            guard let indices = inkSelection[page.id], let ink = document.loadedInk(page.id) else { return nil }
            let picked = ink.keepingStrokes(at: Set(indices))
            return picked.strokes.isEmpty ? nil : (page.id, picked)
        }
    }

    /// Takes the selected ink off its pages and types `text` where the first of it was, as one undo step.
    func replaceInkSelection(with text: String) -> ItemSelection? {
        settleInkTrial()
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let page = pages.first(where: { inkSelection[$0.id]?.isEmpty == false }),
              let bounds = selectedInk().first?.bounds, !bounds.isNull else { return nil }
        let item = InkText.box(for: trimmed, replacing: bounds, pageSize: page.size)
        let action = String(localized: "Turn Ink into Text")
        isMovingInk = true
        let done = document.updateInk(InkLasso.removing(inkSelection, from: liveInk), actionName: action)
        isMovingInk = false
        guard done else { return nil }
        document.updateItems(onPage: page.id, actionName: action) { $0.append(item) }
        setInkSelection([:])
        return ItemSelection(pageID: page.id, itemID: item.id)
    }

    // MARK: PDF text

    /// Puts an overlay over the pages that takes the touches: one finger or the Pencil selects, two fingers still scroll.
    func setSelectingText(_ selecting: Bool) {
        guard selecting != (textOverlay != nil), isViewLoaded else { return }
        if selecting {
            select(nil)
            let overlay = TextSelectOverlay(frame: contentView.bounds)
            overlay.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            overlay.scale = bakedScale
            overlay.addGestureRecognizer(textPan)
            overlay.addGestureRecognizer(textTap)
            contentView.addSubview(overlay)
            if let zoomTarget { contentView.bringSubviewToFront(zoomTarget) }
            textOverlay = overlay
            let index = pendingPage ?? currentPage
            if pages.indices.contains(index), case .pdf(let file, let pdfIndex) = pages[index].background {
                let url = document.package.assetURL(file)
                Task { [pdfText] in await pdfText.prepare(file: url, index: pdfIndex) }
            }
        } else {
            textOverlay?.removeFromSuperview()
            textOverlay = nil
            textAnchor = nil
            textRequest += 1
            setTextSelection(nil)
        }
        lockDidChange()
    }

    /// The PDF page under a point of the stack, and the point on that page.
    private func pdfPage(at point: CGPoint) -> (index: Int, point: CGPoint)? {
        let index = layout.pageIndex(atY: point.y)
        guard layout.isLaidOut(index, in: pages), layout.frames[index].contains(point), case .pdf = pages[index].background else { return nil }
        return (index, CGPoint(x: point.x - layout.frames[index].minX, y: point.y - layout.frames[index].minY))
    }

    /// A drag selects from the letter it began on to the letter it has reached, the way text is selected anywhere.
    @objc private func textPanned(_ gesture: UIPanGestureRecognizer) {
        guard textOverlay != nil, bakedScale > 0 else { return }
        let point = stackPoint(gesture)
        switch gesture.state {
        case .began:
            let down = textOverlay?.touchDown.map { CGPoint(x: $0.x / bakedScale, y: $0.y / bakedScale) }
            setTextSelection(nil)
            textAnchor = pdfPage(at: down ?? point)
            fallthrough
        case .changed, .ended:
            guard let anchor = textAnchor, layout.isLaidOut(anchor.index, in: pages) else { return }
            let frame = layout.frames[anchor.index]
            let reached = CGPoint(x: min(max(point.x - frame.minX, 0), frame.width), y: min(max(point.y - frame.minY, 0), frame.height))
            requestText(.range(from: anchor.point, to: reached), onPage: anchor.index, announces: gesture.state == .ended)
            if gesture.state == .ended { textAnchor = nil }
        default:
            textAnchor = nil
        }
    }

    /// A tap selects the word under it; a tap anywhere else lets the selection go.
    @objc private func textTapped(_ gesture: UITapGestureRecognizer) {
        guard textOverlay != nil, bakedScale > 0 else { return }
        guard let hit = pdfPage(at: stackPoint(gesture)) else { return setTextSelection(nil) }
        requestText(.word(at: hit.point), onPage: hit.index, announces: true)
    }

    /// Every word on the page being read.
    func selectAllText() {
        let index = pendingPage ?? currentPage
        guard textOverlay != nil, pages.indices.contains(index) else { return }
        requestText(.everything, onPage: index, announces: true)
    }

    /// Reads the text off the main thread. Only the latest answer is shown, so a drag never waits on an earlier one.
    private func requestText(_ request: PDFTextReader.Request, onPage index: Int, announces: Bool) {
        textRequest += 1
        guard pages.indices.contains(index), case .pdf(let file, let pdfIndex) = pages[index].background else {
            setTextSelection(nil)
            if announces { AccessibilityNotification.Announcement(String(localized: "This page has no text to select")).post() }
            return
        }
        let token = textRequest, page = pages[index], url = document.package.assetURL(file)
        Task { [weak self] in
            guard let self else { return }
            let found = await pdfText.select(request, file: url, index: pdfIndex, pageSize: page.size)
            guard token == textRequest, textOverlay != nil else { return }
            setTextSelection(found.map { (page.id, $0) })
            guard announces else { return }
            let words = found?.text.split(whereSeparator: \.isWhitespace).count ?? 0
            AccessibilityNotification.Announcement(words == 0 ? String(localized: "This page has no text to select") : String(localized: "\(words) words selected")).post()
        }
    }

    private func setTextSelection(_ selection: (pageID: UUID, selection: TextSelection)?) {
        textSelection = selection
        var rects: [CGRect] = []
        if let selection, let index = index(of: selection.pageID), layout.isLaidOut(index, in: pages) {
            let frame = layout.frames[index]
            rects = selection.selection.lines.map { $0.offsetBy(dx: frame.minX, dy: frame.minY) }
        }
        textOverlay?.show(rects)
        let text = selection?.selection.text
        if session.selectedText != text { session.selectedText = text }
    }

    /// Lays a highlighter stroke over each line of the selected text, as one undo step. They are ink like any other:
    /// the eraser takes them off.
    func highlightSelectedText(_ color: HighlightColor) {
        guard let selected = textSelection, !document.isReadOnly else { return }
        setTextSelection(nil)
        let ink = PKInk(.marker, color: color.uiColor), document = document
        let strokes = selected.selection.lines.map { TextHighlight.stroke(over: $0, ink: ink) }
        document.perform {
            let drawing = await document.ink(selected.pageID)
            document.updateInk([selected.pageID: PKDrawing(strokes: drawing.strokes + strokes)], actionName: String(localized: "Highlight Text"))
        }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        AccessibilityNotification.Announcement(String(localized: "Text highlighted")).post()
    }

    // MARK: Find in the notebook

    func setFinding(_ finding: Bool) {
        guard finding != isFinding, isViewLoaded else { return }
        isFinding = finding
        if finding {
            select(nil)
        } else {
            findRects = [:]
            findCurrent = nil
            for slot in slots.values { showFind(in: slot) }
        }
        lockDidChange()
    }

    // MARK: Tutor's marks

    /// The assistant's mark under a point of the stack, if any.
    private func agentMark(at stack: CGPoint) -> (pageID: UUID, mark: AgentMark, point: CGPoint)? {
        let layer = session.agentLayer
        guard bakedScale > 0, !layer.isEmpty else { return nil }
        for index in layout.frames.indices where layout.isLaidOut(index, in: pages) {
            let frame = layout.frames[index]
            guard frame.insetBy(dx: -12, dy: -12).contains(stack) else { continue }
            let local = CGPoint(x: stack.x - frame.minX, y: stack.y - frame.minY)
            let pageID = pages[index].id
            return layer.mark(at: local, on: pageID, margin: 12 / max(scrollView.zoomScale, 0.1)).map { (pageID, $0, local) }
        }
        return nil
    }

    @objc private func markPanned(_ gesture: UIPanGestureRecognizer) {
        let point = stackPoint(gesture)
        switch gesture.state {
        case .began:
            let moved = gesture.translation(in: contentView)
            let start = CGPoint(x: point.x - moved.x / bakedScale, y: point.y - moved.y / bakedScale)
            guard let hit = agentMark(at: start) else { return }
            markDrag = (hit.pageID, hit.mark.id, start, session.agentLayer.marks)
            fallthrough
        case .changed:
            guard let drag = markDrag else { return }
            let page = pages.first { $0.id == drag.pageID }?.size
            session.agentLayer.move(drag.id, by: CGSize(width: point.x - drag.last.x, height: point.y - drag.last.y), on: drag.pageID, within: page)
            markDrag?.last = point
        default:
            // One drag is one step to undo.
            if let drag = markDrag { session.agentLayer.recordUndo(String(localized: "Move Tutor's Mark"), before: drag.before) }
            markDrag = nil
        }
    }

    @objc private func agentMarksDidChange() {
        for slot in slots.values { showAgentMarks(in: slot) }
    }

    /// The tutor's red-pen layer, above the ink and the find marks.
    private func showAgentMarks(in slot: PageSlotView) {
        let layer = session.agentLayer
        let marks = slot.card == nil ? layer.marks(on: slot.page.id) : []
        let pointer = layer.pointer?.pageID == slot.page.id && slot.card == nil ? layer.pointer?.point : nil
        guard !marks.isEmpty || pointer != nil else {
            slot.agentView?.removeFromSuperview()
            slot.agentView = nil
            return
        }
        let view = slot.agentView ?? AgentMarksView()
        let host = slot.overlayHost
        if view.superview !== host { host.addSubview(view) }
        host.bringSubviewToFront(view)
        view.frame = slot.bounds
        view.show(marks, pointer: pointer, scale: bakedScale, onDark: slot.page.isDark(night: night))
        slot.agentView = view
    }

    /// Marks every match on the pages that are showing, and brings the one being shown into view when it changes.
    func showFind(_ matches: [FindMatch], current: FindMatch?) {
        guard isFinding else { return }
        findRects = Dictionary(grouping: matches, by: \.pageID).mapValues { $0.map(\.rect) }
        let moved = current != findCurrent
        findCurrent = current
        for slot in slots.values { showFind(in: slot) }
        if moved, let current { reveal(current) }
    }

    private func showFind(in slot: PageSlotView) {
        let rects = slot.card == nil ? findRects[slot.page.id] ?? [] : []
        guard isFinding, !rects.isEmpty else {
            slot.findView?.removeFromSuperview()
            slot.findView = nil
            return
        }
        let view = slot.findView ?? FindHighlightView()
        let host = slot.overlayHost
        if view.superview !== host { host.addSubview(view) }
        host.bringSubviewToFront(view)
        if let agentView = slot.agentView, agentView.superview === host { host.bringSubviewToFront(agentView) }
        view.frame = slot.bounds
        view.show(rects, current: findCurrent?.pageID == slot.page.id ? findCurrent?.rect : nil, scale: bakedScale,
                  onDark: slot.page.isDark(night: night))
        slot.findView = view
    }

    private func reveal(_ match: FindMatch) {
        guard let index = index(of: match.pageID) else { return }
        bring(index)
        session.pageDidChange(index)
        reveal(match.rect, onPage: index, margin: 56)
    }

    /// Scrolls just far enough to bring part of a page into what can be seen, clear of the keyboard and the zoom window.
    private func reveal(_ rect: CGRect, onPage index: Int, margin: CGFloat) {
        guard layout.isLaidOut(index, in: pages), effectiveScale > 0 else { return }
        let frame = layout.frames[index], scale = effectiveScale
        let target = CGRect(x: (frame.minX + rect.minX) * scale, y: (frame.minY + rect.minY) * scale, width: rect.width * scale, height: rect.height * scale)
        var area = readableArea
        area.size.height = max(min(area.height, view.bounds.maxY - keyboardOverlap - area.minY), 80)
        let visible = area.offsetBy(dx: scrollView.contentOffset.x, dy: scrollView.contentOffset.y)
        guard !visible.insetBy(dx: 8, dy: min(margin, max((visible.height - target.height) / 2, 0))).contains(target) else { return }
        let x = visible.minX <= target.minX && target.maxX <= visible.maxX ? scrollView.contentOffset.x : target.midX - area.midX
        let offset = clamped(CGPoint(x: x, y: target.midY - area.midY))
        let moves = Motion.slides(abs(offset.y - scrollView.contentOffset.y) + abs(offset.x - scrollView.contentOffset.x) > 0.5, fading: scrollView.layer)
        pendingPage = moves ? index : nil
        scrollView.setContentOffset(offset, animated: moves)
    }

    // MARK: Zoom window

    private var allCanvases: [PageCanvasView] { Array(canvases.values) + stackInkView.activeCanvases + (zoomCanvas.map { [$0] } ?? []) }

    func setZoomWindow(_ open: Bool) {
        guard open != (zoomPanel != nil), isViewLoaded else { return }
        if open { openZoomWindow() } else { closeZoomWindow() }
    }

    private func openZoomWindow() {
        guard !isLocked, !document.isReadOnly, !pages.isEmpty else { return session.zoomWindowDidClose() }
        select(nil)
        let index = pendingPage ?? currentPage
        if !layout.isLaidOut(index, in: pages) { bring(index) }
        let panel = ZoomWindowPanel()
        panel.isLeftHanded = UserDefaults.standard.bool(forKey: SettingsKey.leftHanded)
        panel.onAction = { [weak self] in self?.zoomAction($0) }
        view.insertSubview(panel, belowSubview: laser)
        zoomPanel = panel
        let canvas = makeCanvas()
        canvas.lassoesItself = true
        syncTool(canvas)
        canvas.accessibilityIdentifier = "zoom.canvas"
        panel.host(canvas)
        zoomCanvas = canvas
        let target = ZoomTargetView()
        target.pan.addTarget(self, action: #selector(zoomTargetPanned))
        target.onStep = { [weak self] in self?.zoomAction($0 > 0 ? .forward : .back) }
        scrollView.panGestureRecognizer.require(toFail: target.pan)
        contentView.addSubview(target)
        zoomTarget = target
        layoutZoomPanel()
        placeZoomWindow(onPage: index, center: visibleCenter(ofPage: index))
        updateInsets()
        revealZoomTarget()
        UIAccessibility.post(notification: .layoutChanged, argument: canvas)
    }

    private func closeZoomWindow() {
        guard zoomPanel != nil else { return }
        zoomAdvance?.cancel()
        if let canvas = zoomCanvas {
            if canvas.both.contains(where: \.isFirstResponder) { anchor.becomeFirstResponder() }
            for canvas in canvas.both { canvas.delegate = nil }
        }
        zoomPanel?.removeFromSuperview()
        zoomTarget?.removeFromSuperview()
        zoomPanel = nil
        zoomCanvas = nil
        zoomPaper = nil
        zoomTarget = nil
        zoomWindow = nil
        session.zoomPanelLift = 0
        updateInsets()
        scrollView.contentOffset = clamped(scrollView.contentOffset)
        updateWindow(force: true)
    }

    /// At the foot of the view; the tool tray stands on it. The strip of paper keeps its height; the row of buttons
    /// over it grows with the text size.
    private func layoutZoomPanel() {
        guard let panel = zoomPanel else { return }
        let paper = min(max(view.bounds.height * 0.26, 170), 280) - ZoomWindowPanel.minimumBarHeight
        let height = paper + panel.barHeight(forWidth: view.bounds.width)
        let frame = CGRect(x: 0, y: view.bounds.maxY - height, width: view.bounds.width, height: height)
        let lift = max(height - view.safeAreaInsets.bottom, 0)
        if session.zoomPanelLift != lift { session.zoomPanelLift = lift }
        guard panel.frame != frame else { return }
        let resized = panel.frame.size != frame.size
        panel.frame = frame
        panel.layoutIfNeeded()
        if resized { resizeZoomWindow() }
    }

    /// What the window covers at the current zoom level: the shape of the strip, as wide as that level's share of the page.
    private func zoomSize(onPage index: Int) -> CGSize? {
        guard let area = zoomPanel?.canvasArea.bounds.size, area.width > 0, area.height > 0, pages.indices.contains(index) else { return nil }
        let width = pages[index].sheetSize.width * ZoomWindow.widths[zoomLevel]
        return CGSize(width: width, height: area.height * width / area.width)
    }

    private func placeZoomWindow(onPage index: Int, center: CGPoint?) {
        guard let size = zoomSize(onPage: index) else { return }
        let page = pages[index]
        zoomWindow = ZoomWindow(pageID: page.id, pageSize: page.size, center: center ?? CGPoint(x: page.size.width / 2, y: page.size.height / 2),
                                size: size, lineHeight: ZoomWindow.lineHeight(for: page, windowHeight: size.height))
        zoomReachedBand = false
        pinInk()
        showZoomWindow()
    }

    /// The strip changed shape, or the zoom level changed: the window keeps its corner and takes the new size.
    private func resizeZoomWindow() {
        guard var window = zoomWindow, let index = index(of: window.pageID), let size = zoomSize(onPage: index) else { return }
        window.resize(to: size)
        zoomWindow = window
        showZoomWindow()
    }

    /// The pages changed under the window: it closes if its page is gone, and otherwise shows the page as it now is.
    private func refreshZoomWindow() {
        guard var window = zoomWindow else { return }
        guard let index = index(of: window.pageID) else {
            closeZoomWindow()
            return session.zoomWindowDidClose()
        }
        window.fit(pageSize: pages[index].size)
        zoomWindow = window
        showZoomWindow()
    }

    /// Puts the strip's canvas, the paper behind it and the outline on the page where the window now is.
    private func showZoomWindow() {
        guard let window = zoomWindow, let panel = zoomPanel, let canvas = zoomCanvas, let index = index(of: window.pageID) else { return }
        let page = pages[index], area = panel.canvasArea.bounds
        guard area.width > 0, window.rect.width > 0 else { return }
        let scale = area.width / window.rect.width
        let size = CGSize(width: page.size.width * scale, height: page.size.height * scale)
        canvas.place(frame: area, content: size, offset: CGPoint(x: window.rect.minX * scale, y: window.rect.minY * scale), scale: scale)
        canvas.overrideUserInterfaceStyle = page.inkAppearance(night: night)
        canvas.accessibilityLabel = String(localized: "Zoom window, page \(index + 1)")
        if canvas.pageID != page.id { loadZoomInk(page.id, into: canvas) }
        panel.setTitle(String(localized: "Zoom Window · Page \(index + 1)"))
        panel.setEnabled(zoomLevel > 0, for: .closer)
        panel.setEnabled(zoomLevel < ZoomWindow.widths.count - 1, for: .further)

        showZoomPaper(page, rect: window.rect, scale: scale, in: panel)
        layoutZoomTarget()
    }

    /// The strip's paper is drawn in pieces off the main thread, like the page's, and the pieces are kept as the window moves.
    private func showZoomPaper(_ page: NotebookPage, rect: CGRect, scale: CGFloat, in panel: ZoomWindowPanel) {
        var look = page
        look.inkHash = nil
        if zoomPaper?.page != look || zoomPaper?.night != night || zoomPaper?.links != linkTitles || zoomPaper?.unit != scale {
            // The paper shown before stays under the new until that is drawn, unless it is another page's.
            if zoomPaper?.page.id != page.id { panel.paper.subviews.forEach { $0.removeFromSuperview() } }
            let paper = PagePaperView(page: look, assets: document.package.assetsDirectory, night: night, items: true, links: linkTitles)
            paper.fit(unit: scale, zoom: 1)
            let previous = panel.paper.subviews
            paper.onDrawn = { [weak paper] in
                previous.forEach { $0.removeFromSuperview() }
                paper?.onDrawn = nil
            }
            panel.paper.addSubview(paper)
            panel.paper.backgroundColor = PageRenderer.paperColor(look.effectivePaperColor, night: look.turnsDark(night))
            zoomPaper = paper
        }
        // On whole pixels, so the pieces are shown as drawn.
        let pixel = max(traitCollection.displayScale, 1)
        for case let paper as PagePaperView in panel.paper.subviews where paper.unit > 0 {
            paper.fit(unit: paper.unit, zoom: scale / paper.unit)
            paper.center = CGPoint(x: (-rect.minX * scale * pixel).rounded() / pixel, y: (-rect.minY * scale * pixel).rounded() / pixel)
        }
        let shown = rect.scaled(by: scale)
        zoomPaper?.show(near: shown.insetBy(dx: -shown.width / 4, dy: 0), density: pixel)
    }

    private func loadZoomInk(_ pageID: UUID, into canvas: PageCanvasView) {
        canvas.pageID = pageID
        if let ink = document.loadedInk(pageID) { return showZoomInk(ink, in: canvas) }
        canvas.isLoaded = false
        setDrawingEnabled(false, canvas)
        Task { [weak self] in
            guard let self else { return }
            let ink = await document.ink(pageID)
            if zoomCanvas === canvas, canvas.pageID == pageID, !canvas.isLoaded { showZoomInk(document.loadedInk(pageID) ?? ink, in: canvas) }
        }
    }

    private func showZoomInk(_ ink: PKDrawing, in canvas: PageCanvasView) {
        applyingDrawing {
            canvas.ink = ink
            canvas.strokeCount = nil
        }
        canvas.isLoaded = true
        for canvas in canvas.both { canvas.tileChecks = 2 }
        setDrawingEnabled(canDraw, canvas)
    }

    private func layoutZoomTarget() {
        guard let target = zoomTarget else { return }
        guard let window = zoomWindow, let index = index(of: window.pageID), layout.isLaidOut(index, in: pages) else { return target.isHidden = true }
        let frame = layout.frames[index], scale = bakedScale
        target.isHidden = false
        target.frame = CGRect(x: (frame.minX + window.rect.minX) * scale, y: (frame.minY + window.rect.minY) * scale,
                              width: window.rect.width * scale, height: window.rect.height * scale)
        target.setNeedsLayout()
        target.accessibilityPlace = String(localized: "Page \(index + 1)")
        contentView.bringSubviewToFront(target)
    }

    private func revealZoomTarget() {
        guard let window = zoomWindow, let index = index(of: window.pageID) else { return }
        reveal(window.rect.insetBy(dx: 0, dy: -ZoomTargetView.tabSize.height / max(bakedScale, 0.1)), onPage: index, margin: 12)
    }

    private func zoomAction(_ action: ZoomWindowPanel.Action) {
        zoomAdvance?.cancel()
        switch action {
        case .back: moveZoomWindow { $0.back() }
        case .forward: moveZoomWindow(orTurnPage: true) { $0.advance() }
        case .newLine: moveZoomWindow(orTurnPage: true) { $0.newLine() }
        case .here:
            let index = pendingPage ?? currentPage
            if layout.isLaidOut(index, in: pages) { placeZoomWindow(onPage: index, center: visibleCenter(ofPage: index)) }
        case .closer, .further:
            zoomLevel = min(max(zoomLevel + (action == .closer ? -1 : 1), 0), ZoomWindow.widths.count - 1)
            resizeZoomWindow()
            revealZoomTarget()
        case .close:
            closeZoomWindow()
            session.zoomWindowDidClose()
        }
    }

    /// Moves the window. One that can go no further down its page starts at the top of the next, if it is asked to.
    private func moveZoomWindow(orTurnPage: Bool = false, _ change: (inout ZoomWindow) -> Bool) {
        guard var window = zoomWindow else { return }
        zoomReachedBand = false
        if change(&window) {
            zoomWindow = window
            showZoomWindow()
        } else if orTurnPage, window.isAtPageEnd, let index = index(of: window.pageID), !isSolo, pages.indices.contains(index + 1), !pages[index + 1].isBoard {
            let size = window.rect.size
            bring(index + 1)
            placeZoomWindow(onPage: index + 1, center: CGPoint(x: window.lineStart + size.width / 2, y: size.height / 2 + window.lineHeight))
        } else {
            return
        }
        revealZoomTarget()
    }

    /// Ink that reaches the band on the right moves the window on, once the pen has rested.
    private func zoomStrokeEnded(_ canvas: PageCanvasView, before: PKDrawing?) {
        guard let window = zoomWindow, canvas.tool is PKInkingTool, let stroke = addedStroke(on: canvas, since: before) else { return }
        if window.reachesAdvanceBand(stroke.renderBounds) { zoomReachedBand = true }
        guard zoomReachedBand else { return }
        zoomAdvance?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.moveZoomWindow(orTurnPage: true) { $0.advance() } }
        zoomAdvance = work
        DispatchQueue.main.asyncAfter(deadline: .now() + ZoomWindow.rest, execute: work)
    }

    @objc private func zoomTargetPanned(_ gesture: UIPanGestureRecognizer) {
        guard var window = zoomWindow, bakedScale > 0 else { return }
        switch gesture.state {
        case .began:
            zoomAdvance?.cancel()
            zoomDragOrigin = window.rect.origin
        case .changed, .ended:
            guard let origin = zoomDragOrigin else { return }
            let moved = gesture.translation(in: contentView)
            window.move(to: CGPoint(x: origin.x + moved.x / bakedScale, y: origin.y + moved.y / bakedScale))
            zoomWindow = window
            zoomReachedBand = false
            showZoomWindow()
            if gesture.state == .ended { zoomDragOrigin = nil }
        default:
            zoomDragOrigin = nil
        }
    }

    // MARK: Replaying a recording

    /// Shows the page as it was at `time` into the recording: ink written later is faint. Nil ends the replay.
    func showReplay(_ timeline: ReplayTimeline?, at time: TimeInterval) {
        let changed = (replay == nil) != (timeline == nil)
        replay = timeline.map { ($0, time) }
        if changed {
            undoProxy.isSuspended = replay != nil || isPresenting
            if replay != nil { select(nil) }
            lockDidChange()
        }
        if usesStackCanvas {
            var changedPages: Set<UUID> = []
            for canvas in stackInkView.activeCanvases {
                guard let projection = stackInkView.projection(for: canvas) else { continue }
                for id in projection.pageOrder where stackInkView.loadedPages.contains(id) {
                    let written = replay.flatMap { $0.timeline.hasInk(onPage: id) ? $0.timeline.written(onPage: id, by: time) : nil }
                    if written != replayPages[id]?.written, document.loadedInk(id) != nil {
                        changedPages.insert(id)
                    }
                }
            }
            refreshStackCanvases(forPages: changedPages)
        } else {
            for (id, canvas) in canvases where canvas.isLoaded {
                let written = replay.flatMap { $0.timeline.hasInk(onPage: id) ? $0.timeline.written(onPage: id, by: time) : nil }
                guard written != replayPages[id]?.written, let ink = document.loadedInk(id) else { continue }
                applyingDrawing { canvas.ink = replayed(ink, on: id) }
            }
        }
        if replay == nil { replayPages = [:] }
    }

    private func replayed(_ ink: PKDrawing, on pageID: UUID?) -> PKDrawing {
        guard let pageID else { return ink }
        guard let replay, replay.timeline.hasInk(onPage: pageID) else {
            replayPages[pageID] = nil
            return ink
        }
        return replayPages[pageID, default: ReplayInk.Page(ink, order: replay.timeline.strokes(onPage: pageID))]
            .drawing(written: replay.timeline.written(onPage: pageID, by: replay.time))
    }

    /// A tap on ink written during the recording jumps the sound to when it was written.
    private func seekReplay(to point: CGPoint) {
        guard let replay, bakedScale > 0 else { return }
        let local = contentView.convert(point, from: scrollView)
        let stack = CGPoint(x: local.x / bakedScale, y: local.y / bakedScale)
        // Check the page under the tap first, then neighbouring live pages (for overhanging strokes).
        let orderedSlots = slots.values.filter { $0.card == nil }.sorted { a, b in
            a.frame.contains(local) && !b.frame.contains(local)
        }
        for slot in orderedSlots {
            guard let idx = index(of: slot.page.id) else { continue }
            let frame = layout.frames[idx]
            let onPage = CGPoint(x: stack.x - frame.minX, y: stack.y - frame.minY)
            if let ink = document.loadedInk(slot.page.id), let stroke = ReplayInk.stroke(at: onPage, in: ink),
               let time = replay.timeline.time(ofStroke: stroke, onPage: slot.page.id) {
                session.seekReplay(to: time)
                return
            }
        }
    }

    // MARK: Single flow

    func setPageFlow(_ flow: PageFlow) {
        guard flow != pageFlow else { return }
        pageFlow = flow
        reflow()
    }

    /// The layout as things stand: the open whiteboard alone, the shown page alone in single flow, or the stack.
    private func rebuildLayout() {
        if isSingle, singleID.flatMap(index(of:)) == nil, !pages.isEmpty { singleID = pages[min(max(session.currentPage, 0), pages.count - 1)].id }
        layout = PageStackLayout(pages: pages, solo: soloID.flatMap(index(of:)), single: isSingle ? singleID.flatMap(index(of:)) : nil)
    }

    /// Lays the pages out in the flow that holds now, at the page that is shown. An open whiteboard stays as it is;
    /// the stack behind it follows the flow once it closes.
    private func reflow() {
        guard lastBounds != .zero else { return rebuildLayout() }
        if isSolo { return }
        cancelEndPull()
        let page = pendingPage ?? currentPage
        if let window = zoomWindow, index(of: window.pageID) != page {
            closeZoomWindow()
            session.zoomWindowDidClose()
        }
        select(nil)
        clearInkSelection()
        rememberView()
        scrollView.setContentOffset(scrollView.contentOffset, animated: false)
        if view.window != nil { Motion.crossFade(scrollView.layer) }
        for slot in Array(slots.keys) { removeSlot(slot) }
        tearDownStackCanvases()
        singleID = pages.indices.contains(page) ? pages[page].id : nil
        rebuildLayout()
        canvasWindow = nil
        pendingPage = nil
        measure()
        bake(zoom: zoom)
        scrollToPage(page, animated: false)
        updateWindow(force: true)
        revealZoomTarget()
    }

    /// Single flow: shows a page on its own, sliding it in from the side it lies on. The page already shown goes
    /// back to its top, as a page in the stack does.
    private func turn(to index: Int, animated: Bool) {
        guard pages.indices.contains(index), let from = layout.single else { return }
        // Before the first layout the page is only noted; that layout goes to it.
        guard lastBounds != .zero else {
            singleID = pages[index].id
            return rebuildLayout()
        }
        if from == index {
            let target = clamped(CGPoint(x: scrollView.contentOffset.x, y: pageTopOffset(index)))
            let moves = Motion.slides(animated && abs(target.y - scrollView.contentOffset.y) > 0.5, fading: scrollView.layer)
            pendingPage = moves ? index : nil
            scrollView.setContentOffset(target, animated: moves)
            if !moves { updateWindow() }
            return
        }
        let slides = animated && view.window != nil
        let leaving = slides && !UIAccessibility.isReduceMotionEnabled ? scrollView.snapshotView(afterScreenUpdates: false) : nil
        if slides, leaving == nil { Motion.crossFade(scrollView.layer) }
        select(nil)
        clearInkSelection()
        scrollView.setContentOffset(scrollView.contentOffset, animated: false)
        for id in Array(slots.keys) where id != pages[index].id { removeSlot(id) }
        singleID = pages[index].id
        rebuildLayout()
        canvasWindow = nil
        pendingPage = nil
        measure()
        bake(zoom: zoom)
        scrollView.contentOffset = clamped(CGPoint(x: -scrollView.contentInset.left, y: pageTopOffset(index)))
        updateWindow(force: true)
        session.pageDidChange(index)
        if let leaving { slide(leaving, forward: index > from) }
    }

    /// The old page's picture slides off while the new page comes in behind it from the other side.
    private func slide(_ leaving: UIView, forward: Bool) {
        let width = view.bounds.width
        leaving.frame = scrollView.frame
        view.insertSubview(leaving, aboveSubview: scrollView)
        scrollView.transform = CGAffineTransform(translationX: forward ? width : -width, y: 0)
        UIView.animate(withDuration: Motion.standardDuration, delay: 0, options: [.curveEaseOut, .beginFromCurrentState]) {
            leaving.transform = CGAffineTransform(translationX: forward ? -width : width, y: 0)
            self.scrollView.transform = .identity
        } completion: { _ in
            leaving.removeFromSuperview()
        }
    }

    /// Turns to the page before or after the one shown. False at the first and last page, which only bounce.
    @discardableResult
    private func turnPage(by delta: Int) -> Bool {
        guard let shown = layout.single, pages.indices.contains(shown + delta) else { return false }
        if isPresenting {
            present(page: shown + delta)
        } else {
            turn(to: shown + delta, animated: true)
        }
        AccessibilityNotification.Announcement(String(localized: "Page \(shown + delta + 1) of \(pages.count)")).post()
        return true
    }

    /// The sides of the page the view was at when the last drag began. Within a page wider than the view a drag
    /// pans to a side first; only the next swipe, begun at that side, turns.
    private var edgesAtDragStart: (left: Bool, right: Bool) = (false, false)

    private var sideOffsets: (minX: CGFloat, maxX: CGFloat) {
        let inset = scrollView.contentInset
        let minX = -inset.left
        return (minX, max(minX, scrollView.contentSize.width + inset.right - scrollView.bounds.width))
    }

    private func noteEdges() {
        let (minX, maxX) = sideOffsets, x = scrollView.contentOffset.x
        edgesAtDragStart = (x <= minX + 1, x >= maxX - 1)
    }

    /// A swipe that ended past a side of the page the view was already at turns it: a good way past, or a flick.
    private func swipedTurn() -> Int? {
        guard layout.single != nil, !scrollView.isZooming else { return nil }
        let (minX, maxX) = sideOffsets, x = scrollView.contentOffset.x
        let over = x > maxX && edgesAtDragStart.right ? x - maxX : x < minX && edgesAtDragStart.left ? x - minX : 0
        guard over != 0 else { return nil }
        let speed = scrollView.panGestureRecognizer.velocity(in: scrollView).x
        let flick = over > 0 ? speed < -Self.turnFlick : speed > Self.turnFlick
        guard abs(over) >= Self.turnDistance || (abs(over) >= Self.turnNudge && flick) else { return nil }
        return over > 0 ? 1 : -1
    }

    private static let turnDistance: CGFloat = 60
    private static let turnNudge: CGFloat = 16
    private static let turnFlick: CGFloat = 300

    /// VoiceOver turns the page from the page itself in single flow, and adds a page from the last one.
    private func offerPageActions() {
        let turns: [UIAccessibilityCustomAction] = layout.single == nil ? [] : [
            UIAccessibilityCustomAction(name: String(localized: "Next Page")) { [weak self] _ in self?.turnPage(by: 1) ?? false },
            UIAccessibilityCustomAction(name: String(localized: "Previous Page")) { [weak self] _ in self?.turnPage(by: -1) ?? false },
        ]
        let add = UIAccessibilityCustomAction(name: String(localized: "Add Page")) { [weak self] _ in
            guard let self, canAddAtEnd else { return false }
            addPageAtEnd()
            return true
        }
        let lastID = canAddAtEnd ? pages.last?.id : nil
        for (id, slot) in slots {
            let actions = turns + (id == lastID ? [add] : [])
            let wanted = actions.isEmpty ? nil : actions, names = wanted?.map(\.name)
            if let canvas = slot.canvas, canvas.pageActions?.map(\.name) != names { canvas.pageActions = wanted }
            if let proxy = slot.inkAccessibility, proxy.pageActions?.map(\.name) != names { proxy.pageActions = wanted }
            if let card = slot.card, card.accessibilityCustomActions?.map(\.name) != names { card.accessibilityCustomActions = wanted }
        }
    }

    // MARK: Adding a page at the end

    /// Pages can be added from the pages themselves: not while they are locked or read only, or a whiteboard is open.
    private var canAddAtEnd: Bool { !isLocked && !document.isReadOnly && !isSolo && !pages.isEmpty }

    /// The pull also sits out a zoom, typing, ink being held or shaped, and every page but the last in single flow.
    /// It is off on the Mac, where a trackpad's scroll and its momentum haven't been tried with it.
    private var canPullToAdd: Bool {
        !Device.isMac && canAddAtEnd && !scrollView.isZooming && !scrollView.isZoomBouncing && textView == nil
            && lassoMoveOrigin == nil && inkShaping == nil && (layout.single.map { $0 == pages.count - 1 } ?? true)
    }

    /// Adds a page like the last one at the end and shows it, saying which page it is.
    private func addPageAtEnd() {
        session.addPageAtEnd()
        AccessibilityNotification.Announcement(String(localized: "Page \(document.pages.count) of \(document.pages.count)")).post()
    }

    /// The scroll along the way the pull goes: down the stack, or sideways past a page on its own.
    private var pullOffset: CGFloat { layout.single == nil ? scrollView.contentOffset.y : scrollView.contentOffset.x }

    /// Where that scroll is at the end of the last page.
    private var pullEnd: CGFloat {
        layout.single == nil ? max(-scrollView.contentInset.top, scrollView.contentSize.height + scrollView.contentInset.bottom - scrollView.bounds.height)
            : sideOffsets.maxX
    }

    /// The view is given the paper and scale as the drag begins, so its paper is drawn before it shows. In single
    /// flow the next page comes in from the right in every language, and so does its sheet.
    private func beginEndPull() {
        endPullLift = 0
        endPull.begin(at: pullOffset, end: pullEnd, allowed: canPullToAdd)
        guard endPull.isPulling else { return }
        endPullFalls = false
        endPullView.side = layout.single == nil ? .below : .trailing
        let direction: UISemanticContentAttribute = layout.single == nil ? .unspecified : .forceLeftToRight
        if endPullView.semanticContentAttribute != direction { endPullView.semanticContentAttribute = direction }
        endPullView.page = document.newPageAtEnd()
        endPullView.scale = effectiveScale
    }

    /// Moves and fills the view as the drag goes; nothing else is laid out.
    private func trackEndPull() {
        if endPullFalls { endPullView.frame = endPullFrame(room: pullOffset - pullEnd) }
        guard endPull.isPulling else { return }
        let offset = pullOffset, room = offset - pullEnd
        if endPull.move(to: offset) { UIImpactFeedbackGenerator(style: .light).impactOccurred() }
        guard room > 0 || !endPullView.isHidden else { return }
        endPullView.frame = endPullFrame(room: room)
        endPullView.progress = endPull.progress
        endPullView.isHidden = false
    }

    /// Under the last page and the iPhone's card, or beside the page on its own.
    private func endPullFrame(room: CGFloat) -> CGRect {
        let scale = effectiveScale
        if let single = layout.single {
            return PageEndPullGesture.frame(.trailing, page: layout.frames[single].scaled(by: scale), edge: scrollView.contentSize.width, room: room)
        }
        let card = addPageCard.isHidden ? 0 : addPageRoom
        return PageEndPullGesture.frame(.below, page: (layout.frames.last ?? .zero).scaled(by: scale), edge: scrollView.contentSize.height + card, room: room)
    }

    /// The finger lifted: armed and let go rather than flung, the page is added once the scroll has let go; otherwise
    /// the view falls back with the pages. Says whether a page is being added.
    private func finishEndPull() -> Bool {
        let pulled = endPull.isPulling
        let adds = endPull.end(velocity: endPullLift) && scrollView.panGestureRecognizer.state != .cancelled && canPullToAdd
        if pulled { settleEndPull(added: adds) }
        guard adds else { return false }
        let count = pages.count
        DispatchQueue.main.async { [weak self] in
            guard let self, pages.count == count, canAddAtEnd else { return }
            scrollView.setContentOffset(scrollView.contentOffset, animated: false)
            addPageAtEnd()
        }
        return true
    }

    private func cancelEndPull() {
        let pulled = endPull.isPulling
        endPull.cancel()
        if pulled { settleEndPull(added: false) }
        endPullFalls = false
    }

    private func settleEndPull(added: Bool) {
        guard !endPullView.isHidden else { return }
        endPullFalls = !added
        endPullView.settle(added: added) { [weak self] in
            guard let self, !endPull.isPulling else { return }
            endPullFalls = false
            endPullView.isHidden = true
        }
    }

    // MARK: Presenting

    /// While presenting, whatever writes in the editor points instead: the Pencil always, a finger when fingers draw.
    private var fingersPoint: Bool {
        switch drawingPolicy {
        case .anyInput: true
        case .pencilOnly: false
        default: !UIPencilInteraction.prefersPencilOnlyDrawing
        }
    }

    func setPresenting(_ presenting: Bool) {
        guard presenting != isPresenting else { return }
        isPresenting = presenting
        IdleTimer.shared.hold(presenting, by: self)
        laserGesture.isEnabled = presenting
        laser.clear()
        mirrored = nil
        if presenting { ExternalDisplay.shared.begin(for: self) } else { ExternalDisplay.shared.end(for: self) }
        if presenting { select(nil) }
        undoProxy.isSuspended = presenting || replay != nil
        lockDidChange()
        guard isViewLoaded, lastBounds != .zero else { return }
        if presenting {
            rememberView(evenPresenting: true)
            updateInsets()
            present(page: currentPage)
        } else {
            let page = currentPage
            updateInsets()
            if isSolo {
                placeBoard()
            } else {
                bake(zoom: stackZoom)
                scrollToPage(page, animated: false)
            }
            updateWindow(force: true)
        }
    }

    /// Shows one whole page, the way a slide is shown.
    func present(page index: Int) {
        guard pages.indices.contains(index) else { return }
        bring(index)
        pendingPage = index
        fit(.page)
    }

    func setLaserColor(_ color: LaserColor) {
        laser.color = color.uiColor
    }

    @objc private func pointLaser(_ gesture: UILongPressGestureRecognizer) {
        let point = gesture.location(in: laser)
        switch gesture.state {
        case .began:
            laser.begin(at: point)
            mirrorLaser(.began(onPresentedPage(point)))
        case .changed:
            laser.move(to: point)
            mirrorLaser(.moved(onPresentedPage(point)))
        default:
            laser.end()
            mirrorLaser(.ended)
        }
    }

    // MARK: The second screen

    private var presentedPage: Int? {
        let index = pendingPage ?? session.currentPage
        return isPresenting && pages.indices.contains(index) ? index : nil
    }

    /// A point in the laser's view as a fraction of the presented page.
    private func onPresentedPage(_ point: CGPoint) -> CGPoint {
        guard let index = presentedPage, effectiveScale > 0 else { return .zero }
        let frame = presentedFrame(index), local = contentView.convert(point, from: laser)
        return CGPoint(x: (local.x / bakedScale - frame.minX) / frame.width, y: (local.y / bakedScale - frame.minY) / frame.height)
    }

    private func mirrorLaser(_ event: LaserEvent) {
        ExternalDisplay.shared.laser(event, color: laser.color, by: self)
    }

    @objc private func secondScreenChanged() {
        mirrored = nil
        mirrorPresentation()
    }

    /// Keeps a second screen on the page being presented, and on the part of it the iPad is zoomed in on.
    private func mirrorPresentation() {
        guard let index = presentedPage, effectiveScale > 0, let pixels = ExternalDisplay.shared.pixelSize(for: self) else { return }
        let frame = presentedFrame(index), area = readableArea
        // A whiteboard is shown as the part of it that has something on it; a page with what reaches onto it from the
        // pages beside it.
        let page = layout.solo == index ? Whiteboard.piece(of: pages[index], in: frame) : PageReach.shown(pages[index], in: pages)
        let visible = CGRect(x: (scrollView.contentOffset.x + area.minX) / effectiveScale, y: (scrollView.contentOffset.y + area.minY) / effectiveScale,
                             width: area.width / effectiveScale, height: area.height / effectiveScale).intersection(frame)
        let whole = CGRect(x: 0, y: 0, width: 1, height: 1)
        ExternalDisplay.shared.setViewport(visible.isNull || visible.isEmpty ? whole : CGRect(
            x: (visible.minX - frame.minX) / frame.width, y: (visible.minY - frame.minY) / frame.height,
            width: visible.width / frame.width, height: visible.height / frame.height), by: self)
        let lifted = session.liftedTapes
        let liftedKey = page.hasItems ? page.items.filter { lifted.contains($0.id) }.map(\.id.uuidString).joined() : ""
        let even = EvenHighlights.isOn
        let key = "\(page.id)-\(page.thumbnailKey)-\(Int(pixels.width))x\(Int(pixels.height))-\(liftedKey)-\(page.inkRect)-\(even)"
        guard key != mirrored else { return }
        mirrored = key
        let assets = document.package.assetsDirectory, titles = linkTitles
        let width = PresentationStage.renderWidth(pageSize: page.size, pixels: pixels)
        let isSoloPage = layout.solo == index
        let allPages = pages
        Task { [weak self] in
            guard let self else { return }
            let own = await self.document.ink(page.id)
            let ink = isSoloPage ? own : await PageReach.ink(for: index, in: allPages, own: own) { other in
                await self.document.ink(allPages[other].id)
            }
            let image = await Task.detached(priority: .userInitiated) {
                PageRenderer.image(of: page, ink: ink, assets: assets, width: width, links: titles, lifted: lifted, evenHighlights: even)
            }.value
            guard self.mirrored == key else { return }
            ExternalDisplay.shared.show(image, pageSize: page.size, by: self)
        }
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool {
        // More fingers scroll and zoom the pages under ink that is held.
        let pair = [gestureRecognizer, other]
        if lassoMoveOrigin != nil, pair.contains(where: { $0 === lassoHolder || $0 === heldScroll }),
           pair.contains(where: { $0 === scrollView.panGestureRecognizer || $0 === scrollView.pinchGestureRecognizer || $0 === heldScroll }) { return true }
        let doubleTap = fingerTaps.first { $0.tap == .doubleTap }?.recognizer
        return [laserGesture, itemTap, itemHold, strokeHold, tapeTap, wolframTap, checkBadgeTap, checkTap, doubleTap].contains { $0 === gestureRecognizer || $0 === other }
    }

    /// Two fingers are scrolling or zooming, not pointing.
    private func dropLaser() {
        guard isPresenting, laser.isTracking else { return }
        laser.clear()
        mirrorLaser(.cleared)
        laserGesture.isEnabled = false
        laserGesture.isEnabled = true
    }

    // MARK: Tools

    /// Every canvas takes the tool in hand, the ones waiting to be reused as well.
    @objc private func toolChanged() {
        for canvas in allCanvases + pool { syncTool(canvas) }
        updateShapeOverlay()
        updateInkLasso()
        if toolbox.typesHandwriting { InkText.warmUp() }
        // Handwriting still waiting when the pen is put down, or the helper turned off, is read there and then.
        if !unreadWriting.isEmpty, !(toolbox.typesHandwriting && PencilGestures.writes(toolbox.tool)) { typeUnreadWriting() }
    }

    // MARK: UIPencilInteractionDelegate

    func pencilInteraction(_ interaction: UIPencilInteraction, didReceiveTap tap: UIPencilInteraction.Tap) {
        perform(.setting(SettingsKey.pencilDoubleTap), preferred: UIPencilInteraction.preferredTapAction, at: tap.hoverPose?.location)
    }

    func pencilInteraction(_ interaction: UIPencilInteraction, didReceiveSqueeze squeeze: UIPencilInteraction.Squeeze) {
        let action = GestureAction.setting(SettingsKey.pencilSqueeze, default: GestureAction.squeezeDefault)
        if action == .holdToErase || squeezeHold != nil { return holdSqueeze(squeeze.phase) }
        guard squeeze.phase == .ended else { return }
        perform(action, preferred: UIPencilInteraction.preferredSqueezeAction, at: squeeze.hoverPose?.location)
    }

    /// A squeeze held for the eraser: the tool to go back to, when it started, and whether the Pencil touched the page.
    private struct SqueezeHold {
        var started: CFTimeInterval
        var restore: ToolChoice?
        var touched = false
    }

    /// Shorter than this, a squeeze is a quick squeeze, which undoes; longer, it was held to erase.
    static let quickSqueeze: CFTimeInterval = 0.35
    private var squeezeHold: SqueezeHold?

    /// Hold to erase, as Notability does: the eraser while the squeeze lasts, then the tool before it again. A quick
    /// squeeze that touched nothing is Undo, as the bar's button is.
    private func holdSqueeze(_ phase: UIPencilInteraction.Phase) {
        switch phase {
        case .began:
            guard canTakeSqueeze else { return }
            let toolbox = Toolbox.shared
            squeezeHold = SqueezeHold(started: CACurrentMediaTime(), restore: toolbox.choice == .eraser ? nil : toolbox.choice)
            if toolbox.choice != .eraser { toolbox.take(.eraser) }
        case .ended, .cancelled:
            guard let hold = squeezeHold else { return }
            squeezeHold = nil
            if let restore = hold.restore, Toolbox.shared.choice == .eraser { Toolbox.shared.take(restore) }
            if phase == .ended, !hold.touched, CACurrentMediaTime() - hold.started < Self.quickSqueeze, canTakeSqueeze {
                undoProxy.undo()
            }
        default:
            break
        }
    }

    /// Where a squeeze may change the tool or undo: the pages in hand for writing, with nothing over them.
    private var canTakeSqueeze: Bool {
        guard view.window != nil, session.isActivePane(), !isModalShowing, textView == nil, !document.isReadOnly else { return false }
        return session.mode == .writing || session.mode == .focus
    }

    @objc private func scriptedSqueeze(_ gesture: UITapGestureRecognizer) {
        perform(.palette, preferred: .ignore, at: gesture.location(in: view))
    }

    // MARK: Finger taps

    /// Two and three fingers tap anywhere, but not while the Pencil writes. One finger's double-tap is only on bare
    /// paper, and only where fingers don't draw, since there it would draw two dots first.
    private func allowsFingerTap(_ tap: FingerTap, _ gesture: UIGestureRecognizer) -> Bool {
        guard tap.action() != .off, !strokeHold.pencilIsNear() else { return false }
        guard tap == .doubleTap else { return true }
        return !fingersDraw && !isLocked && cropView == nil && !isOnSelection(gesture) && item(at: gesture.location(in: scrollView)) == nil
    }

    @objc private func fingersTapped(_ gesture: UITapGestureRecognizer) {
        guard let tap = fingerTaps.first(where: { $0.recognizer === gesture })?.tap else { return }
        // The tap before a double tap doesn't open the page's card.
        pendingPageCard?.cancel()
        pendingPageCard = nil
        perform(tap.action(), preferred: .ignore, at: gesture.location(in: view))
    }

    /// A double-tap or a squeeze of the Pencil, or a tap of fingers: the action chosen in Settings, or what the
    /// system's own setting asks for. `point` is where the Pencil's tip or the fingers were over the pages, if known.
    private func perform(_ action: GestureAction, preferred: UIPencilPreferredAction, at point: CGPoint?) {
        guard view.window != nil, session.isActivePane(), !isModalShowing, textView == nil, !document.isReadOnly else { return }
        let mode = session.mode, writing = mode == .writing || mode == .focus
        switch action {
        case .off:
            break
        case .system:
            guard writing else { return }
            switch preferred {
            case .switchEraser: toolbox.switchEraser()
            case .switchPrevious: toolbox.switchPrevious()
            // The system's palettes were the tool picker's; the ink dish stands in for them.
            case .showColorPalette, .showInkAttributes, .showContextualPalette: toggleDish(at: point)
            default: break
            }
        case .eraser, .holdToErase:
            if writing { toolbox.switchEraser() }
        case .undo:
            if writing || mode == .selecting { undoProxy.undo() }
        case .redo:
            if writing || mode == .selecting { undoProxy.redo() }
        case .selectInk:
            guard writing || mode == .selecting else { return }
            session.enter(writing ? .selecting : .writing)
            AccessibilityNotification.Announcement(writing ? String(localized: "Selecting ink. Draw round ink on any page, then drag it.")
                                                           : String(localized: "Back to writing")).post()
        case .toggleTools:
            if writing { session.toggleTools() }
        case .palette:
            if writing { toggleDish(at: point) }
        case .zoomWindow:
            if writing { session.setZoomWindow(!session.isZoomWindowOpen) }
        }
    }

    /// Brings the ink dish out at the Pencil's tip, or in the middle of the pages when the tip was too far off to
    /// place; with the dish out already, puts it away.
    private func toggleDish(at point: CGPoint?) {
        if session.dish != nil { return session.dish = nil }
        session.dish = point ?? CGPoint(x: view.bounds.midX, y: view.bounds.midY)
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    // MARK: UIScrollViewDelegate

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { contentView }

    func scrollViewDidScroll(_ scrollView: UIScrollView) {
        guard !isBaking else { return }
        updateWindow()
        trackInkDrag()
        trackEndPull()
    }

    func scrollViewDidEndScrollingAnimation(_ scrollView: UIScrollView) {
        pendingPage = nil
        updateWindow()
    }

    func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
        pendingPage = nil
        noteEdges()
        beginEndPull()
        dropLaser()
        if fingersDraw { document.dismissNotices(.twoFingersScroll) }
    }

    func scrollViewWillEndDragging(_ scrollView: UIScrollView, withVelocity velocity: CGPoint, targetContentOffset: UnsafeMutablePointer<CGPoint>) {
        endPullLift = (layout.single == nil ? velocity.y : velocity.x) * 1000
    }

    func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
        if finishEndPull() { return }
        if let delta = swipedTurn() { turnPage(by: delta) }
    }

    func scrollViewWillBeginZooming(_ scrollView: UIScrollView, with view: UIView?) {
        pendingPage = nil
        cancelEndPull()
        dropLaser()
        addPageCard.isHidden = true
        if fingersDraw { document.dismissNotices(.twoFingersScroll) }
    }

    /// The zoom at which the page being read fills the width the pages have, with no margin either side, and its
    /// frame in the stack: when `zoom` is within `reach` of it above, or anywhere between it and the stack fitted with
    /// its margins below. A whiteboard has no width to fill.
    private func widthSnap(near zoom: CGFloat, reach: CGFloat = 1.3) -> (zoom: CGFloat, frame: CGRect)? {
        guard layout.solo == nil, fitScale > 0 else { return nil }
        let index = currentPage
        guard layout.frames.indices.contains(index), pages.indices.contains(index), !pages[index].isBoard else { return nil }
        let frame = layout.frames[index], width = max(view.bounds.width - trayAside * 2, view.bounds.width / 2)
        guard frame.width > 0 else { return nil }
        let target = min(width / (frame.width * fitScale), maximumZoom)
        // Anything above the stack fitted with its margins, so that a pinch let go there still shows the margins; when
        // the page is much narrower than the stack, from halfway, as the eye judges it, between the two.
        let low = target > 1 ? min(sqrt(target), max(1.005, target / reach)) : target / reach
        guard zoom >= low, zoom <= target * reach else { return nil }
        return (target, frame)
    }

    func scrollViewDidZoom(_ scrollView: UIScrollView) {
        guard !isBaking else { return }
        updateInsets()
        updateWindow()
        trackInkDrag()
    }

    func scrollViewDidEndZooming(_ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat) {
        // A pinch let go near the page's own width is carried the rest of the way, so the page fills it edge to edge.
        if !snapsToWidth, abs(scale - 1) > 0.001, let snap = widthSnap(near: effectiveScale / max(fitScale, 0.0001)) {
            snapsToWidth = true
            let ratio = snap.zoom / zoom, bounds = scrollView.bounds
            let middleY = (scrollView.contentOffset.y + bounds.height / 2) / scrollView.zoomScale
            let size = CGSize(width: bounds.width / ratio, height: bounds.height / ratio)
            scrollView.zoom(to: CGRect(x: snap.frame.midX * bakedScale - size.width / 2, y: middleY - size.height / 2,
                                       width: size.width, height: size.height), animated: true)
            // The animation ends with another call here, which settles it; should it not, nothing is left half done.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in
                guard let self, self.snapsToWidth, !scrollView.isZooming, !scrollView.isZoomBouncing else { return }
                self.scrollViewDidEndZooming(scrollView, with: view, atScale: scrollView.zoomScale)
            }
            return
        }
        let snapped = snapsToWidth ? widthSnap(near: effectiveScale / max(fitScale, 0.0001), reach: .infinity) : nil
        snapsToWidth = false
        let before = effectiveScale
        let offset = scrollView.contentOffset
        let inset = scrollView.contentInset
        catchUpWithWidth()
        bake(zoom: snapped?.zoom ?? before / fitScale)
        let ratio = bakedScale / before
        var settled = CGPoint(x: (offset.x + inset.left) * ratio - scrollView.contentInset.left,
                              y: (offset.y + inset.top) * ratio - scrollView.contentInset.top)
        if let snapped { settled.x = snapped.frame.midX * bakedScale - scrollView.bounds.width / 2 }
        scrollView.contentOffset = clamped(settled)
        updateWindow(force: true)
        trackInkDrag()
    }
}
