import SwiftUI

/// LOCAL (PadSlice): the Diagnostics section shared by the iPad and iPhone Settings.
struct StudioDiagnosticsSection: View {
    @AppStorage(StudioDiagnosticsPreference.key) private var showDiagnostics = false
    var body: some View {
        Section {
            Toggle("Show diagnostics", isOn: $showDiagnostics)
                .accessibilityIdentifier("app.settings.diagnostics")
            NavigationLink {
                StudioDiagnosticsLogPage()
            } label: {
                Label("Diagnostics log", systemImage: "doc.text.magnifyingglass")
            }
            .accessibilityIdentifier("app.settings.diagnosticsLog")
        } header: { StudioFormHeader("Diagnostics") } footer: {
            Text("Show diagnostics adds technical details to screens like Skip objects. The log is always kept on this device and never sent anywhere unless you share it.")
                .font(.footnote).foregroundStyle(StudioColor.textSecondary)
        }
    }
}

struct StudioDiagnosticsLogPage: View {
    @State private var text = ""
    @State private var copied = false
    @State private var confirmClear = false
    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                Text(text.isEmpty ? "No log lines yet." : text)
                    .font(.caption2.monospaced())
                    .foregroundStyle(StudioColor.textSecondary)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(StudioSpace.x12)
                Color.clear.frame(height: 1).id("end")
            }
            .onAppear { reload(); proxy.scrollTo("end", anchor: .bottom) }
            .onChange(of: text) { _, _ in proxy.scrollTo("end", anchor: .bottom) }
        }
        .background(StudioColor.window)
        .navigationTitle("Diagnostics log")
        .toolbar {
            ToolbarItemGroup(placement: .primaryAction) {
                Button { reload() } label: { Label("Refresh", systemImage: "arrow.clockwise") }
                Button {
                    UIPasteboard.general.string = text; copied = true
                } label: { Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc") }
                ShareLink(item: text, preview: SharePreview("PadSlice diagnostics log")) {
                    Label("Share", systemImage: "square.and.arrow.up")
                }
                Button(role: .destructive) { confirmClear = true } label: { Label("Clear", systemImage: "trash") }
            }
        }
        .confirmationDialog("Clear the diagnostics log?", isPresented: $confirmClear, titleVisibility: .visible) {
            Button("Clear log", role: .destructive) { StudioDiag.clear(); reload() }
        }
    }
    private func reload() {
        copied = false
        text = StudioDiag.recentText()
    }
}
