import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import VeilScanCore

struct RootView: View {
    @StateObject private var model = SessionModel()
    @Environment(\.horizontalSizeClass) private var sizeClass

    @State private var photoSelection: [PhotosPickerItem] = []
    @State private var importing = false
    @State private var importFolders = false
    @State private var showLimits = false

    var body: some View {
        ZStack {
            LampBackground()
            if sizeClass == .regular {
                wideLayout
            } else {
                compactLayout
            }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { privacyBar }
        .sheet(isPresented: $showLimits) { LimitsSheet() }
        .fileImporter(
            isPresented: $importing,
            allowedContentTypes: importFolders ? [.folder] : [.item],
            allowsMultipleSelection: true
        ) { result in
            switch result {
            case .success(let urls):
                model.adopt(urls: urls)
            case .failure(let error):
                model.errorText = error.localizedDescription
            }
        }
        .onChange(of: photoSelection) { _, picked in
            guard !picked.isEmpty else { return }
            model.adopt(photos: picked)
            photoSelection = []
        }
    }

    // MARK: - Layouts

    private var compactLayout: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    header
                    controls
                    ResultsView(model: model)
                        .id("results")
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
                .padding(.bottom, 24)
            }
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: model.running) { _, running in
                if !running {
                    withAnimation(.easeInOut(duration: 0.35)) {
                        proxy.scrollTo("results", anchor: .top)
                    }
                }
            }
        }
    }

    private var wideLayout: some View {
        HStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    header
                    controls
                }
                .padding(20)
            }
            .frame(width: 400)
            .scrollDismissesKeyboard(.interactively)
            Rectangle()
                .fill(Theme.cardStroke)
                .frame(width: 1)
                .ignoresSafeArea()
            ScrollView {
                ResultsView(model: model)
                    .padding(24)
                    .frame(maxWidth: 820, alignment: .leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    // MARK: - Header

    private var header: some View {
        HStack(alignment: .center, spacing: 12) {
            MarkView(size: 44)
            VStack(alignment: .leading, spacing: 2) {
                Text("VeilScan")
                    .font(.title2.weight(.semibold))
                Text("Watermark check, hidden messages, forensic hunt.")
                    .font(.footnote)
                    .foregroundStyle(Theme.muted)
            }
            Spacer(minLength: 0)
            Button {
                showLimits = true
            } label: {
                Image(systemName: "info.circle")
                    .font(.title3)
            }
            .accessibilityLabel("Honest limits and privacy")
        }
    }

    // MARK: - Controls

    private var controls: some View {
        VStack(alignment: .leading, spacing: 18) {
            inputSection
            modeSection
            optionsSection
            runSection
        }
    }

    private var inputSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionLabel("Input")
            HStack(spacing: 8) {
                PhotosPicker(
                    selection: $photoSelection,
                    maxSelectionCount: 200,
                    matching: .images,
                    preferredItemEncoding: .current
                ) {
                    Label("Photos", systemImage: "photo.on.rectangle")
                        .frame(maxWidth: .infinity)
                }
                Button {
                    importFolders = false
                    importing = true
                } label: {
                    Label("Files", systemImage: "doc")
                        .frame(maxWidth: .infinity)
                }
                Button {
                    importFolders = true
                    importing = true
                } label: {
                    Label("Folder", systemImage: "folder")
                        .frame(maxWidth: .infinity)
                }
            }
            .buttonStyle(QuietButtonStyle())
            .disabled(model.running)

            if model.loadingPicks {
                HStack(spacing: 10) {
                    ProgressView()
                    Text("Loading the original photo data")
                        .font(.callout)
                        .foregroundStyle(Theme.muted)
                }
                .card()
            } else if model.inputs.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Nothing picked yet")
                        .font(.subheadline.weight(.semibold))
                    Text("Photos come in as the original file, never re-encoded. Files takes images, WAV, MP3, FLAC, PDF, and archives.")
                        .font(.footnote)
                        .foregroundStyle(Theme.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .card()
            } else {
                pickedCard
            }
        }
    }

    private var pickedCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(model.inputs.prefix(4)) { input in
                HStack(spacing: 12) {
                    Group {
                        if let thumbnail = input.thumbnail {
                            Image(uiImage: thumbnail)
                                .resizable()
                                .aspectRatio(contentMode: .fill)
                        } else {
                            Image(systemName: input.symbol)
                                .font(.title2)
                                .foregroundStyle(Theme.teal)
                        }
                    }
                    .frame(width: 52, height: 52)
                    .background(Color.white.opacity(0.06))
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    VStack(alignment: .leading, spacing: 3) {
                        Text(input.name)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text(input.detail)
                            .font(.caption)
                            .foregroundStyle(Theme.muted)
                            .lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
            }
            HStack {
                if model.inputs.count > 4 {
                    Text("and \(model.inputs.count - 4) more")
                        .font(.caption)
                        .foregroundStyle(Theme.muted)
                }
                Spacer()
                Button("Clear") { model.clearInputs() }
                    .font(.caption.weight(.semibold))
                    .disabled(model.running)
            }
        }
        .card()
    }

    private var modeSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionLabel("Mode")
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(StudioMode.allCases) { mode in
                        Button {
                            model.mode = mode
                        } label: {
                            Text(mode.title)
                                .font(.subheadline.weight(.semibold))
                                .padding(.horizontal, 14)
                                .padding(.vertical, 8)
                                .foregroundStyle(model.mode == mode ? Theme.ink : .white)
                                .background(
                                    Capsule(style: .continuous)
                                        .fill(model.mode == mode ? Theme.teal : Color.white.opacity(0.06))
                                )
                                .overlay(
                                    Capsule(style: .continuous)
                                        .stroke(model.mode == mode ? Theme.teal : Theme.cardStroke, lineWidth: 1)
                                )
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(model.mode == mode ? .isSelected : [])
                    }
                }
            }
            .disabled(model.running)
            Text(model.mode.blurb)
                .font(.footnote)
                .foregroundStyle(Theme.muted)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private var optionsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionLabel("Options")
            switch model.mode {
            case .scan:
                VStack(alignment: .leading, spacing: 10) {
                    Picker("Tier", selection: $model.tier) {
                        ForEach(ScanTier.allCases) { tier in
                            Text(tier.title).tag(tier)
                        }
                    }
                    .pickerStyle(.segmented)
                    Text(model.tier.blurb)
                        .font(.footnote)
                        .foregroundStyle(Theme.muted)
                }
                .card()
            case .decode:
                VStack(alignment: .leading, spacing: 12) {
                    Text("Reads sequential LSB layouts, PNG text, JPEG comments, EXIF text, and a message hidden on this device.")
                        .font(.footnote)
                        .foregroundStyle(Theme.muted)
                        .fixedSize(horizontal: false, vertical: true)
                    Divider().overlay(Theme.cardStroke)
                    passphraseFields
                }
                .card()
            case .hide:
                VStack(alignment: .leading, spacing: 12) {
                    Text("Message")
                        .font(.subheadline.weight(.semibold))
                    TextEditor(text: $model.message)
                        .scrollContentBackground(.hidden)
                        .frame(minHeight: 88, maxHeight: 140)
                        .padding(8)
                        .background(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(Color.white.opacity(0.07))
                        )
                    Picker("Method", selection: $model.hideMethod) {
                        ForEach(HideMethod.allCases) { method in
                            Text(method.title).tag(method)
                        }
                    }
                    .pickerStyle(.segmented)
                    Text(model.hideMethod.detail)
                        .font(.footnote)
                        .foregroundStyle(Theme.muted)
                        .fixedSize(horizontal: false, vertical: true)
                    Divider().overlay(Theme.cardStroke)
                    passphraseFields
                    Text("This writes a new file. The original stays as it is, and no watermark is removed.")
                        .font(.caption)
                        .foregroundStyle(Theme.muted)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .card()
            case .hunt, .casework:
                VStack(alignment: .leading, spacing: 12) {
                    Toggle(isOn: $model.deep) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Deep hunt")
                            Text("Wider bit walks. Slower.")
                                .font(.caption)
                                .foregroundStyle(Theme.muted)
                        }
                    }
                    Divider().overlay(Theme.cardStroke)
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Budget")
                            Text("Milliseconds per file. Blank keeps the default.")
                                .font(.caption)
                                .foregroundStyle(Theme.muted)
                        }
                        Spacer(minLength: 8)
                        TextField("default", text: $model.budgetText)
                            .keyboardType(.numberPad)
                            .multilineTextAlignment(.trailing)
                            .font(.body.monospacedDigit())
                            .frame(width: 96)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .background(
                                RoundedRectangle(cornerRadius: 9, style: .continuous)
                                    .fill(Color.white.opacity(0.07))
                            )
                        Text("ms")
                            .foregroundStyle(Theme.muted)
                    }
                    if model.mode == .casework {
                        Divider().overlay(Theme.cardStroke)
                        Toggle("Include plain text files", isOn: $model.includeText)
                    }
                    Divider().overlay(Theme.cardStroke)
                    passphraseFields
                }
                .card()
            }
        }
        .disabled(model.running)
    }

    private var passphraseFields: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle(model.mode == .hide ? "Protect with a passphrase" : "Passphrase", isOn: $model.usePassphrase)
            if model.usePassphrase {
                SecureField("Passphrase", text: $model.passphrase)
                    .textContentType(.password)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .background(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .fill(Color.white.opacity(0.07))
                    )
            }
            Text(
                model.mode == .hide
                    ? "The same passphrase opens the message in Decode or Hunt on this device."
                    : "Opens a message sealed by Hide on this device. An unknown key stays unread."
            )
            .font(.caption)
            .foregroundStyle(Theme.muted)
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var runSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            if model.running {
                Button(role: .cancel) {
                    model.cancel()
                } label: {
                    Label("Cancel", systemImage: "stop.fill")
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 4)
                }
                .buttonStyle(QuietButtonStyle(color: Theme.attention))
                progressCard
            } else {
                Button {
                    UIApplication.shared.sendAction(
                        #selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                    model.run()
                } label: {
                    Label(
                        model.mode == .hide ? "Hide message" : "Run \(model.mode.title)",
                        systemImage: model.mode == .hide ? "eye.slash" : "play.fill"
                    )
                }
                .buttonStyle(PrimaryButtonStyle())
                .disabled(!model.canRun)
            }
        }
    }

    private var progressCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                ProgressView()
                Text(model.stage.isEmpty ? "Running" : model.stage)
                    .font(.callout)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 8)
                if let started = model.started {
                    TimelineView(.periodic(from: started, by: 0.1)) { context in
                        Text(ReportFormat.elapsed(context.date.timeIntervalSince(started)))
                            .font(.callout.monospacedDigit())
                            .foregroundStyle(Theme.muted)
                    }
                }
            }
            if let fraction = model.fraction {
                ProgressView(value: min(max(fraction, 0), 1))
                    .tint(Theme.teal)
            }
        }
        .card()
    }

    // MARK: - Footer

    private var privacyBar: some View {
        Button {
            showLimits = true
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "lock.fill")
                Text("Runs on this device. No network. Never removes a watermark.")
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Spacer(minLength: 0)
                Image(systemName: "chevron.up")
            }
            .font(.caption)
            .foregroundStyle(Theme.muted)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(.ultraThinMaterial)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Honest limits and privacy")
    }
}
