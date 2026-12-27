import SwiftUI

struct ChannelView: View {
    @EnvironmentObject private var model: AppModel
    let channelId: String
    @State private var showInfo = false
    @State private var confirmSwitch = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var channel: Channel? { model.channel(channelId) }
    private var messages: [VoiceMessage] { model.messagesByChannel[channelId] ?? [] }
    private var pending: [PendingUpload] { model.pendingByChannel[channelId] ?? [] }
    private var unheardHere: Int { model.unheardCount(in: channelId) }
    private var isTuned: Bool { model.tunedChannelId == channelId }
    private var tunedElsewhere: Channel? {
        guard let tuned = model.tunedChannelId, tuned != channelId else { return nil }
        return model.channel(tuned)
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                List {
                    if messages.isEmpty && pending.isEmpty {
                        ContentUnavailableView("No messages yet",
                                               systemImage: "waveform",
                                               description: Text("Hold the button below and talk."))
                            .listRowBackground(Color.clear)
                    }
                    ForEach(messages) { message in
                        MessageRow(message: message, isMine: message.senderId == model.me?.id)
                            .id(message.id)
                            .listRowSeparator(.hidden)
                    }
                    ForEach(pending) { item in
                        PendingUploadRow(item: item, isSending: model.sendingPendingIds.contains(item.id))
                            .id(item.id)
                            .listRowSeparator(.hidden)
                    }
                }
                .listStyle(.plain)
                .defaultScrollAnchor(.bottom)
                // New messages and outbox items slide in; removals fade.
                .animation(Motion.allowed(Motion.enter, reduce: reduceMotion), value: messages.map(\.id) + pending.map(\.id))
                .onChange(of: messages.last?.id) { _, id in
                    if let id { withAnimation { proxy.scrollTo(id, anchor: .bottom) } }
                }
                .onChange(of: pending.last?.id) { _, id in
                    if let id { withAnimation { proxy.scrollTo(id, anchor: .bottom) } }
                }
                .task(id: messages.count) {
                    // Wait one layout pass so the list knows its row heights, then jump to the newest message.
                    try? await Task.sleep(nanoseconds: 150_000_000)
                    if let id = pending.last?.id ?? messages.last?.id { proxy.scrollTo(id, anchor: .bottom) }
                }
            }

            VStack(spacing: 14) {
                if unheardHere > 0 {
                    HStack {
                        Button { model.playUnheard(in: channelId) } label: {
                            Label("Play \(unheardHere) unheard", systemImage: "play.fill")
                                .rollingNumber(unheardHere, reduce: reduceMotion)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.yellow)
                        .foregroundStyle(.black)
                        Button("Mark heard") { model.markAllHeard(in: channelId) }
                            .buttonStyle(.bordered)
                            .tint(.gray)
                            .foregroundStyle(.primary)
                    }
                    .transition(.drop)
                }

                if let channel {
                    TalkButton(channel: channel)
                }

                if let channel, model.pttAvailable {
                    Toggle(isOn: Binding(
                        get: { isTuned },
                        set: { enable in
                            if enable {
                                if tunedElsewhere != nil { confirmSwitch = true }
                                else { model.tune(to: channel) }
                            } else {
                                model.untune()
                            }
                        }
                    )) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Walkie-talkie mode").font(.subheadline.bold())
                            Text(walkieCaption(for: channel))
                                .font(.caption).foregroundStyle(.secondary)
                                .contentTransition(.opacity)
                        }
                    }
                    .tint(.yellow)
                    .padding(.horizontal)
                }
            }
            .padding(.vertical, 16)
            .frame(maxWidth: .infinity)
            .background(.bar)
            .animation(Motion.allowed(Motion.enter, reduce: reduceMotion), value: unheardHere > 0)
            .animation(Motion.allowed(Motion.state, reduce: reduceMotion), value: isTuned)
        }
        .navigationTitle(channel?.name ?? "")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if channel?.kind == .group {
                Button { showInfo = true } label: { Image(systemName: "info.circle") }
            }
        }
        .sheet(isPresented: $showInfo) { if let channel { GroupInfoView(channel: channel) } }
        .confirmationDialog("Switch walkie-talkie to \(channel?.name ?? "")?", isPresented: $confirmSwitch, titleVisibility: .visible) {
            Button("Switch to \(channel?.name ?? "")") {
                if let channel { model.tune(to: channel) }
            }
        } message: {
            if let other = tunedElsewhere {
                Text("You're currently tuned in to \(other.name). Only one conversation can play hands-free at a time.")
            }
        }
        .task { await model.loadMessages(for: channelId) }
        .onAppear { model.openChannelId = nil; currentOpen = channelId }
        .onDisappear { if currentOpen == channelId { currentOpen = nil } }
    }

    private func walkieCaption(for channel: Channel) -> String {
        if isTuned { return "Messages play automatically, even when locked." }
        if let other = tunedElsewhere { return "Currently tuned in to \(other.name). Turn on to switch hands-free listening." }
        return "Turn on to hear \(channel.name) hands-free and talk from the Lock Screen."
    }

    /// Tracks which conversation is on screen so new messages there can auto-play.
    private var currentOpen: String? {
        get { model.visibleChannelId }
        nonmutating set { model.visibleChannelId = newValue }
    }
}

