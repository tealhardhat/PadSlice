import Combine
import Foundation

/// One iPad workspace, one selected store. A status report is an input to the
/// project only. Neither a write to the printer nor a status request is needed.
@MainActor final class StudioAutomaticPrinterSync: ObservableObject {
    enum State: Equatable {
        case waiting, syncing
        case synced(String), paused(String), blocked(String)
    }
    @Published private(set) var state: State = .waiting
    @TaskLocal static var applying = false

    private struct Owner: Equatable {
        let binding: UUID
        let session: UUID
        let project: UUID
        let generation: Int
        let load: UInt64
    }
    private struct Input: Equatable {
        let owner: Owner
        let inventory: StudioPrinterSyncAction.AutomaticInventory
    }
    private struct Restore: Equatable {
        let input: Input
        let gate: UInt64
        let revision: UInt64
    }

    private weak var model: StudioModel?
    private weak var device: StudioDeviceStore?
    private weak var fleet: StudioPrinterFleet?
    private var member: UUID?
    private var binding = UUID()
    private var load: UInt64 = 0
    private var gate: UInt64 = 0
    private var subscriptions = Set<AnyCancellable>()
    private var reviewBlocked = false
    private var deferred = false
    private var requested = false
    private var pendingRestore: Restore?
    /// LOCAL (PadSlice): when the pending tap was made (system uptime); it waits up to 60 s.
    private var pendingRestoreUptime: TimeInterval = 0
    // Undo retires live slot evidence. Match the project, report, material
    // identities and routing exactly. The planner checks colors per row,
    // so a new swatch edit cannot discard protection for the whole palette.
    private var restorePalette: (input: Input, selection: ProfileSelection, origin: StudioPrinterSyncAction.AutomaticOrigin)?
    private var worker: Task<Void, Never>?
    private var handled: (input: Input, state: State, blockedRevision: UInt64?)?
    private var conflictMayHaveCleared: Bool {
        guard let previous = handled?.blockedRevision else { return false }
        return previous != model?.profileRevision
    }

    func bind(model: StudioModel, device: StudioDeviceStore, fleet: StudioPrinterFleet?) {
        guard fleet == nil || fleet?.picked === device else { return }
        guard self.model !== model || self.device !== device || self.fleet !== fleet || member != fleet?.pickedID else {
            request()
            return
        }
        subscriptions.removeAll()
        binding = UUID()
        self.model = model
        self.device = device
        self.fleet = fleet
        member = fleet?.pickedID
        handled = nil
        restorePalette = nil
        model.automaticPrinterOrigin = nil
        publish(.waiting)
        let wake: () -> Void = { [weak self] in self?.request() }
        device.groupingInventoryChanges.sink { wake() }.store(in: &subscriptions)
        device.$phase.dropFirst().sink { _ in wake() }.store(in: &subscriptions)
        model.$initialized.dropFirst().sink { _ in wake() }.store(in: &subscriptions)
        model.$historyProjectID.dropFirst().sink { _ in wake() }.store(in: &subscriptions)
        model.$replacingProject.dropFirst().sink { _ in wake() }.store(in: &subscriptions)
        model.workingChanges.sink { [weak self] working in
            if !working { self?.resumeIfDeferred() }
        }.store(in: &subscriptions)
        // Fence a picker bounce even if SwiftUI coalesces A → B → A into
        // a single frame and never calls bind for B.
        fleet?.$pickedID.dropFirst().sink { [weak self] _ in
            self?.gate &+= 1
            wake()
        }.store(in: &subscriptions)
        request()
    }

    func setReviewBlocked(_ blocked: Bool) {
        guard reviewBlocked != blocked else { return }
        reviewBlocked = blocked
        gate &+= 1
        request()
    }

    func projectDidLoad() {
        load &+= 1
        handled = nil
        restorePalette = nil
        request()
    }

    /// An explicit project choice wins over every repeat of the same input,
    /// including the report received while Undo was running.
    func projectChoicesDidChange() {
        guard let model, let device, let owner = owner(model, device) else { return }
        gate &+= 1
        let previous = handled?.input.owner == owner ? handled?.input.inventory : nil
        var inventory = try? StudioPrinterSyncAction.automaticInventory(model: model, device: device)
        if inventory == nil || (inventory?.spools == nil && inventory?.hardware == previous?.hardware) {
            inventory = previous
        }
        if let inventory {
            handled = (Input(owner: owner, inventory: inventory),
                       .paused("Your changes are kept until the printer setup changes."), nil)
        }
        request()
    }

    func resumeIfDeferred() {
        if deferred || conflictMayHaveCleared { request() }
    }

