import SwiftUI
#if SWIFT_PACKAGE
import UsageCore
#endif

struct GatewayPairingView: View {
    @EnvironmentObject private var store: UsageStore
    @Environment(\.dismiss) private var dismiss
    let source: Source
    @State private var origin = ""
    @State private var code = ""
    @State private var claim: GatewayClaim?
    @State private var approved = false
    @State private var busy = false
    @State private var problem: ExportError?
    @State private var task: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Pair gateway").font(.title2.bold())
            Text("\(source.name) · \(source.provider.title)").font(.headline)
            Text("Each successful check shares usage windows, balances, reset counts, timestamps, app version and a stable account fingerprint with this gateway. Provider credentials and conversations stay private.")
                .fixedSize(horizontal: false, vertical: true)
            if let claim {
                Text(verbatim: claim.origin).textSelection(.enabled)
                Text("Device \(claim.device) · \(claim.identity.provider)").lineLimit(2)
                Text("Enter this number in the original gateway tab to approve the device. Check the plan and device before enabling export.")
                Text(verbatim: claim.check).font(.largeTitle.monospacedDigit()).textSelection(.enabled)
                Text("Expires \(claim.expires.formatted(date: .omitted, time: .standard))").foregroundStyle(.secondary)
                Toggle("I verified the number and approved this device in the gateway.", isOn: $approved)
                    .disabled(busy)
            } else {
                Text("In your gateway, open Telemetry and start pairing a device for this plan. Only enter a trusted HTTPS origin and its one-time code.")
                TextField("https://telemetry.example.org", text: $origin)
                    .accessibilityLabel("Telemetry HTTPS origin").disabled(busy)
                SecureField("16-character pairing code", text: $code).disabled(busy)
            }
            if let problem {
                Text(problem.message).foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Button("Cancel") { task?.cancel(); dismiss() }.keyboardShortcut(.cancelAction).disabled(busy)
                Spacer()
                if busy { ProgressView().controlSize(.small) }
                if let claim {
                    Button("Enable export") { run { try await store.finishPairing(claim, source: source); dismiss() } }
                        .disabled(!approved || busy)
                } else {
                    Button("Check device") {
                        run {
                            defer { code = "" }
                            claim = try await store.beginPairing(source, origin: origin, code: code)
                        }
                    }.disabled(origin.isEmpty || code.isEmpty || busy)
                }
            }
        }
        .padding(22).frame(width: 440).fixedSize(horizontal: false, vertical: true)
        .interactiveDismissDisabled(busy)
        .onDisappear { task?.cancel() }
    }

    private func run(_ action: @escaping @MainActor () async throws -> Void) {
        if case .limited(let until) = problem, until > Date() { return }
        busy = true
        problem = nil
        task = Task { @MainActor in
            defer { busy = false }
            do { try await action() }
            catch {
                problem = error as? ExportError ?? .offline
                if problem == .revokeDevice || problem == .exchangeUncertain {
                    claim = nil
                    approved = false
                }
            }
        }
    }
}
