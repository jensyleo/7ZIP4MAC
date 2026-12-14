import Foundation
import Observation
import SevenZipKit

/// Drives the archive window: opening an archive, tracking load state, and
/// exposing the (sortable) list of entries to the UI.
///
/// All logic lives here; the Views only render `state`, `entries` and forward
/// user intents (`open`, `sort`) back to this model.
@MainActor
@Observable
public final class ArchiveViewModel {

    /// The lifecycle of the window's content.
    public enum State: Equatable {
        case empty
        case loading(URL)
        case loaded(Archive)
        case failed(message: String)
    }

    /// The lifecycle of an extraction operation.
    public enum ExtractionState: Equatable {
        case idle
        case running(ProgressInfo)
        /// `destination` is the folder extraction ran into; `revealTargets`
        /// are the specific item(s) Finder should select — for a flat
        /// single/multi-file extraction that's the extracted file(s), not
        /// the folder itself (selecting the folder would show it one level
        /// up, inside its parent, instead of opening straight to the file).
        case finished(destination: URL, revealTargets: [URL], overwritePolicy: ExtractionRequest.OverwritePolicy)
        case failed(message: String)
    }

    public private(set) var state: State = .empty

    public private(set) var extractionState: ExtractionState = .idle

    /// Entries of the currently loaded archive, in the current sort order.
    public private(set) var entries: [ArchiveEntry] = []

    /// The macOS clutter (`__MACOSX`, `._*`, `.DS_Store`…) in the open archive,
    /// whether or not it is shown while browsing.
    public private(set) var macOSJunk: MacOSJunk.Summary = .none

    /// What the user is being asked to confirm removing, if anything.
    public private(set) var pendingJunkRemoval: MacOSJunk.Summary?

    /// Whether Tools ▸ Remove macOS Junk Files has anything to remove.
    public var canRemoveMacOSJunk: Bool { archive != nil && !macOSJunk.isEmpty }

    /// The folder currently being browsed inside the archive ("" == root).
    public private(set) var currentFolder: String = ""

    /// The rows to show for `currentFolder`: its direct child files plus any
    /// subfolders (synthesized from entry paths when not listed explicitly).
    public private(set) var visibleEntries: [ArchiveEntry] = []

    /// Whether to show "hidden" entries (names starting with "." and
    /// `__MACOSX`, e.g. `.DS_Store`) — off by default, mirrored from
    /// ``AppSettings/showHiddenEntries``.
    public var showHiddenEntries: Bool = false {
        didSet { recomputeVisible() }
    }

    /// The current sort order applied to `entries`.
    public var sortOrder: [KeyPathComparator<ArchiveEntry>] = [
        KeyPathComparator(\ArchiveEntry.name, order: .forward)
    ] {
        didSet { applySort() }
    }

    private let serviceProvider: @Sendable () throws -> ArchiveServing
    private var loadTask: Task<Void, Never>?
    private var extractTask: Task<Void, Never>?

    /// Called with the archive's URL whenever one is successfully opened.
    /// The app uses this to record recents.
    public var onArchiveOpened: ((URL) -> Void)?

    /// - Parameter serviceProvider: Produces the service used to open archives.
    ///   Injected so tests can supply a fake without the bundled engine.
    public init(serviceProvider: @escaping @Sendable () throws -> ArchiveServing) {
        self.serviceProvider = serviceProvider
    }

    /// Convenience initialiser wiring the production service over the bundled engine.
    public convenience init() {
        self.init(serviceProvider: {
            let executable = try BundledEngine.resolve()
            return ArchiveService(executable: executable, fallback: BundledEngine.resolveFallback())
        })
    }

    // MARK: - Derived state

    public var archiveURL: URL? {
        switch state {
        case .loaded(let archive): return archive.url
        case .loading(let url): return url
        case .empty, .failed: return nil
        }
    }

    /// Where entry-level operations (extract, test, Quick Look, drag-out)
    /// should actually read from — see ``Archive/effectiveURL``. Equal to
    /// ``archiveURL`` except for an unwrapped single-stream archive
    /// (`.tar.bz2`, `.tar.gz`, …), where it's the real archive extracted
    /// from inside it.
    public var effectiveArchiveURL: URL? {
        switch state {
        case .loaded(let archive): return archive.effectiveURL
        case .loading(let url): return url
        case .empty, .failed: return nil
        }
    }

    public var archive: Archive? {
        if case .loaded(let archive) = state { return archive }
        return nil
    }

    public var isLoading: Bool {
        if case .loading = state { return true }
        return false
    }

    public var isExtracting: Bool {
        if case .running = extractionState { return true }
        return false
    }

    // MARK: - Intents

