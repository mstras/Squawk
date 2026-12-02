import UIKit
import SwiftUI

struct AddContactView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    var onAdded: (Channel) -> Void
    @State private var code = ""
    @State private var busy = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if let invite = model.me?.inviteCode {
                        HStack {
                            Text(invite).font(.system(.title, design: .monospaced).bold())
                            Spacer()
                            ShareLink(item: "Add me on Squawk with code \(invite)") {
                                Image(systemName: "square.and.arrow.up")
                            }
                            Button { UIPasteboard.general.string = invite } label: { Image(systemName: "doc.on.doc") }
                        }
                    }
                } header: {
                    Text("Your invite code")
                } footer: {
                    Text("Share this with someone, or enter theirs below. Either one connects you both.")
                }
                Section("Their invite code") {
                    TextField("ABC123", text: $code)
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                        .font(.system(.body, design: .monospaced))
                }
            }
            .navigationTitle("Add contact")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add") {
                        busy = true
                        Task {
                            if let c = await model.addContact(code: code.squawkCode) { onAdded(c) }
                            busy = false
                        }
                    }
                    .disabled(code.squawkCode.count < 6 || busy)
                }
            }
        }
        .presentationDetents([.medium])
    }
}

struct NewGroupView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    var onCreated: (Channel) -> Void
    @State private var name = ""
    @State private var busy = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Channel name (e.g. Family)", text: $name)
                } footer: {
                    Text("Everyone in a channel hears every message. You'll get a code to share after creating it.")
                }
            }
            .navigationTitle("New channel")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Create") {
                        busy = true
                        Task {
                            if let c = await model.createGroup(name: name) { onCreated(c) }
                            busy = false
                        }
                    }
                    .disabled(name.trimmingCharacters(in: .whitespaces).isEmpty || busy)
                }
            }
        }
        .presentationDetents([.medium])
    }
}

struct JoinGroupView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    var onJoined: (Channel) -> Void
    @State private var code = ""
    @State private var busy = false

    var body: some View {
        NavigationStack {
            Form {
                Section("Channel code") {
                    TextField("ABC123", text: $code)
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                        .font(.system(.body, design: .monospaced))
                }
            }
            .navigationTitle("Join channel")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Join") {
                        busy = true
                        Task {
                            if let c = await model.joinGroup(code: code.squawkCode) { onJoined(c) }
                            busy = false
                        }
                    }
                    .disabled(code.squawkCode.count < 6 || busy)
                }
            }
        }
        .presentationDetents([.medium])
    }
}

struct GroupInfoView: View {
    @Environment(\.dismiss) private var dismiss
    let channel: Channel

    var body: some View {
        NavigationStack {
            List {
                if let code = channel.joinCode {
                    Section {
                        HStack {
                            Text(code).font(.system(.title2, design: .monospaced).bold())
                            Spacer()
                            ShareLink(item: "Join \(channel.name) on Squawk with code \(code)") {
                                Image(systemName: "square.and.arrow.up")
                            }
                        }
                    } header: { Text("Join code") }
                }
                Section("Members") {
                    ForEach(channel.members) { m in
                        HStack { Avatar(name: m.name, size: 30); Text(m.name) }
                    }
                }
            }
            .navigationTitle(channel.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
        }
    }
}

struct SettingsView: View {
    @EnvironmentObject private var model: AppModel
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var autoPlay = AutoPlay.inOpenChannel
    @State private var recoveryCode: String?
    @State private var generatingRecovery = false
    @State private var confirmDelete = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Name", text: $name)
                        .onSubmit { Task { await model.rename(name) } }
                    if let code = model.me?.inviteCode {
                        LabeledContent("Invite code", value: code)
                    }
                    if let recoveryCode {
                        HStack {
                            Text(recoveryCode)
                                .font(.footnote.monospaced().bold())
                            Spacer()
                            Button { UIPasteboard.general.string = recoveryCode } label: {
                                Image(systemName: "doc.on.doc")
                            }
                        }
                    } else {
                        Button {
                            generatingRecovery = true
                            Task {
                                recoveryCode = await model.generateRecoveryCode()
                                generatingRecovery = false
                            }
                        } label: {
                            HStack {
                                Text("Generate recovery key")
                                Spacer()
                                if generatingRecovery { ProgressView() }
                            }
                        }
                        .disabled(generatingRecovery)
                    }
                } header: {
                    Text("Profile")
                } footer: {
                    Text(recoveryCode == nil
                         ? "Generate a recovery key if you want to sign back into this account on a new phone."
                         : "Save this key somewhere safe. Generating a new key replaces the previous one.")
                }
                Section {
                    Toggle("Auto-play in open conversation", isOn: $autoPlay)
                        .onChange(of: autoPlay) { _, v in AutoPlay.inOpenChannel = v }
                } footer: {
                    Text("Messages you don't hear right away stay in Unheard until you play them. With walkie-talkie mode on, the tuned-in conversation plays automatically, even when your iPhone is locked.")
                }
                Section("Relay") {
                    LabeledContent("Server", value: model.credentials?.serverURL.host ?? "-")
                    LabeledContent("Status", value: model.isConnected ? "Connected" : "Offline")
                    LabeledContent("Push-to-talk", value: model.pttAvailable ? "Available" : "Unavailable")
                }
                Section {
                    Button("Sign out") { Task { await model.signOut(); dismiss() } }
                    Button("Delete account", role: .destructive) { confirmDelete = true }
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                Button("Done") {
                    if name != model.me?.name, !name.isEmpty { Task { await model.rename(name) } }
                    dismiss()
                }
            }
            .onAppear { name = model.me?.name ?? "" }
            .confirmationDialog("Delete your account and all your messages from the relay?", isPresented: $confirmDelete, titleVisibility: .visible) {
                Button("Delete account", role: .destructive) { Task { await model.signOut(deleteAccount: true); dismiss() } }
            }
        }
    }
}