    /// Offer the decision we actually paused, including version-only printers
    /// whose identity is available only through the verified inventory.
    func restoreTarget(for device: StudioDeviceStore) -> String? {
        guard let model, let handled, owner(model, device) == handled.input.owner,
              device.statusIsFresh, state == handled.state || state == .syncing else { return nil }
        switch handled.state {
        case .paused, .blocked: return handled.input.inventory.hardware.model
        default: return nil
        }
    }

    var canSyncNow: Bool {
        // A connected session can outlive the independent nozzle and AMS
        // receipts. Use the same live report check for enablement and a tap.
        guard let model, let device, let handled, pendingRestore == nil, state != .syncing,
              !reviewBlocked, !model.working, model.canAutomaticallySyncPrinter,
              restoreTarget(for: device) != nil else { return false }
        return (try? StudioPrinterSyncAction.automaticInventory(model: model, device: device)) == handled.input.inventory
    }

    /// A tap can reconsider this one report. Never erase the manual choice
    /// to force a retry: a cancelled restore must leave it in force.
    @discardableResult func syncNow(for device: StudioDeviceStore) -> Bool {
        guard self.device === device, let model, let handled, canSyncNow else { return false }
        pendingRestore = Restore(input: handled.input, gate: gate, revision: model.profileRevision)
        pendingRestoreUptime = ProcessInfo.processInfo.systemUptime
        tapTrace("tapped Sync to \(handled.input.inventory.hardware.model)")
        publish(.syncing)
        request()
        return true
    }

    /// LOCAL (PadSlice): why the last Sync printer tap couldn't run.
    @Published private(set) var manualSyncNote: String?
    @Published private(set) var manualSyncRunning = false

    /// LOCAL (PadSlice): a Sync tap found filaments the printer can't use. The sidebar asks
    /// whether to replace them (Bambu Studio's rule) before anything changes.
    struct FilamentSwapQuestion: Equatable {
        let printer: String
        let swaps: [StudioPrinterSyncAction.FilamentSwap]
        /// The saved printer preset for another model this tap leaves, if any.
        var leaving: String? = nil
    }
    @Published private(set) var filamentSwapQuestion: FilamentSwapQuestion?
    private var swapRestore: Restore?
    private var approvedSwaps: [StudioPrinterSyncAction.FilamentSwap]?

    func confirmFilamentSwaps() {
        guard let question = filamentSwapQuestion, let restore = swapRestore else { return }
        filamentSwapQuestion = nil
        swapRestore = nil
        approvedSwaps = question.swaps
        pendingRestore = restore
        pendingRestoreUptime = ProcessInfo.processInfo.systemUptime
        manualSyncNote = nil
        tapTrace("replacements approved: \(question.swaps.map { "\($0.row + 1): \($0.from) -> \($0.to)" })")
        publish(.syncing)
        request()
    }

    func cancelFilamentSwaps() {
        guard filamentSwapQuestion != nil else { return }
        filamentSwapQuestion = nil
        swapRestore = nil
        approvedSwaps = nil
        manualSyncNote = "Nothing changed. The project keeps its printer and filaments."
        tapTrace("replacements cancelled")
        publish(handled?.state ?? .waiting)
    }

    /// LOCAL (PadSlice): the always-shown Sync printer button in Prepare. On the local
    /// network it first asks the printer for a full report (the print-review read, 10 s
    /// cooldown), waits up to 8 s for its nozzles and AMS, then re-applies the printer,
    /// nozzles, AMS filaments and colors to this project, as "Sync to" does after a
    /// manual change. Never writes to the printer.
    func syncFromPrinter(for device: StudioDeviceStore) async {
        guard self.device === device, let model, !manualSyncRunning else { return }
        manualSyncRunning = true; manualSyncNote = nil
        filamentSwapQuestion = nil; swapRestore = nil; approvedSwaps = nil
        defer { manualSyncRunning = false }
        publish(.syncing)
        if let session = device.directPrintReadSession {
            let decision = device.requestDirectPrintStatus(.review, session: session)
            StudioDiag.trace("printerSync.manual", "asked for a full report: \(decision.map { String(describing: $0) } ?? "not sent")")
        }
        let start = ProcessInfo.processInfo.systemUptime
        var inventory: StudioPrinterSyncAction.AutomaticInventory?
        var lastError: Error?
        repeat {
            try? await Task.sleep(for: .milliseconds(500))
            do {
                inventory = try StudioPrinterSyncAction.automaticInventory(model: model, device: device)
                lastError = nil
                if inventory?.spools != nil { break }
            } catch { lastError = error }
        } while ProcessInfo.processInfo.systemUptime - start < 8 && !Task.isCancelled
        guard let inventory, let owner = owner(model, device) else {
            manualSyncNote = (lastError?.localizedDescription ?? "The printer didn't send a current report.") +
                " Check that it's connected, then try again."
            StudioDiag.trace("printerSync.manual", "FAILED: \(manualSyncNote ?? "")")
            request()
            return
        }
        StudioDiag.trace("printerSync.manual", "syncing model=\(inventory.hardware.model) spools=\(inventory.spools == nil ? "none" : "yes")")
        pendingRestore = Restore(input: Input(owner: owner, inventory: inventory), gate: gate, revision: model.profileRevision)
        pendingRestoreUptime = ProcessInfo.processInfo.systemUptime
        request()
    }

