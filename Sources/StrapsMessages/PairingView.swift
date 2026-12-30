#if os(iOS)
import AVFoundation
import SwiftUI
import UniformTypeIdentifiers
import VisionKit

struct ApprovalButton: View {
    let document: PairDocument
    let check: String
    @Environment(\.openURL) private var openURL
    @State private var failed = false

    var body: some View {
        Button("Approve on relay") {
            guard let url = PairingBundle.approvalURL(document, check: check) else { failed = true; return }
            UIPasteboard.general.setItems([[UTType.plainText.identifier: check]],
                                         options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(180)])
            openURL(url) { accepted in failed = !accepted }
        }
        if failed { Text("Could not open the relay approval page.") }
    }
}

struct PairingView: View {
    private enum Step {
        case entry, waiting, preview(PairDocument), phone(String), number, saved(PairDocument, String?)
    }

    let knownOrigins: Set<String>
    let onConfirm: (PairDocument, String?) throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var step = Step.entry
    @State private var session: PairingSession?
    @State private var operation: Task<Void, Never>?
    @State private var deadline: ContinuousClock.Instant?
    @State private var numberShown = false
    @State private var origin = ""
    @State private var code = ""
    @State private var number = ""
    @State private var message = ""
    @State private var scanning = false
    @State private var choosing = false

    init(knownOrigins: Set<String> = [], onConfirm: @escaping (PairDocument, String?) throws -> Void) {
        self.knownOrigins = knownOrigins
        self.onConfirm = onConfirm
    }

    var body: some View {
        NavigationStack {
            Form {
                if !message.isEmpty { Text(message).foregroundStyle(.red) }
                switch step {
                case .entry: entry
                case .waiting: ProgressView("Waiting for the relay")
                case .preview(let document): preview(document)
                case .phone(let digits):
                    Section("Enter this number on the machine") {
                        Text(digits).font(.largeTitle.monospacedDigit())
                        Text("Wait for the machine to show its number.")
                    }
                case .number:
                    Section("Enter the machine’s number") {
                        TextField("Six digits", text: $number).keyboardType(.numberPad)
                        Button("Confirm", action: confirm).disabled(number.utf8.count != 6 || !number.utf8.allSatisfy { (48...57).contains($0) })
                    }
                case .saved(let document, let check):
                    Section("Paired with \(document.label)") {
                        if let check {
                            Text(check).font(.title.monospaced()).textSelection(.enabled)
                            Text("Approve on relay copies the check value. Paste it on the approval page.")
                            ApprovalButton(document: document, check: check)
                        }
                    }
                }
                if let deadline {
                    TimelineView(.periodic(from: .now, by: 1)) { _ in
                        let remaining = ContinuousClock.now.duration(to: deadline)
                        Text("\(max(0, remaining.components.seconds)) seconds left")
                    }
                }
            }
            .navigationTitle("Pair with machine")
            .toolbar {
                if case .saved = step { Button("Done") { dismiss() } }
                else { Button("Cancel", role: .cancel) { cancel() } }
            }
            .interactiveDismissDisabled()
            .task(id: deadline) {
                guard let deadline else { return }
                do {
                    try await Task.sleep(until: deadline, clock: .continuous)
                    try Task.checkCancellation()
                    if self.deadline == deadline { fail(.expired) }
                } catch {}
            }
            .onDisappear { operation?.cancel() }
            .fileImporter(isPresented: $choosing, allowedContentTypes: [.data]) { result in
                do { try readFile(result.get()) } catch { fail(.file) }
            }
            .sheet(isPresented: $scanning) {
                NavigationStack {
                    PairScanner { payload in
                        scanning = false
                        do {
                            guard let payload else { throw PairingError.code }
                            (origin, code) = try PairingCode.qr(payload)
                            message = "Check the relay origin before you continue."
                        } catch { fail(.code) }
                    }
                    .navigationTitle("Scan pairing code")
                    .toolbar { Button("Cancel") { scanning = false } }
                }
            }
        }
    }

    private var entry: some View {
        Section {
            Text("Use a code from a machine you control. Another machine can imitate a familiar label.")
            Button("Scan QR code", systemImage: "qrcode.viewfinder") {
                operation = Task {
                    let allowed = await AVCaptureDevice.requestAccess(for: .video)
                    guard !Task.isCancelled else { return }
                    guard allowed, DataScannerViewController.isSupported, DataScannerViewController.isAvailable else {
                        message = "Camera unavailable. Check camera access in Settings or type the code."
                        return
                    }
                    scanning = true
                }
            }
            TextField("https://relay.example", text: $origin).keyboardType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
            SecureField("Pairing code", text: $code).keyboardType(.asciiCapable).textInputAutocapitalization(.never).autocorrectionDisabled()
            Button("Continue", action: start).disabled(code.isEmpty || origin.isEmpty)
            Button("Import pairing document") { choosing = true }
        }
    }

