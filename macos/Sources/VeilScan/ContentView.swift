import AppKit
import SwiftUI
import UniformTypeIdentifiers

enum Workspace: String, CaseIterable, Identifiable {
    case inspect
    case hide

    var id: String { rawValue }

    var title: String {
        switch self {
        case .inspect: return "Inspect"
        case .hide: return "Hide"
        }
    }
}

struct ContentView: View {
    @StateObject private var model = SessionModel()
    @StateObject private var hide = HideModel()
    @State private var workspace: Workspace = .inspect
    @State private var dropTargeted = false

    var body: some View {
        VStack(spacing: 0) {
            workspaceBar
            if workspace == .inspect {
                HSplitView {
                    controls
                        .frame(minWidth: 340, idealWidth: 400, maxWidth: 480)
                    ResultsView(model: model)
                        .frame(minWidth: 460)
                }
            } else {
                HideView(model: hide, dropTargeted: dropTargeted)
            }
            privacyBar
        }
        .frame(minWidth: 980, minHeight: 680)
        .background(Color(nsColor: .windowBackgroundColor))
        .onAppear(perform: adoptPending)
        .onReceive(NotificationCenter.default.publisher(for: .veilscanOpenFile)) { note in
            if let url = note.object as? URL {
                adopt(url)
            }
        }
        .onDrop(of: [UTType.fileURL], isTargeted: $dropTargeted) { providers in
            if workspace == .hide {
                return hide.acceptDrop(providers)
            }
            return acceptDrop(providers)
        }
    }

    private var workspaceBar: some View {
        HStack(spacing: 16) {
            Picker("Section", selection: $workspace) {
                ForEach(Workspace.allCases) { item in
                    Text(item.title).tag(item)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 240)
            Text(workspace == .inspect
                ? "Watermark check, keyless decode, and forensic hunt."
                : "Hide a message in an image or any file, then read it back.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .lineLimit(2)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .padding(.top, 12)
        .padding(.bottom, 4)
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 2) {
                Text("VeilScan")
                    .font(.title2.weight(.semibold))
                Text("Watermark check, keyless decode, and forensic hunt.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            dropZone

            if let input = model.input {
                fileCard(input)
            }

            Picker("Mode", selection: $model.mode) {
                ForEach(WorkMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .disabled(model.running)

            Text(model.mode.blurb)
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)

            options

            HStack(spacing: 8) {
                Button(action: model.run) {
                    Label("Run", systemImage: "play.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(model.running || model.input == nil)
                .keyboardShortcut("r", modifiers: .command)

                Button(action: model.cancel) {
                    Label("Cancel", systemImage: "stop.fill")
                }
                .disabled(!model.running)
                .keyboardShortcut(".", modifiers: .command)
            }

            if model.running, let started = model.started {
                TimelineView(.periodic(from: started, by: 0.1)) { context in
                    HStack(spacing: 8) {
                        ProgressView()
                            .controlSize(.small)
                        Text("Running")
                        Spacer()
                        Text(Format.elapsed(context.date.timeIntervalSince(started)))
                            .monospacedDigit()
                            .foregroundStyle(.secondary)
                    }
                }
            } else if let wall = model.lastWall {
                Text("Last run \(Format.elapsed(wall))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            logPane
            Spacer(minLength: 0)
        }
        .padding(16)
    }

    private var dropZone: some View {
        VStack(spacing: 8) {
            Image(systemName: dropTargeted ? "arrow.down.circle.fill" : "square.and.arrow.down")
                .font(.system(size: 28, weight: .regular))
                .foregroundStyle(dropTargeted ? Color.accentColor : Color.secondary)
            Text("Drop a file or folder")
                .font(.headline)
            Text("Or use Open. Images, audio, PDFs, archives, and folders.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            HStack {
                Button("Open...") { model.chooseFile() }
                    .keyboardShortcut("o", modifiers: .command)
                Button("Open Folder...") { model.chooseFolder() }
                    .keyboardShortcut("o", modifiers: [.command, .shift])
            }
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

    @ViewBuilder
    private var options: some View {
        VStack(alignment: .leading, spacing: 8) {
            switch model.mode {
            case .scan:
                Picker("Tier", selection: $model.tier) {
                    ForEach(ScanTier.allCases) { tier in
                        Text(tier.title).tag(tier)
                    }
                }
                .pickerStyle(.segmented)
                .disabled(model.running)
            case .decode:
                Text("Decode has no extra options. The report image is not written.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            case .hunt, .casework:
                Toggle("Deep hunt", isOn: $model.deep)
                    .disabled(model.running)
                Text("Wider bit walks. Slower.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                HStack {
                    Text("Budget")
                    TextField("default", text: $model.budgetText)
                        .frame(width: 90)
                        .disabled(model.running)
                    Text("ms")
                        .foregroundStyle(.secondary)
                }
                if model.mode == .casework {
                    Toggle("Include plain text files", isOn: $model.includeText)
                        .disabled(model.running)
                }
            }
        }
    }

    private var logPane: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Log")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            ScrollViewReader { proxy in
                ScrollView {
                    Text(model.logText.isEmpty ? "Waiting to run." : model.logText)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(model.logText.isEmpty ? .tertiary : .primary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .textSelection(.enabled)
                        .id("log-bottom")
                }
                .onChange(of: model.logText) { _, _ in
                    proxy.scrollTo("log-bottom", anchor: .bottom)
                }
            }
            .frame(minHeight: 90, maxHeight: 160)
            .padding(8)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.primary.opacity(0.04))
            )
        }
    }

    private var privacyBar: some View {
        HStack(spacing: 8) {
            Image(systemName: "lock.fill")
                .foregroundStyle(.secondary)
            Text("Runs locally on this Mac. Nothing is uploaded.")
            Spacer()
            if model.runtimeMissing {
                Button("Choose Python...") { model.choosePython() }
                    .controlSize(.small)
            }
            Text(model.runtimeLabel)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .font(.callout)
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(.bar)
    }

    private func adopt(_ url: URL) {
        if workspace == .hide {
            hide.adopt(url: url)
        } else {
            model.adopt(url: url)
        }
    }

    private func adoptPending() {
        if let url = AppDelegate.pending {
            adopt(url)
            AppDelegate.pending = nil
        }
    }

    private func acceptDrop(_ providers: [NSItemProvider]) -> Bool {
        guard let provider = providers.first else { return false }
        let extra = providers.count > 1
        _ = provider.loadObject(ofClass: URL.self) { object, _ in
            guard let url = object else { return }
            Task { @MainActor in
                model.adopt(url: url)
                if extra {
                    model.notice = "Using the first dropped item."
                }
            }
        }
        return true
    }
}
