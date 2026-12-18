import MFlowCore
import SwiftUI

struct SignInView: View {
    @AppStorage("serverAddress") private var address = ""
    @AppStorage("loginProvider") private var provider = DesktopLogin.Provider.gitlab
    @State private var discovery: (server: URL, options: [DesktopLogin.Option]?)?
    let store: ChatStore

    var body: some View {
        VStack(spacing: 0) {
            #if os(macOS)
            Image(nsImage: NSWorkspace.shared.icon(forFile: Bundle.main.bundlePath))
                .resizable()
                .scaledToFit()
                .frame(width: 82, height: 82)
                .accessibilityHidden(true)
            #endif
            Text("MFlow")
                .font(.system(size: 34, weight: .semibold))
                .padding(.top, 14)
            Text("Mattermost")
                .font(.title3)
                .foregroundStyle(.secondary)
                .padding(.top, 2)

            VStack(spacing: 12) {
                if store.isRestoring {
                    ProgressView().controlSize(.small).accessibilityLabel("Restoring your session")
                } else if store.isSigningIn {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("Completing sign-in…")
                    }
                    Button("Cancel", action: store.cancelSignIn)
                } else {
                    let server = DesktopLogin.serverURL(address)
                    TextField("Mattermost server", text: $address, prompt: Text("chat.example.com"))
                        .textFieldStyle(.roundedBorder)
                        #if os(iOS)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        #endif
                        .frame(width: 280)
                        .task(id: server) {
                            discovery = nil
                            guard let server else { return }
                            do {
                                try await Task.sleep(for: .milliseconds(600))
                                let options = try await DesktopLogin.providers(for: server)
                                guard !Task.isCancelled else { return }
                                if let first = options.first, !options.contains(where: { $0.provider == provider }) {
                                    provider = first.provider
                                }
                                discovery = (server, options)
                            } catch {
                                if !Task.isCancelled { discovery = (server, nil) }
                            }
                        }
                    if let server {
                        if let discovery, discovery.server == server {
                            signInControls(server: server, options: discovery.options)
                        } else {
                            HStack {
                                ProgressView().controlSize(.small)
                                Text("Checking sign-in options…")
                            }
                        }
                    } else {
                        Text(address.isEmpty ? "Enter your Mattermost server to find sign-in options." :
                                "Enter an HTTPS hostname without a path or custom port.")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                }
            }
            .padding(.top, 30)

            if let message = store.errorMessage {
                Text(verbatim: message)
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.center)
                    .textSelection(.enabled)
                    .frame(maxWidth: 380)
                    .padding(.top, 18)
            }
        }
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private func signInControls(server: URL, options: [DesktopLogin.Option]?) -> some View {
        let detected = options ?? []
        let choices = detected.isEmpty ? DesktopLogin.Option.manual : detected
        if detected.isEmpty {
            Text(options == nil ? "Couldn’t check sign-in options. Choose a provider manually." :
                    "No supported provider advertised. Choose one manually if available.")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        if choices.count > 1 {
            Picker("Sign in with", selection: $provider) {
                ForEach(choices, id: \.provider) { option in
                    Text(verbatim: option.label).tag(option.provider)
                }
            }
            .frame(width: 280)
        }
        if let choice = choices.first(where: { $0.provider == provider }) ?? choices.first {
            Button {
                store.signIn(server: server, provider: choice.provider)
            } label: {
                Label(choices.count == 1 ? "Sign in with \(choice.label)" : "Sign in with browser",
                      systemImage: "arrow.up.forward.app")
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .keyboardShortcut(.defaultAction)
        }
    }
}
