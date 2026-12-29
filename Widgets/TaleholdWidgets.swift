import SwiftUI
import WidgetKit
import AppIntents

@main struct TaleholdWidgets: WidgetBundle {
    var body: some Widget {
        BookWidget()
        NowPlayingActivity()
    }
}

struct BookEntry: TimelineEntry { let date: Date; let snapshot: WidgetSnapshot? }

// One entry, never scheduled: the app asks for a redraw when something changes.
struct BookProvider: TimelineProvider {
    func placeholder(in context: Context) -> BookEntry { BookEntry(date: .now, snapshot: nil) }
    func getSnapshot(in context: Context, completion: @escaping (BookEntry) -> Void) {
        completion(BookEntry(date: .now, snapshot: WidgetSnapshot.load()))
    }
    func getTimeline(in context: Context, completion: @escaping (Timeline<BookEntry>) -> Void) {
        completion(Timeline(entries: [BookEntry(date: .now, snapshot: WidgetSnapshot.load())], policy: .never))
    }
}

struct BookWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "TaleholdBook", provider: BookProvider()) { entry in
            BookWidgetView(snapshot: entry.snapshot)
                .containerBackground(.fill.tertiary, for: .widget)
        }
        .configurationDisplayName("Current Book")
        .description("See where you are and press play.")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge,
                            .accessoryCircular, .accessoryRectangular, .accessoryInline])
    }
}

private func left(_ seconds: Double) -> String {
    Duration.seconds(max(seconds, 60)).formatted(.units(allowed: [.hours, .minutes], width: .narrow)) + " left"
}

struct CoverImage: View {
    let image: UIImage?
    var body: some View {
        Color.secondary.opacity(0.2).aspectRatio(1, contentMode: .fit)
            .overlay {
                if let image { Image(uiImage: image).resizable().scaledToFill() }
                else { Image(systemName: "book.closed").foregroundStyle(.secondary) }
            }
            .clipShape(RoundedRectangle(cornerRadius: 8))
    }
}

private func saved(_ id: String) -> UIImage? { WidgetSnapshot.cover(id).flatMap { UIImage(contentsOfFile: $0.path) } }

struct BookWidgetView: View {
    @Environment(\.widgetFamily) private var family
    let snapshot: WidgetSnapshot?
    private var book: WidgetSnapshot.Book? { snapshot?.books.first }
    private var playing: Bool { snapshot?.playing ?? false }
    private var symbol: String { playing ? "pause.fill" : "play.fill" }
    private var tint: Color { taleholdColor(snapshot?.tint ?? []) }

    var body: some View {
        switch family {
        case .accessoryInline:
            Label(book?.title ?? "Talehold", systemImage: playing ? "headphones" : "book.closed")
        case .accessoryCircular:
            Button(intent: TogglePlaybackIntent()) {
                Gauge(value: book?.progress ?? 0) { Image(systemName: symbol) }
                    .gaugeStyle(.accessoryCircularCapacity)
            }.buttonStyle(.plain)
        case .accessoryRectangular:
            Button(intent: TogglePlaybackIntent()) {
                VStack(alignment: .leading, spacing: 2) {
                    Label(book?.title ?? "Resume Talehold", systemImage: symbol).font(.headline).lineLimit(1)
                    if let book {
                        Text(left(book.remaining)).font(.caption)
                        ProgressView(value: book.progress)
                    }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.buttonStyle(.plain)
        default:
            if let book { home(book) } else { empty }
        }
    }
    // Shown before anything's been played, or when the widget can't read the app's data.
    private var empty: some View {
        Button(intent: TogglePlaybackIntent()) {
            VStack(spacing: 8) {
                Image(systemName: "play.circle.fill").font(.system(size: 44))
                Text("Resume Talehold").font(.headline)
            }.frame(maxWidth: .infinity, maxHeight: .infinity)
        }.buttonStyle(.plain)
    }
    @ViewBuilder private func home(_ book: WidgetSnapshot.Book) -> some View {
        switch family {
        case .systemSmall:
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .top) {
                    CoverImage(image: saved(book.id)).frame(width: 64)
                    Spacer()
                    playButton(TogglePlaybackIntent(), symbol: symbol)
                }
                Spacer(minLength: 0)
                Text(book.title).font(.caption.weight(.semibold)).lineLimit(2)
                ProgressView(value: book.progress).tint(tint)
                Text(left(book.remaining)).font(.caption2).foregroundStyle(.secondary)
            }
        case .systemMedium:
            hero(book)
        default:
            VStack(spacing: 10) {
                hero(book).frame(height: 120)
                ForEach(Array((snapshot?.books ?? []).dropFirst()), id: \.id) { other in
                    HStack(spacing: 10) {
                        CoverImage(image: saved(other.id)).frame(width: 40)
                        VStack(alignment: .leading) {
                            Text(other.title).font(.caption.weight(.semibold)).lineLimit(1)
                            Text(left(other.remaining)).font(.caption2).foregroundStyle(.secondary)
                        }
                        Spacer()
                        playButton(WidgetPlayIntent(other.id), symbol: "play.fill")
                    }
                }
                Spacer(minLength: 0)
            }
        }
    }
    private func hero(_ book: WidgetSnapshot.Book) -> some View {
        HStack(spacing: 12) {
            CoverImage(image: saved(book.id))
            VStack(alignment: .leading, spacing: 4) {
                Text(book.title).font(.subheadline.weight(.semibold)).lineLimit(2)
                Text(book.author).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                Spacer(minLength: 0)
                ProgressView(value: book.progress).tint(tint)
                HStack {
                    Text(left(book.remaining)).font(.caption2).foregroundStyle(.secondary)
                    Spacer()
                    playButton(TogglePlaybackIntent(), symbol: symbol)
                }
            }
        }
    }
    private func playButton(_ intent: some AppIntent, symbol: String) -> some View {
        Button(intent: intent) {
            Image(systemName: symbol).font(.footnote).foregroundStyle(.white)
                .frame(width: 32, height: 32).background(tint, in: Circle())
        }.buttonStyle(.plain)
    }
}
