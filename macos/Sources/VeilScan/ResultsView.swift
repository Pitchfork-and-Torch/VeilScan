import SwiftUI

struct ResultsView: View {
    @ObservedObject var model: SessionModel

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                header
                if let error = model.errorText {
                    errorBanner(error)
                }
                if let notice = model.notice, model.errorText == nil {
                    noticeBanner(notice)
                }
                if let report = model.report {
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
                } else if model.errorText == nil && !model.running {
                    emptyPrompt
                }
            }
            .padding(20)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background(Color(nsColor: .underPageBackgroundColor))
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            Text("Results")
                .font(.title3.weight(.semibold))
            Spacer()
            Button(model.copiedJSON ? "Copied" : "Copy JSON") {
                model.copyJSON()
            }
            .disabled(model.rawJSON.isEmpty)
            Button("Export JSON...") {
                model.exportJSON()
            }
            .disabled(model.rawJSON.isEmpty)
            .keyboardShortcut("e", modifiers: .command)
        }
    }

    private var emptyPrompt: some View {
        ContentUnavailableView(
            "Nothing yet",
            systemImage: "doc.text.magnifyingglass",
            description: Text("Drop a file or folder, pick a mode, and run. The report stays on this Mac.")
        )
        .frame(maxWidth: .infinity, minHeight: 280)
    }

    private func errorBanner(_ text: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("Could not finish", systemImage: "exclamationmark.triangle.fill")
                .font(.headline)
                .foregroundStyle(Color(red: 0.72, green: 0.28, blue: 0.18))
            Text(text)
                .font(.system(.callout, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color(red: 0.72, green: 0.28, blue: 0.18).opacity(0.12))
        )
    }

    private func noticeBanner(_ text: String) -> some View {
        Label(text, systemImage: "info.circle")
            .font(.callout)
            .foregroundStyle(.secondary)
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(Color.primary.opacity(0.04))
            )
    }

    private func scanView(_ scan: ScanBody) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            summaryCard(
                verdict: scan.present ? "Present" : "Clean",
                tone: scan.present ? .attention : .calm,
                lines: [
                    scan.present
                        ? "The score is above the threshold."
                        : "No watermark signal above the threshold.",
                    "Score \(Format.number(scan.score))   threshold \(Format.number(scan.threshold))   confidence \(Format.number(scan.confidence))",
                    "Family hint \(scan.familyHint)   uncertainty \(Format.number(scan.uncertainty))",
                    "\(scan.active) detectors ran, \(scan.skipped) skipped",
                ]
            )
            locationSection(hotspots: [])
            Text(scan.explanation)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
            Text("Top detectors")
                .font(.headline)
            let ranked = scan.detectors
                .filter { !$0.skipped }
                .sorted { $0.score > $1.score }
                .prefix(8)
            if ranked.isEmpty {
                Text("Every detector was skipped.")
                    .foregroundStyle(.secondary)
            } else {
                ForEach(Array(ranked)) { row in
                    detectorRow(row)
                }
            }
        }
    }

    @ViewBuilder
    private func locationSection(hotspots: [HotspotRect]) -> some View {
        if model.mapping {
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text("Building location map")
                    .foregroundStyle(.secondary)
            }
        } else if let note = model.locationNote, model.location == nil {
            Text(note)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        if let map = model.location, let image = model.locationImage {
            LocationMapView(
                image: image,
                map: map,
                hotspots: hotspots,
                enabled: $model.showLocationMap,
                layer: $model.mapLayer
            )
        }
    }

    private func detectorRow(_ row: DetectorRow) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(row.name)
                    .font(.body.weight(.medium))
                Text(row.tier)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Text(Format.number(row.score))
                    .monospacedDigit()
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.08))
                    Capsule()
                        .fill(Color.accentColor)
                        .frame(width: max(2, geo.size.width * CGFloat(min(max(row.score, 0), 1))))
                }
            }
            .frame(height: 6)
            if !row.explanation.isEmpty {
                Text(row.explanation)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .textSelection(.enabled)
            }
        }
        .padding(10)
        .background(cardFill)
    }

    private func batchView(_ rows: [BatchRow]) -> some View {
        let present = rows.filter(\.present).count
        return VStack(alignment: .leading, spacing: 14) {
            summaryCard(
                verdict: present > 0 ? "Present" : "Clean",
                tone: present > 0 ? .attention : .calm,
                lines: [
                    "\(rows.count) images   \(present) above the threshold",
                    "Batch scan reports one score per image. Drop a single file for the detector list.",
                ]
            )
            if rows.isEmpty {
                Text("No images in that folder.")
                    .foregroundStyle(.secondary)
            } else {
                List(selection: $model.selectedBatchID) {
                    ForEach(rows) { row in
                        HStack {
                            Text(row.present ? "Present" : "Clean")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(row.present ? attention : calm)
                                .frame(width: 64, alignment: .leading)
                            Text(row.name)
                                .lineLimit(1)
                            Spacer()
                            Text(Format.number(row.score))
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                        .tag(row.id)
                    }
                }
                .frame(minHeight: 180, maxHeight: 260)
                if let id = model.selectedBatchID, let row = rows.first(where: { $0.id == id }) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(row.name).font(.headline)
                        Text("Score \(Format.number(row.score))   confidence \(Format.number(row.confidence))   uncertainty \(Format.number(row.uncertainty))")
                        if !row.policy.isEmpty {
                            Text("Policy \(row.policy)").foregroundStyle(.secondary)
                        }
                        Text(row.path)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(cardFill)
                }
            }
        }
    }

    private func decodeView(_ decode: DecodeBody) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            summaryCard(
                verdict: decode.found ? "Plaintext" : "None",
                tone: decode.found ? .attention : .calm,
                lines: [
                    decode.found ? "Keyless plaintext was recovered." : "No keyless plaintext in this file.",
                    "Family \(decode.family)   layout \(decode.layout ?? "none")   confidence \(Format.number(decode.confidence))",
                    decode.kind.isEmpty ? "" : "Kind \(decode.kind)",
                ].filter { !$0.isEmpty }
            )
            locationSection(hotspots: decode.hotspots)
            if let text = decode.text, !text.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Recovered text")
                            .font(.headline)
                        Spacer()
                        Button(model.copiedText ? "Copied" : "Copy") {
                            model.copyDecodedText(text)
                        }
                    }
                    Text(text)
                        .font(.system(.title3, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .padding(12)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(attention.opacity(0.12))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .strokeBorder(attention.opacity(0.4))
                )
            }
            if !decode.candidates.isEmpty {
                Text("Candidates")
                    .font(.headline)
                ForEach(decode.candidates) { candidate in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(candidate.layout).font(.body.weight(.medium))
                            Spacer()
                            Text(Format.number(candidate.score)).monospacedDigit()
                        }
                        Text("\(candidate.family)\(candidate.framed ? "  ·  framed" : "")")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        if !candidate.text.isEmpty {
                            Text(candidate.text)
                                .font(.system(.callout, design: .monospaced))
                                .textSelection(.enabled)
                        }
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(cardFill)
                }
            }
            notesBlock(decode.notes)
            if !decode.hotspots.isEmpty {
                Text("Hotspots")
                    .font(.headline)
                ForEach(decode.hotspots) { spot in
                    Text(spot.label)
                        .font(.system(.caption, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func huntView(_ hunt: HuntBody) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            summaryCard(
                verdict: verdictTitle(hunt.status),
                tone: tone(for: hunt.status),
                lines: [
                    hunt.summary,
                    "\(hunt.hitCount) hits   \(hunt.infoCount) info   \(hunt.flagCount) flags",
                    "Engine \(Format.milliseconds(hunt.elapsedMs))" + (hunt.kind.isEmpty ? "" : "   kind \(hunt.kind)"),
                    hunt.complete ? "Complete" : "Incomplete. A cap stopped some work.",
                ]
            )
            flagRow(hunt.flags)
            if !hunt.complete, let budget = hunt.budget {
                budgetBlock(budget, incomplete: true)
            }
            if hunt.findings.isEmpty {
                cleanMessage("Nothing hidden turned up in this file.")
            } else {
                if hunt.hitCount == 0 {
                    cleanMessage("No hit-tier findings. Informational notes are listed below.")
                }
                ForEach(hunt.findings) { finding in
                    findingCard(finding)
                }
            }
            if hunt.complete, let budget = hunt.budget, !budget.limits.isEmpty {
                budgetBlock(budget, incomplete: false)
            }
            notesBlock(hunt.notes)
        }
    }

    private func caseView(_ body: CaseBody) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            summaryCard(
                verdict: verdictTitle(body.status),
                tone: tone(for: body.status),
                lines: [
                    body.summary,
                    "\(body.fileCount) hunted   \(body.seenCount) seen   \(body.skippedCount) skipped   \(body.failedCount) failed",
                    "Engine \(Format.milliseconds(body.elapsedMs))",
                    body.complete ? "Complete" : "Incomplete. A file failed or a cap stopped some work.",
                ]
            )
            flagRow(body.flags)
            if !body.complete, let budget = body.budget {
                budgetBlock(budget, incomplete: true)
            }
            if body.files.isEmpty {
                cleanMessage("No files in that folder.")
            } else {
                List(selection: $model.selectedCaseID) {
                    ForEach(body.files) { file in
                        HStack {
                            Text(file.status)
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(toneColor(file.status))
                                .frame(width: 72, alignment: .leading)
                            Text(file.name).lineLimit(1)
                            Spacer()
                            Text("\(file.hitCount) hits")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .tag(file.id)
                    }
                }
                .frame(minHeight: 180, maxHeight: 280)
                if let id = model.selectedCaseID, let file = body.files.first(where: { $0.id == id }) {
                    caseDetail(file)
                }
            }
            if body.complete, let budget = body.budget {
                budgetBlock(budget, incomplete: false)
            }
            notesBlock(body.notes)
        }
    }

    private func caseDetail(_ file: CaseFile) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(file.name).font(.headline)
            Text(file.summary).textSelection(.enabled)
            Text("\(file.hitCount) hits   \(file.infoCount) info   \(file.complete ? "complete" : "incomplete")")
                .foregroundStyle(.secondary)
            if !file.kind.isEmpty || !file.sizeText.isEmpty {
                Text("\(file.kind)  \(file.sizeText)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if !file.flags.isEmpty {
                Text(file.flags.joined(separator: "\n"))
                    .font(.system(.callout, design: .monospaced))
                    .textSelection(.enabled)
            }
            if let reason = file.reason, !reason.isEmpty {
                Text("Skipped: \(reason)").foregroundStyle(.secondary)
            }
            if let error = file.error, !error.isEmpty {
                Text(error).foregroundStyle(attention)
            }
            if let duplicate = file.duplicateOf, !duplicate.isEmpty {
                Text("Same content as \(duplicate)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Text(file.rel)
                .font(.caption)
                .foregroundStyle(.tertiary)
                .textSelection(.enabled)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(cardFill)
    }

    private func findingCard(_ finding: Finding) -> some View {
        let hit = finding.tier != "info"
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(hit ? "HIT" : "INFO")
                    .font(.caption.weight(.bold))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background((hit ? attention : Color.secondary).opacity(0.18))
                    .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
                Text("\(finding.family) / \(finding.method)")
                    .font(.body.weight(.semibold))
                Spacer()
                Text(Format.number(finding.confidence))
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            if let text = finding.text, !text.isEmpty {
                Text(text)
                    .font(.system(.body, design: .monospaced))
                    .textSelection(.enabled)
            }
            if !finding.evidence.isEmpty {
                Text(finding.evidence)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            if finding.flagHit {
                Text("Matches the flag pattern")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(attention)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(hit ? attention.opacity(0.12) : Color.primary.opacity(0.04))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(hit ? attention.opacity(0.45) : Color.primary.opacity(0.08))
        )
    }

    private func budgetBlock(_ budget: BudgetView, incomplete: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(incomplete ? "Budget caps and skipped passes" : "Budget")
                .font(.headline)
            if incomplete && budget.skipped.isEmpty {
                Text("The report is incomplete. No skipped pass was named.")
                    .foregroundStyle(.secondary)
            }
            ForEach(Array(budget.skipped.enumerated()), id: \.offset) { _, row in
                Text("\(row.0): \(row.1)")
                    .textSelection(.enabled)
            }
            if !budget.spent.isEmpty {
                Text("Spent  \(budget.spent)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            if !budget.limits.isEmpty {
                Text(budget.limits.map { "\($0.0) \($0.1)" }.joined(separator: "   "))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(incomplete ? attention.opacity(0.10) : Color.primary.opacity(0.04))
        )
    }

    private func notesBlock(_ notes: [String]) -> some View {
        Group {
            if !notes.isEmpty {
                DisclosureGroup("Notes (\(notes.count))") {
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(Array(notes.enumerated()), id: \.offset) { _, note in
                            Text(note)
                                .font(.callout)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .padding(.top, 4)
                }
            }
        }
    }

    private func flagRow(_ flags: [String]) -> some View {
        Group {
            if !flags.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Flags")
                        .font(.headline)
                    ForEach(flags, id: \.self) { flag in
                        Text(flag)
                            .font(.system(.body, design: .monospaced))
                            .textSelection(.enabled)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(attention.opacity(0.14))
                            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                }
            }
        }
    }

    private func cleanMessage(_ text: String) -> some View {
        Label(text, systemImage: "checkmark.shield")
            .font(.body)
            .foregroundStyle(calm)
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(calm.opacity(0.12))
            )
    }

    private enum Tone { case attention, calm, muted }

    private func summaryCard(verdict: String, tone: Tone, lines: [String]) -> some View {
        let color = tone == .attention ? attention : (tone == .calm ? calm : Color.secondary)
        return VStack(alignment: .leading, spacing: 6) {
            Text(verdict)
                .font(.title2.weight(.semibold))
                .foregroundStyle(color)
            ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                Text(line)
                    .textSelection(.enabled)
            }
            if let wall = model.lastWall {
                Text("Wall clock \(Format.elapsed(wall))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(color.opacity(0.10))
        )
    }

    private func verdictTitle(_ status: String) -> String {
        switch status {
        case "flags": return "Flags"
        case "findings": return "Findings"
        case "empty": return "Empty"
        case "skipped": return "Skipped"
        case "failed": return "Failed"
        default: return status.isEmpty ? "Result" : status.capitalized
        }
    }

    private func tone(for status: String) -> Tone {
        switch status {
        case "flags", "findings": return .attention
        case "empty": return .calm
        default: return .muted
        }
    }

    private func toneColor(_ status: String) -> Color {
        switch tone(for: status) {
        case .attention: return attention
        case .calm: return calm
        case .muted: return .secondary
        }
    }

    private var cardFill: some View {
        RoundedRectangle(cornerRadius: 10, style: .continuous)
            .fill(Color(nsColor: .controlBackgroundColor))
    }

    private var attention: Color { Color(red: 0.76, green: 0.36, blue: 0.16) }
    private var calm: Color { Color(red: 0.16, green: 0.50, blue: 0.38) }
}
