import AppKit
import CapacityNotchCore
import Combine
import CoreGraphics
import os
import SwiftUI

@MainActor
final class NotchPanelController: NSWindowController, NSWindowDelegate {
    private let store: CapacityNotchStore
    private let music: MusicReader
    private let teleprompter: TeleprompterController
    private let shelf: ShelfController
    private let calendar: CalendarReader
    private let translator: TranslatorController?
    private let pages = SurfacePages()
    private let pointer = SurfacePointer()
    private var scrollMonitor: Any?
    private var keyMonitor: Any?
    private var swipe: CGFloat = 0
    private var swipeScrollsShelf = false
    private let connect: (Provider) -> Void
    private let refresh: (Provider) -> Void
    private let openProviderSettings: () -> Void
    private let metrics = SurfaceMetrics()
    private let shape = SurfaceShape()
    private var observers: Set<AnyCancellable> = []
    private var pointerTimer: Timer?
    private var presentTicks = 0
    /// The pointer is approaching the closed surface, which rises to meet it.
    private var pointerNear = false
    private var absentTicks = 0
    /// The drag pasteboard as it stood while no button was held, so a drag
    /// that starts is told from one that ended long ago.
    private var dragCountAtRest = NSPasteboard(name: .drag).changeCount
    /// When the button was let go during a drop, before the drop arrived.
    private var dragReleasedAt: Date?
    /// A file being carried over the surface: the page it showed before the
    /// Shelf took over, whether it was closed then, and whether the file was
    /// dropped — not dropped, it goes back as it was.
    private var fileDrop: (page: SurfacePage, opened: Bool, dropped: Bool)?

    private static let pointerInterval: TimeInterval = 0.1
    /// A pointer passing over the strip on its way somewhere else has not
    /// asked for anything. It must settle for this long before the surface
    /// opens.
    private static let presentTicksBeforeOpen = 3
    /// And a pointer that leaves for an instant has not left.
    private static let absentTicksBeforeClose = 2
    /// Opened by two taps, the surface stays this long for a glance, then
    /// closes unless the pointer has come onto it.
    private static let peekDuration: TimeInterval = 4
    /// Until when a surface opened for a glance holds open by itself.
    private var peekUntil: Date?

    init(
        store: CapacityNotchStore,
        music: MusicReader,
        teleprompter: TeleprompterController,
        shelf: ShelfController,
        calendar: CalendarReader,
        translator: TranslatorController? = nil,
        connect: @escaping (Provider) -> Void,
        refresh: @escaping (Provider) -> Void,
        openProviderSettings: @escaping () -> Void
    ) {
        self.store = store
        self.music = music
        self.teleprompter = teleprompter
        self.shelf = shelf
        self.calendar = calendar
        self.translator = translator
        self.connect = connect
        self.refresh = refresh
        self.openProviderSettings = openProviderSettings

        let panel = Self.makePanel()
        let root = NotchRootView(
            store: store,
            metrics: metrics,
            music: music,
            teleprompter: teleprompter,
            shelf: shelf,
            calendar: calendar,
            translator: translator,
            pages: pages,
            shape: shape,
            pointer: pointer,
            connect: connect,
            refresh: refresh,
            openProviderSettings: openProviderSettings
        )
        let host = SurfaceHostingView(rootView: FollowsLanguage { root })
        // The panel alone decides the window's size. As the window's content
        // view, a hosting view resizes the window itself to follow a SwiftUI
        // animation (`updateAnimatedWindowSize`) — with the shape on a spring
        // and the panel setting the frame too, the two fought until AppKit
        // gave up on the constraint pass and ended the application. Inside a
        // plain container it only fills what it is given.
        host.sizingOptions = []
        host.autoresizingMask = [.width, .height]
        let container = SurfaceDropView()
        container.addSubview(host)
        panel.contentView = container
        host.frame = container.bounds

        super.init(window: panel)

        // Files held over the surface, closed or open: the Shelf takes them.
        container.accepts = { [weak self] point in
            guard let self, self.shelf.isEnabled, let panel = self.window else { return false }
            return self.surfaceRegionContains(panel.convertPoint(toScreen: point))
        }
        // A drag that arrives straight over the surface opens the Shelf as
        // one carried near it does. Its end is the panel's to settle: the
        // drop, if there is one, comes after.
        container.targeted = { [weak self] targeted in
            if targeted { self?.beginFileDrop() }
        }
        // Kapa watches the file: where it is, in the surface's coordinates.
        container.moved = { [weak host] point in
            KapaDrag.shared.point = point.flatMap { host?.convert($0, from: nil) }
        }
        container.willDrop = { [weak self] in
            guard let self else { return }
            self.fileDrop?.dropped = true
            Sounds.shared.play(.shelfTook)
            self.shelf.swallow()
            self.shelf.isDropTargeted = false
            self.shelf.isDropNear = false
        }
        container.drop = { [weak self] urls in
            guard let self else { return }
            self.shelf.add(urls)
            self.showDropped()
        }
        container.dropImage = { [weak self] name, data in
            guard let self else { return }
            self.shelf.addInMemory(named: name, data: data)
            self.showDropped()
        }

        panel.delegate = self
        panel.dismiss = { [weak self] in self?.store.dismiss() }
        setSharingAllowed(Self.storedSharingAllowed())

        // `@Published` announces a change before it lands, and the panel
        // measures live SwiftUI content. Measuring on that announcement would
        // lay out the layout being left behind at the size of the one
        // arriving. Taking the next turn of the run loop lets the content
        // become what it is about to be before the window is sized to it.
        store.$presentation
            .receive(on: DispatchQueue.main)
            .sink { [weak self] presentation in
                self?.positionPanel(for: presentation, animated: self?.window?.isVisible == true)
            }
            .store(in: &observers)

        // Capacity arriving while the surface is open makes the column taller
        // or shorter. The window has to follow, or it clips what it shows.
        store.$snapshots
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self, self.store.presentation == .expanded else { return }
                self.positionPanel(for: .expanded, animated: true)
            }
            .store(in: &observers)

        // A display arriving, leaving, or changing resolution changes the
        // strip the surface belongs in. Measuring once at launch left it the
        // wrong height on the next screen, and could leave it off-screen
        // altogether.
        NotificationCenter.default
            .publisher(for: NSApplication.didChangeScreenParametersNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.followDisplays() }
            .store(in: &observers)

