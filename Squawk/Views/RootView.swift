import SwiftUI

struct RootView: View {
    @EnvironmentObject private var model: AppModel

    var body: some View {
        Group {
            if model.credentials == nil {
                OnboardingView()
            } else {
                ChannelListView()
            }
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

struct OnboardingView: View {
    @EnvironmentObject private var model: AppModel
    @AppStorage("lastServer") private var server = "https://squawk.strasserco.com"
    @State private var existingAccount = false
    @State private var name = ""
    @State private var inviteCode = ""
    @State private var recoveryCode = ""
    @State private var secret = ""
    @State private var busy = false

    private var canSubmit: Bool {
        guard !busy, !secret.isEmpty, !server.isEmpty else { return false }
        if existingAccount {
            return inviteCode.squawkCode.count == 6 && !recoveryCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        return !name.trimmingCharacters(in: .whitespaces).isEmpty
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    VStack(spacing: 12) {
                        Image(systemName: "antenna.radiowaves.left.and.right")
                            .font(.system(size: 56, weight: .semibold))
                            .foregroundStyle(.yellow)
                        Text("Squawk").font(.largeTitle.bold())
                        Text("Push-to-talk with your people. Messages you miss are saved until you hear them.")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                }
                .listRowBackground(Color.clear)

                Section {
                    Picker("Mode", selection: $existingAccount) {
                        Text("New account").tag(false)
                        Text("Existing account").tag(true)
                    }
                    .pickerStyle(.segmented)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets())
                }

                if existingAccount {
                    Section {
                        TextField("Invite code (e.g. K7QX4M)", text: $inviteCode)
                            .textInputAutocapitalization(.characters)
                            .autocorrectionDisabled()
                            .font(.system(.body, design: .monospaced))
                        TextField("Recovery key", text: $recoveryCode)
                            .textInputAutocapitalization(.characters)
                            .autocorrectionDisabled()
                            .font(.system(.body, design: .monospaced))
                    } header: {
                        Text("Your account")
                    } footer: {
                        Text("Enter the invite code and recovery key you saved from Settings.")
                    }
                } else {
                    Section("Your name") {
                        TextField("What friends will see", text: $name)
                            .textContentType(.givenName)
                    }
                }

                Section {
                    TextField("Server", text: $server)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    SecureField("Server password", text: $secret)
                } header: {
                    Text("Relay")
                } footer: {
                    Text("Ask whoever runs the Squawk relay for the address and password.")
                }
                Section {
                    Button {
                        busy = true
                        Task {
                            defer { busy = false }
                            do {
                                if existingAccount {
                                    try await model.recover(server: server, inviteCode: inviteCode.squawkCode, recoveryCode: recoveryCode, secret: secret)
                                } else {
                                    try await model.signIn(server: server, name: name, secret: secret)
                                }
                            } catch {
                                model.errorMessage = error.localizedDescription
                            }
                        }
                    } label: {
                        HStack {
                            Spacer()
                            if busy { ProgressView() } else { Text(existingAccount ? "Sign in" : "Get started").bold() }
                            Spacer()
                        }
                    }
                    .disabled(!canSubmit)
                }
            }
        }
    }
}
