import SwiftUI

struct WatchRootView: View {
    @EnvironmentObject private var model: WatchModel
    @State private var path: [String] = []

    var body: some View {
        NavigationStack(path: $path) {
            Group {
                if model.credentials == nil {
                    VStack(spacing: 8) {
                        Image(systemName: "iphone.and.arrow.forward").font(.title)
                        Text("Open Squawk on your iPhone to sign in.")
                            .multilineTextAlignment(.center)
                            .font(.footnote)
                        Button("Retry") { model.requestCredentialsFromPhone() }
                    }
                } else {
                    WatchChannelList()
                }
            }
            .navigationTitle("Squawk")
        }
        .onAppear {
            if Demo.screen == "channel" || Demo.screen == "talking" { path = [Demo.momId] }
        }
        .alert("Squawk", isPresented: Binding(
            get: { model.errorMessage != nil },
            set: { if !$0 { model.errorMessage = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(model.errorMessage ?? "")
        }
    }
}

struct WatchChannelList: View {
    @EnvironmentObject private var model: WatchModel

    var body: some View {
        List {
            if !model.unheard.isEmpty {
                Button {
                    model.playingMessageId == nil ? model.playUnheard() : model.stopPlayback()
                } label: {
                    Label(model.playingMessageId == nil ? "Play \(model.unheard.count) unheard" : "Stop",
                          systemImage: model.playingMessageId == nil ? "play.fill" : "stop.fill")
                }
                .tint(.yellow)
            }
            if model.channels.isEmpty {
                Text("Add contacts and channels from your iPhone.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            ForEach(model.channels) { channel in
                NavigationLink(value: channel.id) {
                    HStack {
                        Image(systemName: channel.kind == .group ? "person.3.fill" : "person.fill")
                            .foregroundStyle(.yellow)
                        Text(channel.name).lineLimit(1)
                        Spacer()
                        if channel.unheard > 0 {
                            Text("\(channel.unheard)")
                                .font(.caption2.bold())
                                .padding(.horizontal, 6).padding(.vertical, 2)
                                .background(.yellow, in: Capsule())
                                .foregroundStyle(.black)
                        }
                    }
                }
            }
        }
        .navigationDestination(for: String.self) { WatchChannelView(channelId: $0) }
    }
}

struct WatchChannelView: View {
    @EnvironmentObject private var model: WatchModel
    @Environment(\.scenePhase) private var scenePhase
    let channelId: String
    @State private var pressing = false

    private var channel: Channel? { model.channels.first { $0.id == channelId } }
    private var unheardHere: Int { model.unheardCount(in: channelId) }
    private var pendingHere: [PendingUpload] { model.pendingByChannel[channelId] ?? [] }
    private var recent: [VoiceMessage] { Array((model.messagesByChannel[channelId] ?? []).suffix(15).reversed()) }

    var body: some View {
        ScrollView {
            VStack(spacing: 10) {
                talkButton

                if unheardHere > 0 {
                    Button {
                        model.playingMessageId == nil ? model.playUnheard(in: channelId) : model.stopPlayback()
                    } label: {
                        Label(model.playingMessageId == nil ? "Play \(unheardHere) unheard" : "Stop",
                              systemImage: model.playingMessageId == nil ? "play.fill" : "stop.fill")
                    }
                    .tint(.yellow)
                }

                ForEach(pendingHere.reversed()) { item in
                    let isSending = model.sendingPendingIds.contains(item.id)
                    HStack(spacing: 6) {
                        Button { if !isSending { model.retryUpload(item) } } label: {
                            HStack {
                                Image(systemName: isSending ? "arrow.up.circle" : "exclamationmark.circle.fill")
                                    .foregroundStyle(isSending ? .yellow : .orange)
                                VStack(alignment: .leading) {
                                    Text(isSending ? "Sending…" : "Tap to retry").font(.caption.bold())
                                    Text(item.seconds.durationLabel).font(.caption2).foregroundStyle(.secondary)
                                }
                                Spacer()
                            }
                        }
                        if !isSending {
                            Button(role: .destructive) { model.discardPending(item) } label: {
                                Image(systemName: "trash")
                            }
                            .frame(width: 32)
                        }
                    }
                }

                ForEach(recent) { m in
                    Button { model.play(m) } label: {
                        HStack {
                            Image(systemName: model.playingMessageId == m.id ? "stop.circle.fill" : "play.circle.fill")
                            VStack(alignment: .leading) {
                                Text(m.senderId == model.myId ? "You" : m.senderName).font(.caption.bold())
                                Text("\(m.seconds.durationLabel) · \(m.date.formatted(date: .omitted, time: .shortened))")
                                    .font(.caption2).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if !m.heard && m.senderId != model.myId { Circle().fill(.yellow).frame(width: 6, height: 6) }
                        }
                    }
                }
            }
        }
        .navigationTitle(channel?.name ?? "")
        .task { await model.loadMessages(for: channelId) }
        .onAppear { model.visibleChannelId = channelId }
        .onDisappear { if model.visibleChannelId == channelId { model.visibleChannelId = nil } }
        .onChange(of: scenePhase) { _, phase in
            if phase != .active, pressing {
                pressing = false
                model.stopTalking(channelId: channelId)
            }
        }
    }

    private var talkButton: some View {
        let active = model.isRecording
        return ZStack {
            Circle().fill(active ? Color.red : Color.yellow)
            VStack(spacing: 2) {
                if model.sending && !active {
                    ProgressView()
                } else {
                    Image(systemName: active ? "waveform" : "mic.fill").font(.title2)
                }
                Text(active ? "Release" : "Hold to talk").font(.caption2.bold())
            }
            .foregroundStyle(active ? .white : .black)
        }
        .frame(width: 96, height: 96)
        .scaleEffect(pressing ? 0.95 : 1)
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { _ in
                    guard !pressing else { return }
                    pressing = true
                    model.startTalking()
                }
                .onEnded { _ in
                    pressing = false
                    model.stopTalking(channelId: channelId)
                }
        )
        .accessibilityLabel("Hold to talk")
    }
}