        // A track starting or ending grows or shrinks the closed strip by its
        // music row; the window follows so the row is neither clipped nor
        // floating in an empty band.
        music.$shown
            .map { $0 != nil }
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self, self.store.presentation == .compact else { return }
                self.positionPanel(for: .compact, animated: self.window?.isVisible == true)
            }
            .store(in: &observers)

        // An event about to start adds its row under the strip, and takes
        // it away once it has begun; the window follows, as for music.
        calendar.$rowEvent
            .map { $0 != nil }
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self, self.store.presentation == .compact else { return }
                self.positionPanel(for: .compact, animated: self.window?.isVisible == true)
            }
            .store(in: &observers)

        // The Teleprompter Row coming or going, or changing its text size,
        // resizes the closed surface; while it shows, the surface is kept out
        // of screen capture whatever the switch says.
        Publishers.CombineLatest3(
            teleprompter.$playback.map(\.isShowing).removeDuplicates(),
            teleprompter.$textSize.removeDuplicates(),
            teleprompter.$isEnabled.removeDuplicates()
        )
        .receive(on: DispatchQueue.main)
        .sink { [weak self] _ in
            guard let self else { return }
            self.applySharing()
            guard self.store.presentation == .compact else { return }
            self.positionPanel(for: .compact, animated: self.window?.isVisible == true)
        }
        .store(in: &observers)

        // While the Shelf holds a Clipping the surface is kept out of screen
        // capture, whatever the switch says (ADR 0005).
        shelf.$clippings
            .map(\.items.isEmpty)
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.applySharing() }
            .store(in: &observers)

        // Which pages there are: a Module switched on or off. The music page
        // stands while its Module is on, playing or not, so the surface keeps
        // its height and its pages as tracks come and go.
        // The calendar's page stands while it is on and allowed to read.
        Publishers.CombineLatest4(
            music.$isOn.removeDuplicates(),
            teleprompter.$isEnabled.removeDuplicates(),
            shelf.$isEnabled.removeDuplicates(),
            // Four at most to combine: the calendar and the translator ride as one.
            Publishers.CombineLatest(
                Publishers.CombineLatest(calendar.$isEnabled, calendar.$access).map { $0 && $1 == .granted }.removeDuplicates(),
                translator?.$isEnabled.removeDuplicates().eraseToAnyPublisher() ?? Just(false).eraseToAnyPublisher()
            )
        )
        .sink { [weak self] music, teleprompter, shelf, later in
            let (calendar, translator) = later
            self?.pages.setAvailable(SurfacePageOrder.pages(music: music, teleprompter: teleprompter, shelf: shelf, calendar: calendar, translator: translator))
        }
        .store(in: &observers)

        // Open, the page shown decides the height, and a page arriving or
        // going changes the dots.
        Publishers.CombineLatest(pages.$available, pages.$selected)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self, self.store.presentation == .expanded else { return }
                self.positionPanel(for: .expanded, animated: true)
            }
            .store(in: &observers)

        watchPageGestures()

        // macOS hides the surface as a Space starts to slide, and tells the
        // Space has changed only once the slide is over (measured on macOS
        // 27.0): asked then, the music row folds away just as the surface
        // comes back, in plain sight. Hidden is the first sign, so the
        // question is asked from there, while nobody can see the answer.
        NotificationCenter.default
            .publisher(for: NSWindow.didChangeOcclusionStateNotification)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] note in
                guard let self, let panel = self.window, note.object as? NSWindow === panel,
                      !panel.occlusionState.contains(.visible) else { return }
                self.metrics.checkFullscreenAsItSettles()
            }
            .store(in: &observers)

        metrics.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                self.positionPanel(for: self.store.presentation, animated: false)
            }
            .store(in: &observers)

        // A pinned surface has to be able to hear Escape and notice a click
        // elsewhere, and a borderless panel hears neither until it is key.
        store.$isPinned
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] pinned in
                guard let self, self.window?.isVisible == true else { return }
                if pinned { self.takeKey() } else { self.window?.resignKey() }
            }
            .store(in: &observers)

        // Closed, the Translator lets go of a selection nobody acted on.
        store.$presentation
            .removeDuplicates()
            .filter { $0 == .compact }
            .sink { [weak self] _ in self?.translator?.surfaceClosed() }
            .store(in: &observers)

        positionPanel(for: store.presentation, animated: false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    // MARK: - Showing and hiding

    func show() {
        positionPanel(for: store.presentation, animated: false)
        window?.orderFrontRegardless()
        startPointerTracking()
        dumpMetricsIfAsked()
        swipeIfAsked()
    }

    /// Ends a swipe whose lift never arrived; see `settleIfTheSwipeGoesQuiet`.
    private var swipeQuiet: Task<Void, Never>?

    /// Open for `swipeIfAsked`, whatever the pointer does.
    private var heldOpenForTest = false

    /// Opens the surface and turns its pages as a two-finger swipe does,
    /// back and forth, so a turn can be recorded and looked at frame by frame
    /// without a trackpad (`CAPACITY_NOTCH_SWIPE_TEST=<seconds>`).
    private func swipeIfAsked() {
        guard let seconds = ProcessInfo.processInfo.environment["CAPACITY_NOTCH_SWIPE_TEST"].flatMap(Double.init) else { return }
        // Open without a pin: a pin takes the keyboard, and losing it to the
        // application in front would close the surface at once.
        heldOpenForTest = true
        store.expand()
        Task { @MainActor [weak self] in
            let until = Date().addingTimeInterval(seconds)
            var direction: CGFloat = -1
            try? await Task.sleep(for: .seconds(1))
            while let self, Date() < until {
                let available = self.pages.available
                if let index = available.firstIndex(of: self.pages.selected) {
                    if index == available.count - 1 { direction = 1 }
                    if index == 0 { direction = -1 }
                }
                // Fingers travel 160 points in a quarter of a second, as a
                // brisk swipe does, a frame at a time, and lift.
                for step in 1 ... 15 {
                    self.pages.follow(direction * CGFloat(step) * 160 / 15)
                    try? await Task.sleep(for: .milliseconds(16))
                }
                self.pages.settle(direction * 160)
                try? await Task.sleep(for: .seconds(0.9))
            }
            NSApplication.shared.terminate(nil)
        }
    }

    /// Prints what the surface actually measures, so its size can be compared
    /// with the drawing without anyone squinting at a screenshot.
    private func dumpMetricsIfAsked() {
        guard ProcessInfo.processInfo.environment["CAPACITY_NOTCH_DUMP_METRICS"] == "1" else {
            return
        }

        let width = metrics.geometry.surfaceWidth()

        func height(of view: NSView) -> CGFloat {
            view.frame = NSRect(x: 0, y: 0, width: width, height: 0)
            view.layoutSubtreeIfNeeded()
            return view.fittingSize.height
        }

        let column = height(of: NSHostingView(
            rootView: SurfaceColumn(
                snapshots: store.snapshots,
                geometry: metrics.geometry,
                now: Date(),
                isExpanded: true,
                connect: { _ in },
                refresh: { _ in },
                toggle: {}
            )
        ))
        let detail = height(of: NSHostingView(
            rootView: DetailCapacityView(
                snapshots: store.snapshots,
                now: Date(),
                connect: { _ in },
                refresh: { _ in }
            )
        ))

        let sample = CapacitySnapshot(
            provider: .codex,
            capturedAt: Date(),
            windows: [
                QuotaWindow(id: "a", label: "5 hour", durationMinutes: 300,
                            usedFraction: 0.96, resetsAt: Date().addingTimeInterval(2160)),
                QuotaWindow(id: "b", label: "Weekly", durationMinutes: 10_080,
                            usedFraction: 0.31, resetsAt: Date().addingTimeInterval(187_200)),
            ],
            connectionState: .fresh
        )
        let card = NSHostingView(
            rootView: ProviderCard(snapshot: sample, now: Date(), connect: {}, refresh: {})
        )
        card.frame = NSRect(x: 0, y: 0, width: 256, height: 0)
        card.layoutSubtreeIfNeeded()

        FileHandle.standardError.write(Data(
            "metrics: strip=\(metrics.geometry.menuBarHeight) card=\(card.fittingSize.height) detail=\(detail) column=\(column) width=\(width)\n".utf8
        ))
        // Nothing connected: the three marks and the button to Settings.
        let disconnected = height(of: NSHostingView(
            rootView: SurfaceColumn(
                snapshots: UnreadCapacity.snapshots(),
                geometry: metrics.geometry,
                now: Date(),
                isExpanded: true,
                connect: { _ in },
                refresh: { _ in },
                toggle: {}
            )
        ))
        FileHandle.standardError.write(Data("disconnected: column=\(disconnected)\n".utf8))

        // The Music Module, measured against the drawing: the row under the
        // closed strip, the expanded page, and the open surface showing it.
        let track = NowPlaying(
            title: "Mad Technology", artist: "CZARFACE, Frankie Pulitzer, Method Man",
            player: "com.google.Chrome", isPlaying: true, duration: 224, elapsed: 46,
            elapsedAt: Date(), rate: 1
        )
        let row = NSHostingView(
            rootView: CompactMusicRow(track: track, width: metrics.geometry.compactWidth(), send: { _ in })
        )
        let page = height(of: NSHostingView(rootView: MusicPage(track: track, now: Date(), send: { _ in })))
        let playingColumn = height(of: NSHostingView(
            rootView: SurfaceColumn(
                snapshots: store.snapshots,
                geometry: metrics.geometry,
                now: Date(),
                isExpanded: true,
                loaded: track,
                page: .music,
                connect: { _ in },
                refresh: { _ in },
                toggle: {}
            )
        ))
        let idle = height(of: NSHostingView(rootView: MusicIdlePage(remembered: nil)))
        FileHandle.standardError.write(Data(
            "music: idle=\(idle) row=\(row.fittingSize.height) page=\(page) open=\(playingColumn) closed=\(metrics.geometry.menuBarHeight + row.fittingSize.height)\n".utf8
        ))

        // Pictures of both, to hold against the drawing, when asked for.
        if let folder = ProcessInfo.processInfo.environment["CAPACITY_NOTCH_DUMP_PICTURES"] {
            func picture(_ view: some View, width: CGFloat, named name: String) {
                let host = NSHostingView(rootView: view.background(Color.black))
                host.frame = NSRect(x: 0, y: 0, width: width, height: 0)
                host.layoutSubtreeIfNeeded()
                host.frame.size = host.fittingSize
                guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
                host.cacheDisplay(in: host.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?
                    .write(to: URL(fileURLWithPath: folder).appendingPathComponent(name))
            }
            let geometry = metrics.geometry
            // The shape itself, shoulders and all, over a menu bar, at both
            // scalings a MacBook Pro draws its notch at.
            for (name, notch, bar) in [("shape-default", CGFloat(185), CGFloat(32)), ("shape-more-space", 220, 38)] {
                let drawn = NotchGeometry(menuBarHeight: bar, notchWidth: notch)
                let full = [sample, CapacitySnapshot(provider: .claudeCode, capturedAt: Date(), windows: sample.windows, connectionState: .fresh)]
                for (state, expanded) in [("compact", false), ("expanded", true)] {
                    let width = expanded ? drawn.surfaceWidth() : drawn.compactWidth()
                    let height = expanded ? drawn.openHeight : bar
                    let outline = NotchOutline(size: CGSize(width: width, height: height), radius: expanded ? 38 : 22)
                    picture(
                        ZStack(alignment: .top) {
                            Color(white: 0.63)
                            Rectangle().fill(Color(white: 0.56)).frame(height: bar)
                            outline.fill(Color.black)
                            SurfaceColumn(snapshots: full, geometry: drawn, now: Date(), isExpanded: expanded,
                                          connect: { _ in }, refresh: { _ in }, toggle: {})
                                .frame(width: drawn.surfaceWidth(), height: height, alignment: .top)
                                .clipShape(outline)
                        }
                        .frame(width: drawn.surfaceWidth() + 60, height: height + 30),
                        width: drawn.surfaceWidth() + 60, named: "\(name)-\(state).png"
                    )
                }
            }
            // A card with windows in it, which a fresh launch has not read yet.
            picture(ProviderCard(snapshot: sample, now: Date(), connect: {}, refresh: {}), width: 256, named: "card.png")
            drawShelf(into: folder, sample: [sample, CapacitySnapshot(provider: .claudeCode, capturedAt: Date(), windows: sample.windows, connectionState: .fresh)])
            CalendarPictures.draw(into: folder, geometry: geometry, snapshots: [sample, CapacitySnapshot(provider: .claudeCode, capturedAt: Date(), windows: sample.windows, connectionState: .fresh)])
            // The gauge states of "Limits — C": stale beside connecting, and a
            // window used up beside a Provider that cannot be read.
            let stale = CapacitySnapshot(provider: .codex, capturedAt: Date(), windows: sample.windows, connectionState: .stale)
            let connecting = CapacitySnapshot(provider: .claudeCode, capturedAt: Date(), windows: [], connectionState: .connecting)
            let exhausted = CapacitySnapshot(
                provider: .codex, capturedAt: Date(),
                windows: [
                    QuotaWindow(id: "a", label: "5 hour", durationMinutes: 300, usedFraction: 1, resetsAt: Date().addingTimeInterval(2160)),
                    QuotaWindow(id: "b", label: "Weekly", durationMinutes: 10_080, usedFraction: 0.6, resetsAt: Date().addingTimeInterval(187_200)),
                ],
                connectionState: .fresh
            )
            let unreadable = CapacitySnapshot.disconnected(provider: .claudeCode, capturedAt: Date(), reason: .claudeStatusLineUnavailable)
            for (pair, name) in [([stale, connecting], "expanded-stale-connecting.png"), ([exhausted, unreadable], "expanded-exhausted-no-data.png")] {
                picture(
                    SurfaceColumn(snapshots: pair, geometry: geometry, now: Date(), isExpanded: true,
                                  connect: { _ in }, refresh: { _ in }, toggle: {}),
                    width: geometry.surfaceWidth(), named: name
                )
            }
            // OpenCode beside Codex, alone, and with its month used up:
            // "Limits — C · OpenCode + Codex", "· OpenCode alone".
            let openCodeWindows = [
                QuotaWindow(id: "opencode-five-hour", label: "5 hour", durationMinutes: 300, usedFraction: 0.12, resetsAt: Date().addingTimeInterval(11_000)),
                QuotaWindow(id: "opencode-weekly", label: "Weekly", durationMinutes: 10_080, usedFraction: 0.39, resetsAt: Date().addingTimeInterval(300_000)),
            ]
            let openCodeReading = CapacitySnapshot(provider: .openCode, capturedAt: Date(), windows: openCodeWindows, connectionState: .fresh)
            let monthGone = CapacitySnapshot(
                provider: .openCode, capturedAt: Date(), windows: openCodeWindows, connectionState: .fresh,
                statusReason: .openCodeMonthlyLimitReached(until: Date().addingTimeInterval(2_500_000))
            )
            let openCodeOff = [UnreadCapacity.snapshot(for: .claudeCode)]
            for (shown, name) in [
                ([sample, openCodeReading] + openCodeOff, "expanded-opencode-codex.png"),
                ([UnreadCapacity.snapshot(for: .codex), openCodeReading] + openCodeOff, "expanded-opencode-alone.png"),
                ([sample, monthGone] + openCodeOff, "expanded-opencode-month.png"),
                ([UnreadCapacity.snapshot(for: .codex), monthGone] + openCodeOff, "expanded-opencode-month-alone.png"),
            ] {
                picture(
                    SurfaceColumn(snapshots: shown, geometry: geometry, now: Date(), isExpanded: true,
                                  connect: { _ in }, refresh: { _ in }, toggle: {}),
                    width: geometry.surfaceWidth(), named: name
                )
            }
            // One Provider on, the other off: "Notch — Compact/Expanded — One provider".
            let one = [
                UnreadCapacity.snapshot(for: .codex),
                CapacitySnapshot(provider: .claudeCode, capturedAt: Date(), windows: sample.windows, connectionState: .fresh),
            ]
            picture(
                SurfaceColumn(snapshots: one, geometry: geometry, now: Date(), isExpanded: false,
                              connect: { _ in }, refresh: { _ in }, toggle: {})
                    .frame(height: geometry.menuBarHeight, alignment: .top).clipped(),
                width: geometry.surfaceWidth(), named: "compact-one-provider.png"
            )
            picture(
                SurfaceColumn(snapshots: one, geometry: geometry, now: Date(), isExpanded: true,
                              connect: { _ in }, refresh: { _ in }, toggle: {}),
                width: geometry.surfaceWidth(), named: "expanded-one-provider.png"
            )
            picture(
                SurfaceColumn(snapshots: [sample, one[1]], geometry: geometry, now: Date(), isExpanded: false,
                              connect: { _ in }, refresh: { _ in }, toggle: {})
                    .frame(height: geometry.menuBarHeight, alignment: .top).clipped(),
                width: geometry.surfaceWidth(), named: "compact-two-providers.png"
            )
            picture(
                VStack(spacing: 0) {
                    SurfaceColumn(
                        snapshots: store.snapshots, geometry: geometry, now: Date(),
                        isExpanded: false, playing: track, connect: { _ in }, refresh: { _ in }, toggle: {}
                    )
                    .frame(height: geometry.menuBarHeight + MusicType.rowHeight, alignment: .top)
                    .clipped()
                },
                width: geometry.surfaceWidth(), named: "compact-playing.png"
            )
            picture(
                SurfaceColumn(
                    snapshots: store.snapshots, geometry: geometry, now: Date(),
                    isExpanded: true, loaded: track, page: .music,
                    connect: { _ in }, refresh: { _ in }, toggle: {}
                ),
                width: geometry.surfaceWidth(), named: "expanded-playing.png"
            )
            // Nothing loaded: the last track, and before anything has played.
            let gone = RememberedTrack(track: track, endedAt: Date())
            for (remembered, name) in [(Optional(gone), "expanded-music-last.png"), (nil, "expanded-music-none.png")] {
                picture(
                    SurfaceColumn(
                        snapshots: store.snapshots, geometry: geometry, now: Date(),
                        isExpanded: true, musicOn: true, remembered: remembered, page: .music,
                        connect: { _ in }, refresh: { _ in }, toggle: {}
                    ),
                    width: geometry.surfaceWidth(), named: name
                )
            }
            picture(
                SurfaceColumn(
                    snapshots: store.snapshots, geometry: geometry, now: Date(),
                    isExpanded: true, loaded: track, page: .capacity,
                    connect: { _ in }, refresh: { _ in }, toggle: {}
                ),
                width: geometry.surfaceWidth(), named: "expanded.png"
            )
            picture(
                SurfaceColumn(
                    snapshots: UnreadCapacity.snapshots(), geometry: geometry, now: Date(),
                    isExpanded: true, loaded: track, page: .capacity,
                    connect: { _ in }, refresh: { _ in }, toggle: {}
                ),
                width: geometry.surfaceWidth(), named: "disconnected.png"
            )
            picture(
                SurfaceColumn(
                    snapshots: store.snapshots, geometry: geometry, now: Date(),
                    isExpanded: false, connect: { _ in }, refresh: { _ in }, toggle: {}
                )
                .frame(height: geometry.menuBarHeight, alignment: .top)
                .clipped(),
                width: geometry.surfaceWidth(), named: "compact.png"
            )
        }

        // Measured and drawn: the run is done. Left running, each run stayed
        // on screen as one more notch beside the real one.
        NSApplication.shared.terminate(nil)
    }

    /// The Teleprompter's closed row and open page, drawn from `standIn` into
    /// `folder`, with their heights. The row is Core Animation, so it is
    /// rendered from the layer tree rather than drawn.
    /// The Shelf against Paper "Notch — … — Shelf", "— Shelf empty",
    /// "— Dropping on the Shelf" and "Notch — Page switcher — States", from a
    /// stand-in holding sample files made for the purpose — never the
    /// person's own Shelf.
    private func drawShelf(into folder: String, sample: [CapacitySnapshot]) {
        let suite = "capacity-notch-shelf-dump-\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else { return }
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }
        let demo = Preferences(defaults: defaults)
        let standIn = ShelfController(preferences: demo)
        standIn.setEnabled(true)
        let geometry = metrics.geometry
        let width = geometry.surfaceWidth()

        func settle() { RunLoop.current.run(until: Date().addingTimeInterval(0.3)) }
        /// Measured as well as drawn, so each tab can be held to 210.
        var heights: [String] = []
        func picture(_ view: some View, height: CGFloat? = nil, named name: String) {
            let host = NSHostingView(rootView: view.coordinateSpace(name: SurfacePointer.space).background(Color.black))
            host.frame = NSRect(x: 0, y: 0, width: width, height: 0)
            host.layoutSubtreeIfNeeded()
            host.frame.size = height.map { NSSize(width: width, height: $0) } ?? host.fittingSize
            heights.append("\((name as NSString).deletingPathExtension)=\(host.frame.height)")
            // Hover reads frames measured on the way in; one more turn lets them land.
            settle()
            host.layoutSubtreeIfNeeded()
            guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { return }
            host.cacheDisplay(in: host.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?
                .write(to: URL(fileURLWithPath: folder).appendingPathComponent(name))
        }
        func column(pointer: SurfacePointer = SurfacePointer(), expanded: Bool = true, buttons: Bool = false) -> some View {
            SurfaceColumn(
                snapshots: sample, geometry: geometry, now: Date(), isExpanded: expanded,
                teleprompter: teleprompter, shelf: standIn, pointer: pointer,
                page: .shelf, controlsShown: buttons, connect: { _ in }, refresh: { _ in }, toggle: {}
            )
        }

        picture(column(), named: "shelf-empty.png")
        // The other two tabs, empty: Screenshots with its intake off, then
        // on; Clipboard, which says how to turn text intake on.
        standIn.tab = .screenshots
        picture(column(), named: "shelf-screenshots-off.png")
        standIn.setTakesClipboardImages(true)
        picture(column(), named: "shelf-screenshots-empty.png")
        standIn.setTakesClipboardImages(false)
        standIn.tab = .clipboard
        picture(column(), named: "shelf-clipboard-empty.png")
        standIn.tab = .files

        let files = FileManager.default.temporaryDirectory.appendingPathComponent("capacity-notch-shelf-sample")
        try? FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
        let names = ["Договор.docx", "Демо для команды.key", "CapacityNotch-0.2.8.zip", "Снимок экрана 12.41.png", "Отчёт за сентябрь.pdf"]
        for name in names {
            let url = files.appendingPathComponent(name)
            if name.hasSuffix(".png") {
                let image = NSImage(size: NSSize(width: 112, height: 76), flipped: false) { rect in
                    NSGradient(colors: [NSColor(red: 0.17, green: 0.24, blue: 0.34, alpha: 1), NSColor(red: 0.56, green: 0.69, blue: 0.8, alpha: 1)])?
                        .draw(in: rect, angle: 45)
                    return true
                }
                if let tiff = image.tiffRepresentation, let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) {
                    try? png.write(to: url)
                }
            } else {
                try? Data("sample".utf8).write(to: url)
            }
        }
        standIn.add(names.map { files.appendingPathComponent($0) })
        // One file moved away since it was set down.
        try? FileManager.default.removeItem(at: files.appendingPathComponent("Договор.docx"))
        standIn.refreshAvailability()
        RunLoop.current.run(until: Date().addingTimeInterval(1.5))

        picture(column(), named: "shelf.png")
        // A copied screenshot under its own tab; the files wait under theirs.
        if let png = NSImage(size: NSSize(width: 112, height: 76), flipped: false, drawingHandler: { rect in
            NSColor(red: 0.3, green: 0.4, blue: 0.5, alpha: 1).setFill()
            rect.fill()
            return true
        }).tiffRepresentation.flatMap({ NSBitmapImageRep(data: $0)?.representation(using: .png, properties: [:]) }) {
            standIn.addInMemory(named: ScreenshotClipboard.name(at: Date()), data: png, to: .screenshots)
        }
        standIn.tab = .screenshots
        picture(column(), named: "shelf-screenshots.png")
        // The Clipboard tab, on, empty and then holding Clippings.
        standIn.setKeepsText(true)
        standIn.tab = .clipboard
        picture(column(), named: "shelf-clipboard-on-empty.png")
        for (text, minutes) in [
            ("ssh deploy@example.com -p 2222", 42.0),
            ("Встреча перенесена на четверг, 15:00. Ссылка та же, повестка в документе.", 18),
            ("https://github.com/anomalyco/opencode/pull/16513", 3),
        ] {
            standIn.keepClipping(text, at: Date().addingTimeInterval(-minutes * 60))
        }
        picture(column(), named: "shelf-clipboard.png")
        standIn.tab = .files
        FileHandle.standardError.write(Data("shelf: \(heights.joined(separator: " "))\n".utf8))
        // The pointer on the first tile, then over the switcher.
        let onTile = SurfacePointer()
        onTile.location = CGPoint(x: 60, y: 38 + 60)
        picture(column(pointer: onTile), named: "shelf-hover-tile.png")
        let tall = NSHostingView(rootView: column())
        tall.frame = NSRect(x: 0, y: 0, width: width, height: 0)
        tall.layoutSubtreeIfNeeded()
        let bottom = tall.fittingSize.height
        let near = SurfacePointer()
        near.location = CGPoint(x: width / 2 - 90, y: bottom - 14)
        picture(column(pointer: near, buttons: true), named: "switcher-near.png")
        let onButton = SurfacePointer()
        // The first of the buttons, which stand 14 points lower than the dots.
        onButton.location = CGPoint(x: width / 2 - 13, y: bottom + PageSwitcher.growth - 19)
        picture(column(pointer: onButton, buttons: true), named: "switcher-hover.png")

        // A file carried over the surface: the Shelf's drop area in place of
        // its tiles, and close up, with the words gone and Kapa grown.
        standIn.isDropTargeted = true
        picture(column(), named: "shelf-dropping.png")
        standIn.isDropNear = true
        picture(column(), named: "shelf-dropping-near.png")
        standIn.isDropNear = false
        standIn.isDropTargeted = false
        try? FileManager.default.removeItem(at: files)
    }

    func drawTeleprompter(_ standIn: TeleprompterController, to folder: String) {
        let geometry = metrics.geometry
        ScriptScrollView.drawnForPictures = true
        defer { ScriptScrollView.drawnForPictures = false }
        func picture(_ view: some View, named name: String) -> CGFloat {
            let host = NSHostingView(rootView: view.background(Color.black))
            host.frame = NSRect(x: 0, y: 0, width: geometry.surfaceWidth(), height: 0)
            host.layoutSubtreeIfNeeded()
            host.frame.size = host.fittingSize
            // Out of a window a hosted AppKit view's layer hangs from nothing,
            // and the render cannot reach it.
            // Inside a plain container, never as the content view (see init).
            let window = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: false)
            let container = NSView(frame: host.frame)
            container.addSubview(host)
            window.contentView = container
            host.layoutSubtreeIfNeeded()
            host.layer?.displayIfNeeded()
            let scale: CGFloat = 2
            let size = host.bounds.size
            guard let context = CGContext(
                data: nil, width: Int(size.width * scale), height: Int(size.height * scale),
                bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ) else { return size.height }
            // Layers draw with the origin at the top; the context has it at
            // the bottom.
            context.translateBy(x: 0, y: size.height * scale)
            context.scaleBy(x: scale, y: -scale)
            host.layer?.render(in: context)
            // SwiftUI keeps a hosted AppKit view's layer out of its own tree,
            // so the Script's lines are drawn on top, where the row stands.
            func scrolls(in view: NSView) -> [ScriptScrollView] {
                (view as? ScriptScrollView).map { [$0] } ?? view.subviews.flatMap(scrolls)
            }
            func shown(_ view: NSView?) -> Bool {
                guard let view else { return true }
                return !view.isHidden && view.alphaValue > 0 && shown(view.superview)
            }
            for scroll in scrolls(in: host) where shown(scroll) {
                let frame = scroll.convert(scroll.bounds, to: host)
                context.saveGState()
                context.translateBy(x: frame.minX, y: frame.minY)
                scroll.layer?.render(in: context)
                context.restoreGState()
            }
            if let image = context.makeImage() {
                let rep = NSBitmapImageRep(cgImage: image)
                try? rep.representation(using: .png, properties: [:])?
                    .write(to: URL(fileURLWithPath: folder).appendingPathComponent(name))
            }
            return size.height
        }
        let closed = picture(
            SurfaceColumn(
                snapshots: store.snapshots, geometry: geometry, now: Date(),
                isExpanded: false, teleprompter: standIn, connect: { _ in }, refresh: { _ in }, toggle: {}
            )
            .frame(height: geometry.menuBarHeight + TeleprompterLayout.rowHeight(standIn.textSize), alignment: .top)
            .clipped(),
            named: "compact-teleprompter.png"
        )
        let open = picture(
            SurfaceColumn(
                snapshots: store.snapshots, geometry: geometry, now: Date(),
                isExpanded: true, teleprompter: standIn, page: .teleprompter,
                connect: { _ in }, refresh: { _ in }, toggle: {}
            ),
            named: "expanded-teleprompter.png"
        )
        FileHandle.standardError.write(Data(
            "teleprompter: row=\(TeleprompterLayout.rowHeight(standIn.textSize)) closed=\(closed) open=\(open) lines=\(standIn.lines.count) words=\(standIn.wordCount)\n".utf8
        ))
    }

    /// What was just dropped is shown: under Files, where a drop lands, and
    /// on the Shelf's page when the surface is open.
    private func showDropped() {
        shelf.tab = .files
        if store.presentation == .expanded { pages.select(.shelf) }
    }

    /// Opens the surface, as finishing onboarding does: the first thing the
    /// person should see is the Capacity they just connected.
    func open() {
        store.pin()
    }

    /// Opens the surface pinned on the Translator page, for a selection the
    /// shortcut brought: pinned, it is key, so Return and Escape reach it.
    func openTranslator() {
        peekUntil = nil
        pages.select(.translator)
        store.pin()
        // Already pinned, it did not take the keyboard again on its own.
        if window?.isKeyWindow == false { takeKey() }
    }

    /// Opens the surface for a glance (two taps, ticket 14): unpinned, it
    /// holds for `peekDuration` and then closes like a surface the pointer
    /// left; once the pointer comes onto it, it follows the pointer as usual.
    /// Two taps on an open surface close it.
    func peek() {
        if store.presentation == .expanded {
            peekUntil = nil
            store.dismiss()
            return
        }
        peekUntil = Date().addingTimeInterval(Self.peekDuration)
        store.expand()
    }

    // MARK: - Screen sharing

    /// Whether the surface appears in screen recordings and shared screens.
    ///
    /// Off by default: Capacity is the person's account standing, and a shared
    /// screen is the easiest way to show it to a room by accident. macOS can
    /// exclude a window from the capture paths it controls; it cannot promise
    /// anything about a camera pointed at the screen, so this is a strong
    /// default rather than a guarantee.
    private(set) var sharingAllowed = false

    func setSharingAllowed(_ allowed: Bool) {
        sharingAllowed = allowed
        UserDefaults.standard.set(allowed, forKey: "allowScreenSharing")
        applySharing()
    }

    private func applySharing() {
        let excluded = TeleprompterSurface.excludedFromCapture(
            sharingAllowed: sharingAllowed,
            teleprompterShowing: teleprompter.isShowingRow,
            holdsClippings: !shelf.clippings.items.isEmpty
        )
        let type: NSWindow.SharingType = excluded ? .none : .readOnly
        // On macOS 27 a window kept out of capture never comes back: setting
        // it shared again reads back as excluded. The surface is shared again
        // by moving its content into a new panel.
        if type == .readOnly, let old = window as? NotchPanel, old.sharingType == .none {
            replacePanel(old)
        }
        window?.sharingType = type
        sharingTypeChanged?(type)
    }

    private func replacePanel(_ old: NotchPanel) {
        let fresh = Self.makePanel()
        let content = old.contentView
        let visible = old.isVisible, key = old.isKeyWindow
        old.contentView = NSView()
        old.delegate = nil
        old.orderOut(nil)
        fresh.contentView = content
        fresh.setFrame(old.frame, display: false)
        fresh.delegate = self
        fresh.dismiss = old.dismiss
        window = fresh
        if key { fresh.makeKeyAndOrderFront(nil) } else if visible { fresh.orderFrontRegardless() }
    }

    private static func makePanel() -> NotchPanel {
        let panel = NotchPanel(
            contentRect: .zero,
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.backgroundColor = .clear
        panel.isOpaque = false
        // No shadow. A surface that continues the menu bar has nothing to
        // cast one onto, and AppKit builds a borderless panel's shadow from
        // the window rectangle rather than from the rounded shape clipped
        // inside it — which drew a pale rim along the edges where the two
        // disagreed.
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.acceptsMouseMovedEvents = true
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.mainMenu.rawValue + 1)
        // One surface, on every Space and over a fullscreen application, and
        // never a second copy on another display.
        panel.collectionBehavior = [
            .canJoinAllSpaces,
            .fullScreenAuxiliary,
            .stationary,
            .ignoresCycle,
        ]
        return panel
    }

    private static func storedSharingAllowed() -> Bool {
        UserDefaults.standard.bool(forKey: "allowScreenSharing")
    }

    // MARK: - Displays

    var displays: [DisplayDescriptor] { metrics.displays }
    var chosenDisplay: DisplayDescriptor? { metrics.chosenDisplay }

    func useDisplay(_ id: UInt32?) {
        metrics.preferredDisplayID = id
    }

    private func followDisplays() {
        metrics.refresh()
        positionPanel(for: store.presentation, animated: false)
    }

    // MARK: - The pointer

    /// The panel lives as long as the application, so its watches are released
    /// here rather than in a deinitialiser that cannot reach them.
    func stopPointerTracking() {
        pointerTimer?.invalidate()
        pointerTimer = nil
        pointerNear = false
        presentTicks = 0
        absentTicks = 0
    }

    /// The surface watches where the pointer is, rather than waiting to be
    /// told that it arrived.
    ///
    /// Neither kind of event monitor can see this panel's pointer. A global
    /// monitor skips events aimed at its own application, and a local monitor
    /// never receives mouse movement while this panel is not the key window.
    /// Asking for the pointer's position answers both, and it cannot be
    /// confused by a window that resizes underneath the pointer.
    private func startPointerTracking() {
        guard pointerTimer == nil else { return }

        let timer = Timer(timeInterval: Self.pointerInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.readPointer() }
        }
        RunLoop.main.add(timer, forMode: .common)
        pointerTimer = timer
    }

    private func readPointer() {
        guard let panel = window, panel.isVisible else { return }

        // The window is larger than the surface, and around the shape it is
        // transparent. It lets the pointer through there, to the menu bar and
        // whatever lies under it, and takes it only over the shape itself.
        let top = panel.frame.maxY
        let surface = NSRect(
            x: panel.frame.midX - shape.size.width / 2,
            y: top - shape.size.height,
            width: shape.size.width,
            height: shape.size.height
        )
        let mouse = NSEvent.mouseLocation
        let overSurface = surfaceRegionContains(mouse)
        if panel.ignoresMouseEvents == overSurface { panel.ignoresMouseEvents = !overSurface }

        followPageSwitcher(surface: surface, mouse: mouse)

        // What lights under the pointer on the open surface reads it here.
        let location: CGPoint? = store.presentation == .expanded && overSurface
            ? CGPoint(x: mouse.x - panel.frame.minX, y: panel.frame.maxY - mouse.y)
            : nil
        if location != pointer.location { pointer.location = location }

        // Closed, the surface answers to its strip — and only the strip, so
        // a music row under it keeps its buttons within reach; open, to the
        // whole of itself. The region is the shape's, not the window's.
        let region = store.presentation == .expanded
            ? surface
            : NSRect(
                x: panel.frame.midX - metrics.geometry.compactWidth() / 2,
                y: top - metrics.geometry.menuBarHeight,
                width: metrics.geometry.compactWidth(),
                height: metrics.geometry.menuBarHeight
            )
        // A file carried towards the closed strip opens the Shelf while the
        // pointer is still near — not once it is over the strip: carried any
        // higher, macOS takes the top edge for its own Spaces bar before the
        // drop can happen. Open, the drop area is well below that edge.
        followFileDrag(near: region, mouse: mouse)

        // Closed, the surface grows a little as the pointer comes near it,
        // before it is over it and long before it opens.
        let near = store.presentation == .compact
            && region.insetBy(dx: -Self.nearDistance, dy: -Self.nearDistance).contains(NSEvent.mouseLocation)
        if near != pointerNear {
            pointerNear = near
            positionPanel(for: store.presentation, animated: true, nearing: true)
        }

        guard !region.contains(NSEvent.mouseLocation) else {
            absentTicks = 0
            peekUntil = nil
            // A button held down is a drag on its way somewhere — a file for
            // the Shelf among them — not a pointer resting on the strip.
            guard NSEvent.pressedMouseButtons & 1 == 0, !shelf.isDropTargeted else {
                presentTicks = 0
                return
            }
            // While the Script runs, a passing pointer does not open the
            // surface over it; a click on the strip still does.
            guard TeleprompterSurface.hoverOpens(teleprompter: teleprompter.playback.state) else {
                presentTicks = 0
                return
            }
            presentTicks += 1
            if presentTicks >= Self.presentTicksBeforeOpen { store.expand() }
            return
        }

        presentTicks = 0

        // A pinned surface was asked for. It waits to be dismissed. With no
        // Provider on it closes like any other: the marks and the way to
        // Settings are there whenever it is opened, without hanging open.
        // Nor while a file is carried over it: the drag decides, in
        // `followFileDrag`, and a pointer that wanders a little off the
        // shape on its way to the drop area has not left.
        guard store.presentation == .expanded, !store.isPinned, !heldOpenForTest, fileDrop == nil else {
            absentTicks = 0
            return
        }
        // Opened for a glance: it holds until its time is up.
        if let peekUntil, Date() < peekUntil {
            absentTicks = 0
            return
        }
        peekUntil = nil

        absentTicks += 1
        guard absentTicks >= Self.absentTicksBeforeClose else { return }

        absentTicks = 0
        store.collapse()
    }

    /// A click anywhere else dismisses a pinned surface.
    func windowDidResignKey(_ notification: Notification) {
        guard store.isPinned else { return }
        store.dismiss()
    }

    /// Called when the surface is pinned, so Escape and a click elsewhere can
    /// reach it. A borderless panel receives neither while it is not key.
    func takeKey() {
        window?.makeKeyAndOrderFront(nil)
    }

    /// Open, the page dots become buttons as the pointer comes down to them,
    /// and the surface lets itself down to hold them; they go back to dots
    /// once it has moved well away, so the edge of the reach does not flicker.
    private func followPageSwitcher(surface: NSRect, mouse: NSPoint) {
        let shown: Bool
        if store.presentation == .expanded, pages.available.count > 1,
           mouse.x >= surface.minX, mouse.x <= surface.maxX, mouse.y >= surface.minY {
            let fromBottom = mouse.y - surface.minY
            shown = pages.controlsShown ? fromBottom < Self.switcherLeaves : fromBottom < Self.switcherReach
        } else {
            shown = false
        }
        guard shown != pages.controlsShown else { return }
        let motion = PageSwitcher.motion(reduced: NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        withAnimation(motion) {
            pages.controlsShown = shown
        }
        // The surface lets itself down on the same spring, measured with the
        // buttons already there.
        positionPanel(for: .expanded, animated: true, motion: motion)
    }

    /// How close to the open surface's bottom edge the pointer comes before
    /// the dots become buttons, and how far it goes before they are dots again.
    private static let switcherReach: CGFloat = 40
    private static let switcherLeaves: CGFloat = 58

    /// Whether a file is being dragged right now, anywhere: a button held,
    /// and the drag pasteboard changed since it was pressed and carrying
    /// files. Only its types are read, never what it holds.
    private var fileDragUnderWay: Bool {
        let board = NSPasteboard(name: .drag)
        guard NSEvent.pressedMouseButtons & 1 != 0 else {
            dragCountAtRest = board.changeCount
            return false
        }
        return board.changeCount != dragCountAtRest && SurfaceDropView.carriesFiles(board.types ?? [])
    }

    /// Opens the Shelf while a file is carried near the closed strip, or over
    /// the open surface, and lets it go when the file goes elsewhere.
    private func followFileDrag(near region: NSRect, mouse: NSPoint) {
        guard shelf.isEnabled, fileDragUnderWay else {
            // Let go, the drop is delivered a moment later; the Shelf stays
            // until then, and goes back as it was if none came.
            if fileDrop != nil {
                if dragReleasedAt == nil { dragReleasedAt = Date() }
                if let released = dragReleasedAt, Date().timeIntervalSince(released) > 0.6 {
                    endFileDrop()
                    dragReleasedAt = nil
                }
            }
            return
        }
        dragReleasedAt = nil
        let wanted = region.insetBy(dx: -Self.nearDistance, dy: -Self.nearDistance).contains(mouse)
        if wanted, fileDrop == nil {
            beginFileDrop()
        } else if !wanted, fileDrop != nil {
            endFileDrop()
        }
        followDropArea(mouse: mouse)
    }

    /// Near the drop area, the area makes room for Kapa to take the file.
    /// Read from the pointer on the panel's own beat, as hover is, rather
    /// than from the drag's updates: those stop for a while when the drag
    /// pauses, and the area went back to its words with the file inside it.
    private func followDropArea(mouse: NSPoint) {
        guard let panel = window else { return }
        let near = fileDrop != nil && shelf.isDropTargeted
            && (pointer.dropArea?.insetBy(dx: -Self.dropAreaReach, dy: -Self.dropAreaReach)
                .contains(CGPoint(x: mouse.x - panel.frame.minX, y: panel.frame.maxY - mouse.y)) ?? false)
        if near != shelf.isDropNear { shelf.isDropNear = near }
    }

    /// The Shelf, open on its Files, showing where to drop: the closed surface
    /// opens for it, an open one turns to it.
    private func beginFileDrop() {
        guard shelf.isEnabled, fileDrop == nil else { return }
        fileDrop = (pages.selected, store.presentation == .compact, false)
        shelf.tab = .files
        pages.select(.shelf)
        shelf.isDropTargeted = true
        if store.presentation == .compact { store.expand() }
    }

    /// The file went elsewhere, or was let go and dropped: either way the
    /// drop area goes. Not dropped, the surface goes back as it was — closed
    /// if the file opened it, on the page it showed.
    private func endFileDrop() {
        guard let drop = fileDrop else { return }
        fileDrop = nil
        shelf.isDropTargeted = false
        shelf.isDropNear = false
        KapaDrag.shared.point = nil
        guard !drop.dropped else { return }
        if drop.opened, store.presentation == .expanded, !store.isPinned { store.collapse() }
        if pages.available.contains(drop.page) { pages.select(drop.page) }
    }

    /// The shape as it stands, in screen coordinates.
    private func surfaceRegionContains(_ point: NSPoint) -> Bool {
        guard let panel = window else { return false }
        let top = panel.frame.maxY
        let surface = NSRect(
            x: panel.frame.midX - shape.size.width / 2,
            y: top - shape.size.height,
            width: shape.size.width,
            height: shape.size.height
        )
        return surface.contains(point)
    }

    // MARK: - Pages

    /// Moving between the expanded surface's pages: a two-finger swipe, and —
    /// for anyone without a trackpad — the arrow keys while it is pinned.
    /// VoiceOver has its own actions on the column.
    private func watchPageGestures() {
        scrollMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
            guard let self, event.window === self.window else { return event }
            if self.moveScript(with: event) { return nil }
            return self.follow(swipe: event) ? nil : event
        }
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self, event.window === self.window else { return event }
            // Return on the Translator page chooses what the pill offers,
            // while it shows a selection the shortcut brought.
            if self.store.presentation == .expanded, self.pages.selected == .translator,
               self.translator?.handleKey(event.keyCode) == true { return nil }
            guard self.canTurnPages else { return event }
            switch event.keyCode {
            case 123: self.pages.previous(); return nil
            case 124: self.pages.next(); return nil
            default: return event
            }
        }
    }

    private var canTurnPages: Bool {
        store.presentation == .expanded && pages.available.count > 1
    }

    /// Two fingers on the Teleprompter Row, closed: the Script follows them,
    /// whichever way the person has scrolling set, and pauses. It stops when
    /// they lift — the glide after is not theirs. Open, two fingers still
    /// turn pages.
    private func moveScript(with event: NSEvent) -> Bool {
        guard store.presentation == .compact,
              teleprompter.isShowingRow,
              event.hasPreciseScrollingDeltas,
              abs(event.scrollingDeltaY) >= abs(event.scrollingDeltaX),
              let panel = window
        else { return false }
        guard event.momentumPhase.isEmpty else { return true }
        // Only over the row: under the strip, inside the shape.
        let point = NSEvent.mouseLocation
        let row = NSRect(
            x: panel.frame.midX - shape.size.width / 2,
            y: panel.frame.maxY - shape.size.height,
            width: shape.size.width,
            height: shape.size.height - metrics.geometry.menuBarHeight
        )
        guard row.contains(point) else { return false }
        let followed = event.isDirectionInvertedFromDevice ? event.scrollingDeltaY : -event.scrollingDeltaY
        teleprompter.move(byLines: -Double(followed / TeleprompterLayout.pitch(teleprompter.textSize)))
        return true
    }

    /// Accumulates one horizontal swipe and turns a page when it ends, so one
    /// gesture is one page however long it runs.
    private func follow(swipe event: NSEvent) -> Bool {
        guard canTurnPages, event.hasPreciseScrollingDeltas else { return false }
        // A swipe that starts over the Shelf's overflowing row is the row's,
        // all of it, its glide included: the files scroll, the page stays.
        if event.phase == .began {
            swipeScrollsShelf = pointer.location.map { pointer.scrollableRow?.contains($0) ?? false } ?? false
        }
        // Decided again at the next swipe's start, so the glide after the
        // fingers lift goes where the swipe went.
        if swipeScrollsShelf { return false }
        guard abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY) || swipe != 0 else { return false }

        // Fingers moving left bring the next page in, as on a phone,
        // whichever way the person has scrolling set.
        let travel = { event.isDirectionInvertedFromDevice ? self.swipe : -self.swipe }

        switch event.phase {
        case .began:
            swipe = 0
            pages.follow(0)
        case .changed:
            swipe += event.scrollingDeltaX
            pages.follow(travel())
            settleIfTheSwipeGoesQuiet(travel())
        case .ended, .cancelled:
            swipeQuiet?.cancel()
            pages.settle(travel())
            swipe = 0
        default:
            break
        }
        return true
    }

    /// The end of a swipe can be lost: scrolling goes to whichever window is
    /// under the pointer, and the panel lets the pointer through the moment
    /// it judges it outside the shape, so the lift may land in the
    /// application behind. The pages then stood part-turned, a neighbour's
    /// edge showing inside the surface until the next swipe. Silence for a
    /// third of a second ends the swipe where it is.
    private func settleIfTheSwipeGoesQuiet(_ travel: CGFloat) {
        swipeQuiet?.cancel()
        swipeQuiet = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(0.35))
            guard !Task.isCancelled, let self, self.swipe != 0 else { return }
            self.pages.settle(travel)
            self.swipe = 0
        }
    }

    // MARK: - Placement

    private(set) var surfaceFrame: NSRect = .zero
    var surfaceFrameChanged: ((NSRect) -> Void)?
    /// The Dictation capsule belongs to the surface, so it is shared or kept
    /// out of capture exactly as the surface is.
    var sharingTypeChanged: ((NSWindow.SharingType) -> Void)? {
        didSet { applySharing() }
    }

    /// How close the pointer comes before the closed surface grows, and by
    /// how much ("Screen — 16″ more space — Compact": 410 by 38 to 420 by 42).
    private static let nearDistance: CGFloat = 60
    /// How close to the drop area a file comes before Kapa makes ready for it.
    private static let dropAreaReach: CGFloat = 28
    private static let nearGrowth = CGSize(width: 10, height: 4)

    private func positionPanel(
        for presentation: CapacityNotchStore.Presentation,
        animated: Bool,
        nearing: Bool = false,
        motion override: Animation? = nil
    ) {
        guard let panel = window, let screen = metrics.screen else { return }

        let geometry = metrics.geometry
        let openWidth = geometry.surfaceWidth()
        var size = switch presentation {
        case .compact:
            switch compactRow {
            case .teleprompter:
                NSSize(
                    width: openWidth,
                    height: geometry.menuBarHeight + TeleprompterLayout.rowHeight(teleprompter.textSize)
                )
            case .music:
                NSSize(width: geometry.compactWidth(), height: geometry.menuBarHeight + MusicType.rowHeight)
            case .calendar:
                NSSize(width: geometry.compactWidth(), height: geometry.menuBarHeight + CalendarType.rowHeight)
            case .none:
                NSSize(width: geometry.compactWidth(), height: geometry.menuBarHeight)
            }
        case .expanded:
            NSSize(width: openWidth, height: expandedHeight(on: screen, width: openWidth))
        }
        if presentation == .compact, pointerNear {
            size.width += Self.nearGrowth.width
            size.height += Self.nearGrowth.height
        }
        surfaceFrame = Self.frame(of: size, on: screen)
        surfaceFrameChanged?(surfaceFrame)
        let radius: CGFloat = presentation == .expanded ? 38 : 22

        // The window keeps one size, and only the black shape inside it
        // moves. A window resized under a SwiftUI animation left the layout
        // a step behind it, and the shape was drawn where the old window had
        // been — above the screen or off to one side. So the window is sized
        // once for the open surface with room for the spring's overshoot,
        // and grows, without animation, only if the content outgrows it.
        let room = NSSize(
            width: max(panel.frame.width, geometry.surfaceWidth() + max(Self.overshoot, SurfaceOutline.shoulder) * 2),
            height: max(panel.frame.height, size.height + Self.overshoot, Self.minimumRoomHeight)
        )
        let frame = Self.frame(of: room, on: screen)
        if panel.frame != frame {
            panel.setFrame(frame, display: true)
        }

        guard animated else {
            shape.size = size
            shape.radius = radius
            return
        }

        let reduced = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        // Growing towards the pointer is a small, quick give, not an opening.
        let motion = override ?? (nearing
            ? (reduced ? .easeInOut(duration: 0.15) : .spring(response: 0.28, dampingFraction: 0.7))
            : SurfaceType.surfaceMotion(opening: presentation == .expanded, reduced: reduced))
        withAnimation(motion) {
            shape.size = size
            shape.radius = radius
        }
    }

    /// How far past its size the opening spring may carry the shape.
    private static let overshoot: CGFloat = 24
    /// Enough for the open surface as drawn, with a sentence of guidance in
    /// a card, so the window rarely has to grow at all.
    private static let minimumRoomHeight: CGFloat = 320

    private static func frame(of size: NSSize, on screen: NSScreen) -> NSRect {
        NSRect(
            x: screen.frame.midX - size.width / 2,
            y: screen.frame.maxY - size.height,
            width: size.width,
            height: size.height
        )
    }

    /// Closed, a track adds its row under the strip — except over a
    /// fullscreen application, where the strip stands alone — and the
    /// Teleprompter Row takes its place while it shows, fullscreen or not.
    private var compactRow: TeleprompterSurface.CompactRow {
        TeleprompterSurface.compactRow(
            teleprompterShowing: teleprompter.isShowingRow,
            musicShown: music.shown != nil,
            fullscreen: metrics.isFullscreen,
            calendarShown: calendar.rowEvent != nil
        )
    }

    /// The expanded surface as measured: every page is given the same room
    /// (`NotchGeometry.pageHeight`), so this is the open height — 210 under a
    /// 38-point menu bar — and only the page switcher, grown into buttons,
    /// adds to it. A page too tall for its room is cut, not measured taller.
    private func expandedHeight(on screen: NSScreen, width: CGFloat) -> CGFloat {
        let measuring = NSHostingView(
            rootView: SurfaceColumn(
                snapshots: store.snapshots,
                geometry: metrics.geometry,
                now: Date(),
                isExpanded: true,
                loaded: music.loaded,
                musicOn: music.isOn,
                remembered: music.remembered,
                teleprompter: teleprompter,
                shelf: shelf,
                calendarEvents: calendar.showsPage ? calendar.events : nil,
                page: pages.selected,
                controlsShown: pages.controlsShown,
                connect: { _ in },
                refresh: { _ in },
                toggle: {}
            )
        )
        measuring.frame = NSRect(x: 0, y: 0, width: width, height: 0)
        measuring.layoutSubtreeIfNeeded()

        return min(measuring.fittingSize.height, screen.visibleFrame.height)
    }
}

