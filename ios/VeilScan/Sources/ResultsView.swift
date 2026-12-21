import Charts
import SwiftUI
import UIKit
import UniformTypeIdentifiers
import VeilScanCore

struct ResultsView: View {
    @ObservedObject var model: SessionModel
    @State private var exporting = false
    @State private var exportingHidden = false
    @State private var showJSON = false
    @State private var expandedRow: String?

    /// Rows drawn for a batch or a case. The JSON export always holds every row.
    private let rowLimit = 300

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            header
            if let error = model.errorText {
                errorBanner(error)
            }
            if let notice = model.notice, model.errorText == nil {
                noticeBanner(notice)
            }
            if let hidden = model.hidden {
                hiddenCard(hidden)
            }
            if let report = model.report {
                reportBody(report)
                rawJSON(report)
            } else if model.hidden == nil && model.errorText == nil && !model.running {
                emptyPrompt
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .fileExporter(
            isPresented: $exporting,
            document: JSONReportFile(text: model.jsonText),
            contentType: .json,
            defaultFilename: model.reportName
        ) { result in
            if case .failure(let error) = result {
                model.errorText = "Could not save the report. \(error.localizedDescription)"
            }
        }
        .fileExporter(
            isPresented: $exportingHidden,
            document: ByteFile(data: model.hidden?.data ?? Data()),
            contentType: hiddenContentType,
            defaultFilename: hiddenExportName
        ) { result in
            if case .failure(let error) = result {
                model.errorText = "Could not save the file. \(error.localizedDescription)"
            }
        }
    }

    private var hiddenContentType: UTType {
        guard let name = model.hidden?.name else { return .data }
        let ext = (name as NSString).pathExtension
        if ext.isEmpty { return .data }
        return UTType(filenameExtension: ext) ?? .data
    }

    private var hiddenExportName: String {
        guard let name = model.hidden?.name else { return "hidden" }
        let file = name as NSString
        if file.pathExtension.isEmpty { return name }
        return file.deletingPathExtension
    }