    /// The archive currently awaiting a password (drives the unlock prompt).
    public private(set) var pendingPasswordURL: URL?
    /// True when the last password attempt for `pendingPasswordURL` was wrong.
    public private(set) var passwordAttemptFailed = false

    /// Wrong-password attempts for the current unlock prompt. Resets back to
    /// the empty state after `maxPasswordAttempts` to avoid leaving the
    /// archive half-open in a confusing state (browsable but unusable).
    public private(set) var passwordAttemptCount = 0
    public let maxPasswordAttempts = 3

    /// The password used to open the current archive, if any — kept only in
    /// memory for this session (never persisted) so in-place edits
    /// (Add/Delete/Move/Copy), Quick Look, and drag-out on an encrypted
    /// archive don't need to re-prompt for every single operation. Cleared
    /// when the archive closes.
    public private(set) var sessionPassword: String?

    /// Opens an archive at the given URL, replacing any current content. If
    /// it turns out to be encrypted, the unlock prompt is shown.
    public func open(url: URL, password: String? = nil) {
        // A later volume of a split archive (…7z.002) opens through the first.
        attemptOpen(url: SplitVolumes.firstVolume(for: url), password: password)
    }

    /// Submits a password entered in the unlock prompt.
    public func submitPassword(_ password: String) {
        guard let url = pendingPasswordURL else { return }
        // The archive is already loaded and browsable: only its entries'
        // *content* is encrypted, so listing it again with the password
        // can't validate anything (the engine only needs the password once
        // it decrypts real bytes) — it would just re-read every volume, which
        // takes minutes on a network volume, and reset the folder being
        // viewed. Keep the password for extraction instead.
        if case .loaded(let archive) = state, archive.url == url {
            sessionPassword = password
            pendingPasswordURL = nil
            passwordAttemptFailed = false
            passwordAttemptCount = 0
            return
        }
        attemptOpen(url: url, password: password)
    }

    /// Dismisses the unlock prompt without opening. An archive left "open but
    /// locked" invites mistakes (browsing without being able to extract), so
    /// cancelling — via the Cancel button or Escape, which are the same
    /// action — resets all the way back to the empty state, as if the app
    /// had just launched, rather than leaving it half-open.
    public func cancelPasswordEntry() {
        pendingPasswordURL = nil
        passwordAttemptFailed = false
        passwordAttemptCount = 0
        close()
    }

    private func attemptOpen(url: URL, password: String?) {
        loadTask?.cancel()
        extractTask?.cancel()
        extractionState = .idle
        cleanupStagingDirectory()
        state = .loading(url)
        entries = []
        macOSJunk = .none
        currentFolder = ""
        visibleEntries = []

        loadTask = Task { [serviceProvider] in
            do {
                let service = try serviceProvider()
                let archive = try await service.open(archiveAt: url, password: password)
                if Task.isCancelled { return }
                self.state = .loaded(archive)
                self.applySort()
                self.macOSJunk = MacOSJunk.summary(of: archive.entries)
                self.pendingPasswordURL = nil
                self.passwordAttemptFailed = false
                self.passwordAttemptCount = 0
                self.sessionPassword = password
                self.onArchiveOpened?(archive.url)
                // Some archives encrypt only entry *content*, not names/headers
                // — listing such an archive succeeds without ever needing a
                // password (7-Zip only asks for one once it has to decrypt
                // actual bytes). If we let that slide, the first Extract/Add/
                // etc. on an encrypted entry runs with no password at all,
                // and the engine falls back to an interactive prompt that
                // hangs against our closed stdin ("Break signaled", exit 255).
                // Ask for the password proactively in that case — the
                // archive is already loaded and browsable underneath, so
                // cancelling just means "browse only, don't extract yet".
                if password == nil, archive.entries.contains(where: \.isEncrypted) {
                    self.pendingPasswordURL = url
                }
            } catch is CancellationError {
                return
            } catch ArchiveError.wrongPassword {
                // Count every real wrong-password result even if a newer
                // attempt superseded (cancelled) this Task in the meantime —
                // the engine still genuinely rejected this password, and a
                // user retyping quickly shouldn't get extra free attempts.
                if password?.isEmpty == false {
                    self.passwordAttemptCount += 1
                    if self.passwordAttemptCount >= self.maxPasswordAttempts {
                        self.cancelPasswordEntry()
                        return
                    }
                }
                if Task.isCancelled { return }
                self.passwordAttemptFailed = (password?.isEmpty == false)
                self.pendingPasswordURL = url
                self.state = .empty
            } catch {
                if Task.isCancelled { return }
                self.state = .failed(message: error.displayMessage)
            }
        }
    }

