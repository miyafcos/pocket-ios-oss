import SwiftUI
import UIKit
import os
import PhotosUI
import Observation

// UIKit owns the keyboard guide; SwiftUI owns the transcript. No Web bridge.
@MainActor final class TalkViewController: UIViewController, UITextViewDelegate, PHPickerViewControllerDelegate {
    let store: TalkStore
    let motion: MotionSettings
    let openDesk: DeskOpenAction
    let input = ImagePasteTextView()
    let composer = UIView()
    private let placeholder = UILabel()
    private let attach = UIButton(type: .system)
    private let send = UIButton(type: .system)
    private let selectionStrip = UIStackView()
    private var selectionHeight: NSLayoutConstraint!
    private var sendWidth: NSLayoutConstraint!
    private var selectionSignature = ""
    // The pictures attached to the draft, one row each, above the input: until
    // this the only sign of one was its path in the text.
    private let attachmentStrip = UIStackView()
    private let pictureScroll = UIScrollView()
    private let pictureRow = UIStackView()
    private var seenAttachmentIDs: [String] = []
    private var seenVideoRevision = -1
    private var pickingVideo = false
    private var videoHeight: NSLayoutConstraint!
    private lazy var videoHost = UIHostingController(rootView: VideoAttachmentStrip(model: store.videos) { [weak self] id in
        self?.store.removeVideo(id)
    })
    private var inputTop: NSLayoutConstraint!
    /// Holds the attachment strip at zero while it has no rows. See rebuildAttachmentStrip().
    private var stripHeight: NSLayoutConstraint!
    private var seenAttachmentRevision = -1
    private var textHeight: NSLayoutConstraint!
    private var host: UIHostingController<AnyView>!
    private var mountingTranscript = false
    private var transcriptMounted = false
    private var lastGeometry = ""
    private var scrollProbe: TalkScrollProbe?
    private lazy var scrolling = TalkScrollCoordinator(store: store, motion: motion)
    private var commands: [String] = []
    private var seenSessionID: String?
    private var seenDraftRevision = 0
    private var seenDeliveryRevision = -1
    private var hasPrompts = false
    private var deferredDraft: String?
    private var shownDraft = ""
    private var commandsKey: String { "talk.native.commands:\(store.base):\(store.sessionID)" }
    private let logger = Logger(subsystem: "dev.miyazaki.pocket", category: "TalkNative")
    init(store: TalkStore, motion: MotionSettings, openDesk: DeskOpenAction = .init(open: { _ in })) {
        self.store = store; self.motion = motion; self.openDesk = openDesk
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }
    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .systemBackground
        // Reserve the final transcript viewport immediately. Populate it only
        // after the native composer has had a display turn of its own.
        host = UIHostingController(rootView: AnyView(Color(uiColor: .systemBackground).accessibilityHidden(true)))
        host.safeAreaRegions = []
        addChild(host); view.addSubview(host.view); host.didMove(toParent: self)
        host.view.translatesAutoresizingMaskIntoConstraints = false
        host.view.backgroundColor = .systemBackground
        host.view.accessibilityIdentifier = "talk.body"
        buildComposer()
        NSLayoutConstraint.activate([
            host.view.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            host.view.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            host.view.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            host.view.bottomAnchor.constraint(equalTo: composer.topAnchor, constant: -8),
            composer.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 8),
            composer.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -8),
            composer.bottomAnchor.constraint(equalTo: view.keyboardLayoutGuide.topAnchor, constant: -8)
        ])
        // Belt and braces after 2026-09-19: whatever the composer decides it
        // needs, the room keeps half the screen. Three attachment rows and a
        // six-line input come to about 340 points, so this never fights real
        // content -- it only refuses to let the composer take the room.
        let cap = composer.heightAnchor.constraint(lessThanOrEqualTo: view.heightAnchor, multiplier: 0.5)
        cap.priority = .defaultHigh
        cap.isActive = true
        registerForTraitChanges([UITraitPreferredContentSizeCategory.self]) { (self: TalkViewController, _: UITraitCollection) in
            self.updateFonts(); self.resizeInput()
        }
        NotificationCenter.default.addObserver(self, selector: #selector(evidenceAction(_:)), name: TalkEvidence.notification, object: nil)
        // "画像を貼り付け" is greyed while the board holds no picture; the board
        // changes when this app copies and, more often, while it is in the
        // background. Both are heard so the menu is right when it opens.
        NotificationCenter.default.addObserver(self, selector: #selector(pasteboardChanged), name: UIPasteboard.changedNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(pasteboardChanged), name: UIApplication.didBecomeActiveNotification, object: nil)
        observeStore()
        if TalkScrollStubFixture.active && TalkLaunch.measuring {
            scrollProbe = TalkScrollProbe(in: view, scroll: { [weak self] in self?.transcriptScroll },
                                         following: { [weak self] in self?.store.followingNewest == true },
                                         metrics: { [weak self] in
                                             guard let self else { return [:] }
                                             var result = TalkTranscriptMetrics.sample(self.store, scroll: self.transcriptScroll)
                                             result.merge(self.scrolling.historyProbe, uniquingKeysWith: { _, new in new })
                                             result["inputY"] = Double(self.input.convert(self.input.bounds, to: nil).minY)
                                             result["composerY"] = Double(self.composer.convert(self.composer.bounds, to: nil).minY)
                                             return result
                                         }, historyRevision: { [weak self] in self?.store.olderRevision ?? 0 })
        }
    }
    @objc private func pasteboardChanged() { if isViewLoaded { rebuildMenu() } }
    /// The `+` menu as built, for tests that check which entries are offered.
    var attachMenuForTesting: UIMenu? { attach.menu }
    private func observeStore() {
        withObservationTracking {
            updateComposer()
            // Reading it here is what subscribes this controller to it.
            _ = store.revision
            _ = store.loadingOlder
            _ = store.olderRevision
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.observeStore()
                self.scrolling.synchronizeConversation()
                self.scrolling.requestFollow()
                // A refresh that ends while the reader is near the top may free the next page.
                self.scrolling.requestOlderCheck()
            }
        }
    }
    // ScrollPosition and ScrollViewProxy did not move this hosted transcript in
    // earlier measurements. The single coordinator observes its real geometry
    // and writes its offset without replacing SwiftUI's scroll-view delegate.
    private var transcriptScroll: UIScrollView? {
        func find(_ view: UIView) -> UIScrollView? {
            if let scroll = view as? UIScrollView { return scroll }
            for child in view.subviews { if let found = find(child) { return found } }
            return nil
        }
        return isViewLoaded ? find(host.view) : nil
    }

    private func scheduleTranscriptMount() {
        guard !transcriptMounted, !mountingTranscript, view.window != nil else { return }
        mountingTranscript = true
        // Compose the SwiftUI transcript after the native composer has laid
        // out. Doing both inside the push blocked a single main-loop turn.
        Task { @MainActor [weak self] in
            await TalkDisplayTurn.wait()
            guard let self else { return }
            self.mountingTranscript = false
            guard self.viewIfLoaded?.window != nil else { return }
            self.transcriptMounted = true
            self.host.rootView = AnyView(TalkTranscriptView(motion: self.motion, store: self.store,
                                                           openDesk: self.openDesk, scrolling: self.scrolling))
            // The hosted scroll view only exists once the new root has been laid
            // out, and a delayed mount may have no later parent layout to attach
            // it (an idle, cached room). Lay it out now and attach directly, and
            // still ask for a parent layout as the fallback.
            self.host.view.setNeedsLayout()
            self.host.view.layoutIfNeeded()
            if let scroll = self.transcriptScroll { self.scrolling.attach(scroll) }
            self.view.setNeedsLayout()
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        store.setAnswerCover(.host, false)
        // A mount whose display turn ended while the room was off screen gave up;
        // coming back need not lay the parent out again to ask for it (B12).
        scheduleTranscriptMount()
        if let scroll = transcriptScroll { scrolling.attach(scroll) }
        LaunchPaintProbe.appeared(in: view)
        if TalkLaunch.evidenceFlag("-PocketEvidenceKeyboard") { input.becomeFirstResponder() }
    }
    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        store.setAnswerCover(.host, true)
        scrolling.detach()
    }
    private func buildComposer() {
        composer.translatesAutoresizingMaskIntoConstraints = false
        // A card that lifts off the room: white with a hairline and a soft
        // shadow in light mode, the raised grey in dark. The flat grey bar with
        // a bare "+" and a "/" read as unfinished (owner 2026-12-14).
        composer.backgroundColor = UIColor { $0.userInterfaceStyle == .dark ? .secondarySystemBackground : .systemBackground }
        composer.layer.cornerRadius = 26
        composer.layer.cornerCurve = .continuous
        composer.layer.borderWidth = 0.5
        composer.layer.shadowColor = UIColor.black.cgColor
        composer.layer.shadowOffset = CGSize(width: 0, height: 2)
        composer.layer.shadowRadius = 10
        updateComposerEdge()
        registerForTraitChanges([UITraitUserInterfaceStyle.self]) { (self: TalkViewController, _: UITraitCollection) in
            self.updateComposerEdge()
        }
        composer.accessibilityIdentifier = "talk.composer"
        view.addSubview(composer)
        input.translatesAutoresizingMaskIntoConstraints = false
        input.backgroundColor = .clear
        input.textColor = .label
        input.adjustsFontForContentSizeCategory = true
        input.textContainerInset = UIEdgeInsets(top: 6, left: 0, bottom: 6, right: 0)
        input.textContainer.lineFragmentPadding = 0
        input.isScrollEnabled = false
        input.delegate = self
        input.accessibilityIdentifier = "talk.input"
        input.accessibilityLabel = Copy.composePlaceholder
        input.text = store.shownDraft(store.draft)
        shownDraft = input.text
        input.onPasteImage = { [weak self] image in self?.adopt(image) }
        input.onPasteVideo = { [weak self] provider in self?.adoptVideo(provider) }
        addChild(videoHost)
        videoHost.view.backgroundColor = .clear
        videoHost.sizingOptions = .intrinsicContentSize
        videoHost.view.translatesAutoresizingMaskIntoConstraints = false
        videoHeight = videoHost.view.heightAnchor.constraint(equalToConstant: 44)
        videoHeight.isActive = true
        videoHost.didMove(toParent: self)
        attachmentStrip.axis = .vertical
        attachmentStrip.spacing = 6
        attachmentStrip.translatesAutoresizingMaskIntoConstraints = false
        attachmentStrip.accessibilityIdentifier = "talk.attachments"
        buildPictureStrip()
        placeholder.text = Copy.composePlaceholder
        placeholder.textColor = .placeholderText
        placeholder.adjustsFontForContentSizeCategory = true
        placeholder.isUserInteractionEnabled = false
        placeholder.translatesAutoresizingMaskIntoConstraints = false
        selectionStrip.axis = .vertical; selectionStrip.spacing = 3
        selectionStrip.translatesAutoresizingMaskIntoConstraints = false
        selectionHeight = selectionStrip.heightAnchor.constraint(equalToConstant: 0)
        selectionHeight.isActive = true
        // Commands and skills are in the "+" menu; "/" typed in the input still
        // lists them inline (owner 2026-12-14: no "/" button of its own).
        for (button, symbol, label, id) in [(attach, "plus", "添付・コマンドとスキル", "talk.attach"),
                                          (send, "arrow.up", "送信", "talk.send")] {
            var configuration = UIButton.Configuration.plain()
            configuration.image = UIImage(systemName: symbol)
            configuration.baseForegroundColor = .label
            configuration.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(pointSize: 16, weight: .semibold)
            // A 36-point disc inside the 44-point target.
            configuration.background.backgroundColor = .tertiarySystemFill
            configuration.background.backgroundInsets = NSDirectionalEdgeInsets(top: 4, leading: 4, bottom: 4, trailing: 4)
            configuration.background.cornerRadius = 18
            button.configuration = configuration
            button.accessibilityLabel = label; button.accessibilityIdentifier = id
            button.translatesAutoresizingMaskIntoConstraints = false
            let width = button.widthAnchor.constraint(equalToConstant: 44)
            width.isActive = true
            if button === send { sendWidth = width }
            button.heightAnchor.constraint(equalToConstant: 44).isActive = true
        }
        send.addTarget(self, action: #selector(submit), for: .touchUpInside)
        attach.showsMenuAsPrimaryAction = true
        rebuildMenu()
        for child in [selectionStrip, attachmentStrip, input, placeholder, attach, send] { composer.addSubview(child) }
        textHeight = input.heightAnchor.constraint(equalToConstant: 36)
        // The strip is 0 points tall while empty, so the input sits where it always did.
        inputTop = input.topAnchor.constraint(equalTo: attachmentStrip.bottomAnchor)
        stripHeight = attachmentStrip.heightAnchor.constraint(equalToConstant: 0)
        stripHeight.isActive = true
        NSLayoutConstraint.activate([
            selectionStrip.topAnchor.constraint(equalTo: composer.topAnchor, constant: 8),
            selectionStrip.leadingAnchor.constraint(equalTo: composer.leadingAnchor, constant: 8),
            selectionStrip.trailingAnchor.constraint(equalTo: composer.trailingAnchor, constant: -8),
            attachmentStrip.topAnchor.constraint(equalTo: selectionStrip.bottomAnchor),
            attachmentStrip.leadingAnchor.constraint(equalTo: input.leadingAnchor),
            attachmentStrip.trailingAnchor.constraint(equalTo: input.trailingAnchor),
            inputTop,
            input.bottomAnchor.constraint(equalTo: composer.bottomAnchor, constant: -8),
            input.leadingAnchor.constraint(equalTo: attach.trailingAnchor, constant: 6),
            input.trailingAnchor.constraint(equalTo: send.leadingAnchor, constant: -4), textHeight,
            placeholder.leadingAnchor.constraint(equalTo: input.leadingAnchor),
            placeholder.trailingAnchor.constraint(equalTo: input.trailingAnchor),
            placeholder.topAnchor.constraint(equalTo: input.topAnchor, constant: 6),
            attach.leadingAnchor.constraint(equalTo: composer.leadingAnchor, constant: 4),
            attach.bottomAnchor.constraint(equalTo: composer.bottomAnchor, constant: -4),
            send.trailingAnchor.constraint(equalTo: composer.trailingAnchor, constant: -4),
            send.bottomAnchor.constraint(equalTo: composer.bottomAnchor, constant: -4)
        ])
        updateFonts()
    }
    private func updateComposerEdge() {
        let dark = traitCollection.userInterfaceStyle == .dark
        composer.layer.borderColor = UIColor.separator.resolvedColor(with: traitCollection).cgColor
        composer.layer.shadowOpacity = dark ? 0 : 0.08
    }
    private func updateFonts() {
        // Same 15 pt step as the transcript and the situation previews.
        input.font = .preferredFont(forTextStyle: .subheadline)
        placeholder.font = .preferredFont(forTextStyle: .subheadline)
    }
    func updateComposer() {
        guard isViewLoaded else { return }
        if seenSessionID != store.sessionID {
            seenSessionID = store.sessionID
            if !store.dryRun && !store.sessionID.isEmpty {
                commands = UserDefaults.standard.stringArray(forKey: commandsKey) ?? []
            }
        }
        placeholder.isHidden = !input.text.isEmpty
        if seenDeliveryRevision != store.deliveryRevision {
            seenDeliveryRevision = store.deliveryRevision
            hasPrompts = !store.prompts.load().isEmpty
        }
        if seenDraftRevision != store.draftRevision
            || (store.sharesAgyDraft && shownDraft != store.shownDraft(store.draft) && input.markedTextRange == nil) {
            seenDraftRevision = store.draftRevision
            store.adoptRestoredPictures()
            let draft = store.shownDraft(store.draft)
            if input.markedTextRange == nil {
                if input.text != draft { input.text = draft }
                shownDraft = draft
            } else if !store.sharesAgyDraft, input.text != draft {
                deferredDraft = draft
            }
        }
        if seenAttachmentRevision != store.attachmentRevision || seenVideoRevision != store.videos.revision
            || seenAttachmentIDs != store.presentAttachments.map(\.id) {
            seenAttachmentRevision = store.attachmentRevision
            seenVideoRevision = store.videos.revision
            rebuildAttachmentStrip()
        }
        input.allowsMediaPaste = (store.launch == nil || store.canAttach) && store.snapshot?.offersUpload != false
        let stop = showsStopAction
        composerShowsStop = stop
        composerAgyIdentity = store.snapshot?.agyIdentity
        displayedKeyboard = store.keyboardTarget
        // Windows is where the message would go; while it cannot be reached the draft stays and send waits.
        let winBlocked = ConnectionMonitor.shared.blocksWinSend && !store.queuesLaunchMessage
        send.isHidden = stop ? store.snapshot?.canInterrupt == false
            || (store.snapshot?.agent == "agy" && store.snapshot?.offersInterrupt != true)
            : store.snapshot?.agent == "agy" && store.snapshot?.offersSend != true
        // What would be sent: the input and the attachment paths it hides.
        let normalized = TalkSendText.normalize(store.fullDraft(typed: input.text))
        let lengthNotice = TalkSendText.lengthNotice(normalized)
        send.isEnabled = !send.isHidden && !winBlocked
            && (stop ? store.canInterrupt : store.canSubmit && TalkSendText.valid(normalized))
        // Pictures and saved text keep the rule the "+" always had. The command
        // palette, there since the "/" button went (2026-12-14), also opens while
        // a send is under way or a new seat is starting, as that button did.
        menuAttachable = (store.launch == nil || store.canAttach)
            && !store.attaching && !store.videos.busy && !store.sending && !store.questionOpen
        attach.isEnabled = !store.attaching && !store.videos.busy && !store.questionOpen
        let armed = store.clearArmed
        send.configuration?.image = armed ? nil : UIImage(systemName: stop ? "stop.fill" : "arrow.up")
        send.configuration?.title = armed ? TalkSelectCopy.confirmClear : nil
        send.configuration?.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
            var result = attributes; result.font = .preferredFont(forTextStyle: .caption1); return result
        }
        sendWidth.constant = armed ? 154 : 44
        send.accessibilityLabel = armed ? TalkSelectCopy.confirmClear : stop ? TalkSelectCopy.interrupt : "送信"
        send.accessibilityHint = armed ? TalkSelectCopy.clearHint : stop ? nil : lengthNotice
        send.accessibilityValue = stop ? nil : store.pendingInputNotice
        input.accessibilityHint = lengthNotice ?? store.pendingInputNotice
        // While the seat is asking, say so where the message would have gone.
        // VoiceOver reads the text view, not this label, so both carry it.
        let currentAgent = TalkSlashCatalog.agent(for: store.snapshot?.agent ?? store.launch?.record.request.target)
        if store.slash.agent != currentAgent { store.slash.agent = currentAgent }
        let entry = store.slash.entry(for: input.text)
        placeholder.text = store.questionOpen ? store.selectionNotice : winBlocked ? ConnectionCopy.sendWhenWin : entry?.category == .arg ? entry?.argHint ?? Copy.composePlaceholder : Copy.composePlaceholder
        input.accessibilityLabel = placeholder.text
        placeholder.isHidden = !input.text.isEmpty
        updateSelectionStrip(lengthNotice: lengthNotice)
        updateSendColor()
        resizeInput()
        rebuildMenu()
    }
    @objc private func showSlash() {
        guard presentedViewController == nil else { return }
        TalkSelectMetrics.shared.slashBegan()
        let sheet = UIHostingController(rootView: TalkSlashPalette(catalog: store.slash, select: { [weak self] entry in
            guard let self else { return }
            self.insertSlash(entry)
            self.dismiss(animated: !UIAccessibility.isReduceMotionEnabled) { self.input.becomeFirstResponder() }
        }, close: { [weak self] in self?.dismiss(animated: !UIAccessibility.isReduceMotionEnabled) })
            .onDisappear { [weak store] in store?.setAnswerCover(.commands, false) })
        if let presentation = sheet.sheetPresentationController {
            presentation.detents = [.medium(), .large()]
            presentation.prefersGrabberVisible = true
        }
        // The medium sheet must show its first cached row inside 150 ms.
        store.setAnswerCover(.commands, true)
        present(sheet, animated: false)
        Task { await store.slash.refresh(session: store.client.session) }
    }
    private func insertSlash(_ entry: TalkSlashEntry) {
        guard entry.selectable else { return }
        input.unmarkText()
        guard mergeAgyDraftIntoInput() else { return }
        store.saveDraft(store.fullDraft(typed: input.text ?? ""))
        store.insertSlash(entry)
        input.text = store.shownDraft(store.draft)
        input.selectedRange = NSRange(location: (input.text as NSString).length, length: 0)
        textViewDidChange(input)
        input.becomeFirstResponder()
    }
    private func updateSelectionStrip(lengthNotice: String?) {
        let entries = store.questionOpen ? [] : store.slash.inline(input.text ?? "")
        let hint = store.questionOpen ? (store.answerInputHint == nil ? TalkSelectCopy.selectionFirst : nil)
            : store.slash.entry(for: input.text ?? "").flatMap { $0.category == .arg ? $0.argHint : nil }
        let pendingHint = store.fullDraft(typed: input.text).isEmpty ? nil : store.pendingInputNotice
        let messages = [lengthNotice, store.selectionResult, hint, pendingHint].map { $0 ?? "" }.joined(separator: "|")
        let signature = messages + entries.map { $0.id + $0.call + $0.line }.joined(separator: "|")
        guard signature != selectionSignature else { return }
        selectionSignature = signature
        for child in selectionStrip.arrangedSubviews { selectionStrip.removeArrangedSubview(child); child.removeFromSuperview() }
        if let lengthNotice {
            let label = UILabel()
            label.text = lengthNotice; label.accessibilityLabel = lengthNotice
            label.font = .preferredFont(forTextStyle: .caption1)
            label.textColor = .secondaryLabel; label.numberOfLines = 0
            label.adjustsFontForContentSizeCategory = true
            label.accessibilityIdentifier = "talk.length"
            selectionStrip.addArrangedSubview(label)
        }
        if let pendingHint {
            let label = UILabel()
            label.text = pendingHint; label.font = .preferredFont(forTextStyle: .caption1)
            label.textColor = .secondaryLabel; label.numberOfLines = 0
            label.accessibilityIdentifier = "talk.pendingInput"
            selectionStrip.addArrangedSubview(label)
        }
        if let result = store.selectionResult {
            let label = UILabel()
            label.text = result; label.accessibilityLabel = result
            label.font = .preferredFont(forTextStyle: .caption1)
            label.textColor = .secondaryLabel; label.numberOfLines = 0
            label.adjustsFontForContentSizeCategory = true
            label.accessibilityIdentifier = "talk.selectionResult"
            selectionStrip.addArrangedSubview(label)
        }
        if let hint {
            let label = UILabel()
            label.text = hint; label.font = .preferredFont(forTextStyle: .caption1)
            label.textColor = .secondaryLabel; label.numberOfLines = 0
            label.adjustsFontForContentSizeCategory = true
            label.accessibilityIdentifier = "talk.selectionNotice"
            selectionStrip.addArrangedSubview(label)
        }
        for entry in entries {
            let button = UIButton(type: .system)
            var config = UIButton.Configuration.plain()
            config.title = entry.call; config.subtitle = entry.line
            config.titleAlignment = .leading; config.contentInsets = NSDirectionalEdgeInsets(top: 3, leading: 5, bottom: 3, trailing: 5)
            config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
                var result = attributes; result.font = UIFontMetrics(forTextStyle: .subheadline).scaledFont(for: .monospacedSystemFont(ofSize: 14, weight: .medium)); return result
            }
            config.subtitleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attributes in
                var result = attributes; result.font = .preferredFont(forTextStyle: .caption2); return result
            }
            button.configuration = config
            button.contentHorizontalAlignment = .leading
            button.accessibilityIdentifier = "talk.slash.inline.\(entry.id)"
            button.accessibilityLabel = entry.call + "。" + entry.line
            button.addAction(UIAction { [weak self] _ in self?.insertSlash(entry) }, for: .touchUpInside)
            selectionStrip.addArrangedSubview(button)
        }
        selectionHeight.isActive = selectionStrip.arrangedSubviews.isEmpty
    }
    @objc private func evidenceAction(_ notification: Notification) {
        guard store.dryRun, store.sessionID == TalkLaunch.argument("-PocketEvidenceTalk"), let action = notification.object as? String else { return }
        switch action {
        case "send":
            input.text = "乾いた送信の確認。ネイティブの入力から送達表示まで。"
            textViewDidChange(input); submit()
        case "keyboard": if store.dryRun { input.becomeFirstResponder() }
        case "lines":
            guard store.dryRun else { return }
            input.text = "line 1\nline 2\nline 3\nline 4\nline 5\nline 6\nline 7"
            textViewDidChange(input); input.becomeFirstResponder()
        case "cancel":
            if store.dryRun, let id = store.reservations.first?.id { Task { await store.cancelReservation(id) } }
        case "retry":
            if store.dryRun, let message = store.localMessages.last, message.retryAllowed {
                Task { await store.submit(message.text, retryID: message.id) }
            }
        default: break
        }
        logger.info("native_evidence_action action=\(action, privacy: .public) session=\(self.store.sessionID, privacy: .public)")
    }
    private var composerAgyIdentity: TalkAgyIdentity?
    private var displayedKeyboard: TalkStore.KeyboardTarget?
    private var composerShowsStop = false
    private var showsStopAction: Bool {
        guard store.workingForInterrupt else { return false }
        let text = TalkSendText.normalize(store.fullDraft(typed: input.text)).trimmingCharacters(in: .whitespacesAndNewlines)
        // Antigravity may only accept an interrupt while working. Keep the next draft intact.
        return text.isEmpty || (store.snapshot?.agent == "agy" && store.snapshot?.offersSend != true
                                && store.snapshot?.offersInterrupt == true)
    }
    @objc private func submit() {
        guard send.isEnabled else { return }
        let displayedAgy = composerAgyIdentity
        if displayedAgy != nil ? composerShowsStop : showsStopAction {
            let target = displayedKeyboard
            Task { await store.interrupt(displayedAgy: displayedAgy, target: target); updateComposer() }
            return
        }
        if store.sharesAgyDraft, shownDraft != store.shownDraft(store.draft) {
            updateComposer()
            return
        }
        guard let target = displayedKeyboard, target == store.keyboardTarget else { updateComposer(); return }
        store.submitted(at: .now)
        input.unmarkText()
        let text = store.fullDraft(typed: input.text ?? "")
        store.saveDraft(text)
        let edit = store.editorRevision
        send.isEnabled = false
        motion.talkSend()
        Task { await store.submit(text, displayedAgy: displayedAgy, target: target, edit: edit); updateComposer() }
    }
    /// The pictures sit side by side in one strip that scrolls sideways, each
    /// with its own ×, at a fixed height whatever their number. Until
    /// 2026-12-14 three had a row each and the rest were only counted; with the
    /// paths out of the input, a fourth could not otherwise be taken off.
    static let tileSide: CGFloat = 56
    private func rebuildAttachmentStrip() {
        for row in attachmentStrip.arrangedSubviews { attachmentStrip.removeArrangedSubview(row); row.removeFromSuperview() }
        for tile in pictureRow.arrangedSubviews { pictureRow.removeArrangedSubview(tile); tile.removeFromSuperview() }
        thumbRecords = [:]
        let pictures = store.presentAttachments
        seenAttachmentIDs = pictures.map(\.id)
        if !pictures.isEmpty {
            for record in pictures { pictureRow.addArrangedSubview(attachmentTile(record)) }
            attachmentStrip.addArrangedSubview(pictureScroll)
        }
        if store.videos.isVisible {
            videoHeight.constant = (store.videos.hasPreview ? 150 : 0) + (store.videos.busy ? 38 : 0)
                + (store.videos.failure != nil ? 44 : 0)
            attachmentStrip.addArrangedSubview(videoHost.view)
        }
        inputTop.constant = attachmentStrip.arrangedSubviews.isEmpty ? 0 : 6
        // An empty stack view has no intrinsic height, and the strip's own top
        // and bottom are both pinned inside the composer: with no rows the
        // height is whatever Auto Layout feels like, and on 2026-09-19 it came
        // out at some 650 points -- the composer filled the screen, the room was
        // squeezed to nothing, and the phone showed a grey card with an input at
        // the bottom of it. Empty means zero, said out loud.
        stripHeight.isActive = attachmentStrip.arrangedSubviews.isEmpty
    }
    private func buildPictureStrip() {
        pictureScroll.showsHorizontalScrollIndicator = false
        pictureScroll.translatesAutoresizingMaskIntoConstraints = false
        pictureScroll.accessibilityIdentifier = "talk.attachment.list"
        pictureRow.axis = .horizontal; pictureRow.spacing = 8; pictureRow.alignment = .bottom
        pictureRow.translatesAutoresizingMaskIntoConstraints = false
        pictureScroll.addSubview(pictureRow)
        NSLayoutConstraint.activate([
            pictureRow.leadingAnchor.constraint(equalTo: pictureScroll.contentLayoutGuide.leadingAnchor),
            pictureRow.trailingAnchor.constraint(equalTo: pictureScroll.contentLayoutGuide.trailingAnchor),
            pictureRow.topAnchor.constraint(equalTo: pictureScroll.contentLayoutGuide.topAnchor),
            pictureRow.bottomAnchor.constraint(equalTo: pictureScroll.contentLayoutGuide.bottomAnchor),
            pictureRow.heightAnchor.constraint(equalTo: pictureScroll.frameLayoutGuide.heightAnchor),
            pictureScroll.heightAnchor.constraint(equalToConstant: Self.tileSide + 8)
        ])
    }
    /// One attached picture: its small copy, which enlarges when tapped, and a
    /// × on its corner that takes it off -- its hidden line in the draft too.
    private func attachmentTile(_ record: TalkStore.Attachment) -> UIView {
        let side = Self.tileSide
        let tile = UIView()
        tile.accessibilityIdentifier = "talk.attachment"
        tile.translatesAutoresizingMaskIntoConstraints = false
        let thumb = UIImageView(image: record.thumbnail.flatMap(UIImage.init(data:)))
        thumb.contentMode = .scaleAspectFill; thumb.clipsToBounds = true
        thumb.layer.cornerRadius = 10; thumb.layer.cornerCurve = .continuous; thumb.backgroundColor = .tertiarySystemFill
        thumb.layer.borderWidth = 0.5; thumb.layer.borderColor = UIColor.separator.resolvedColor(with: traitCollection).cgColor
        thumb.translatesAutoresizingMaskIntoConstraints = false
        thumb.isAccessibilityElement = true
        let number = (store.presentAttachments.firstIndex { $0.id == record.id } ?? 0) + 1
        thumb.accessibilityLabel = "添付した画像 \(number)"
        thumb.accessibilityHint = "拡大して表示します"
        thumb.accessibilityTraits = .image
        thumb.accessibilityIdentifier = "talk.attachment.thumb"
        if record.thumbnail == nil { loadServerThumb(thumb, path: record.path) }
        // Tapping the picture shows it large (owner 2026-12-14: it could not be enlarged).
        thumb.isUserInteractionEnabled = true
        thumb.addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(enlargeAttachment(_:))))
        thumbRecords[ObjectIdentifier(thumb)] = record.id
        var configuration = UIButton.Configuration.plain()
        configuration.image = UIImage(systemName: "xmark.circle.fill")
        configuration.preferredSymbolConfigurationForImage = UIImage.SymbolConfiguration(pointSize: 20, weight: .semibold)
            .applying(UIImage.SymbolConfiguration(paletteColors: [.white, UIColor.black.withAlphaComponent(0.62)]))
        configuration.contentInsets = .zero
        let remove = UIButton(configuration: configuration, primaryAction: UIAction { [weak self] _ in
            guard let self else { return }
            self.store.removeAttachment(record.id)
            self.updateComposer()
        })
        remove.accessibilityLabel = "画像 \(number) を外す"
        remove.accessibilityIdentifier = "talk.attachment.remove"
        remove.translatesAutoresizingMaskIntoConstraints = false
        tile.addSubview(thumb); tile.addSubview(remove)
        NSLayoutConstraint.activate([
            tile.widthAnchor.constraint(equalToConstant: side + 8),
            tile.heightAnchor.constraint(equalToConstant: side + 8),
            thumb.leadingAnchor.constraint(equalTo: tile.leadingAnchor),
            thumb.bottomAnchor.constraint(equalTo: tile.bottomAnchor),
            thumb.widthAnchor.constraint(equalToConstant: side),
            thumb.heightAnchor.constraint(equalToConstant: side),
            remove.trailingAnchor.constraint(equalTo: tile.trailingAnchor),
            remove.topAnchor.constraint(equalTo: tile.topAnchor),
            remove.widthAnchor.constraint(equalToConstant: 26),
            remove.heightAnchor.constraint(equalToConstant: 26)
        ])
        return tile
    }
    /// A row brought back with a saved draft has no small copy of its own: it is read from the server.
    private func loadServerThumb(_ thumb: UIImageView, path: String) {
        guard let url = FileOpen.contentURL(base: store.base, path: path) else { return }
        let side = Self.tileSide
        Task { [weak thumb] in
            let image = await HermesImageLoader.shared.image(for: url.absoluteString, size: .init(CGSize(width: side, height: side), scale: 3, fill: true))
            if let image, let thumb, thumb.image == nil { thumb.image = image }
        }
    }
    private var thumbRecords: [ObjectIdentifier: String] = [:]
    private var menuAttachable = false
    @objc private func enlargeAttachment(_ gesture: UITapGestureRecognizer) {
        guard let view = gesture.view as? UIImageView, let id = thumbRecords[ObjectIdentifier(view)] else { return }
        if !enlargeAttachment(id: id, shown: view.image), view.image == nil,
           let record = store.attachments.first(where: { $0.id == id }) {
            // Its small copy could not be read (offline when the draft came back): try again.
            loadServerThumb(view, path: record.path)
        }
    }
    /// The attached picture, full screen: pinch and double-tap zoom as in the room.
    /// The uploaded copy when the phone still has it; otherwise the server's.
    @discardableResult
    func enlargeAttachment(id: String, shown: UIImage? = nil) -> Bool {
        guard presentedViewController == nil, let record = store.attachments.first(where: { $0.id == id }) else { return false }
        let local = (record.image ?? record.thumbnail).flatMap(UIImage.init(data:))
        let source = local == nil ? FileOpen.contentURL(base: store.base, path: record.path)?.absoluteString : ""
        guard let image = local ?? shown, let source else { return false }
        input.resignFirstResponder()
        let viewer = UIHostingController(rootView: HermesPictureViewer(image: image, source: source, identifierPrefix: "talk.attachment")
            .onDisappear { [weak store] in store?.setAnswerCover(.picker, false) })
        viewer.modalPresentationStyle = .fullScreen
        store.setAnswerCover(.picker, true)
        present(viewer, animated: !UIAccessibility.isReduceMotionEnabled)
        return true
    }
    /// A picture from the pasteboard, or from the picker, on its way to the
    /// same reduction and upload the photo picker has always used.
    private func adopt(_ image: UIImage) {
        Task.detached(priority: .userInitiated) { [weak self] in
            let data = TalkAttachment.jpeg(image)
            Task { @MainActor [weak self] in
                guard let self else { return }
                if let data { await self.store.attach(data) } else { self.store.attachmentRejected() }
                self.updateComposer()
            }
        }
    }
    /// The menu's way in: the words go in at the cursor, the picture is attached.
    private func pasteImage(preferVideo: Bool = false) {
        let paste = TalkPaste.take(preferVideo: preferVideo)
        if let text = paste.text { input.insertPastedText(text) }
        if let image = paste.image { adopt(image) }
        if let video = paste.video { adoptVideo(video) }
    }
    private func adoptVideo(_ provider: NSItemProvider) {
        Task { await store.attachVideo(VideoSelection(provider: provider)); updateComposer() }
    }
    private func pickVideo() {
        store.setAnswerCover(.picker, true)
        pickingVideo = true
        var config = PHPickerConfiguration(photoLibrary: .shared())
        config.filter = .videos; config.selectionLimit = 1
        config.preferredAssetRepresentationMode = .current
        let picker = PHPickerViewController(configuration: config); picker.delegate = self
        present(picker, animated: !UIAccessibility.isReduceMotionEnabled)
    }
    private func pickImage() {
        store.setAnswerCover(.picker, true)
        pickingVideo = false
        var config = PHPickerConfiguration(photoLibrary: .shared())
        config.filter = .images; config.selectionLimit = 1
        let picker = PHPickerViewController(configuration: config); picker.delegate = self
        present(picker, animated: !UIAccessibility.isReduceMotionEnabled)
    }
    func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
        picker.dismiss(animated: !UIAccessibility.isReduceMotionEnabled) { [weak store] in
            store?.setAnswerCover(.picker, false)
        }
        guard let provider = results.first?.itemProvider else { return }
        if pickingVideo {
            adoptVideo(provider)
            return
        }
        provider.loadObject(ofClass: UIImage.self) { [weak self] value, _ in
            // The same reduction the web app applies before its upload: the
            // server accepts a body of 6 MB, base64 included, and a phone photo
            // sent at full size came back 413 on 2026-09-15.
            let data = (value as? UIImage).flatMap(TalkAttachment.jpeg)
            Task { @MainActor in
                guard let self else { return }
                if let data { await self.store.attach(data) } else { self.store.attachmentRejected() }
                self.updateComposer()
            }
        }
    }
    private func showPrompts() {
        let sheet = UIHostingController(rootView: TalkPromptHistoryView(store: store.prompts) { [weak self] text in
            self?.insertCommand(text)
        }.onDisappear { [weak store] in store?.setAnswerCover(.prompts, false) })
        store.setAnswerCover(.prompts, true)
        sheet.view.accessibilityIdentifier = "talk.prompts"
        present(sheet, animated: !UIAccessibility.isReduceMotionEnabled)
    }
    private func insertCompact() {
        if let entry = store.slash.entry(for: "/compact") { store.slash.remember(entry) }
        insertCommand("/compact")
    }
    private func insertCommand(_ text: String) {
        input.text = input.text.isEmpty ? text : input.text + "\n" + text
        textViewDidChange(input); input.becomeFirstResponder()
    }
    private func persistCommands() {
        if !store.dryRun && !store.sessionID.isEmpty { UserDefaults.standard.set(commands, forKey: commandsKey) }
        rebuildMenu()
    }
    private func rebuildMenu() {
        // The palette the "/" button used to open (owner 2026-12-14).
        var entries: [UIMenuElement] = [
            UIAction(title: TalkSelectCopy.slash, image: UIImage(systemName: "command"),
                     attributes: store.attaching || store.videos.busy ? .disabled : []) { [weak self] _ in self?.showSlash() }
        ]
        guard menuAttachable else { attach.menu = UIMenu(children: entries); return }
        if store.snapshot?.offersUpload != false {
            entries += [
                UIAction(title: "写真を添付", image: UIImage(systemName: "photo"), attributes: store.canAttach ? [] : .disabled) { [weak self] _ in self?.pickImage() },
                UIAction(title: "動画を選ぶ", image: UIImage(systemName: "video"), attributes: store.canAttach ? [] : .disabled) { [weak self] _ in self?.pickVideo() },
                // Only metadata is asked here: reading the board itself would
                // show the "pasted from" banner every time the menu is built.
                UIAction(title: "動画を貼り付け", image: UIImage(systemName: "doc.on.clipboard"),
                         attributes: store.canAttach && TalkPaste.canPasteVideo() ? [] : .disabled) { [weak self] _ in self?.pasteImage(preferVideo: true) },
                UIAction(title: "画像を貼り付け", image: UIImage(systemName: "doc.on.clipboard"),
                         attributes: store.canAttach && TalkPaste.canPasteImage() ? [] : .disabled) { [weak self] _ in self?.pasteImage() }
            ]
        }
        if store.slash.agent != "agy" || store.slash.entry(for: "/compact")?.selectable == true {
            entries.append(UIAction(title: "/compact", image: UIImage(systemName: "text.bubble")) { [weak self] _ in self?.insertCompact() })
        }
        entries.append(UIAction(title: "よく使う文面", image: UIImage(systemName: "clock.arrow.circlepath"),
                                attributes: hasPrompts ? [] : .disabled) { [weak self] _ in self?.showPrompts() })
        if !store.failedDrafts.entries.isEmpty {
            let copies = store.failedDrafts.entries.map { entry in
                let status = entry.unconfirmed ? "届いたか確かめられませんでした" : "送れませんでした"
                let preview = entry.text.replacingOccurrences(of: "\n", with: " ").prefix(24)
                return UIMenu(title: "\(status)　\(preview)", children: [
                    UIAction(title: "原文をコピー", image: UIImage(systemName: "doc.on.doc")) { _ in
                        UIPasteboard.general.string = entry.text
                    },
                    UIAction(title: "控えを削除", attributes: .destructive) { [weak self] _ in
                        self?.store.failedDrafts.remove(entry.id)
                    }
                ])
            }
            entries.append(UIMenu(title: "送れなかった文・届いたか分からない文", children: copies))
        }
        for command in commands {
            let label = String(command.replacingOccurrences(of: "\n", with: " ").prefix(24))
            entries.append(UIMenu(title: label, children: [
                UIAction(title: "挿入") { [weak self] _ in self?.insertCommand(command) },
                UIAction(title: "登録を解除", attributes: .destructive) { [weak self] _ in
                    guard let self else { return }
                    let alert = UIAlertController(title: "このクイックコマンドの登録を解除しますか？", message: label, preferredStyle: .alert)
                    self.store.setAnswerCover(.alert, true)
                    alert.addAction(UIAlertAction(title: "戻る", style: .cancel) { [weak self] _ in
                        self?.store.setAnswerCover(.alert, false)
                    })
                    alert.addAction(UIAlertAction(title: "解除", style: .destructive) { [weak self] _ in
                        self?.store.setAnswerCover(.alert, false)
                        self?.commands.removeAll { $0 == command }; self?.persistCommands()
                    })
                    self.present(alert, animated: !UIAccessibility.isReduceMotionEnabled)
                }
            ]))
        }
        let empty = input.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let canRegister = !store.sessionID.isEmpty
        let registerTitle = commands.count >= 12 ? "登録は12件まで" : "入力をクイックコマンドに登録"
        entries.append(UIAction(title: canRegister ? registerTitle : "起動後にクイックコマンドを登録できます",
            image: UIImage(systemName: "bookmark"), attributes: !canRegister || empty || commands.count >= 12 ? .disabled : []) { [weak self] _ in
                guard let self, !self.store.sessionID.isEmpty, !self.commands.contains(self.input.text) else { return }
                self.commands.append(self.input.text); self.persistCommands()
            })
        attach.menu = UIMenu(children: entries)
    }
    private func mergeAgyDraftIntoInput() -> Bool {
        let latest = store.shownDraft(store.draft)
        guard store.sharesAgyDraft, latest != shownDraft, latest != input.text else { return true }
        // A reply can prepend text while the current view is typing or still has marked text.
        guard input.markedTextRange == nil else { return false }
        let typed = input.text ?? ""
        let addition = latest.hasSuffix(shownDraft) ? String(latest.dropLast(shownDraft.count)) : latest + "\n"
        let caret = input.selectedRange
        input.text = addition + typed
        input.selectedRange = NSRange(location: caret.location + addition.utf16.count, length: caret.length)
        return true
    }
    func textViewDidChange(_ textView: UITextView) {
        guard mergeAgyDraftIntoInput() else { return }
        // Defer programmatic restoration until Japanese marked text is committed.
        if input.markedTextRange == nil, let deferredDraft {
            self.deferredDraft = nil
            input.text = deferredDraft.isEmpty ? input.text : deferredDraft + (input.text.isEmpty ? "" : "\n" + input.text)
        }
        store.saveDraft(store.fullDraft(typed: textView.text))
        // A picture's path pasted or inserted as text has just become a row:
        // take its line out of the input too, or the next edit would send it twice.
        let shown = store.shownDraft(store.draft)
        if input.markedTextRange == nil, shown != input.text {
            // The caret keeps its place in the words: what was hidden before it is taken off it.
            let text = input.text as NSString
            let caret = min(input.selectedRange.location, text.length)
            let before = (store.shownDraft(text.substring(to: caret)) as NSString).length
            input.text = shown
            input.selectedRange = NSRange(location: min(before, (shown as NSString).length), length: 0)
        }
        shownDraft = textView.text
        placeholder.isHidden = !textView.text.isEmpty
        updateComposer()
    }
    private func updateSendColor() {
        let hasText = !store.fullDraft(typed: input.text).trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        send.configuration?.background.backgroundColor = hasText ? UIColor(named: "Accent") : .tertiarySystemFill
        send.configuration?.baseForegroundColor = hasText ? .white : .secondaryLabel
    }
    private func resizeInput() {
        guard input.bounds.width > 0, let font = input.font else { return }
        let minimum = max(36, ceil(font.lineHeight) + 12)
        let maximum = ceil(font.lineHeight * 6) + 12
        let fitting = input.sizeThatFits(CGSize(width: input.bounds.width, height: .greatestFiniteMagnitude)).height
        let height = min(maximum, max(minimum, ceil(fitting)))
        if abs(textHeight.constant - height) > 0.5 { textHeight.constant = height }
        input.isScrollEnabled = fitting > maximum
    }
    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        scheduleTranscriptMount()
        if view.window != nil, let scroll = transcriptScroll { scrolling.attach(scroll) }
        resizeInput()
        composer.layer.shadowPath = UIBezierPath(roundedRect: composer.bounds, cornerRadius: composer.layer.cornerRadius).cgPath
        let guide = view.keyboardLayoutGuide.layoutFrame
        let value = "card=\(composer.frame) guide=\(guide) gap=\(guide.minY - composer.frame.maxY) body=\(host.view.frame)"
        if value != lastGeometry {
            lastGeometry = value; logger.info("\(value, privacy: .public)")
        }
    }
}