    /// LOCAL (PadSlice) diagnostics: what became of a Sync tap after the printer was read.
    private func tapTrace(_ text: String) {
        StudioDiag.trace("printerSync.apply", text)
    }

    // Reuse the existing grouping expiry tick. This does not poll the printer.
    func checkFreshness() {
        if !reviewBlocked, device?.phase == .connected || deferred { request() }
    }

    private func owner(_ model: StudioModel, _ device: StudioDeviceStore) -> Owner? {
        guard self.model === model, self.device === device,
              member == fleet?.pickedID, member == nil || fleet?.picked === device else { return nil }
        return Owner(binding: binding, session: device.activitySessionID, project: model.historyProjectID,
                     generation: model.lane.generation, load: load)
    }

    private func publish(_ value: State) {
        if state != value { state = value }
    }

    private func request() {
        guard model != nil, device != nil else { return }
        requested = true
        guard worker == nil else { return }
        worker = Task { [weak self] in
            // Combine may wake us from inside a project edit. Never inherit
            // its right to run nested work on the native action lane.
            await StudioActionLane.$owner.withValue(nil) {
                await Self.$applying.withValue(false) { await self?.drain() }
            }
        }
    }

    private func drain() async {
        defer { worker = nil }
        while requested && !Task.isCancelled {
            // Coalesce a burst of telemetry without resetting a timer on
            // every packet. A continuously reporting printer still syncs.
            try? await Task.sleep(for: .milliseconds(120))
            requested = false
            await reconcile()
        }
    }