    private func hiddenCard(_ hidden: HiddenFile) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .firstTextBaseline) {
                Text(hidden.verified ? "Hidden" : "Written")
                    .font(.system(size: 34, weight: .semibold, design: .rounded))
                    .foregroundStyle(hidden.verified ? Theme.calm : Theme.attention)
                Spacer()
                Text(hidden.name)
                    .font(.caption.monospaced())
                    .foregroundStyle(Theme.muted)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Text(hidden.note)
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            if let recovered = hidden.recovered, hidden.verified {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Read back")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(Theme.muted)
                    Text(recovered)
                        .font(.body.monospaced())
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            Text("Share or export saves the new file. The original was not changed, and no watermark was removed.")
                .font(.caption)
                .foregroundStyle(Theme.muted)
                .fixedSize(horizontal: false, vertical: true)
        }
        .card(tint: hidden.verified ? Theme.calm : Theme.attention, padding: 16)
    }

    // MARK: - Header and banners

    private var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            SectionLabel("Results")
            if model.report != nil || model.hidden != nil {
                HStack(spacing: 8) {
                    if model.report != nil {
                        Button {
                            model.copyJSON()
                        } label: {
                            Label(model.copiedJSON ? "Copied" : "Copy JSON", systemImage: "doc.on.doc")
                        }
                    }
                    if let url = model.hidden?.shareURL ?? model.shareURL {
                        ShareLink(item: url) {
                            Label("Share", systemImage: "square.and.arrow.up")
                        }
                    }
                    Button {
                        if model.hidden != nil {
                            exportingHidden = true
                        } else {
                            exporting = true
                        }
                    } label: {
                        Label("Export", systemImage: "square.and.arrow.down")
                    }
                }
                .buttonStyle(QuietButtonStyle())
                .labelStyle(.titleAndIcon)
                .lineLimit(1)
            }
        }
    }

    private var emptyPrompt: some View {
        VStack(alignment: .leading, spacing: 8) {
            Image(systemName: "doc.text.magnifyingglass")
                .font(.title)
                .foregroundStyle(Theme.teal)
            Text("Nothing yet")
                .font(.headline)
            Text("Pick a photo, a file, or a folder, choose a mode, and run. The report stays on this device.")
                .font(.subheadline)
                .foregroundStyle(Theme.muted)
                .fixedSize(horizontal: false, vertical: true)
        }
        .card(padding: 18)
    }

    private func errorBanner(_ text: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("Could not finish", systemImage: "exclamationmark.triangle.fill")
                .font(.headline)
                .foregroundStyle(Theme.failure)
            Text(text)
                .font(.callout)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
        }
        .card(tint: Theme.failure)
    }

    private func noticeBanner(_ text: String) -> some View {
        Label(text, systemImage: "info.circle")
            .font(.callout)
            .foregroundStyle(Theme.muted)
            .card()
    }

    @ViewBuilder
    private func reportBody(_ report: ReportDocument) -> some View {
        switch report.kind {
        case .scan:
            if let scan = report.scan { scanView(scan) }
        case .batch:
            batchView(report.batch)
        case .decode:
            if let decode = report.decode { decodeView(decode) }
        case .hunt:
            if let hunt = report.hunt { huntView(hunt) }
        case .caseReport:
            if let body = report.caseBody { caseView(body) }
        }
    }

    // MARK: - Scan

    private func scanView(_ scan: ScanSummary) -> some View {
        let tone: Theme.Tone = scan.present ? .attention : .calm
        let ranked = Array(scan.ranked.prefix(8))
        return VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .firstTextBaseline) {
                    Text(scan.present ? "Present" : "Clean")
                        .font(.system(size: 40, weight: .semibold, design: .rounded))
                        .foregroundStyle(tone.color)
                    Spacer()
                    VStack(alignment: .trailing, spacing: 0) {
                        Text(ReportFormat.number(scan.score))
                            .font(.title2.monospacedDigit().weight(.semibold))
                        Text("score")
                            .font(.caption)
                            .foregroundStyle(Theme.muted)
                    }
                }
                ScoreBar(value: scan.score, threshold: scan.threshold, color: tone.color, height: 8)
                Text(scan.present ? "The score is above the threshold." : "No watermark signal above the threshold.")
                    .font(.subheadline)
                factGrid([
                    ("Threshold", ReportFormat.number(scan.threshold)),
                    ("Confidence", ReportFormat.number(scan.confidence)),
                    ("Uncertainty", ReportFormat.number(scan.uncertainty)),
                    ("Family hint", scan.familyHint),
                    ("Detectors", "\(scan.active) ran, \(scan.skipped) skipped"),
                ])
                wallLine
            }
            .card(tint: tone.color, padding: 16)

            if let map = model.signalMap {
                SignalMapCard(image: model.mapImage, map: map)
            }

            if !scan.explanation.isEmpty {
                Text(scan.explanation)
                    .font(.callout)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                    .card()
            }

            SectionLabel("Top detectors")
            if ranked.isEmpty {
                Text("Every detector was skipped.")
                    .foregroundStyle(Theme.muted)
                    .card()
            } else {
                ForEach(ranked) { row in
                    detectorRow(row)
                }
            }
            let skipped = scan.skippedDetectors
            if !skipped.isEmpty {
                DisclosureGroup("Skipped detectors (\(skipped.count))") {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(skipped) { row in
                            VStack(alignment: .leading, spacing: 2) {
                                Text(row.name)
                                    .font(.subheadline.weight(.medium))
                                Text(row.explanation)
                                    .font(.caption)
                                    .foregroundStyle(Theme.muted)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .padding(.top, 8)
                }
                .font(.subheadline)
                .card()
            }
        }
    }

    private func detectorRow(_ row: DetectorSummary) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(row.name)
                    .font(.subheadline.weight(.semibold))
                Text(row.tier)
                    .font(.caption)
                    .foregroundStyle(Theme.muted)
                Spacer()
                Text(ReportFormat.number(row.score))
                    .font(.subheadline.monospacedDigit())
            }
            ScoreBar(value: row.score, threshold: nil, color: Theme.teal, height: 5)
            if !row.explanation.isEmpty {
                Text(row.explanation)
                    .font(.caption)
                    .foregroundStyle(Theme.muted)
                    .lineLimit(3)
                    .textSelection(.enabled)
            }
        }
        .card(padding: 12)
    }

    private func batchView(_ rows: [BatchRowSummary]) -> some View {
        let present = rows.filter(\.present).count
        let failed = rows.filter { $0.error != nil }.count
        let tone: Theme.Tone = present > 0 ? .attention : .calm
        return VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 8) {
                Text(present > 0 ? "Present" : "Clean")
                    .font(.system(size: 34, weight: .semibold, design: .rounded))
                    .foregroundStyle(tone.color)
                Text("\(rows.count) image\(rows.count == 1 ? "" : "s"), \(present) above the threshold" + (failed > 0 ? ", \(failed) unreadable" : ""))
                    .font(.subheadline)
                Text("A batch reports one score per image. Scan a single image for the detector list.")
                    .font(.footnote)
                    .foregroundStyle(Theme.muted)
                    .fixedSize(horizontal: false, vertical: true)
                wallLine
            }
            .card(tint: tone.color, padding: 16)

            if rows.isEmpty {
                Text("No images in that selection.")
                    .foregroundStyle(Theme.muted)
                    .card()
            } else {
                VStack(spacing: 0) {
                    ForEach(rows.prefix(rowLimit)) { row in
                        batchRow(row)
                        Divider().overlay(Theme.cardStroke)
                    }
                    truncationNote(total: rows.count)
                }
                .card(padding: 4)
            }
        }
    }

    private func batchRow(_ row: BatchRowSummary) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                if row.error != nil {
                    Tag(text: "Error", color: Theme.failure)
                } else {
                    Tag(text: row.present ? "Present" : "Clean", color: row.present ? Theme.attention : Theme.calm)
                }
                Text(row.name)
                    .font(.subheadline)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 8)
                Text(ReportFormat.number(row.score))
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(Theme.muted)
            }
            if let error = row.error {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(Theme.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
    }

    // MARK: - Decode

    private func decodeView(_ decode: DecodeSummary) -> some View {
        let tone: Theme.Tone = decode.found ? .attention : .calm
        return VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 8) {
                Text(decode.found ? "Plaintext" : "None")
                    .font(.system(size: 36, weight: .semibold, design: .rounded))
                    .foregroundStyle(tone.color)
                Text(decode.found ? "Keyless plaintext was recovered." : "No keyless plaintext in this file.")
                    .font(.subheadline)
                factGrid([
                    ("Family", decode.family),
                    ("Layout", decode.layout ?? "none"),
                    ("Confidence", ReportFormat.number(decode.confidence)),
                    ("Kind", decode.kind.isEmpty ? "unknown" : decode.kind),
                ])
                wallLine
            }
            .card(tint: tone.color, padding: 16)

            if let text = decode.text, !text.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        SectionLabel("Recovered text")
                        Spacer()
                        Button(model.copiedText ? "Copied" : "Copy") {
                            model.copyText(text)
                        }
                        .font(.caption.weight(.semibold))
                    }
                    Text(text)
                        .font(.system(.title3, design: .monospaced))
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .card(tint: Theme.attention)
            }

            if !decode.candidates.isEmpty {
                SectionLabel("Candidates")
                ForEach(decode.candidates.prefix(12)) { candidate in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(candidate.layout)
                                .font(.subheadline.weight(.semibold))
                            Spacer()
                            Text(ReportFormat.number(candidate.score))
                                .font(.subheadline.monospacedDigit())
                        }
                        Text(candidate.family + (candidate.framed ? ", framed" : ""))
                            .font(.caption)
                            .foregroundStyle(Theme.muted)
                        if !candidate.text.isEmpty {
                            Text(candidate.text)
                                .font(.system(.callout, design: .monospaced))
                                .lineLimit(6)
                                .textSelection(.enabled)
                        }
                    }
                    .card(padding: 12)
                }
            }
            if !decode.hotspots.isEmpty {
                DisclosureGroup("Hotspots (\(decode.hotspots.count))") {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(Array(decode.hotspots.enumerated()), id: \.offset) { _, spot in
                            Text(spot)
                                .font(.system(.caption, design: .monospaced))
                                .foregroundStyle(Theme.muted)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .padding(.top, 8)
                }
                .font(.subheadline)
                .card()
            }
            notesBlock(decode.notes)
        }
    }

    // MARK: - Hunt

    private func huntView(_ hunt: HuntSummary) -> some View {
        let tone = Theme.tone(forStatus: hunt.status)
        return VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 8) {
                Text(ReportFormat.statusTitle(hunt.status))
                    .font(.system(size: 36, weight: .semibold, design: .rounded))
                    .foregroundStyle(tone.color)
                Text(hunt.summary)
                    .font(.subheadline)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                factGrid([
                    ("Hits", "\(hunt.hitCount)"),
                    ("Info", "\(hunt.infoCount)"),
                    ("Flags", "\(hunt.flagCount)"),
                    ("Kind", hunt.kind.isEmpty ? "unknown" : hunt.kind),
                    ("Size", ReportFormat.bytes(hunt.size)),
                    ("Engine", ReportFormat.milliseconds(hunt.elapsedMs)),
                ])
                completeness(hunt.complete, incompleteText: "Incomplete. A cap stopped some work.")
                wallLine
            }
            .card(tint: tone.color, padding: 16)

            flagBlock(hunt.flags)
            if !hunt.complete, let budget = hunt.budget {
                budgetBlock(budget, incomplete: true)
            }
            if hunt.findings.isEmpty {
                cleanMessage("Nothing hidden turned up in this file.")
            } else {
                if hunt.hitCount == 0 {
                    cleanMessage("No hit-tier findings. Informational notes are listed below.")
                }
                SectionLabel("Findings")
                ForEach(hunt.findings.prefix(rowLimit)) { finding in
                    findingCard(finding)
                }
                truncationNote(total: hunt.findings.count)
            }
            if hunt.complete, let budget = hunt.budget, !budget.limits.isEmpty {
                budgetBlock(budget, incomplete: false)
            }
            notesBlock(hunt.notes)
        }
    }

    private func findingCard(_ finding: FindingSummary) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Tag(text: finding.isHit ? "Hit" : "Info", color: finding.isHit ? Theme.attention : Theme.muted)
                Text("\(finding.family) / \(finding.method)")
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(2)
                Spacer(minLength: 8)
                Text(ReportFormat.number(finding.confidence))
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(Theme.muted)
            }
            if let text = finding.text, !text.isEmpty {
                Text(text)
                    .font(.system(.callout, design: .monospaced))
                    .lineLimit(12)
                    .textSelection(.enabled)
            }
            if !finding.evidence.isEmpty {
                Text(finding.evidence)
                    .font(.caption)
                    .foregroundStyle(Theme.muted)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if finding.flagHit {
                Text("Matches the flag pattern")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(Theme.attention)
            }
        }
        .card(tint: finding.isHit ? Theme.attention : nil, padding: 12)
    }

    // MARK: - Case

    private func caseView(_ body: CaseSummary) -> some View {
        let tone = Theme.tone(forStatus: body.status)
        return VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 8) {
                Text(ReportFormat.statusTitle(body.status))
                    .font(.system(size: 36, weight: .semibold, design: .rounded))
                    .foregroundStyle(tone.color)
                Text(body.summary)
                    .font(.subheadline)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                factGrid([
                    ("Hunted", "\(body.fileCount)"),
                    ("Seen", "\(body.seenCount)"),
                    ("Skipped", "\(body.skippedCount)"),
                    ("Failed", "\(body.failedCount)"),
                    ("Duplicates", "\(body.duplicateCount)"),
                    ("Engine", ReportFormat.milliseconds(body.elapsedMs)),
                ])
                completeness(body.complete, incompleteText: "Incomplete. A file failed or a cap stopped some work.")
                wallLine
            }
            .card(tint: tone.color, padding: 16)

            flagBlock(body.flags)
            if !body.complete, let budget = body.budget {
                budgetBlock(budget, incomplete: true)
            }
            if body.files.isEmpty {
                cleanMessage("No files in that selection.")
            } else {
                SectionLabel("Files")
                VStack(spacing: 0) {
                    ForEach(body.files.prefix(rowLimit)) { file in
                        caseRow(file)
                        Divider().overlay(Theme.cardStroke)
                    }
                    truncationNote(total: body.files.count)
                }
                .card(padding: 4)
            }
            if body.complete, let budget = body.budget {
                budgetBlock(budget, incomplete: false)
            }
            notesBlock(body.notes)
        }
    }

    private func caseRow(_ file: CaseFileSummary) -> some View {
        let open = expandedRow == file.id
        return VStack(alignment: .leading, spacing: 8) {
            Button {
                withAnimation(.easeInOut(duration: 0.2)) {
                    expandedRow = open ? nil : file.id
                }
            } label: {
                HStack(spacing: 10) {
                    Tag(text: file.status.isEmpty ? "file" : file.status, color: Theme.tone(forStatus: file.status).color)
                    Text(file.name)
                        .font(.subheadline)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 8)
                    Text("\(file.hitCount) hit\(file.hitCount == 1 ? "" : "s")")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(Theme.muted)
                    Image(systemName: open ? "chevron.up" : "chevron.down")
                        .font(.caption2)
                        .foregroundStyle(Theme.faint)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if open {
                caseDetail(file)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
    }

    private func caseDetail(_ file: CaseFileSummary) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            if !file.summary.isEmpty {
                Text(file.summary)
                    .font(.callout)
                    .textSelection(.enabled)
            }
            Text("\(file.hitCount) hits, \(file.infoCount) info, \(file.complete ? "complete" : "incomplete")")
                .font(.caption)
                .foregroundStyle(Theme.muted)
            if !file.kind.isEmpty || file.size != nil {
                Text([file.kind, file.size.map { ReportFormat.bytes($0) } ?? ""].filter { !$0.isEmpty }.joined(separator: ", "))
                    .font(.caption)
                    .foregroundStyle(Theme.muted)
            }
            if !file.flags.isEmpty {
                Text(file.flags.joined(separator: "\n"))
                    .font(.system(.callout, design: .monospaced))
                    .foregroundStyle(Theme.attention)
                    .textSelection(.enabled)
            }
            if let reason = file.reason, !reason.isEmpty {
                Text("Skipped: \(reason)")
                    .font(.caption)
                    .foregroundStyle(Theme.muted)
            }
            if let error = file.error, !error.isEmpty {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(Theme.failure)
            }
            if let duplicate = file.duplicateOf, !duplicate.isEmpty {
                Text("Same content as \(duplicate)")
                    .font(.caption)
                    .foregroundStyle(Theme.muted)
            }
            Text(file.rel)
                .font(.caption2)
                .foregroundStyle(Theme.faint)
                .textSelection(.enabled)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
    }

    // MARK: - Shared pieces

    private func factGrid(_ facts: [(String, String)]) -> some View {
        LazyVGrid(
            columns: [GridItem(.adaptive(minimum: 104), spacing: 10, alignment: .leading)],
            alignment: .leading,
            spacing: 8
        ) {
            ForEach(Array(facts.enumerated()), id: \.offset) { _, fact in
                VStack(alignment: .leading, spacing: 1) {
                    Text(fact.0)
                        .font(.caption2)
                        .foregroundStyle(Theme.muted)
                    Text(fact.1)
                        .font(.footnote.monospacedDigit().weight(.medium))
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }

    @ViewBuilder
    private var wallLine: some View {
        if let wall = model.lastWall {
            Text("Wall clock \(ReportFormat.elapsed(wall))")
                .font(.caption)
                .foregroundStyle(Theme.muted)
        }
    }

    private func completeness(_ complete: Bool, incompleteText: String) -> some View {
        Label(
            complete ? "Complete" : incompleteText,
            systemImage: complete ? "checkmark.circle" : "exclamationmark.triangle"
        )
        .font(.footnote)
        .foregroundStyle(complete ? Theme.muted : Theme.attention)
    }

    @ViewBuilder
    private func flagBlock(_ flags: [String]) -> some View {
        if !flags.isEmpty {
            VStack(alignment: .leading, spacing: 8) {
                SectionLabel("Flags")
                ForEach(Array(flags.enumerated()), id: \.offset) { _, flag in
                    Text(flag)
                        .font(.system(.body, design: .monospaced))
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .card(tint: Theme.attention)
        }
    }

    private func budgetBlock(_ budget: BudgetSummary, incomplete: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            SectionLabel(incomplete ? "Budget caps and skipped passes" : "Budget")
            if incomplete && budget.skipped.isEmpty {
                Text("The report is incomplete. No skipped pass was named.")
                    .font(.footnote)
                    .foregroundStyle(Theme.muted)
            }
            ForEach(Array(budget.skipped.enumerated()), id: \.offset) { _, row in
                Text("\(row.name): \(row.value)")
                    .font(.footnote)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !budget.spent.isEmpty {
                Text("Spent  " + budget.spent.map { "\($0.name) \($0.value)" }.joined(separator: "   "))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(Theme.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !budget.limits.isEmpty {
                Text("Limits  " + budget.limits.map { "\($0.name) \($0.value)" }.joined(separator: "   "))
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(Theme.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .card(tint: incomplete ? Theme.attention : nil)
    }

    @ViewBuilder
    private func notesBlock(_ notes: [String]) -> some View {
        if !notes.isEmpty {
            DisclosureGroup("Notes (\(notes.count))") {
                VStack(alignment: .leading, spacing: 6) {
                    ForEach(Array(notes.prefix(200).enumerated()), id: \.offset) { _, note in
                        Text(note)
                            .font(.footnote)
                            .foregroundStyle(Theme.muted)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                .padding(.top, 8)
            }
            .font(.subheadline)
            .card()
        }
    }

    private func cleanMessage(_ text: String) -> some View {
        Label(text, systemImage: "checkmark.shield")
            .font(.callout)
            .foregroundStyle(Theme.calm)
            .card(tint: Theme.calm)
    }

    @ViewBuilder
    private func truncationNote(total: Int) -> some View {
        if total > rowLimit {
            Text("Showing the first \(rowLimit) of \(total). The JSON export holds all of them.")
                .font(.caption)
                .foregroundStyle(Theme.muted)
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func rawJSON(_ report: ReportDocument) -> some View {
        DisclosureGroup("Raw JSON", isExpanded: $showJSON) {
            if showJSON {
                let text = report.jsonText
                let shown = text.count > 20_000 ? String(text.prefix(20_000)) + "\n... truncated here, export for the full report" : text
                ScrollView(.horizontal, showsIndicators: false) {
                    Text(shown)
                        .font(.system(.caption2, design: .monospaced))
                        .foregroundStyle(Theme.muted)
                        .textSelection(.enabled)
                        .padding(.top, 8)
                }
            }
        }
        .font(.subheadline)
        .card()
    }
}

struct SignalMapCard: View {
    var image: UIImage?
    var map: SignalMap

    @State private var showText = true
    @State private var showLSB = true
    @State private var showMark = true

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            SectionLabel("Where the signal sits")
            Text("Hidden text, low-bit anomalies, and watermark energy. This map does not change the image.")
                .font(.footnote)
                .foregroundStyle(Theme.muted)
                .fixedSize(horizontal: false, vertical: true)
            HStack(spacing: 8) {
                overlayToggle("Text", isOn: $showText, color: Theme.teal)
                overlayToggle("LSB", isOn: $showLSB, color: Theme.attention)
                overlayToggle("Mark", isOn: $showMark, color: Theme.calm)
            }
            Color.clear
                .aspectRatio(aspect, contentMode: .fit)
                .frame(maxWidth: .infinity)
                .background {
                    if let image {
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFill()
                    } else {
                        Theme.ink
                    }
                }
                .overlay {
                    Canvas { context, size in
                        drawHeat(context, size)
                        drawRegions(context, size)
                    }
                    .allowsHitTesting(false)
                }
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(Theme.cardStroke, lineWidth: 1)
                )
            Chart(plotPoints) { point in
                LineMark(
                    x: .value("Column", point.column),
                    y: .value("Intensity", point.value),
                    series: .value("Signal", point.name)
                )
                .foregroundStyle(by: .value("Signal", point.name))
                .interpolationMethod(.linear)
            }
            .chartForegroundStyleScale([
                "Hidden text": Theme.teal,
                "LSB anomaly": Theme.attention,
                "Watermark": Theme.calm,
            ])
            .chartYScale(domain: 0...1)
            .chartXAxis {
                AxisMarks(values: .automatic(desiredCount: min(6, max(map.columns, 1))))
            }
            .frame(height: 150)
            if !visibleRegions.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(visibleRegions) { region in
                        Text(
                            "\(region.label)  \(region.width) x \(region.height) at \(region.x), \(region.y)  \(ReportFormat.number(region.intensity))"
                        )
                        .font(.caption.monospaced())
                        .foregroundStyle(Theme.muted)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                    }
                }
            }
        }
        .card()
    }

    private var aspect: CGFloat {
        let width = CGFloat(max(map.imageWidth, 1))
        let height = CGFloat(max(map.imageHeight, 1))
        return width / height
    }

    private struct PlotPoint: Identifiable {
        var id: String
        var column: Int
        var value: Double
        var name: String
    }

    private var plotPoints: [PlotPoint] {
        visibleBands.flatMap { band in
            band.values.enumerated().map { index, value in
                PlotPoint(id: "\(band.id)-\(index)", column: index, value: value, name: band.name)
            }
        }
    }

    private var visibleBands: [SignalBand] {
        map.bands.filter { band in
            switch band.id {
            case "payload": return showText
            case "lsb": return showLSB
            case "watermark": return showMark
            default: return true
            }
        }
    }

    private var visibleRegions: [SignalRegion] {
        map.regions.filter { region in
            switch region.kind {
            case "payload": return showText
            case "lsb": return showLSB
            case "watermark": return showMark
            default: return true
            }
        }
    }

    private func overlayToggle(_ title: String, isOn: Binding<Bool>, color: Color) -> some View {
        Button {
            isOn.wrappedValue.toggle()
        } label: {
            HStack(spacing: 6) {
                Circle()
                    .fill(isOn.wrappedValue ? color : Theme.faint)
                    .frame(width: 8, height: 8)
                Text(title)
                    .font(.caption.weight(.semibold))
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(
                Capsule(style: .continuous)
                    .fill(isOn.wrappedValue ? color.opacity(0.16) : Color.white.opacity(0.05))
            )
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isOn.wrappedValue ? .isSelected : [])
    }

    private func drawHeat(_ context: GraphicsContext, _ size: CGSize) {
        let cols = map.columns
        let rows = map.rows
        if cols <= 0 || rows <= 0 { return }
        let cellW = size.width / CGFloat(cols)
        let cellH = size.height / CGFloat(rows)
        for cell in map.cells {
            var amount = 0.0
            var color = Theme.teal
            if showText && cell.payload > amount {
                amount = cell.payload
                color = Theme.teal
            }
            if showLSB && cell.lsb > amount {
                amount = cell.lsb
                color = Theme.attention
            }
            if showMark && cell.watermark > amount {
                amount = cell.watermark
                color = Theme.calm
            }
            if amount < 0.12 { continue }
            let rect = CGRect(
                x: CGFloat(cell.column) * cellW,
                y: CGFloat(cell.row) * cellH,
                width: cellW + 0.6,
                height: cellH + 0.6
            )
            context.fill(Path(rect), with: .color(color.opacity(0.18 + 0.5 * amount)))
        }
    }

    private func drawRegions(_ context: GraphicsContext, _ size: CGSize) {
        let width = CGFloat(max(map.imageWidth, 1))
        let height = CGFloat(max(map.imageHeight, 1))
        let sx = size.width / width
        let sy = size.height / height
        for region in visibleRegions {
            let color: Color
            switch region.kind {
            case "payload": color = Theme.teal
            case "lsb": color = Theme.attention
            default: color = Theme.calm
            }
            let rect = CGRect(
                x: CGFloat(region.x) * sx,
                y: CGFloat(region.y) * sy,
                width: max(2, CGFloat(region.width) * sx),
                height: max(2, CGFloat(region.height) * sy)
            )
            context.stroke(Path(roundedRect: rect, cornerRadius: 3), with: .color(color), lineWidth: 1.5)
        }
    }
}