    /// Clears the window back to its empty state.
    public func close() {
        loadTask?.cancel()
        loadTask = nil
        extractTask?.cancel()
        extractTask = nil
        testToken = nil
        testTask?.cancel()
        testTask = nil
        isTesting = false
        testProgress = nil
        extractionState = .idle
        cleanupStagingDirectory()
        state = .empty
        entries = []
        macOSJunk = .none
        currentFolder = ""
        visibleEntries = []
        sessionPassword = nil
    }

    /// Deletes the currently-loaded archive's staging directory, if it has
    /// one (an unwrapped `.tar.bz2`/`.tar.gz`/… — see
    /// ``Archive/stagingDirectory``). Called before replacing or clearing
    /// `state`, so that scratch directory never outlives the archive it was
    /// extracted for.
    private func cleanupStagingDirectory() {
        guard case .loaded(let archive) = state, let staging = archive.stagingDirectory else { return }
        try? FileManager.default.removeItem(at: staging)
    }

    // MARK: - Extraction

    /// Extracts the loaded archive into `folder`, creating a subfolder named
    /// after the archive. When `selectedPaths` is non-empty, only those entries
    /// are extracted.
    public func extract(
        into folder: URL,
        selectedPaths: [String] = [],
        intoSubfolder: Bool = true,
        flattenPaths: Bool = false,
        overwritePolicy: ExtractionRequest.OverwritePolicy = .overwrite
    ) {
        guard case .loaded(let archive) = state else { return }
        extractTask?.cancel()
        extractionState = .running(.zero)

        let destination = intoSubfolder
            ? folder.appending(
                path: archive.url.deletingPathExtension().lastPathComponent,
                directoryHint: .isDirectory
              )
            : folder
        let total = uncompressedSize(of: archive, paths: selectedPaths)
        let request = ExtractionRequest(
            archiveURL: archive.effectiveURL,
            destinationURL: destination,
            password: sessionPassword,
            selectedPaths: selectedPaths,
            overwritePolicy: overwritePolicy,
            totalUncompressedSize: total,
            flattenPaths: flattenPaths
        )
        // What Finder should select afterwards:
        //  • whole archive → the destination folder itself;
        //  • flat file selection → the extracted file(s) (which sit directly
        //    in the destination);
        //  • preserved selection (a folder, or files with paths) → each
        //    selected item at its recreated location under the destination,
        //    so Finder opens right to it instead of showing the destination
        //    folder selected inside its own parent.
        let revealTargets: [URL]
        if selectedPaths.isEmpty {
            revealTargets = [destination]
        } else if flattenPaths {
            revealTargets = selectedPaths.map { destination.appendingPathComponent(($0 as NSString).lastPathComponent) }
        } else {
            // `selectedPaths` are entry names from inside the archive, not
            // necessarily trustworthy — a crafted "../../etc/passwd" would
            // otherwise make Finder reveal a location outside `destination`
            // (found in security audit, 2026-09-17). 7-Zip itself sanitizes
            // ".."/"." out of the real extraction path, so this mirrors that
            // to keep pointing Finder at where the actual extracted file
            // ends up, rather than trusting the raw entry name.
            revealTargets = selectedPaths.map { destination.appendingPathComponent(Self.sanitizedRelativePath($0)) }
        }

        extractTask = Task { [serviceProvider] in
            do {
                let service = try serviceProvider()
                try await service.extract(request) { info in
                    Task { @MainActor in
                        if case .running(let current) = self.extractionState,
                           let next = info.advancing(from: current) {
                            self.extractionState = .running(next)
                        }
                    }
                }
                if Task.isCancelled { return }
                self.extractionState = .finished(destination: destination, revealTargets: revealTargets, overwritePolicy: overwritePolicy)
            } catch is CancellationError {
                self.extractionState = .idle
            } catch ArchiveError.cancelled {
                self.extractionState = .idle
            } catch {
                self.extractionState = .failed(message: error.displayMessage)
            }
        }
    }

    /// Cancels a running extraction.
    public func cancelExtraction() {
        extractTask?.cancel()
        extractTask = nil
        extractionState = .idle
    }

    /// Dismisses the finished/failed extraction result, returning to idle.
    public func dismissExtractionResult() {
        extractionState = .idle
    }

    // MARK: - Test

    /// Message from the last integrity test, shown in an alert.
    public private(set) var testMessage: String?

    /// True while an integrity test runs. A second Test is ignored until it
    /// ends — each click used to start another full read of the archive
    /// (four at once were seen on a network volume, 2026-10-06).
    public private(set) var isTesting = false

    /// Live progress of the running test, once the engine has reported any.
    public private(set) var testProgress: ProgressInfo?
    private var testTask: Task<Void, Never>?
    private var testToken: UUID?

