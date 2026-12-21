import AppKit
import SwiftUI

struct LocationMapView: View {
    var image: NSImage
    var map: LocationMap
    var hotspots: [HotspotRect]
    @Binding var enabled: Bool
    @Binding var layer: MapLayer

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 12) {
                Toggle("Location map", isOn: $enabled)
                Spacer(minLength: 8)
                if enabled {
                    Picker("Layer", selection: $layer) {
                        ForEach(MapLayer.allCases) { item in
                            Text(item.title).tag(item)
                        }
                    }
                    .pickerStyle(.segmented)
                    .frame(maxWidth: 340)
                }
            }
            if enabled {
                canvas
                Text(map.summary)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
                if let text = map.text, !text.isEmpty {
                    Text(text)
                        .font(.system(.callout, design: .monospaced))
                        .textSelection(.enabled)
                        .lineLimit(6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                        .background(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .fill(Color.primary.opacity(0.04))
                        )
                }
                HStack(alignment: .top, spacing: 12) {
                    channelCard
                    regionCard
                }
                Text(legend)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if !hotspots.isEmpty {
                    Text("Orange frames are decode windows from the report.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(12)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
    }

    private var canvas: some View {
        ZStack {
            Image(nsImage: image)
                .resizable()
                .aspectRatio(contentMode: .fit)
            Canvas { context, size in
                let content = fitted(CGSize(width: map.width, height: map.height), in: size)
                guard content.width > 1, content.height > 1, map.width > 0, map.height > 0 else { return }
                let sx = content.width / CGFloat(map.width)
                let sy = content.height / CGFloat(map.height)
                for cell in map.cells {
                    let score = shade(cell)
                    let showText = layer == .text || (layer == .combined && cell.text >= score && cell.text > 0.2)
                    if score < 0.08 && !showText { continue }
                    let rect = CGRect(
                        x: content.minX + CGFloat(cell.x) * sx,
                        y: content.minY + CGFloat(cell.y) * sy,
                        width: max(1, CGFloat(cell.w) * sx),
                        height: max(1, CGFloat(cell.h) * sy)
                    )
                    let color = showText ? textColor(cell.text) : heat(score)
                    context.fill(Path(rect), with: .color(color))
                }
                for spot in hotspots {
                    let rect = CGRect(
                        x: content.minX + CGFloat(spot.x) * sx,
                        y: content.minY + CGFloat(spot.y) * sy,
                        width: max(1, CGFloat(spot.w) * sx),
                        height: max(1, CGFloat(spot.h) * sy)
                    )
                    context.stroke(Path(rect), with: .color(hotspot), lineWidth: 1.5)
                }
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: 360)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08))
        )
    }

    private var channelCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Channels")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            ForEach(map.channels) { channel in
                HStack(spacing: 6) {
                    Text(channel.name)
                        .font(.caption.weight(.semibold))
                        .frame(width: 14, alignment: .leading)
                        .foregroundStyle(channelColor(channel.id))
                    bar(channel.lsb, channelColor(channel.id))
                    Text(Format.number(channel.lsb))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(width: 42, alignment: .trailing)
                }
            }
            Text("Even and odd pairs. Higher means the lowest bits look more mixed.")
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(cardFill)
    }

    private var regionCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Regions")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 8), GridItem(.flexible(), spacing: 8)], spacing: 8) {
                ForEach(map.regions) { region in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(region.name)
                            .font(.caption2.weight(.semibold))
                        miniBar("LSB", region.lsb)
                        miniBar("Energy", region.energy)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(cardFill)
    }

    private func bar(_ value: Double, _ color: Color) -> some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.primary.opacity(0.08))
                Capsule()
                    .fill(color)
                    .frame(width: max(2, geo.size.width * CGFloat(min(max(value, 0), 1))))
            }
        }
        .frame(height: 6)
    }

    private func miniBar(_ name: String, _ value: Double) -> some View {
        HStack(spacing: 4) {
            Text(name)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .frame(width: 40, alignment: .leading)
            bar(value, Color.accentColor)
        }
    }

    private func shade(_ cell: MapCell) -> Double {
        switch layer {
        case .lsb: return cell.lsbShade
        case .energy: return cell.energyShade
        case .text: return cell.text
        case .combined: return max(cell.energyShade, cell.lsbShade, cell.text)
        }
    }

    private func heat(_ value: Double) -> Color {
        let x = min(1, max(0, value))
        return Color(red: 0.18 + 0.74 * x, green: 0.52 - 0.22 * x, blue: 0.58 - 0.40 * x)
            .opacity(0.14 + 0.50 * x)
    }

    private func textColor(_ value: Double) -> Color {
        Color(red: 0.16, green: 0.55, blue: 0.40).opacity(0.18 + 0.45 * min(1, max(0, value)))
    }

    private func channelColor(_ id: String) -> Color {
        switch id {
        case "r": return Color(red: 0.75, green: 0.32, blue: 0.28)
        case "g": return Color(red: 0.22, green: 0.55, blue: 0.36)
        case "b": return Color(red: 0.24, green: 0.42, blue: 0.72)
        default: return .accentColor
        }
    }

    private var legend: String {
        switch layer {
        case .lsb:
            return "Brighter blocks have more even lowest bits. A hidden payload often mixes those bits."
        case .energy:
            return "Brighter blocks have more local detail. Energy is scaled to the strongest area in this image."
        case .text:
            return "Green marks pixels that hold bytes this app can read back. A PNG comment or file trailer is named above and is not painted."
        case .combined:
            return "The overlay stacks LSB mix, local detail, and readable hidden bytes. Pick a layer to see one signal."
        }
    }

    private func fitted(_ image: CGSize, in box: CGSize) -> CGRect {
        guard image.width > 0, image.height > 0, box.width > 0, box.height > 0 else { return .zero }
        let scale = min(box.width / image.width, box.height / image.height)
        let width = image.width * scale
        let height = image.height * scale
        return CGRect(x: (box.width - width) / 2, y: (box.height - height) / 2, width: width, height: height)
    }

    private var cardFill: some View {
        RoundedRectangle(cornerRadius: 8, style: .continuous)
            .fill(Color.primary.opacity(0.04))
    }

    private var hotspot: Color { Color(red: 0.90, green: 0.55, blue: 0.20) }
}
