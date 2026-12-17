//
//  RecordingActivityWidget.swift
//  Hootz Live Activity prototype (widget extension)
//
//  Renders the recording status everywhere the system surfaces a Live
//  Activity: the Lock Screen card and the Dynamic Island (compact, minimal,
//  expanded). The elapsed clock and the auto-stop progress are system-
//  provided monotonic `timerInterval` views, so they keep ticking while this
//  extension process is suspended â€” no app updates, no push, ever.
//
//  Structure follows Omi's OmiCaptureLiveActivity (MIT, commit ca75d17): an
//  ActivityKit-independent snapshot the views draw from, a ViewThatFits
//  clockâ†’dot fallback where the compact island is too narrow, and expanded
//  content margins so the leading text clears the camera. Branding is
//  Hootz's own recorder-card language (indigo canvas, live red) and there
//  is no waveform flipbook, notice taxonomy, or per-status re-render â€” the
//  Hootz card is a single, unchanging recording state.
//
//  Build target: compiled with RecordingActivityAttributes.swift and
//  RecordingActivityIntents.swift into HootzRecordingActivity.appex
//  (com.apple.widgetkit-extension). This file never touches the recorder.
//

import ActivityKit
import SwiftUI
import WidgetKit
#if compiler(>=6.4)
import AppIntents
#endif

@main
struct HootzRecordingActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: RecordingActivityAttributes.self) { context in
            LockScreenRecordingCard(snapshot: context.hootzSnapshot)
        } dynamicIsland: { context in
            let snapshot = context.hootzSnapshot
            let island = DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    HStack(spacing: 6) {
                        Image(systemName: "mic.fill")
                            .font(.body.weight(.semibold))
                            .foregroundStyle(RecordingPalette.live)
                        Text("Recording")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(RecordingPalette.label)
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
                    .padding(.top, 6)
                    .padding(.leading, 4)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    RecordingClock(snapshot: snapshot, font: .headline.weight(.semibold))
                        .foregroundStyle(RecordingPalette.live)
                        .padding(.top, 6)
                        .padding(.trailing, 4)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(alignment: .leading, spacing: 6) {
                        ProgressView(
                            timerInterval: snapshot.startedAt...snapshot.autoStopsAt,
                            countsDown: true
                        )
                        .tint(RecordingPalette.live)
                        Text("Auto-stops at the recording limit")
                            .font(.caption2)
                            .foregroundStyle(RecordingPalette.secondary)
                    }
                }
            } compactLeading: {
                Image(systemName: "mic.fill")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(RecordingPalette.live)
                    .accessibilityLabel("Hootz is recording")
            } compactTrailing: {
                // Turned sideways the trailing slot is about as wide as the
                // island, so the clock gives way to a dot rather than clip.
                ViewThatFits(in: .horizontal) {
                    RecordingClock(snapshot: snapshot, font: .caption2.weight(.semibold))
                        .foregroundStyle(RecordingPalette.label)
                    Circle()
                        .fill(RecordingPalette.live)
                        .frame(width: 8, height: 8)
                }
                .padding(.trailing, 4)
            } minimal: {
                Circle()
                    .fill(RecordingPalette.live)
                    .frame(width: 12, height: 12)
                    .accessibilityLabel("Hootz is recording")
            }
            .keylineTint(RecordingPalette.live)
            // Default side margins leave ~100 pt beside the camera; 12 pt
            // gives the mic and title room without shrinking text.
            .contentMargins(.horizontal, 12, for: .expanded)
            return island
        }
    }
}

/// Everything the card draws, independent of ActivityKit so the same views
/// can render for layout verification. Mirrors Omi's CaptureSnapshot.
struct RecordingActivitySnapshot {
    let recordingID: UUID
    let startedAt: Date
    let autoStopsAt: Date
    let isStale: Bool

    /// Elapsed capture time. Kept as a derived fact so a future busy/ended
    /// state can freeze it without touching the views.
    var elapsedInterval: ClosedRange<Date> {
        startedAt...autoStopsAt
    }
}