    /// Tests the integrity of the loaded archive, or just `selectedPaths`
    /// when given.
    ///
    /// - Parameter notifySuccess: Whether to show an alert when the test
    ///   passes. A failed/damaged result always shows, regardless.
    public func test(selectedPaths: [String] = [], notifySuccess: Bool = true) {
        guard case .loaded(let archive) = state, !isTesting else { return }
        isTesting = true
        testProgress = nil
        let token = UUID()
        testToken = token
        let basis = testBasis(for: archive, paths: selectedPaths)
        testTask = Task { [serviceProvider] in
            defer {
                if self.testToken == token {
                    self.isTesting = false
                    self.testTask = nil
                    self.testProgress = nil
                }
            }
            do {
                let service = try serviceProvider()
                let password = self.sessionPassword
                let ok = try await service.test(
                    archiveAt: archive.effectiveURL, selectedPaths: selectedPaths, password: password,
                    basis: basis
                ) { info in
                    Task { @MainActor in
                        if self.testToken == token, let next = info.advancing(from: self.testProgress) {
                            self.testProgress = next
                        }
                    }
                }
                guard self.testToken == token else { return }
                guard ok == false || notifySuccess else { return }
                let subject = selectedPaths.count == 1
                    ? "“\((selectedPaths[0] as NSString).lastPathComponent)”"
                    : selectedPaths.isEmpty
                        ? "“\(archive.url.lastPathComponent)”"
                        : "\(selectedPaths.count) selected items"
                self.testMessage = ok
                    ? "\(subject) tested OK — no errors were found."
                    : "\(subject) failed the integrity test. It may be damaged."
            } catch ArchiveError.cancelled {
                return
            } catch {
                guard self.testToken == token else { return }
                self.testMessage = error.displayMessage
            }
        }
    }

    /// Stops a running integrity test.
    public func cancelTest() {
        testToken = nil
        testTask?.cancel()
        testTask = nil
        isTesting = false
        testProgress = nil
    }

    public func dismissTest() {
        testMessage = nil
    }

    // MARK: - Edit (add / delete / move / copy)

    /// Message from the last add/delete/move/copy, shown in an alert.
    public private(set) var editMessage: String?

    /// Progress of a running Add or Copy — the same underlying `compress`/
    /// `extract` calls `extract(into:...)` reports through `extractionState`
    /// already had progress; these two just silently discarded it, leaving
    /// no indication at all that anything was happening for a large add/copy
    /// ("hace falta una barra de progreso cuando comprime" — 2026-09-21).
    /// `nil` when nothing is running.
    public private(set) var editProgress: ProgressInfo?
    private var editTask: Task<Void, Never>?

    /// Whether the running edit is a Delete. It cannot be cancelled: 7-Zip
    /// rewrites the archive into a temporary file and then puts that in place,
    /// and stopping it in the middle of that could leave the archive damaged.
    public private(set) var isDeletingEntries = false

    /// Cancels a running Add or Copy (never a Delete, see ``isDeletingEntries``).
    public func cancelEdit() {
        guard !isDeletingEntries else { return }
        editTask?.cancel()
        editTask = nil
        editProgress = nil
    }

    /// Adds files/folders into the archive — see ``addFilesCore(_:progress:)``
    /// for how — reporting the outcome via `editMessage` instead of throwing.
    public func addFiles(_ sources: [URL], notifySuccess: Bool = true) {
        guard !sources.isEmpty else { return }
        editTask?.cancel()
        editProgress = .zero
        editTask = Task {
            do {
                try await self.addFilesCore(sources) { info in
                    Task { @MainActor in
                        if let current = self.editProgress, let next = info.advancing(from: current) {
                            self.editProgress = next
                        }
                    }
                }
                self.editProgress = nil
                guard notifySuccess else { return }
                self.editMessage = sources.count == 1
                    ? "Added “\(sources[0].lastPathComponent)”."
                    : "Added \(sources.count) items."
            } catch is CancellationError {
                self.editProgress = nil
            } catch ArchiveError.cancelled {
                self.editProgress = nil
            } catch {
                self.editProgress = nil
                self.editMessage = error.displayMessage
            }
        }
    }

    /// Same operation as ``addFiles(_:notifySuccess:)``, but awaits
    /// completion and throws instead of only ever reporting failure via
    /// `editMessage` — for a caller that has something irreversible of its
    /// own to do right after (a cross-archive Move deleting the entries from
    /// their source archive) and needs to know whether this genuinely
    /// succeeded *before* doing that, not find out from an alert afterward.
    public func addFilesAwaiting(_ sources: [URL]) async throws {
        guard !sources.isEmpty else { return }
        try await addFilesCore(sources)
    }

