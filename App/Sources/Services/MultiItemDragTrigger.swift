import AppKit
import SwiftUI
import UniformTypeIdentifiers
import SevenZipKit

/// Writes one archive entry to disk on demand, as an `NSFilePromiseProvider`
/// — the AppKit type Finder itself uses for multi-item drag-and-drop.
/// Unlike SwiftUI's `.onDrag`/`NSItemProvider`, a set of these handed to
/// `NSView.beginDraggingSession(with:event:source:)` lands as separate loose
/// files in Finder, one per provider — which is exactly the gap `.onDrag`
/// can't close for a `Table` multi-selection (only the row the drag started
/// from is ever included, regardless of how much else is selected).
///
/// Also declares `DragOut.crossArchiveTypeIdentifier` alongside its normal
/// file-promise types (see the `writableTypes`/`pasteboardPropertyList`
/// overrides below), so a *different* 7ZIP4MAC window can recognize this
/// same item as "an entry from one of our own archives". That data really
/// does land on the drag pasteboard — confirmed by reading it directly via
/// `NSDraggingInfo.draggingPasteboard` in `CrossArchiveDropTarget`. It does
/// *not*, however, surface through `NSDraggingInfo.itemProviders` (the
/// bridge SwiftUI's own `.onDrop` reads incoming drops through), which only
/// recognizes types a plain `NSPasteboardItem` declares — that's why this
/// one item needs its own dedicated AppKit drop destination instead of
/// being picked up by `.onDrop` like a normal file drop.
private final class ArchiveEntryFilePromiseProvider: NSFilePromiseProvider, NSFilePromiseProviderDelegate {
    private let archiveURL: URL
    private let entryPath: String
    private let entryName: String
    private let password: String?
    private let crossArchiveTransferData: Data?
    /// Shared across every provider `beginMultiDrag` creates for the same
    /// drag, so a multi-item selection shows one steady progress panel
    /// instead of one per item — see `DragProgressPanelController`'s doc
    /// comment.
    private let panelController: DragProgressPanelController

    init(
        archiveURL: URL, entryPath: String, entryName: String, password: String?,
        typeIdentifier: String, panelController: DragProgressPanelController
    ) {
        self.archiveURL = archiveURL
        self.entryPath = entryPath
        self.entryName = entryName
        self.password = password
        self.panelController = panelController
        let transfer = DragOut.EntryTransfer(archiveURL: archiveURL, entryPath: entryPath)
        self.crossArchiveTransferData = try? JSONEncoder().encode(transfer)
        super.init()
        fileType = typeIdentifier
        delegate = self
    }

    override func writableTypes(for pasteboard: NSPasteboard) -> [NSPasteboard.PasteboardType] {
        var types = super.writableTypes(for: pasteboard)
        if crossArchiveTransferData != nil {
            types.append(NSPasteboard.PasteboardType(DragOut.crossArchiveTypeIdentifier))
        }
        return types
    }

    override func pasteboardPropertyList(forType type: NSPasteboard.PasteboardType) -> Any? {
        if type.rawValue == DragOut.crossArchiveTypeIdentifier {
            return crossArchiveTransferData
        }
        return super.pasteboardPropertyList(forType: type)
    }

    func filePromiseProvider(_ filePromiseProvider: NSFilePromiseProvider, fileNameForType fileType: String) -> String {
        entryName
    }

    func filePromiseProvider(
        _ filePromiseProvider: NSFilePromiseProvider,
        writePromiseTo url: URL,
        completionHandler: @escaping @Sendable (Error?) -> Void
    ) {
        // Capture plain, Sendable values only — not `self` (an NSObject
        // subclass, not Sendable) — to satisfy Swift 6 strict concurrency.
        let entryPath = entryPath
        let archiveURL = archiveURL
        let password = password
        let entryName = entryName
        let panelController = panelController
        // Publishing a `Progress` for Finder's own UI to pick up (tried
        // 2026-09-21) doesn't work: Finder has nothing to show progress
        // *for* while extraction writes to our hidden scratch directory,
        // since nothing is happening yet at `url` itself. This shows our
        // *own* floating panel instead, reusing the exact same
        // `ProgressPanelView` Extract's toolbar/menu action uses (see
        // `DragProgressPanelController`'s doc comment for why it's a real
        // key/active panel, not a non-activating one, and why it's shared
        // across a multi-item drag), one phase at a time: extraction first,
        // then the move into `url` (see `DragOut.moveWithProgress`: an
        // instant same-volume rename in the common case, genuinely
        // progress-worthy only crossing volumes).
        // `Task` itself is only assigned once the initializer below returns
        // (synchronously) — this box lets the closure reach the very task
        // it's running in, so ProgressPanelView's Cancel button can stop it.
        final class TaskBox: @unchecked Sendable { var task: Task<Void, Never>? }
        let box = TaskBox()
        box.task = Task { @MainActor in
            let item = panelController.beginItem(path: entryPath, itemName: entryName)
            item.onCancel = { box.task?.cancel() }
            defer { panelController.finishItem(item) }
            do {
                // Finder starts every promised item at once; this holds the
                // extra ones back so only a couple hit the archive together.
                try await panelController.acquireSlot()
                defer { panelController.releaseSlot() }
                let staged = try await DragOut.extractStaged(
                    entryPath: entryPath, archiveURL: archiveURL, password: password,
                    stagingIn: url.deletingLastPathComponent()
                ) { info in
                    Task { @MainActor in item.report(info) }
                }
                let extractedURL = staged.item
                defer { try? FileManager.default.removeItem(at: staged.staging) }
                if Task.isCancelled { throw CancellationError() }
                if FileManager.default.fileExists(atPath: url.path) {
                    try FileManager.default.removeItem(at: url)
                }
                // Normally a rename inside the destination volume: no second
                // stage. Only a real copy gets its own.
                if !DragOut.isSameVolume(extractedURL, url) { item.phase = .moving }
                try await DragOut.moveWithProgress(from: extractedURL, to: url) { copied, total in
                    Task { @MainActor in
                        item.report(ProgressInfo(
                            fractionCompleted: total > 0 ? Double(copied) / Double(total) : 1,
                            processedBytes: copied, totalBytes: total,
                            bytesPerSecond: 0, estimatedTimeRemaining: nil, currentFile: nil
                        ))
                    }
                }
                completionHandler(nil)
            } catch {
                // Whatever is at `url` now is a partial copy (we cleared the
                // spot before moving); leave nothing behind, not a 0-byte file.
                try? FileManager.default.removeItem(at: url)
                completionHandler(error)
            }
        }
    }
}

