import SwiftUI

struct ChannelListView: View {
    @EnvironmentObject private var model: AppModel
    @State private var path: [String] = []
    @State private var sheet: Sheet?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    enum Sheet: String, Identifiable {
        case addContact, newGroup, joinGroup, settings
        var id: String { rawValue }
    }

    private var contacts: [Channel] { model.channels.filter { $0.kind == .direct } }
    private var groups: [Channel] { model.channels.filter { $0.kind == .group } }

    var body: some View {
        NavigationStack(path: $path) {
            List {
                if !model.unheard.isEmpty {
                    Section {
                        UnheardBanner()
                    }
                }
                if let tuned = model.tunedChannelId, let channel = model.channel(tuned) {
                    Section {
                        Label {
                            VStack(alignment: .leading) {
                                Text("Walkie-talkie on").font(.subheadline.bold())
                                Text("\(channel.name) · use the talk button on your Lock Screen")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                        } icon: {
                            Image(systemName: "antenna.radiowaves.left.and.right").foregroundStyle(.yellow)
                        }
                    }
                }
                Section("Contacts") {
                    if contacts.isEmpty {
                        Button { sheet = .addContact } label: { Label("Add a contact", systemImage: "person.badge.plus") }
                    }
                    ForEach(contacts) { ChannelRow(channel: $0) }
                }
                Section("Channels") {
                    if groups.isEmpty {
                        Button { sheet = .newGroup } label: { Label("Create a group channel", systemImage: "person.3") }
                    }
                    ForEach(groups) { ChannelRow(channel: $0) }
                }
            }
            // Banners drop in, and conversations glide to the top when a message arrives.
            .animation(Motion.allowed(Motion.enter, reduce: reduceMotion), value: model.unheard.isEmpty)
            .animation(Motion.allowed(Motion.enter, reduce: reduceMotion), value: model.tunedChannelId)
            .animation(Motion.allowed(Motion.state, reduce: reduceMotion), value: model.channels.map(\.id))
            .navigationTitle("Squawk")
            .navigationDestination(for: String.self) { id in ChannelView(channelId: id) }
            .refreshable { await model.refresh() }
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { sheet = .settings } label: { Image(systemName: "gearshape") }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button { sheet = .addContact } label: { Label("Add contact", systemImage: "person.badge.plus") }
                        Button { sheet = .newGroup } label: { Label("New group channel", systemImage: "person.3") }
                        Button { sheet = .joinGroup } label: { Label("Join with code", systemImage: "number") }
                    } label: { Image(systemName: "plus") }
                }
                ToolbarItem(placement: .status) {
                    if !model.isConnected {
                        Label("Offline", systemImage: "wifi.slash").font(.caption).foregroundStyle(.secondary)
                            .transition(.opacity)
                    }
                }
            }
            .sheet(item: $sheet) { sheet in
                switch sheet {
                case .addContact: AddContactView { open($0) }
                case .newGroup: NewGroupView { open($0) }
                case .joinGroup: JoinGroupView { open($0) }
                case .settings: SettingsView()
                }
            }
            .onAppear {
                if let id = model.openChannelId { path = [id]; model.openChannelId = nil }
                switch Demo.screen {
                case "add": sheet = .addContact
                case "settings": sheet = .settings
                default: break
                }
            }
            .onChange(of: model.openChannelId) { _, id in
                guard let id else { return }
                path = [id]
                model.openChannelId = nil
            }
        }
    }

    private func open(_ channel: Channel) {
        sheet = nil
        path = [channel.id]
    }
}

struct ChannelRow: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let channel: Channel

    var body: some View {
        NavigationLink(value: channel.id) {
            HStack(spacing: 12) {
                Avatar(name: channel.name, isGroup: channel.kind == .group)
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text(channel.name).font(.body.weight(channel.unheard > 0 ? .semibold : .regular))
                        if model.tunedChannelId == channel.id {
                            Image(systemName: "antenna.radiowaves.left.and.right").font(.caption).foregroundStyle(.yellow)
                                .transition(.pop)
                        }
                    }
                    Text(subtitle).font(.caption).foregroundStyle(.secondary)
                        .contentTransition(.numericText(value: Double(channel.unheard)))
                }
                Spacer()
                if channel.unheard > 0 {
                    Text("\(channel.unheard)")
                        .font(.caption.bold().monospacedDigit())
                        .rollingNumber(channel.unheard, reduce: reduceMotion)
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(.yellow, in: Capsule())
                        .foregroundStyle(.black)
                        .transition(.pop)
                }
            }
            .animation(Motion.allowed(Motion.enter, reduce: reduceMotion), value: channel.unheard > 0)
            .animation(Motion.allowed(Motion.state, reduce: reduceMotion), value: model.tunedChannelId == channel.id)
        }
        .swipeActions {
            Button(role: .destructive) { Task { await model.leave(channel) } } label: {
                Label(channel.kind == .group ? "Leave" : "Remove", systemImage: "trash")
            }
        }
    }

    private var subtitle: String {
        if channel.unheard > 0 { return "\(channel.unheard) unheard" }
        if channel.kind == .group { return "\(channel.members.count) members" }
        return channel.lastMessageAt == nil ? "No messages yet" : channel.lastActivity.formatted(.relative(presentation: .named))
    }
}

struct UnheardBanner: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack {
            Image(systemName: "envelope.badge.fill").foregroundStyle(.yellow).font(.title2)
            VStack(alignment: .leading) {
                Text("\(model.unheard.count) unheard message\(model.unheard.count == 1 ? "" : "s")").font(.headline)
                    .rollingNumber(model.unheard.count, reduce: reduceMotion)
                Text(Set(model.unheard.map(\.senderName)).sorted().joined(separator: ", "))
                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer()
            Button {
                if model.playingMessageId != nil { model.stopPlayback() } else { model.playUnheard() }
            } label: {
                Image(systemName: model.playingMessageId != nil ? "stop.fill" : "play.fill")
                    .contentTransition(.symbolEffect(.replace))
                    .padding(10)
                    .background(.yellow, in: Circle())
                    .foregroundStyle(.black)
            }
            .buttonStyle(.plain)
        }
        .transition(.drop)
    }
}

struct Avatar: View {
    let name: String
    var isGroup = false
    var size: CGFloat = 40

    var body: some View {
        ZStack {
            Circle().fill(color.gradient)
            if isGroup {
                Image(systemName: "person.3.fill").font(.system(size: size * 0.35)).foregroundStyle(.white)
            } else {
                Text(initials).font(.system(size: size * 0.4, weight: .semibold)).foregroundStyle(.white)
            }
        }
        .frame(width: size, height: size)
    }

    private var initials: String {
        name.split(separator: " ").prefix(2).compactMap(\.first).map(String.init).joined().uppercased()
    }

    private var color: Color {
        let palette: [Color] = [.orange, .pink, .purple, .blue, .teal, .green, .indigo, .red]
        let hash = name.unicodeScalars.reduce(0) { ($0 &* 31 &+ Int($1.value)) & 0x7fffffff }
        return palette[hash % palette.count]
    }
}