    private struct AddFilesError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    /// Adds files/folders into the archive under the folder currently being
    /// browsed (appends via `compress`, which is `7zz a` — an append/update
    /// when the destination archive already exists) and refreshes the listing.
    ///
    /// To land items under `currentFolder` rather than always at the
    /// archive's root, each source is staged into a scratch folder that
    /// mirrors `currentFolder`'s path before compressing — `7zz a` has no
    /// "add under this internal path" option; it only takes the archive path
    /// from the source's own path relative to the working directory.
    private func addFilesCore(
        _ sources: [URL],
        progress: @escaping @Sendable (ProgressInfo) -> Void = { _ in }
    ) async throws {
        guard case .loaded(let archive) = state else { return }
        guard let format = Self.writableFormat(for: archive) else {
            throw AddFilesError(message: Self.unwritableFormatMessage(for: archive))
        }
        let folder = currentFolder
        let scratch = try FileManager.default.makeScratchDirectory(tag: "Add")
        defer { try? FileManager.default.removeItem(at: scratch) }
        let destRoot = folder.isEmpty ? scratch : scratch.appendingPathComponent(folder, isDirectory: true)
        try FileManager.default.createDirectory(at: destRoot, withIntermediateDirectories: true)
        for source in sources {
            try FileManager.default.copyItem(at: source, to: destRoot.appendingPathComponent(source.lastPathComponent))
        }
        // Whatever ended up directly inside `scratch` is what gets added —
        // either the files themselves (root) or the first folder segment of
        // `currentFolder` (preserving its nesting).
        let topLevelItems = try FileManager.default.contentsOfDirectory(at: scratch, includingPropertiesForKeys: nil)

        let service = try serviceProvider()
        let password = self.sessionPassword
        try await service.compress(
            CompressionRequest(
                destinationURL: archive.url, sourceURLs: topLevelItems, format: format, password: password,
                totalSourceSize: FileManager.default.totalSize(of: sources)
            ),
            progress: progress
        )
        try await self.reload(url: archive.url, password: password)
    }

    /// Deletes entries from the archive in place and refreshes the listing.
    /// - Parameter notifySuccess: Whether to show a confirmation alert once
    ///   done. Failures always show, regardless.
    public func deleteEntries(paths: [String], notifySuccess: Bool = true, successMessage: String? = nil) {
        guard case .loaded(let archive) = state, !paths.isEmpty else { return }
        guard !archive.isUnwrapped else {
            editMessage = Self.unwritableFormatMessage(for: archive)
            return
        }
        guard !isDeletingEntries else { return }
        isDeletingEntries = true
        editProgress = .zero
        Task { [serviceProvider] in
            defer {
                self.isDeletingEntries = false
                self.editProgress = nil
            }
            do {
                let service = try serviceProvider()
                let password = self.sessionPassword
                try await service.delete(archiveAt: archive.url, paths: paths, password: password) { info in
                    Task { @MainActor in
                        if self.isDeletingEntries, let next = info.advancing(from: self.editProgress) {
                            self.editProgress = next
                        }
                    }
                }
                try await self.reload(url: archive.url, password: password)
                guard notifySuccess else { return }
                self.editMessage = successMessage ?? (paths.count == 1
                    ? "Deleted “\((paths[0] as NSString).lastPathComponent)”."
                    : "Deleted \(paths.count) items.")
            } catch {
                self.editMessage = error.displayMessage
                // A delete that failed partway (it runs in batches) may still
                // have changed the archive, so show what is really in it.
                try? await self.reload(url: archive.url, password: self.sessionPassword)
            }
        }
    }

    /// Asks for confirmation to remove the macOS clutter from the open archive
    /// (see ``MacOSJunk``). Says so instead when there is none, or when the
    /// format can't be edited in place.
    public func requestJunkRemoval() {
        guard case .loaded(let archive) = state else { return }
        guard !archive.isUnwrapped, Self.writableFormat(for: archive) != nil else {
            editMessage = Self.unwritableFormatMessage(for: archive)
            return
        }
        guard !macOSJunk.isEmpty else {
            editMessage = "There are no macOS junk files (__MACOSX, ._*, .DS_Store…) in this archive."
            return
        }
        pendingJunkRemoval = macOSJunk
    }

    public func confirmJunkRemoval() {
        guard let request = pendingJunkRemoval else { return }
        pendingJunkRemoval = nil
        let count = request.fileCount
        deleteEntries(
            paths: request.roots,
            successMessage: count == 0
                ? "Removed the empty macOS junk folders."
                : "Removed \(count) macOS junk file\(count == 1 ? "" : "s")."
        )
    }