/// A transparent AppKit view overlaid on a `Table` row's Name cell — but
/// only for rows that are already part of a multi-selection (see
/// `EntryDragModifier`). It disambiguates the very same mouse-down between a
/// real drag (begins a genuine multi-item `NSDraggingSession`, one loose
/// file per selected entry) and a plain click (forwarded as an ordinary
/// single-selection click, matching what clicking an already-selected
/// `Table` row normally does) — the classic AppKit "wait past the drag
/// threshold, then decide" pattern, since SwiftUI's own `Table` never sees
/// this mouse-down at all while this view is on top of it.
final class MultiItemDragTriggerView: NSView, NSDraggingSource {
    var entries: [ArchiveEntry] = []
    var archiveURL: URL?
    var password: String?
    var onPlainClick: (() -> Void)?
    var onDoubleClick: (() -> Void)?

    override func hitTest(_ point: NSPoint) -> NSView? {
        // Only this view itself is ever hit — there's nothing beneath it to
        // delegate to (it exists purely to intercept the gesture).
        bounds.contains(point) ? self : nil
    }

    override func mouseDown(with event: NSEvent) {
        if event.clickCount >= 2 {
            onDoubleClick?()
            return
        }
        guard let window, let archiveURL, !entries.isEmpty else {
            onPlainClick?()
            return
        }

        // Classic click-vs-drag disambiguation: keep pulling events until
        // either the pointer moves past the drag threshold (→ real drag) or
        // the button comes up first (→ plain click, no drag happened).
        let startLocation = event.locationInWindow
        let dragThreshold: CGFloat = 4
        var didDrag = false
        while let next = window.nextEvent(
            matching: [.leftMouseDragged, .leftMouseUp],
            until: .distantFuture,
            inMode: .eventTracking,
            dequeue: true
        ) {
            if next.type == .leftMouseUp { break }
            let dx = next.locationInWindow.x - startLocation.x
            let dy = next.locationInWindow.y - startLocation.y
            if hypot(dx, dy) > dragThreshold {
                didDrag = true
                break
            }
        }

        if didDrag {
            beginMultiDrag(with: event, archiveURL: archiveURL)
        } else {
            onPlainClick?()
        }
    }

    private func beginMultiDrag(with event: NSEvent, archiveURL: URL) {
        let icon = NSWorkspace.shared.icon(for: .data)
        // One controller for every item of *this* drag, so a multi-selection
        // shows a single steady progress panel instead of one per item.
        let listed = OpenArchiveWindowRegistry.viewModel(for: archiveURL)?.entries ?? []
        let panelController = DragProgressPanelController(expected: entries.map { entry in
            (path: entry.path, name: entry.name, bytes: DragOut.uncompressedSize(forEntryPath: entry.path, in: listed))
        })
        let items: [NSDraggingItem] = entries.map { entry in
            let provider = ArchiveEntryFilePromiseProvider(
                archiveURL: archiveURL,
                entryPath: entry.path,
                entryName: entry.name,
                password: password,
                typeIdentifier: DragOut.typeIdentifier(for: entry),
                panelController: panelController
            )
            let draggingItem = NSDraggingItem(pasteboardWriter: provider)
            draggingItem.setDraggingFrame(bounds, contents: icon)
            return draggingItem
        }
        beginDraggingSession(with: items, event: event, source: self)
    }

    func draggingSession(_ session: NSDraggingSession, sourceOperationMaskFor context: NSDraggingContext) -> NSDragOperation {
        .copy
    }
}

/// SwiftUI wrapper for `MultiItemDragTriggerView`. Placed as an overlay only
/// on rows that are part of a multi-selection — see `EntryDragModifier`.
struct MultiItemDragTrigger: NSViewRepresentable {
    let entries: [ArchiveEntry]
    let archiveURL: URL
    let password: String?
    let onPlainClick: () -> Void
    let onDoubleClick: () -> Void

    func makeNSView(context: Context) -> MultiItemDragTriggerView {
        let view = MultiItemDragTriggerView()
        configure(view)
        return view
    }

    func updateNSView(_ nsView: MultiItemDragTriggerView, context: Context) {
        configure(nsView)
    }

    private func configure(_ view: MultiItemDragTriggerView) {
        view.entries = entries
        view.archiveURL = archiveURL
        view.password = password
        view.onPlainClick = onPlainClick
        view.onDoubleClick = onDoubleClick
    }
}