/// The surface is never the active window, and AppKit keeps the first click
/// on an inactive window from SwiftUI's tap gestures — the Teleprompter Row's
/// pause among them. Buttons take it anyway; this lets the rest do the same.
private final class SurfaceHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

/// The panel's content: takes files dragged onto the surface for the Shelf.
/// Whether a point counts, and what a drop does, the panel decides.
private final class SurfaceDropView: NSView {
    var accepts: (NSPoint) -> Bool = { _ in false }
    var targeted: (Bool) -> Void = { _ in }
    /// Where the file is, in the window, or nil once it has gone.
    var moved: (NSPoint?) -> Void = { _ in }
    /// A drop is about to be taken: before the tab is told the drag is over.
    var willDrop: () -> Void = {}
    var drop: ([URL]) -> Void = { _ in }
    /// An image with no file behind it, to hold in memory: its name, its bytes.
    var dropImage: (String, Data) -> Void = { _, _ in }

    /// Files, and files promised: a screenshot's floating thumbnail or an
    /// image from a browser, which are written only where they are dropped.
    private static let promised = NSFilePromiseReceiver.readableDraggedTypes.map { NSPasteboard.PasteboardType($0) }

    /// An image with no file behind it — dragged from a browser — is kept
    /// too, written where screenshots go (ADR 0005, amended).
    private static let images: [NSPasteboard.PasteboardType] = [.png, .tiff]