struct MessageRow: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let message: VoiceMessage
    let isMine: Bool

    private var isPlaying: Bool { model.playingMessageId == message.id }
    private var progress: Double? { isPlaying ? model.playingProgress : nil }

    private var bubbleColor: Color {
        if isPlaying { return Color.yellow.opacity(isMine ? 0.35 : 0.22) }
        return isMine ? Color.yellow.opacity(0.25) : Color.secondary.opacity(0.12)
    }

    private var durationText: String {
        guard isPlaying else { return message.seconds.durationLabel }
        let elapsed = Int((Double(message.durationMs) / 1000 * model.playingProgress).rounded(.down))
        let elapsedLabel = elapsed >= 60 ? String(format: "%d:%02d", elapsed / 60, elapsed % 60) : "\(elapsed)s"
        return "\(elapsedLabel) / \(message.seconds.durationLabel)"
    }

    var body: some View {
        HStack {
            if isMine { Spacer(minLength: 60) }
            Button { model.play(message) } label: {
                HStack(spacing: 10) {
                    Image(systemName: isPlaying ? "stop.circle.fill" : "play.circle.fill")
                        .font(.title)
                        .contentTransition(.symbolEffect(.replace))
                        .symbolEffect(.pulse, isActive: isPlaying && !reduceMotion)
                    VStack(alignment: .leading, spacing: 2) {
                        if !isMine { Text(message.senderName).font(.caption.bold()) }
                        HStack(spacing: 6) {
                            Waveform(levels: message.waveform, seed: message.id, progress: progress)
                            Text(durationText).font(.caption.monospacedDigit())
                        }
                        Text(message.date.formatted(date: .omitted, time: .shortened))
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                    if !message.heard && !isMine {
                        Circle().fill(.yellow).frame(width: 8, height: 8)
                            .transition(.pop)
                    }
                }
                .padding(10)
                .background(bubbleColor, in: RoundedRectangle(cornerRadius: 16))
                .overlay {
                    // Now-playing outline grows in around the bubble.
                    RoundedRectangle(cornerRadius: 16)
                        .strokeBorder(Color.yellow, lineWidth: 2)
                        .opacity(isPlaying ? 1 : 0)
                }
                .scaleEffect(isPlaying && !reduceMotion ? 1.02 : 1)
            }
            .buttonStyle(.plain)
            .animation(Motion.allowed(Motion.state, reduce: reduceMotion), value: isPlaying)
            .animation(Motion.allowed(Motion.state, reduce: reduceMotion), value: message.heard)
            if !isMine { Spacer(minLength: 60) }
        }
    }
}

struct PendingUploadRow: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let item: PendingUpload
    let isSending: Bool
    @State private var shakes: CGFloat = 0
    @State private var failures = 0

    var body: some View {
        HStack {
            Spacer(minLength: 60)
            Button {
                if !isSending { model.retryUpload(item) }
            } label: {
                HStack(spacing: 10) {
                    if isSending {
                        ProgressView()
                            .transition(.pop)
                    } else {
                        Image(systemName: "exclamationmark.circle.fill")
                            .font(.title2)
                            .foregroundStyle(.orange)
                            .transition(.pop)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Waveform(levels: item.waveform, seed: item.id)
                            Text(item.seconds.durationLabel).font(.caption.monospacedDigit())
                        }
                        Text(isSending ? "Sending…" : "Not sent · Tap to retry")
                            .font(.caption2)
                            .foregroundStyle(isSending ? Color.secondary : Color.orange)
                            .contentTransition(.opacity)
                    }
                }
                .padding(10)
                .background(Color.yellow.opacity(0.14), in: RoundedRectangle(cornerRadius: 16))
                .shimmer(isSending)
                .modifier(Shake(shakes: shakes))
            }
            .buttonStyle(.plain)
            .animation(Motion.allowed(Motion.state, reduce: reduceMotion), value: isSending)
            .sensoryFeedback(.error, trigger: failures)
            .onChange(of: isSending) { was, now in
                // Still here after sending stopped means it failed (a sent message leaves the outbox).
                guard was, !now else { return }
                failures += 1
                if !reduceMotion { withAnimation(Motion.shake) { shakes += 1 } }
            }
            .swipeActions {
                Button(role: .destructive) { model.discardPending(item) } label: {
                    Label("Delete", systemImage: "trash")
                }
            }
        }
    }
}

