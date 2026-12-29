import SwiftUI
import WidgetKit
import ActivityKit
import AppIntents

private typealias PlayState = NowPlayingAttributes.ContentState

// The lock screen banner and Dynamic Island.
struct NowPlayingActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: NowPlayingAttributes.self) { context in
            let s = context.state
            VStack(spacing: 10) {
                HStack(spacing: 12) {
                    ActivityCover(data: s.cover).frame(width: 52)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(s.title).font(.headline).lineLimit(1)
                        Text(s.chapter).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                ChapterProgress(state: s)
                if let left = s.left { Text(timeLeftText(left)).font(.caption).foregroundStyle(.secondary) }
                Controls(state: s)
            }
            .padding(14)
        } dynamicIsland: { context in
            let s = context.state
            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) { ActivityCover(data: s.cover).frame(width: 48) }
                DynamicIslandExpandedRegion(.center) {
                    VStack(alignment: .leading) {
                        Text(s.title).font(.subheadline.weight(.semibold)).lineLimit(1)
                        Text(s.chapter).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(spacing: 8) { ChapterProgress(state: s); Controls(state: s) }
                }
            } compactLeading: {
                ActivityCover(data: s.cover).frame(width: 24)
            } compactTrailing: {
                Image(systemName: s.playing ? "waveform" : "pause.fill").foregroundStyle(taleholdColor(s.tint))
            } minimal: {
                Image(systemName: s.playing ? "headphones" : "pause.fill").foregroundStyle(taleholdColor(s.tint))
            }
            .keylineTint(taleholdColor(s.tint))
        }
    }
}

private struct ActivityCover: View {
    let data: Data?
    var body: some View { CoverImage(image: data.flatMap { UIImage(data: $0) }) }
}

private struct ChapterProgress: View {
    let state: PlayState
    var body: some View {
        HStack(spacing: 8) {
            Group {
                if state.playing && state.end > state.start {
                    ProgressView(timerInterval: state.start...state.end, countsDown: false) { EmptyView() } currentValueLabel: { EmptyView() }
                } else {
                    ProgressView(value: min(max(state.elapsed / max(state.length, 1), 0), 1))
                }
            }
            .tint(taleholdColor(state.tint))
            // Time left in the chapter at your speed.
            Group {
                if state.playing && state.end > state.start {
                    Text(timerInterval: state.start...state.end, countsDown: true)
                } else {
                    let speed = state.end.timeIntervalSince(state.start) > 0 ? state.length / state.end.timeIntervalSince(state.start) : 1
                    Text(Duration.seconds(max(state.length - state.elapsed, 0) / max(speed, 0.1))
                        .formatted(.time(pattern: .hourMinuteSecond)))
                }
            }
            .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            .multilineTextAlignment(.trailing).frame(width: 60, alignment: .trailing)
        }
    }
}

private struct Controls: View {
    let state: PlayState
    var body: some View {
        HStack(spacing: 44) {
            Button(intent: WidgetSkipIntent(forward: false)) { Image(systemName: "gobackward.\(state.back)").font(.title2) }
                .accessibilityLabel("Back \(state.back) seconds")
            Button(intent: TogglePlaybackIntent()) { Image(systemName: state.playing ? "pause.circle.fill" : "play.circle.fill").font(.system(size: 36)) }
                .accessibilityLabel(state.playing ? "Pause" : "Play")
            Button(intent: WidgetSkipIntent(forward: true)) { Image(systemName: "goforward.\(state.forward)").font(.title2) }
                .accessibilityLabel("Forward \(state.forward) seconds")
        }
        .buttonStyle(.plain)
    }
}