    private func reconcile() async {
        // Consume even when grouping, review or freshness prevents this pass.
        // A later automatic wake must never replay a tap in a new context.
        // LOCAL (PadSlice): a tap is no longer consumed by a pass that only waits for the
        // project to be ready. It is kept (up to 60 s) and used by the first pass that
        // reaches the apply step. It still never applies in a new context: `restoring`
        // below requires the same owner, gate, revision and printer hardware.
        var restore = pendingRestore
        if restore != nil, ProcessInfo.processInfo.systemUptime - pendingRestoreUptime > 60 {
            tapTrace("expired: the project wasn't ready within 60 s")
            manualSyncNote = "The project wasn't ready to sync. Tap Sync again."
            pendingRestore = nil
            restore = nil
        }
        deferred = false
        guard let model, let device, let start = owner(model, device), !Task.isCancelled else {
            if restore != nil {
                tapTrace("dropped: the printer or project changed before it could sync")
                if pendingRestore == restore { pendingRestore = nil }
            }
            return
        }
        guard model.initialized, device.statusIsFresh else {
            if restore != nil {
                tapTrace("waiting: initialized=\(model.initialized) statusFresh=\(device.statusIsFresh)")
                deferred = true
            }
            publish(.waiting)
            return
        }
        guard !reviewBlocked, model.canAutomaticallySyncPrinter else {
            if restore != nil {
                tapTrace("waiting: reviewBlocked=\(reviewBlocked) project=\(model.automaticPrinterSyncWaitReasons)")
                manualSyncNote = "Waiting for the project to be ready. It will sync then."
            }
            deferred = true
            publish(.paused("Printer settings will sync when the project is ready."))
            return
        }
        let startedAt = gate
        guard await model.waitForPrinterGrouping(device: device),
              owner(model, device) == start, gate == startedAt, !reviewBlocked, model.canAutomaticallySyncPrinter else {
            if restore != nil {
                tapTrace("waiting: grouping or project changed (gateMoved=\(gate != startedAt) " +
                         "project=\(model.automaticPrinterSyncWaitReasons))")
            }
            deferred = true
            return
        }
        // The tap is used from here on; a newer tap stays pending.
        if restore != nil, pendingRestore == restore { pendingRestore = nil }
        let input: Input
        do {
            input = Input(owner: start, inventory: try StudioPrinterSyncAction.automaticInventory(model: model, device: device))
        } catch StudioPrinterSyncError.needsConnection, StudioPrinterSyncError.waitingForStatus, StudioPrinterSyncError.stale {
            if restore != nil {
                tapTrace("not applied: no current printer report")
                manualSyncNote = "The printer didn't send a current report. Check that it's connected, then try again."
            }
            publish(.waiting)
            return
        } catch {
            if restore != nil {
                tapTrace("not applied: \(error.localizedDescription)")
                manualSyncNote = error.localizedDescription
            }
            publish(.blocked(error.localizedDescription))
            return
        }
        // Successful decisions and explicit choices ignore project revisions
        // and receipt timestamps. A blocked comparison may become safe if a
        // conflicting custom setting was reset while the report stayed valid.
        // LOCAL (PadSlice): a tap asks for the printer's current state, so a newer report
        // (AMS remain, temperatures) of the same printer hardware still counts as that tap.
        let restoring = restore.map {
            $0.input.owner == input.owner && $0.input.inventory.hardware == input.inventory.hardware &&
                $0.gate == startedAt && $0.revision == model.profileRevision
        } ?? false
        if let restore, !restoring {
            tapTrace("not applied: context changed since the tap (owner=\(restore.input.owner == input.owner) " +
                     "hardware=\(restore.input.inventory.hardware == input.inventory.hardware) gate=\(restore.gate == startedAt) " +
                     "revision=\(restore.revision == model.profileRevision))")
            manualSyncNote = "The project or printer changed. Tap Sync again."
        }
        if !restoring, let handled, handled.input.owner == input.owner {
            if handled.input == input && !conflictMayHaveCleared {
                publish(handled.state)
                return
            }
            // Losing only the AMS receipt is not a new printer setup. Keep
            // the last decision (including Undo) through a stale/fresh pair.
            if input.inventory.spools == nil, handled.input.inventory.spools != nil,
               input.inventory.hardware == handled.input.inventory.hardware {
                publish(input.inventory.spoolIssue.map(State.blocked) ?? .waiting)
                return
            }
        }
        let revision = model.profileRevision
        let current = { [weak self, weak model, weak device] in
            guard let self, let model, let device, !Task.isCancelled,
                  self.owner(model, device) == start, self.gate == startedAt, !self.reviewBlocked,
                  device.statusIsFresh, model.profileRevision == revision, model.canAutomaticallySyncPrinter else { return false }
            return (try? StudioPrinterSyncAction.automaticInventory(model: model, device: device)) == input.inventory
        }
        publish(.syncing)
        let selection = model.selection
        let previous = restorePalette.flatMap {
            restoring && $0.input == input && $0.selection == selection ? $0.origin : nil
        }
        let swapsForThisPass = restoring ? approvedSwaps : nil
        if restoring { approvedSwaps = nil }
        let result = await Self.$applying.withValue(true) {
            await StudioPrinterSyncAction.automatic(model: model, device: device, restoring: restoring,
                                                     restoreOrigin: previous, approvedSwaps: swapsForThisPass, isCurrent: current)
        }
        if restoring { tapTrace("applied to \(input.inventory.hardware.model): \(result)") }
        guard owner(model, device) == start else { request(); return }
        let final: State
        switch result {
        case .synced(let message), .unchanged(let message):
            final = .synced(message)
            if restoring {
                manualSyncNote = swapsForThisPass.map { swaps in
                    "Replaced " + swaps.map { "filament \($0.row + 1) with \($0.to)" }.joined(separator: ", ") + "."
                }
            }
        case .confirmFilaments(let printer, let swaps, let leaving):
            // LOCAL (PadSlice): ask first. The answer re-runs this tap with the approved list.
            swapRestore = Restore(input: input, gate: startedAt, revision: model.profileRevision)
            filamentSwapQuestion = .init(printer: printer, swaps: swaps, leaving: leaving)
            manualSyncNote = nil
            publish(handled?.state ?? .waiting)
            return
        case .needsConnection:
            if restoring { manualSyncNote = "The printer didn't send a current report. Check that it's connected, then try again." }
            publish(.waiting)
            return
        case .failed(let message):
            guard current() else {
                // LOCAL (PadSlice): the project or report moved mid-apply. Keep the tap
                // (same time limit) so the retry still applies it.
                if restoring, pendingRestore == nil {
                    pendingRestore = Restore(input: input, gate: startedAt, revision: model.profileRevision)
                    approvedSwaps = swapsForThisPass
                    tapTrace("retrying: the project or report changed while syncing")
                }
                deferred = true
                request()
                return
            }
            final = .blocked(message)
            if restoring { manualSyncNote = message }
        case .chooseNozzle:
            final = .blocked("This printer hasn’t reported a compatible nozzle setup.")
            if restoring { manualSyncNote = "This printer hasn’t reported a compatible nozzle setup." }
        }
        guard gate == startedAt || handled?.input != input else { request(); return }
        if restoring, case .synced = result, let origin = model.automaticPrinterOrigin {
            restorePalette = (input, selection, origin)
        }
        // Only an automatic conflict may retry on revision changes. A
        // rejected tap still owns the manual choice until another tap.
        if case .blocked = final, !restoring { handled = (input, final, revision) }
        else { handled = (input, final, nil) }
        if !reviewBlocked { publish(final) }
    }
}