/// Waveform derived from recorded peak buckets (or message id fallback for older clips).
struct Waveform: View {
    var levels: [Int]? = nil
    let seed: String
    var progress: Double? = nil
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let bars: [CGFloat] = {
            if let levels, !levels.isEmpty {
                return levels.prefix(18).map { CGFloat(max(3, min(18, ($0 * 15) / 100 + 3))) }
            }
            return seed.unicodeScalars.prefix(18).map { CGFloat(($0.value * 7) % 13 + 3) }
        }()
        let filledCount = progress.map { Int((Double(bars.count) * $0).rounded(.up)) } ?? 0
        HStack(spacing: 2) {
            ForEach(Array(bars.enumerated()), id: \.offset) { idx, h in
                Capsule()
                    .fill(progress != nil && idx < filledCount ? Color.yellow : Color.primary.opacity(progress != nil ? 0.3 : 0.65))
                    .frame(width: 2.5, height: h)
            }
        }
        .frame(height: 18)
        .animation(Motion.allowed(Motion.progress, reduce: reduceMotion), value: filledCount)
    }
}

struct TalkButton: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let channel: Channel
    @State private var pressing = false
    @State private var level: CGFloat = 0

    private let size: CGFloat = 112

    var body: some View {
        let active = model.isTransmitting
        ZStack {
            // Voice-level rings: a soft halo that breathes with your voice, and a crisp ring that tracks it closely.
            Circle()
                .fill(Color.red.opacity(0.14))
                .frame(width: size, height: size)
                .scaleEffect(active ? 1.2 + level * 0.32 : 0.9)
                .opacity(active ? 1 : 0)
            Circle()
                .strokeBorder(Color.red.opacity(0.4), lineWidth: 3)
                .frame(width: size, height: size)
                .scaleEffect(active ? 1.07 + level * 0.15 : 0.9)
                .opacity(active ? 1 : 0)
            Circle()
                .fill(active ? Color.red : Color.yellow)
                .frame(width: size, height: size)
                .shadow(color: .black.opacity(pressing ? 0.08 : 0.18), radius: pressing ? 3 : 8, y: pressing ? 1 : 4)
            VStack(spacing: 4) {
                Image(systemName: active ? "waveform" : "mic.fill")
                    .font(.system(size: 34, weight: .semibold))
                    .contentTransition(.symbolEffect(.replace))
                    .symbolEffect(.variableColor.iterative, isActive: active && !reduceMotion)
                Text(active ? "Release to send" : "Hold to talk")
                    .font(.caption.bold())
                    .contentTransition(.opacity)
            }
            .foregroundStyle(active ? .white : .black)
        }
        .frame(height: 164)
        .scaleEffect(pressing && !reduceMotion ? 0.92 : 1)
        // Firm spring in, bouncier spring out.
        .animation(Motion.allowed(pressing ? Motion.press : Motion.release, reduce: reduceMotion), value: pressing)
        .animation(Motion.allowed(Motion.state, reduce: reduceMotion), value: active)
        .animation(Motion.allowed(Motion.level, reduce: reduceMotion), value: level)
        .sensoryFeedback(.impact(weight: .medium), trigger: active) { _, now in now }
        .sensoryFeedback(.impact(weight: .light), trigger: active) { was, now in was && !now }
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { _ in
                    guard !pressing else { return }
                    pressing = true
                    model.pressTalk(in: channel)
                }
                .onEnded { _ in
                    pressing = false
                    model.releaseTalk()
                }
        )
        .task(id: active) {
            guard active, !reduceMotion else { level = 0; return }
            while !Task.isCancelled {
                level = CGFloat(model.inputLevel)
                try? await Task.sleep(nanoseconds: 80_000_000)
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active, pressing {
                pressing = false
                model.releaseTalk()
            }
        }
        .overlay(alignment: .topTrailing) {
            if model.uploadingCount > 0 {
                ProgressView().padding(8).transition(.pop)
            }
        }
        .animation(Motion.allowed(Motion.state, reduce: reduceMotion), value: model.uploadingCount > 0)
        .accessibilityLabel("Hold to talk to \(channel.name)")
        .accessibilityAddTraits(.isButton)
    }
}