extension ActivityViewContext where Attributes == RecordingActivityAttributes {
    /// The snapshot every Hootz presentation renders.
    var hootzSnapshot: RecordingActivitySnapshot {
        RecordingActivitySnapshot(
            recordingID: attributes.recordingID,
            startedAt: attributes.startedAt,
            autoStopsAt: attributes.autoStopsAt,
            isStale: isStale
        )
    }
}

/// Fixed tones for the recording card, which stays dark in both color
/// schemes â€” the in-app recorder card's language (Hootz branding, not Omi's
/// Midnight Graphite).
enum RecordingPalette {
    /// Live recording red, matching the in-app card.
    static let live = Color(red: 1.00, green: 0.55, blue: 0.64)
    /// Primary label on the dark card.
    static let label = Color.white.opacity(0.92)
    /// Muted caption on the dark card.
    static let secondary = Color.white.opacity(0.72)
    /// Indigo paper gradient, echoing the in-app recorder canvas.
    static let canvasTop = Color(red: 0.19, green: 0.20, blue: 0.35)
    static let canvasBottom = Color(red: 0.08, green: 0.09, blue: 0.15)
}

/// The Lock Screen / banner presentation: mic, live dot, status, elapsed
/// clock, and the Stop button.
private struct LockScreenRecordingCard: View {
    let snapshot: RecordingActivitySnapshot

    var body: some View {
        VStack(spacing: 10) {
            HStack(spacing: 12) {
                Image(systemName: "mic.fill")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(RecordingPalette.label)
                    .accessibilityHidden(true)
                HStack(spacing: 7) {
                    Circle()
                        .fill(RecordingPalette.live)
                        .frame(width: 9, height: 9)
                        .accessibilityHidden(true)
                    Text("Recording")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(RecordingPalette.label)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                RecordingClock(snapshot: snapshot, font: .title3.weight(.semibold))
                    .foregroundStyle(RecordingPalette.live)
            }
            .frame(height: 32)
            stopAction
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .foregroundStyle(RecordingPalette.label)
        .background(
            LinearGradient(
                colors: [RecordingPalette.canvasTop, RecordingPalette.canvasBottom],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        )
        .activityBackgroundTint(RecordingPalette.canvasBottom)
        .activitySystemActionForegroundColor(RecordingPalette.label)
        .dynamicTypeSize(...DynamicTypeSize.xLarge)
    }

    /// The card's single action: stop the recording through the app's
    /// dispatcher. A stale card never offers it.
    @ViewBuilder
    private var stopAction: some View {
        #if compiler(>=6.4)
        if !snapshot.isStale {
            Button(
                intent: RecordingControlIntent(
                    recordingID: snapshot.recordingID.uuidString, action: "stop"
                )
            ) {
                Text("Stop")
                    .font(.subheadline.weight(.bold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                     .frame(maxWidth: .infinity, minHeight: 44)
                    .foregroundStyle(.white)
                    .background(RecordingPalette.stop, in: Capsule())
            }
            .buttonStyle(RecordingActionStyle())
            .dynamicTypeSize(...DynamicTypeSize.xLarge)
        }
        #endif
    }
}

/// The elapsed clock: a system-provided monotonic timer over the fixed
/// capture interval, capped at the recorder's auto-stop deadline. It keeps
/// ticking while the extension process is suspended.
private struct RecordingClock: View {
    let snapshot: RecordingActivitySnapshot
    let font: Font

    var body: some View {
        Text(timerInterval: snapshot.elapsedInterval, countsDown: false)
            .font(font)
            .monospacedDigit()
            .multilineTextAlignment(.trailing)
            .lineLimit(1)
            .minimumScaleFactor(0.5)
            .accessibilityLabel("Elapsed recording time")
    }
}

/// The system's plain style dims a disabled button; keep the fill stable so
/// a busy moment never recolors the whole row.
private struct RecordingActionStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
    }
}

/// The muted crimson the in-app Stop action uses, paired with white text.
private extension RecordingPalette {
    static let stop = Color(red: 0.70, green: 0.16, blue: 0.27)
}