    public func cancelJunkRemoval() {
        pendingJunkRemoval = nil
    }

    /// Moves (or renames) an entry to a new path within the same archive.
    public func moveEntry(path: String, toPath newPath: String, notifySuccess: Bool = true) {
        guard case .loaded(let archive) = state, path != newPath else { return }
        guard newPath.isSafeArchiveRelativePath else {
            Task { @MainActor in self.editMessage = Self.destinationNotAllowedMessage }
            return
        }
        guard !archive.isUnwrapped else {
            editMessage = Self.unwritableFormatMessage(for: archive)
            return
        }
        // 7-Zip's `rn` doesn't check this itself — asked to rename onto a
        // path that's already taken, it silently creates a second entry
        // with that same name instead of erroring or replacing it, which
        // looks like data loss the next time either one is opened (whichever
        // 7-Zip happens to read first "wins", the other's content is still
        // there but orphaned under a name nothing lists as available).
        if Self.pathExists(newPath, in: archive.entries) {
            // Deferred a beat, not set synchronously: this runs right as
            // `PathPromptPanel`'s modal `NSAlert` is still tearing down, and
            // SwiftUI's own `.alert` can silently fail to present a new one
            // triggered *that* immediately after — the (also
            // Task-suspension-deferred) success path below never hits this
            // because it's already at least one run-loop turn later by the
            // time it sets `editMessage`.
            Task { @MainActor in
                self.editMessage = "An item named “\((newPath as NSString).lastPathComponent)” already exists here."
            }
            return
        }
        Task { [serviceProvider] in
            do {
                let service = try serviceProvider()
                let password = self.sessionPassword
                try await service.rename(archiveAt: archive.url, from: path, to: newPath, password: password)
                try await self.reload(url: archive.url, password: password)
                guard notifySuccess else { return }
                self.editMessage = "Moved “\((path as NSString).lastPathComponent)”."
            } catch {
                self.editMessage = error.displayMessage
            }
        }
    }