    static func carriesFiles(_ types: [NSPasteboard.PasteboardType]) -> Bool {
        types.contains(.fileURL) || types.contains { promised.contains($0) || images.contains($0) }
    }

    private static let logger = Logger(subsystem: "app.capacitynotch.CapacityNotch", category: "Shelf")

    override init(frame: NSRect) {
        super.init(frame: frame)
        registerForDraggedTypes([.fileURL] + Self.promised)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        // The kinds of thing offered, never what they hold.
        let types = (sender.draggingPasteboard.types ?? []).map(\.rawValue).joined(separator: ", ")
        Self.logger.info("Drag entered with types: \(types, privacy: .public)")
        return follow(sender)
    }
    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation { follow(sender) }
    // Leaving the shape is not leaving the tab's reach: the panel, which
    // follows the pointer, closes it. Only the drag's end does here.
    override func draggingEnded(_ sender: NSDraggingInfo) {
        moved(nil)
        targeted(false)
    }
    override func draggingExited(_ sender: NSDraggingInfo?) { moved(nil) }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let urls = Self.files(in: sender)
        let promises = urls.isEmpty ? Self.promises(in: sender) : []
        // Read now, while the pasteboard is still there: a browser that
        // promises a file can cancel writing it, and its image is the fallback.
        let image = urls.isEmpty ? NSImage(pasteboard: sender.draggingPasteboard) : nil
        let counts = (!urls.isEmpty || !promises.isEmpty || image != nil) && accepts(sender.draggingLocation)
        Self.logger.info("Drop: \(urls.count) files, \(promises.count) promises, image \(image != nil), accepted \(counts)")
        moved(nil)
        if counts { willDrop() }
        targeted(false)
        guard counts else { return false }
        if !urls.isEmpty {
            drop(urls)
            return true
        }
        if promises.isEmpty, let image {
            guard let png = Self.png(image) else { return false }
            dropImage(Self.imageName(), png)
            return true
        }
        // A promise is received into a folder of our own for a moment, taken
        // into memory, and the file removed: the Shelf writes nothing that
        // outlives it (ADR 0005, amended).
        let folder = FileManager.default.temporaryDirectory
            .appendingPathComponent("capacity-notch-shelf-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for (index, promise) in promises.enumerated() {
            // The image stands in once, for the first promise, not once each.
            let image = index == 0 ? image : nil
            promise.receivePromisedFiles(atDestination: folder, options: [:], operationQueue: Self.receiving) { [weak self] url, error in
                let data = error == nil ? try? Data(contentsOf: url) : nil
                if error == nil { try? FileManager.default.removeItem(at: url) }
                if let error {
                    Self.logger.error("Promised file not received: \(String(describing: error), privacy: .public)")
                }
                DispatchQueue.main.async {
                    if let data {
                        self?.dropImage(url.lastPathComponent, data)
                    } else if let image, let png = Self.png(image) {
                        // Yandex Browser and others cancel the promise at
                        // times; the image they sent alongside it is kept.
                        self?.dropImage(Self.imageName(), png)
                    }
                    try? FileManager.default.removeItem(at: folder)
                }
            }
        }
        return true
    }

    private static let receiving: OperationQueue = {
        let queue = OperationQueue()
        queue.qualityOfService = .userInitiated
        return queue
    }()

    private static func png(_ image: NSImage) -> Data? {
        guard let tiff = image.tiffRepresentation else { return nil }
        return NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:])
    }

    /// An image dropped without a name of its own is named by when, as a
    /// screenshot is.
    private static func imageName() -> String {
        let screenshot = ScreenshotClipboard.name(at: Date())
        let stamp = screenshot.drop { !$0.isNumber }
        return L("Image %@", String(stamp))
    }

    private static func promises(in sender: NSDraggingInfo) -> [NSFilePromiseReceiver] {
        (sender.draggingPasteboard.readObjects(forClasses: [NSFilePromiseReceiver.self], options: nil) as? [NSFilePromiseReceiver]) ?? []
    }

    /// Only files, and only over the surface. The Shelf keeps a reference,
    /// so what the source is told is a copy — nothing of its is moved.
    private func follow(_ sender: NSDraggingInfo) -> NSDragOperation {
        guard Self.carriesFiles(sender.draggingPasteboard.types ?? []) else { return [] }
        // Seen before it counts: Kapa looks at a file coming, not only at
        // one already over the tab.
        moved(sender.draggingLocation)
        guard accepts(sender.draggingLocation) else { return [] }
        targeted(true)
        return .copy
    }

    private static func files(in sender: NSDraggingInfo) -> [URL] {
        (sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL]) ?? []
    }
}

private final class NotchPanel: NSPanel {
    var dismiss: (() -> Void)?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    /// Escape closes a pinned surface, the way Escape closes anything.
    override func cancelOperation(_ sender: Any?) {
        dismiss?()
    }
}
