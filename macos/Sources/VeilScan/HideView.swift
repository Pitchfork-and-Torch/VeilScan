import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct HideOutcome {
    var url: URL
    var written: String
    var recovered: String
    var matched: Bool
    var sealed: Bool
    var methodTitle: String
    var note: String
    var size: String
}

@MainActor
final class HideModel: ObservableObject {
    @Published var input: InputItem?
    @Published var method: HideMethod = .lsb
    @Published var message = ""
    @Published var passphrase = ""
    @Published var confirm = ""
    @Published var busy = false
    @Published var errorText: String?
    @Published var capacityNote = ""
    @Published var outcome: HideOutcome?
    @Published var copied = false

    private var scopeURL: URL?
    private var cached: (url: URL, file: LoadedFile)?

    var canSave: Bool {
        guard let input, !input.isDirectory, !busy else { return false }
        if message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return false }
        if method != .trailer && !input.isImage { return false }
        return true
    }

    func adopt(url: URL) {
        scopeURL?.stopAccessingSecurityScopedResource()
        _ = url.startAccessingSecurityScopedResource()
        scopeURL = url
        input = InputItem.load(url)
        cached = nil
        outcome = nil
        errorText = nil
        refreshCapacity()
    }

    func chooseFile() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Open"
        panel.message = "Choose an image or any file. The hidden copy is written somewhere you pick."
        if panel.runModal() == .OK, let url = panel.url {
            adopt(url: url)
        }
    }

    func refreshCapacity() {
        guard let input else {
            capacityNote = ""
            return
        }
        if input.isDirectory {
            capacityNote = "Hide reads one file."
            return
        }
        if method == .trailer || !input.isImage {
            capacityNote = HideFormat.capacityNote(method: method, raster: nil, isImage: input.isImage)
            return
        }
        if let cached, cached.url == input.url {
            capacityNote = HideFormat.capacityNote(method: method, raster: cached.file.raster, isImage: true)
            return
        }
        capacityNote = "Reading the picture..."
        let url = input.url
        Task { @MainActor in
            do {
                let loaded = try ImageBytes.load(url: url, readPixels: true)
                guard self.input?.url == url else { return }
                self.cached = (url, loaded)
                self.capacityNote = HideFormat.capacityNote(method: self.method, raster: loaded.raster, isImage: true)
            } catch {
                guard self.input?.url == url else { return }
                self.capacityNote = error.localizedDescription
            }
        }
    }

    func save() {
        guard !busy else { return }
        errorText = nil
        guard let input else {
            errorText = "Drop a file, or use Open."
            return
        }
        if message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            errorText = "Enter a message."
            return
        }
        if !passphrase.isEmpty && passphrase != confirm {
            errorText = "The passphrase and the confirmation do not match."
            return
        }
        let loaded: LoadedFile
        do {
            if let cached, cached.url == input.url {
                loaded = cached.file
            } else if method == .trailer {
                loaded = try ImageBytes.load(url: input.url, readPixels: false)
            } else {
                loaded = try ImageBytes.load(url: input.url, readPixels: true)
                cached = (input.url, loaded)
            }
            let request = HideRequest(
                file: loaded.data,
                raster: loaded.raster,
                exactPNG: loaded.exactPNG,
                message: message,
                passphrase: passphrase,
                method: method
            )
            try HideFormat.preflight(request)
        } catch {
            errorText = error.localizedDescription
            return
        }
        guard let dest = chooseDestination(for: input.url, method: method) else { return }
        let scoped = dest.startAccessingSecurityScopedResource()
        busy = true
        outcome = nil
        let request = HideRequest(
            file: loaded.data,
            raster: loaded.raster,
            exactPNG: loaded.exactPNG,
            message: message,
            passphrase: passphrase,
            method: method
        )
        let written = message
        let methodTitle = method.title
        let sealed = !passphrase.isEmpty
        Task {
            do {
                let checked = try await Task.detached(priority: .userInitiated) {
                    let built = try HideFormat.build(request)
                    try built.bytes.write(to: dest, options: .atomic)
                    let readBack = try Data(contentsOf: dest)
                    guard readBack == built.bytes else {
                        throw HideError.fail("The saved file does not match what was written.")
                    }
                    let recovered = try HideFormat.readSaved(
                        file: readBack,
                        passphrase: request.passphrase,
                        method: request.method
                    )
                    return (built.note, recovered, readBack.count)
                }.value
                let size = ByteCountFormatter.string(fromByteCount: Int64(checked.2), countStyle: .file)
                self.outcome = HideOutcome(
                    url: dest,
                    written: written,
                    recovered: checked.1,
                    matched: checked.1 == written,
                    sealed: sealed,
                    methodTitle: methodTitle,
                    note: checked.0,
                    size: size
                )
                self.busy = false
                if scoped { dest.stopAccessingSecurityScopedResource() }
            } catch {
                self.errorText = error.localizedDescription
                self.busy = false
                if scoped { dest.stopAccessingSecurityScopedResource() }
            }
        }
    }

    func reveal() {
        guard let url = outcome?.url else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    func copyRecovered() {
        guard let text = outcome?.recovered else { return }
        let board = NSPasteboard.general
        board.clearContents()
        board.setString(text, forType: .string)
        copied = true
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            copied = false
        }
    }

    func acceptDrop(_ providers: [NSItemProvider]) -> Bool {
        guard let provider = providers.first else { return false }
        let extra = providers.count > 1
        _ = provider.loadObject(ofClass: URL.self) { object, _ in
            guard let url = object else { return }
            Task { @MainActor in
                self.adopt(url: url)
                if extra {
                    self.errorText = "Using the first dropped item."
                }
            }
        }
        return true
    }

    private func chooseDestination(for input: URL, method: HideMethod) -> URL? {
        let panel = NSSavePanel()
        panel.canCreateDirectories = true
        panel.allowsOtherFileTypes = true
        panel.isExtensionHidden = false
        panel.prompt = "Save"
        panel.message = "Save the file with the hidden message. VeilScan reads that copy back immediately."
        panel.nameFieldStringValue = suggestedName(for: input, method: method)
        if method == .trailer {
            let ext = input.pathExtension
            if let type = UTType(filenameExtension: ext.isEmpty ? "data" : ext) {
                panel.allowedContentTypes = [type]
            }
        } else {
            panel.allowedContentTypes = [.png]
        }
        guard panel.runModal() == .OK else { return nil }
        return panel.url
    }

    private func suggestedName(for input: URL, method: HideMethod) -> String {
        let stem = input.deletingPathExtension().lastPathComponent
        let base = stem.isEmpty ? "hidden" : stem
        if method == .trailer {
            let ext = input.pathExtension
            if ext.isEmpty { return base + "-hidden" }
            return base + "-hidden." + ext
        }
        return base + "-hidden.png"
    }
}