    /// Duplicates an entry to a new path within the same archive.
    ///
    /// 7-Zip's CLI has no "copy within archive" command, so this extracts the
    /// entry to a scratch folder, restages it under `newPath`, and appends it
    /// back into the same archive via `compress` (which is `7zz a`, an append
    /// when the destination already exists).
    public func copyEntry(path: String, toPath newPath: String, notifySuccess: Bool = true) {
        guard case .loaded(let archive) = state, path != newPath else { return }
        guard newPath.isSafeArchiveRelativePath else {
            Task { @MainActor in self.editMessage = Self.destinationNotAllowedMessage }
            return
        }
        guard let format = Self.writableFormat(for: archive) else {
            // Deferred a beat — see the matching comment in `moveEntry`;
            // this runs at the same "right after a modal `NSAlert` closes"
            // moment, with the same risk of SwiftUI silently failing to
            // present a new `.alert` triggered that immediately.
            let message = Self.unwritableFormatMessage(for: archive)
            Task { @MainActor in self.editMessage = message }
            return
        }
        // Unlike `rn`, `a` (what this ends up calling) does replace a
        // matching path rather than duplicating it — but still silently,
        // with no confirmation, so this is checked here for the same reason.
        if Self.pathExists(newPath, in: archive.entries) {
            Task { @MainActor in
                self.editMessage = "An item named “\((newPath as NSString).lastPathComponent)” already exists here."
            }
            return
        }
        editTask?.cancel()
        editProgress = .zero
        editTask = Task { [serviceProvider] in
            do {
                let scratch = try FileManager.default.makeScratchDirectory(tag: "Copy")
                defer { try? FileManager.default.removeItem(at: scratch) }
                let service = try serviceProvider()
                let password = self.sessionPassword

                try await service.extract(
                    ExtractionRequest(
                        archiveURL: archive.url, destinationURL: scratch, password: password, selectedPaths: [path],
                        totalUncompressedSize: self.uncompressedSize(of: archive, paths: [path])
                    ),
                    progress: { info in
                        Task { @MainActor in
                            if let current = self.editProgress, let next = info.scaled(into: 0, 0.5).advancing(from: current) {
                            self.editProgress = next
                        }
                        }
                    }
                )

                // Deliberately not `scratch.appendingPathComponent(path)`:
                // `path` is an untrusted entry name from inside the archive,
                // and something like "../../../../Users/me/.ssh/id_rsa"
                // would resolve outside `scratch` to a real file — which the
                // `moveItem` below would then relocate into the archive
                // being edited (found in security audit, 2026-09-16). This
                // walks the real extracted structure instead — see
                // `DragOut.locateExtractedItem`'s doc comment, including why
                // it also has to handle `path` naming a nested entry.
                let extractedURL = try DragOut.locateExtractedItem(forEntryPath: path, in: scratch)
                let stagedURL = scratch.appendingPathComponent(newPath)
                try FileManager.default.createDirectory(at: stagedURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                if extractedURL.standardizedFileURL != stagedURL.standardizedFileURL {
                    try FileManager.default.moveItem(at: extractedURL, to: stagedURL)
                }

                // The source handed to `compress` must be the top-level item
                // directly inside `scratch`, so its computed working directory
                // lands on `scratch` itself — otherwise `newPath`'s folder
                // structure would be lost (collapsed into just a filename).
                let topSegment = newPath.split(separator: "/", maxSplits: 1).first.map(String.init) ?? newPath
                try await service.compress(
                    CompressionRequest(
                        destinationURL: archive.url,
                        sourceURLs: [scratch.appendingPathComponent(topSegment)],
                        format: format,
                        password: password,
                        totalSourceSize: self.uncompressedSize(of: archive, paths: [path])
                    ),
                    progress: { info in
                        Task { @MainActor in
                            if let current = self.editProgress, let next = info.scaled(into: 0.5, 1).advancing(from: current) {
                            self.editProgress = next
                        }
                        }
                    }
                )

                self.editProgress = nil
                try await self.reload(url: archive.url, password: password)
                guard notifySuccess else { return }
                self.editMessage = "Copied to “\(newPath)”."
            } catch is CancellationError {
                self.editProgress = nil
            } catch ArchiveError.cancelled {
                self.editProgress = nil
            } catch {
                self.editProgress = nil
                self.editMessage = error.displayMessage
            }
        }
    }

    public func dismissEdit() {
        editMessage = nil
    }

    /// Surfaces `message` through the same "Edit Archive" alert every other
    /// edit operation here uses — for a caller (a cross-archive transfer)
    /// that already knows its own outcome and just needs to show it, without
    /// duplicating its own alert plumbing for what's really the same kind of
    /// message.
    public func reportEditResult(_ message: String) {
        editMessage = message
    }

    private static let destinationNotAllowedMessage =
        "That destination isn't allowed: it must be a path inside the archive."

    /// Strips ".."/"." components from an archive entry's path — used only
    /// to guess where 7-Zip's own extraction (which does the same
    /// sanitizing for real) will have put a file, never to read/write
    /// anything itself. See the `revealTargets` call site.
    private static func sanitizedRelativePath(_ path: String) -> String {
        path.split(separator: "/").filter { $0 != ".." && $0 != "." && !$0.isEmpty }.joined(separator: "/")
    }

    /// Whether `path` already names an entry in `entries` — trailing slashes
    /// (how folders are stored) normalized away so a file and a
    /// same-named folder are still correctly seen as a collision.
    private static func pathExists(_ path: String, in entries: [ArchiveEntry]) -> Bool {
        let normalized = path.trimmingTrailingSlash
        return entries.contains { entry in
            let entryPath = entry.path.trimmingTrailingSlash
            return entryPath == normalized
        }
    }

    /// The container format to use when writing back into `archive` (Add,
    /// Copy), or nil if this archive's format can't be modified in place.
    ///
    /// Matching by file extension against `ArchiveFormat.allCases` and
    /// falling back to `.sevenZip` when there's no match was a real bug: for
    /// any archive that isn't actually .7z/.zip/.tar (RAR, ISO, GZip, and the
    /// ~30 other read-only-for-writing formats this app can open), it forced
    /// `-t7z` onto a file that isn't a 7z archive — silently failing or doing
    /// nothing instead of adding/copying anything. This requires an exact
    /// match; there is no guessing fallback.
    private static func writableFormat(for archive: Archive) -> ArchiveFormat? {
        ArchiveFormat.allCases.first { $0.fileExtension == archive.url.pathExtension.lowercased() }
    }

    private static func unwritableFormatMessage(for archive: Archive) -> String {
        "\(archive.properties.format ?? archive.url.pathExtension.uppercased()) archives can't be modified in place — only .7z, .zip and .tar support Add/Copy. (RAR in particular is read-only here, per the bundled engine's unRAR license.)"
    }

    /// Re-lists the archive after an in-place edit (delete/move/copy).
    private func reload(url: URL, password: String?) async throws {
        let service = try serviceProvider()
        let archive = try await service.open(archiveAt: url, password: password)
        cleanupStagingDirectory()
        self.state = .loaded(archive)
        self.applySort()
        self.macOSJunk = MacOSJunk.summary(of: archive.entries)
    }

    /// What an integrity test will verify: every file, or the files under the
    /// selected paths (a selected folder counts all of its descendants).
    private func testBasis(for archive: Archive, paths: [String]) -> TestProgressBasis {
        var sizes: [String: UInt64] = [:]
        var total: UInt64 = 0
        for entry in archive.entries where !entry.isDirectory {
            if !paths.isEmpty,
               !paths.contains(where: { entry.path == $0 || entry.path.hasPrefix($0 + "/") }) {
                continue
            }
            sizes[entry.path] = entry.size
            total += entry.size
        }
        return TestProgressBasis(totalBytes: total, entrySizes: sizes)
    }

    private func uncompressedSize(of archive: Archive, paths: [String]) -> UInt64 {
        guard !paths.isEmpty else { return archive.totalSize }
        let set = Set(paths)
        return archive.entries.lazy
            .filter { !$0.isDirectory && set.contains($0.path) }
            .reduce(0) { $0 + $1.size }
    }

    // MARK: - Sorting

    private func applySort() {
        guard case .loaded(let archive) = state else { return }
        // Directories first, then apply the user's comparator within each group,
        // matching Finder's default grouping behaviour.
        let sorted = archive.entries.sorted { lhs, rhs in
            if lhs.isDirectory != rhs.isDirectory {
                return lhs.isDirectory && !rhs.isDirectory
            }
            for comparator in sortOrder {
                switch comparator.compare(lhs, rhs) {
                case .orderedAscending: return true
                case .orderedDescending: return false
                case .orderedSame: continue
                }
            }
            return false
        }
        entries = sorted
        recomputeVisible()
    }

    // MARK: - Navigation

    /// Path components of the current folder, for a breadcrumb bar.
    public var breadcrumbs: [String] {
        currentFolder.isEmpty ? [] : currentFolder.split(separator: "/").map(String.init)
    }

    /// Enters a subfolder row.
    public func enter(_ entry: ArchiveEntry) {
        guard entry.isDirectory else { return }
        currentFolder = entry.path.trimmingTrailingSlash
        recomputeVisible()
    }

    /// Goes up one folder level.
    public func goUp() {
        guard !currentFolder.isEmpty else { return }
        var parts = currentFolder.split(separator: "/").map(String.init)
        parts.removeLast()
        currentFolder = parts.joined(separator: "/")
        recomputeVisible()
    }

    /// Navigates to the folder made of the first `count` breadcrumb components
    /// (0 == root).
    public func navigateToBreadcrumb(count: Int) {
        let parts = currentFolder.split(separator: "/").map(String.init)
        currentFolder = parts.prefix(count).joined(separator: "/")
        recomputeVisible()
    }

    /// Rebuilds `visibleEntries` for `currentFolder` from the full `entries`.
    private func recomputeVisible() {
        let prefix = currentFolder.isEmpty ? "" : currentFolder + "/"
        var folderOrder: [String] = []
        var explicitFolders: [String: ArchiveEntry] = [:]
        var seenFolder = Set<String>()
        var files: [ArchiveEntry] = []

        for entry in entries {
            guard entry.path.hasPrefix(prefix) else { continue }
            let rest = String(entry.path.dropFirst(prefix.count))
            if rest.isEmpty { continue }
            if let slash = rest.firstIndex(of: "/") {
                let name = String(rest[..<slash])
                guard showHiddenEntries || !MacOSJunk.isHiddenName(name) else { continue }
                if seenFolder.insert(name).inserted { folderOrder.append(name) }
            } else if entry.isDirectory {
                guard showHiddenEntries || !MacOSJunk.isHiddenName(rest) else { continue }
                if seenFolder.insert(rest).inserted { folderOrder.append(rest) }
                explicitFolders[rest] = entry
            } else {
                guard showHiddenEntries || !MacOSJunk.isHiddenName(entry.name) else { continue }
                files.append(entry)
            }
        }

        let folderRows: [ArchiveEntry] = folderOrder.map { name in
            explicitFolders[name] ?? ArchiveEntry(
                path: prefix + name, isDirectory: true, size: 0, packedSize: nil,
                modified: nil, crc: nil, isEncrypted: false, method: nil, attributes: nil
            )
        }

        // A ".." row to go up one level, Windows-Explorer / 7-Zip-for-Windows
        // style, in addition to the toolbar Up button.
        var rows = folderRows + files
        if !currentFolder.isEmpty {
            let parentLink = ArchiveEntry(
                path: "..", isDirectory: true, size: 0, packedSize: nil,
                modified: nil, crc: nil, isEncrypted: false, method: nil, attributes: nil
            )
            rows.insert(parentLink, at: 0)
        }
        visibleEntries = rows
    }
}
