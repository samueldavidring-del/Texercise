import SwiftUI
import UniformTypeIdentifiers

enum ShareCardStyle: String, CaseIterable, Identifiable {
    case leftOver = "Left over"
    case earned = "Earned only"
    var id: String { rawValue }
}

// MARK: - The card

/// The receipt itself, laid out at 1080 × 1350 so one point is one pixel in
/// the shared image. Colors are fixed because it's a picture, not part of the
/// interface, so it looks the same in light and dark mode.
struct ShareCardView: View {
    let data: ShareCardData
    let style: ShareCardStyle
    let hidden: Set<String>

    static let size = CGSize(width: 1080, height: 1350)

    private let ink = Color(red: 30 / 255, green: 30 / 255, blue: 35 / 255)
    private let grey = Color(red: 85 / 255, green: 85 / 255, blue: 95 / 255)

    // Fixed sizes: the picture must not grow with Dynamic Type.
    private func text(_ size: CGFloat) -> Font { .custom("Archivo-ShareText", fixedSize: size) }
    private func heading(_ size: CGFloat) -> Font { .custom("Archivo-ShareHeading", fixedSize: size) }
    private func number(_ size: CGFloat) -> Font { .custom("Archivo-ShareNumber", fixedSize: size) }

    var body: some View {
        VStack(spacing: 0) {
            receipt
            Spacer(minLength: 0)
            footer
        }
        .frame(width: Self.size.width, height: Self.size.height)
        .background(ink)
        .environment(\.colorScheme, .light)
    }

    private var receipt: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(style == .leftOver ? "I earned more\nthan I used" : "Screen time,\npaid in full")
                .font(heading(70))
                .tracking(-1.4)
                .fixedSize()

            Text(data.date.formatted(.dateTime.weekday(.wide).month(.wide).day()))
                .font(text(34))
                .foregroundColor(grey)
                .padding(.top, 14)

            rule.padding(.top, 30)

            VStack(spacing: 12) {
                ForEach(data.visibleLines(hiding: hidden)) { line in
                    row(line.label, line.minutes)
                }
            }
            .padding(.top, 24)

            rule.padding(.top, 26)

            if style == .leftOver {
                VStack(spacing: 12) {
                    row("Earned", data.earnedMinutes)
                    row("Used", data.usedMinutes)
                }
                .padding(.top, 24)

                rule.padding(.top, 26)
            }

            Text(style == .leftOver ? "Minutes I didn’t need" : "Minutes earned")
                .font(text(40))
                .padding(.top, 24)

            Text((style == .leftOver ? data.leftOverMinutes : data.earnedMinutes).formatted())
                .font(number(250))
                .tracking(-12)
                .lineLimit(1)
                .minimumScaleFactor(0.4)
                .frame(height: 220)

            Spacer(minLength: 0)
        }
        .foregroundColor(ink)
        .padding(.top, 72)
        .padding(.horizontal, 68)
        .frame(width: 820, height: 1180, alignment: .topLeading)
        .background(Color.white)
        .clipShape(TornPaper())
    }

    private func row(_ label: String, _ minutes: Int) -> some View {
        HStack(spacing: 24) {
            Text(label)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
            Spacer(minLength: 0)
            Text("\(minutes.formatted()) min")
                .monospacedDigit()
                .fixedSize()
        }
        .font(text(40))
        .frame(height: 50)
    }

    private var rule: some View {
        DashedLine()
            .stroke(ink, style: StrokeStyle(lineWidth: 4, dash: [12, 8]))
            .frame(height: 4)
    }

    private var footer: some View {
        HStack(spacing: 18) {
            Image("ShareMark")
                .resizable()
                .frame(width: 76, height: 76)
            Text("Texercise").font(heading(42))
            Spacer()
            Text("texercise.app").font(text(36))
        }
        .foregroundColor(.white)
        .frame(width: 820, height: 84)
        .padding(.bottom, 48)
    }
}

private struct DashedLine: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.midY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.midY))
        return path
    }
}

/// A rectangle with a zigzag bottom edge.
private struct TornPaper: Shape {
    func path(in rect: CGRect) -> Path {
        let teeth = 10
        let depth: CGFloat = 35
        let width = rect.width / CGFloat(teeth)
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - depth))
        for tooth in 0..<teeth {
            let right = rect.maxX - CGFloat(tooth) * width
            path.addLine(to: CGPoint(x: right - width / 2, y: rect.maxY))
            path.addLine(to: CGPoint(x: right - width, y: rect.maxY - depth))
        }
        path.closeSubpath()
        return path
    }
}

// MARK: - Sharing

/// The finished picture. It's made on the phone and only leaves it if the
/// person picks somewhere to send it.
struct ShareCardImage: Transferable {
    let png: Data

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(exportedContentType: .png) { $0.png }
            .suggestedFileName("Texercise.png")
    }
}

struct ShareCardSheet: View {
    let data: ShareCardData

    @Environment(\.dismiss) private var dismiss
    @State private var style: ShareCardStyle
    @State private var hidden: Set<String> = []
    @State private var image: UIImage?
    @State private var png: Data?

    init(data: ShareCardData) {
        self.data = data
        _style = State(initialValue: data.canShowLeftOver ? .leftOver : .earned)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    preview
                        .frame(maxWidth: .infinity)
                        .listRowBackground(Color.clear)
                }

                if data.canShowLeftOver {
                    Section {
                        Picker("Card", selection: $style) {
                            ForEach(ShareCardStyle.allCases) { Text($0.rawValue).tag($0) }
                        }
                        .pickerStyle(.segmented)
                    } footer: {
                        Text(style == .leftOver
                             ? "Shows how much screen time you used in the apps you track."
                             : "Leaves out how much screen time you used.")
                    }
                }

                Section {
                    ForEach(data.lines) { line in
                        Toggle(line.label, isOn: isShown(line.id))
                    }
                } header: {
                    Text("Show on the card")
                } footer: {
                    Text("Anything you turn off is counted as other activity. The card shows up to \(ShareCardData.maxLines) lines.")
                }
            }
            .navigationTitle("Share Today")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if let png, let image {
                        ShareLink(
                            item: ShareCardImage(png: png),
                            preview: SharePreview("My day in Texercise", image: Image(uiImage: image))
                        )
                    }
                }
            }
            .onAppear(perform: render)
            .onChange(of: style) { render() }
            .onChange(of: hidden) { render() }
        }
    }

    @ViewBuilder
    private var preview: some View {
        if let image {
            Image(uiImage: image)
                .resizable()
                .scaledToFit()
                .frame(maxHeight: 380)
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .accessibilityLabel(accessibilitySummary)
        } else {
            ProgressView().frame(height: 380)
        }
    }

    private var accessibilitySummary: String {
        style == .leftOver
            ? "Share card. Earned \(data.earnedMinutes) minutes, used \(data.usedMinutes), \(data.leftOverMinutes) left over."
            : "Share card. Earned \(data.earnedMinutes) minutes."
    }

    private func isShown(_ id: String) -> Binding<Bool> {
        Binding(
            get: { !hidden.contains(id) },
            set: { show in
                if show { hidden.remove(id) } else { hidden.insert(id) }
            }
        )
    }

    @MainActor
    private func render() {
        let renderer = ImageRenderer(content: ShareCardView(data: data, style: style, hidden: hidden))
        renderer.scale = 1
        renderer.isOpaque = true
        image = renderer.uiImage
        png = image?.pngData()
    }
}