    private func preview(_ document: PairDocument) -> some View {
        Section("Confirm trusted pairing") {
            if session == nil {
                Text("Use a private channel that proves who sent the file. Check the origin and pair ID through that channel. Never reuse a pairing after losing its state.")
            } else { Text(document.label).font(.headline) }
            Text(document.origin).textSelection(.enabled)
            if !knownOrigins.contains(document.origin) { Text("None of your pairs uses this relay.").foregroundStyle(.orange) }
            Text("Pair ID: \(document.pair)").textSelection(.enabled)
            if let deadline, let session {
                TimelineView(.periodic(from: .now, by: 1)) { _ in
                    Button("Import") { accept(session) }.disabled(ContinuousClock.now + .seconds(30) >= deadline)
                }
            } else {
                Button("Import") { save(document, check: nil) }
            }
        }
    }

    private func readFile(_ url: URL) throws {
        guard url.startAccessingSecurityScopedResource() else { throw PairingError.file }
        defer { url.stopAccessingSecurityScopedResource() }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        guard let data = try file.read(upToCount: 65537), data.count <= 65536 else { throw PairingError.file }
        step = .preview(try PairDocument.parse(data))
        message = ""
        code = ""
    }

    private func run(_ action: @escaping @MainActor () async throws -> Void) {
        operation?.cancel()
        step = .waiting
        message = ""
        operation = Task {
            do { try await action() }
            catch { if !Task.isCancelled { fail(error as? PairingError ?? .failed) } }
        }
    }

    private func start() {
        run {
            let active = try PairingSession(origin: origin, code: code)
            code = ""
            session = active
            let document = try await active.preview()
            let end = await active.deadline
            try Task.checkCancellation()
            deadline = end
            step = .preview(document)
        }
    }

    private func accept(_ active: PairingSession) {
        run {
            let digits = try await active.importPair()
            let end = await active.deadline
            try Task.checkCancellation()
            deadline = end
            numberShown = true
            step = .phone(digits)
            try await active.waitForCommit()
            let numberDeadline = await active.deadline
            try Task.checkCancellation()
            deadline = numberDeadline
            step = .number
        }
    }

    private func confirm() {
        guard let session else { return }
        run {
            let result = try await session.confirm(number: number)
            try Task.checkCancellation()
            save(result.document, check: result.check)
        }
    }

    private func save(_ document: PairDocument, check: String?) {
        do {
            try onConfirm(document, check)
            reset()
            step = .saved(document, check)
        } catch {
            fail(.failed)
            message = "Could not save the pair. \(error.localizedDescription) \(message)"
        }
    }

    private func reset() {
        operation?.cancel()
        operation = nil
        deadline = nil
        session = nil
        code = ""
        number = ""
        numberShown = false
    }

    private func fail(_ reason: PairingError) {
        message = reason.rawValue
        if numberShown { message += " If the machine showed a number, delete its pairing state before starting again." }
        reset()
        step = .entry
    }

    private func cancel() {
        if numberShown { fail(.failed) }
        else { reset(); dismiss() }
    }
}

private struct PairScanner: UIViewControllerRepresentable {
    let finish: @MainActor (String?) -> Void

    @MainActor final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        var finish: (@MainActor (String?) -> Void)?
        init(_ finish: @escaping @MainActor (String?) -> Void) { self.finish = finish }

        func dataScanner(_ dataScanner: DataScannerViewController, didAdd addedItems: [RecognizedItem], allItems: [RecognizedItem]) {
            for case .barcode(let barcode) in addedItems {
                dataScanner.stopScanning()
                finish?(barcode.payloadStringValue)
                finish = nil
                break
            }
        }

        func dataScanner(_ dataScanner: DataScannerViewController, becameUnavailableWithError error: DataScannerViewController.ScanningUnavailable) {
            finish?(nil)
            finish = nil
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(finish) }

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let scanner = DataScannerViewController(recognizedDataTypes: [.barcode(symbologies: [.qr])])
        scanner.delegate = context.coordinator
        Task { @MainActor in
            do { try scanner.startScanning() } catch { finish(nil) }
        }
        return scanner
    }

    func updateUIViewController(_ uiViewController: DataScannerViewController, context: Context) {}
    static func dismantleUIViewController(_ scanner: DataScannerViewController, coordinator: Coordinator) {
        coordinator.finish = nil
        scanner.stopScanning()
    }
}
#endif