struct HideView: View {
    @ObservedObject var model: HideModel
    var dropTargeted: Bool

    var body: some View {
        HSplitView {
            form
                .frame(minWidth: 340, idealWidth: 420, maxWidth: 520)
            check
                .frame(minWidth: 420)
        }
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Hide a message")
                    .font(.title2.weight(.semibold))
                Text("Writes a message you can read back. It does not remove a watermark.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            dropWell

            if let input = model.input {
                fileCard(input)
            }

            Picker("Method", selection: $model.method) {
                ForEach(HideMethod.allCases) { method in
                    Text(method.title).tag(method)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .disabled(model.busy)
            .onChange(of: model.method) { _, _ in
                model.outcome = nil
                model.refreshCapacity()
            }

            Text(model.method.blurb)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            if !model.capacityNote.isEmpty {
                Text(model.capacityNote)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Text("Message")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            TextEditor(text: $model.message)
                .font(.system(.body, design: .monospaced))
                .frame(minHeight: 110, maxHeight: 180)
                .scrollContentBackground(.hidden)
                .padding(6)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.primary.opacity(0.04))
                )
                .disabled(model.busy)
                .onChange(of: model.message) { _, _ in
                    model.outcome = nil
                }

            SecureField("Passphrase, optional", text: $model.passphrase)
                .disabled(model.busy)
                .onChange(of: model.passphrase) { _, _ in
                    model.outcome = nil
                }
            if !model.passphrase.isEmpty {
                SecureField("Confirm passphrase", text: $model.confirm)
                    .disabled(model.busy)
            }
            Text("Leave the passphrase blank to store the message in the clear. A passphrase seals it with AES-GCM.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            Button(action: model.save) {
                Label("Save hidden file", systemImage: "square.and.arrow.down")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .disabled(!model.canSave)
            .keyboardShortcut(.return, modifiers: .command)

            if model.busy {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Writing and reading the file back")
                    Spacer()
                }
            }

            if let error = model.errorText {
                Text(error)
                    .font(.callout)
                    .foregroundStyle(Color(red: 0.72, green: 0.28, blue: 0.18))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 0)
        }
        .padding(16)
    }

    private var dropWell: some View {
        VStack(spacing: 8) {
            Image(systemName: dropTargeted ? "arrow.down.circle.fill" : "square.and.arrow.down")
                .font(.system(size: 28, weight: .regular))
                .foregroundStyle(dropTargeted ? Color.accentColor : Color.secondary)
            Text("Drop an image or file")
                .font(.headline)
            Text("LSB and PNG chunk need an image. File trailer takes any file.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button("Open...") { model.chooseFile() }
                .keyboardShortcut("o", modifiers: .command)
                .controlSize(.small)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 18)
        .padding(.horizontal, 12)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(dropTargeted ? Color.accentColor.opacity(0.08) : Color.primary.opacity(0.03))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(
                    dropTargeted ? Color.accentColor : Color.secondary.opacity(0.45),
                    style: StrokeStyle(lineWidth: 1.25, dash: [7, 5])
                )
        )
    }

    private func fileCard(_ input: InputItem) -> some View {
        HStack(alignment: .center, spacing: 12) {
            Image(nsImage: input.preview)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(width: 64, height: 64)
                .background(Color.primary.opacity(0.04))
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            VStack(alignment: .leading, spacing: 3) {
                Text(input.name)
                    .font(.body.weight(.semibold))
                    .lineLimit(2)
                Text("\(input.typeDescription)  ·  \(input.sizeDescription)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(input.url.path)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .lineLimit(2)
                    .textSelection(.enabled)
            }
            Spacer(minLength: 0)
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
    }

    private var check: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("Check")
                    .font(.title3.weight(.semibold))
                if let outcome = model.outcome {
                    result(outcome)
                } else {
                    ContentUnavailableView(
                        "Nothing hidden yet",
                        systemImage: "eye.slash",
                        description: Text("Save a file and VeilScan reads the message back from that copy.")
                    )
                    .frame(maxWidth: .infinity, minHeight: 280)
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(Color(nsColor: .underPageBackgroundColor))
    }

    private func result(_ outcome: HideOutcome) -> some View {
        let tone = outcome.matched ? calm : attention
        return VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 6) {
                Text(outcome.matched ? "Verified" : "Did not match")
                    .font(.title2.weight(.semibold))
                    .foregroundStyle(tone)
                Text(outcome.matched
                    ? "The saved file reads back the same message."
                    : "The saved file read back different text.")
                Text("\(outcome.methodTitle)   \(outcome.size)" + (outcome.sealed ? "   sealed" : "   in the clear"))
                    .foregroundStyle(.secondary)
                Text(outcome.note)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                Text(outcome.url.path)
                    .font(.caption)
                    .foregroundStyle(.tertiary)
                    .textSelection(.enabled)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(tone.opacity(0.10))
            )

            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Read back")
                        .font(.headline)
                    Spacer()
                    Button(model.copied ? "Copied" : "Copy") {
                        model.copyRecovered()
                    }
                    Button("Show in Finder") {
                        model.reveal()
                    }
                }
                Text(outcome.recovered)
                    .font(.system(.title3, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(12)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(tone.opacity(0.12))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(tone.opacity(0.4))
            )

            if !outcome.matched {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Written")
                        .font(.headline)
                    Text(outcome.written)
                        .font(.system(.body, design: .monospaced))
                        .textSelection(.enabled)
                }
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(cardFill)
            }
        }
    }

    private var cardFill: some View {
        RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(Color(nsColor: .controlBackgroundColor))
    }

    private var attention: Color { Color(red: 0.76, green: 0.36, blue: 0.16) }
    private var calm: Color { Color(red: 0.16, green: 0.50, blue: 0.38) }
}
