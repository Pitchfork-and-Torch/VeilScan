import SwiftUI
import VeilScanCore

/// What the app does, what it does not do, and where the data goes (nowhere).
struct LimitsSheet: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ZStack {
                LampBackground()
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        HStack(spacing: 12) {
                            MarkView(size: 40)
                            VStack(alignment: .leading, spacing: 2) {
                                Text("Honest limits and privacy")
                                    .font(.title3.weight(.semibold))
                                Text("VeilScan \(Self.version), engine \(VeilScanInfo.engineVersion)")
                                    .font(.footnote)
                                    .foregroundStyle(Theme.muted)
                            }
                        }

                        section(
                            "Privacy",
                            symbol: "lock.fill",
                            lines: [
                                "Everything runs on this device. The app makes no network connection of any kind.",
                                "No analytics, no telemetry, no accounts, no ads, and no third-party code.",
                                "Files you pick are read in place. Photos are read as the original file and are never re-encoded before a scan.",
                                "Hiding a message writes a new file. The original stays where it is.",
                                "A report or a hidden file leaves the app only when you copy, share, or export it yourself.",
                            ]
                        )
                        section(
                            "What it does",
                            symbol: "checkmark.seal",
                            lines: [
                                "Scan estimates whether an image carries an invisible watermark and answers Present or Clean, with a score and the detectors behind it.",
                                "Decode recovers keyless plaintext: sequential LSB layouts, bit-plane QR, JSteg, PNG text chunks, JPEG comments, EXIF text, and a message hidden on this device.",
                                "Hunt extracts hidden text, embedded files, and metadata such as EXIF and XMP from one image, audio file, PDF, or archive.",
                                "Case hunts every file in a folder and reports each file's status.",
                                "Hide writes your own message into a new image or file: low bits of a PNG, a PNG text chunk, or a trailer with a checksum.",
                                "A scan of one image draws a map of where hidden text, low-bit anomalies, and watermark energy sit.",
                            ]
                        )
                        section(
                            "What it does not do",
                            symbol: "hand.raised",
                            lines: [
                                "It never removes, strips, or weakens a watermark. There is no such feature.",
                                "It reads keyless plaintext, plus a message you sealed here when you type the same passphrase. An unknown key stays unread.",
                                "Present and Clean are statistical answers. A score near the threshold is uncertain, and a heavily recompressed image can hide a mark from every detector.",
                                "Clean does not prove a file is original, and Present does not say who made it.",
                                "A hunt runs under a work budget. When a cap stops some work, the report names what was skipped and says it is incomplete. It is never silent about it.",
                            ]
                        )
                        section(
                            "On this device",
                            symbol: "cpu",
                            lines: [
                                "The two neural detectors run through Core ML on the processor, in single precision.",
                                "HEIC and other system formats are decoded by the system's own image decoder.",
                                "Letters in a spectrogram are read by on-device text recognition. MP3 audio is decoded by the system.",
                            ]
                        )
                    }
                    .padding(20)
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .toolbarBackground(.hidden, for: .navigationBar)
        }
        .preferredColorScheme(.dark)
        .tint(Theme.teal)
    }

    private static var version: String {
        (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String) ?? VeilScanInfo.engineVersion
    }

    private func section(_ title: String, symbol: String, lines: [String]) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(title, systemImage: symbol)
                .font(.headline)
                .foregroundStyle(Theme.teal)
            ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    Circle()
                        .fill(Theme.faint)
                        .frame(width: 4, height: 4)
                        .alignmentGuide(.firstTextBaseline) { $0[.bottom] + 3 }
                    Text(line)
                        .font(.callout)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .card(padding: 16)
    }
}
