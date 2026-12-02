import SwiftUI

struct ChannelView: View {
    @EnvironmentObject private var model: AppModel
    let channelId: String
    @State private var showInfo = false

    private var channel: Channel? { model.channel(channelId) }
    private var messages: [VoiceMessage] { model.messagesByChannel[channelId] ?? [] }
    private var unheardHere: Int { model.unheardCount(in: channelId) }
    private var isTuned: Bool { model.tunedChannelId == channelId }

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                List {
                    if messages.isEmpty {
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
                }
                .listStyle(.plain)
                .defaultScrollAnchor(.bottom)
                .onChange(of: messages.last?.id) { _, id in
                    if let id { withAnimation { proxy.scrollTo(id, anchor: .bottom) } }
                }
                .task(id: messages.count) {
                    // Wait one layout pass so the list knows its row heights, then jump to the newest message.
                    try? await Task.sleep(nanoseconds: 150_000_000)
                    if let id = messages.last?.id { proxy.scrollTo(id, anchor: .bottom) }
                }
            }

            VStack(spacing: 14) {
                if unheardHere > 0 {
                    HStack {
                        Button { model.playUnheard(in: channelId) } label: {
                            Label("Play \(unheardHere) unheard", systemImage: "play.fill")
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.yellow)
                        .foregroundStyle(.black)
                        Button("Mark heard") { model.markAllHeard(in: channelId) }
                            .buttonStyle(.bordered)
                            .tint(.gray)
                            .foregroundStyle(.primary)
                    }
                }

                if let channel {
                    TalkButton(channel: channel)
                }

                if let channel, model.pttAvailable {
                    Toggle(isOn: Binding(
                        get: { isTuned },
                        set: { $0 ? model.tune(to: channel) : model.untune() }
                    )) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Walkie-talkie mode").font(.subheadline.bold())
                            Text(isTuned ? "Messages play automatically, even when locked."
                                         : "Turn on to hear \(channel.name) hands-free and talk from the Lock Screen.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .tint(.yellow)
                    .padding(.horizontal)
                }
            }
            .padding(.vertical, 16)
            .frame(maxWidth: .infinity)
            .background(.bar)
        }
        .navigationTitle(channel?.name ?? "")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if channel?.kind == .group {
                Button { showInfo = true } label: { Image(systemName: "info.circle") }
            }
        }
        .sheet(isPresented: $showInfo) { if let channel { GroupInfoView(channel: channel) } }
        .task { await model.loadMessages(for: channelId) }
        .onAppear { model.openChannelId = nil; currentOpen = channelId }
        .onDisappear { if currentOpen == channelId { currentOpen = nil } }
    }

    /// Tracks which conversation is on screen so new messages there can auto-play.
    private var currentOpen: String? {
        get { model.visibleChannelId }
        nonmutating set { model.visibleChannelId = newValue }
    }
}

struct MessageRow: View {
    @EnvironmentObject private var model: AppModel
    let message: VoiceMessage
    let isMine: Bool

    private var isPlaying: Bool { model.playingMessageId == message.id }

    var body: some View {
        HStack {
            if isMine { Spacer(minLength: 60) }
            Button { model.play(message) } label: {
                HStack(spacing: 10) {
                    Image(systemName: isPlaying ? "stop.circle.fill" : "play.circle.fill")
                        .font(.title)
                        .symbolEffect(.pulse, isActive: isPlaying)
                    VStack(alignment: .leading, spacing: 2) {
                        if !isMine { Text(message.senderName).font(.caption.bold()) }
                        HStack(spacing: 6) {
                            Waveform(seed: message.id, progressing: isPlaying)
                            Text(message.seconds.durationLabel).font(.caption.monospacedDigit())
                        }
                        Text(message.date.formatted(date: .omitted, time: .shortened))
                            .font(.caption2).foregroundStyle(.secondary)
                    }
                    if !message.heard && !isMine {
                        Circle().fill(.yellow).frame(width: 8, height: 8)
                    }
                }
                .padding(10)
                .background(isMine ? Color.yellow.opacity(0.25) : Color.secondary.opacity(0.12),
                            in: RoundedRectangle(cornerRadius: 16))
            }
            .buttonStyle(.plain)
            if !isMine { Spacer(minLength: 60) }
        }
    }
}

/// Decorative waveform derived from the message id so it's stable between launches.
struct Waveform: View {
    let seed: String
    var progressing = false

    var body: some View {
        let bars = seed.unicodeScalars.prefix(18).map { CGFloat(($0.value * 7) % 13 + 3) }
        HStack(spacing: 2) {
            ForEach(Array(bars.enumerated()), id: \.offset) { _, h in
                Capsule().frame(width: 2.5, height: h)
            }
        }
        .frame(height: 16)
        .opacity(progressing ? 1 : 0.6)
    }
}

struct TalkButton: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.scenePhase) private var scenePhase
    let channel: Channel
    @State private var pressing = false
    @State private var level: CGFloat = 0

    var body: some View {
        let active = model.isTransmitting
        ZStack {
            Circle()
                .fill(Color.yellow.opacity(0.25))
                .frame(width: 128 + level * 40, height: 128 + level * 40)
                .opacity(active ? 1 : 0)
            Circle()
                .fill(active ? Color.red : Color.yellow)
                .frame(width: 112, height: 112)
                .shadow(color: .black.opacity(0.15), radius: 6, y: 3)
            VStack(spacing: 4) {
                Image(systemName: active ? "waveform" : "mic.fill").font(.system(size: 34, weight: .semibold))
                Text(active ? "Release to send" : "Hold to talk").font(.caption.bold())
            }
            .foregroundStyle(active ? .white : .black)
        }
        .frame(height: 150)
        .scaleEffect(pressing ? 0.96 : 1)
        .animation(.easeOut(duration: 0.12), value: pressing)
        .animation(.easeOut(duration: 0.08), value: level)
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
            guard active else { level = 0; return }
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
                ProgressView().padding(8)
            }
        }
        .accessibilityLabel("Hold to talk to \(channel.name)")
        .accessibilityAddTraits(.isButton)
    }
}
