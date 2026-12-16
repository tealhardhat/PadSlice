import UIKit
import SwiftUI

/// Objects come from the file this app sent for the current job
/// (StudioSkipObjectsSources), or from the printer's own current project when
/// a file transport is installed. The Prepare document is never an input.
struct StudioSkipObjectsSheet: View {
    @ObservedObject var device: StudioDeviceStore
    @ObservedObject private var store: StudioSkipObjectsStore
    @Environment(\.dismiss) private var dismiss
    @State private var pending: StudioSkipObjectsReview?
    @State private var confirmationShown = false
    @AppStorage(StudioDiagnosticsPreference.key) private var showDiagnostics = false
    /// LOCAL: reading the object list from the printer's copy of the file.
    @State private var fetching = false
    @State private var fetchError: String?
    @State private var plateImage: UIImage?

    init(device: StudioDeviceStore) {
        self.device = device; self.store = device.skipObjects
    }
    private var current: StudioSkipObjectsContext? { device.skipObjectsContext }
    private var reviewIssue: String? {
        guard device.controlCommandInFlight == nil else { return "Another printer control is still waiting for a reply." }
        do { _ = try store.review(current: current); return nil }
        catch { return error.localizedDescription }
    }
    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: StudioSpace.x16) {
                    Text("Skip a failed object and keep the other objects printing. This cannot be undone.")
                        .studioFont(.body).foregroundStyle(StudioColor.textSecondary)
                    if store.loading { ProgressView("Reading the current print's objects…") }
                    if let catalog = store.catalog {
                        Text("Current print · Plate \(catalog.plate)").studioFont(.sectionHeader)
                        if let plateImage {
                            Image(uiImage: plateImage).resizable().scaledToFit()
                                .frame(maxWidth: .infinity, maxHeight: 280)
                                .background(StudioColor.raised, in: RoundedRectangle(cornerRadius: StudioRadius.tile, style: .continuous))
                                .accessibilityLabel("Plate \(catalog.plate)")
                        }
                        Text("Pick objects by name from this print's file.")
                            .studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                        ForEach(catalog.objects) { object in
                            let skipped = current?.skipped.contains(object.id) == true
                            Toggle(isOn: Binding(get: { skipped || store.selection.contains(object.id) }, set: { selected in
                                if selected { store.selection.insert(object.id) } else { store.selection.remove(object.id) }
                            })) {
                                VStack(alignment: .leading, spacing: StudioSpace.x4) {
                                    Text(object.name).studioFont(.bodyStrong)
                                    Text("Object \(object.id)" + (skipped ? " · Skipped" : ""))
                                        .studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                                }
                            }
                            .disabled(skipped || store.sending || current?.binding != store.context?.binding)
                            .accessibilityIdentifier("skipObjects.object.\(object.id)")
                        }
                        Button("Skip selected objects…", role: .destructive) {
                            guard let review = try? store.review(current: current) else { return }
                            pending = review; confirmationShown = true
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(reviewIssue != nil || store.sending)
                        .accessibilityIdentifier("skipObjects.review")
                        if let reviewIssue {
                            Text(reviewIssue).studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                                .accessibilityIdentifier("skipObjects.reason")
                        }
                    }
                    if let message = store.message {
                        Text(message).studioFont(.body).foregroundStyle(StudioColor.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .accessibilityIdentifier("skipObjects.status")
                    }
                    if store.catalog == nil, !store.loading, device.currentTaskIdentity != nil, device.localPrintAccess() != nil {
                        Button {
                            Task { await fetchFromPrinter() }
                        } label: {
                            if fetching { ProgressView("Reading the printer's copy…") }
                            else { Label("Read parts from the printer", systemImage: "arrow.down.doc") }
                        }
                        .buttonStyle(.bordered)
                        .disabled(fetching)
                        .accessibilityIdentifier("skipObjects.readFromPrinter")
                        Text("For prints sent from Bambu Studio, Bambu Handy or the printer's screen: PadSlice downloads the file from the printer's storage to list its parts.")
                            .studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                        if let fetchError {
                            Text(fetchError).studioFont(.footnote).foregroundStyle(StudioColor.textSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    if showDiagnostics {
                        // LOCAL: technical details (Settings → Diagnostics).
                        Text(device.skipObjectsWhy).font(.caption2.monospaced()).foregroundStyle(StudioColor.textMuted)
                            .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                    }

                    Button("Refresh current objects") {
                        if let task = device.currentTaskIdentity { device.refreshTaskStatus(after: task) }
                        Task { await load() }
                    }
                    .disabled(store.loading || store.sending)
                    .accessibilityIdentifier("skipObjects.refresh")
                }
                .padding(StudioSpace.x20)
            }
            .navigationTitle("Skip objects")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() }.keyboardShortcut(.cancelAction) }
            }
            .confirmationDialog("Skip selected objects?", isPresented: $confirmationShown, titleVisibility: .visible) {
                if let pending {
                    Button("Skip \(pending.ids.count) object\(pending.ids.count == 1 ? "" : "s")", role: .destructive) {
                        Task { @MainActor in
                            await store.send(pending, current: { device.skipObjectsContext }) { fields in
                                _ = try await device.sendControlCommand(fields)
                            }
                            self.pending = nil
                        }
                    }
                }
                Button("Keep printing", role: .cancel) { pending = nil }
            } message: {
                Text(pending?.confirmation ?? "Review the current job before skipping.")
            }
        }
        .presentationBackground(StudioColor.surface)
        .task { await load() }
        .onChange(of: device.skipObjectsObservation) { _, _ in
            if let current = device.skipObjectsContext { store.reconcile(current) }
            if pending?.binding != device.skipObjectsContext?.binding { pending = nil; confirmationShown = false }
        }
        .onChange(of: device.phase) { _, phase in
            if phase != .connected { pending = nil; confirmationShown = false; store.close() }
        }
        .onDisappear { pending = nil; store.close() }
    }
    private func load() async {
        if let factory = device.currentProjectTransportFactory {
            await store.load(current: { device.skipObjectsContext }, factory: factory)
            return
        }
        let context = device.skipObjectsContext
        StudioDiag.log("skipObjects.open", context == nil ? device.skipObjectsWhy : "ok plate=\(context!.plate) task=\(context!.subtaskName ?? "nil")")
        store.loadLocal(current: context) { current in
            StudioSkipObjectsSources.sliceInfo(serialSHA256: current.task.printerSerialSHA256, reportedFile: current.task.filename,
                                               taskName: current.subtaskName)
        }
        plateImage = context.flatMap {
            StudioSkipObjectsSources.image(serialSHA256: $0.task.printerSerialSHA256, reportedFile: $0.task.filename, taskName: $0.subtaskName)
        }.flatMap(UIImage.init(data:))
    }

    /// LOCAL (PadSlice): downloads the printer's copy of the current print, saves its
    /// object list, plate and picture, then loads them as for a print PadSlice sent.
    private func fetchFromPrinter() async {
        guard let task = device.currentTaskIdentity else { return }
        fetching = true; fetchError = nil
        defer { fetching = false }
        let taskName = device.skipObjectsContext?.subtaskName ?? device.snapshot?.jobName
        do {
            _ = try await StudioSkipObjectsPrinterCopy.fetch(device: device, reportedFile: task.filename, taskName: taskName,
                                                             serialSHA256: task.printerSerialSHA256)
            device.forgetSavedPlateLookup()
            // A P1-series context appears with the next report once the plate is saved.
            for _ in 0..<16 where device.skipObjectsContext == nil { try? await Task.sleep(for: .milliseconds(500)) }
            await load()
        } catch {
            fetchError = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            StudioDiag.trace("skipObjects.printerCopy", "FAILED: \(fetchError ?? "")")
        }
    }
}
