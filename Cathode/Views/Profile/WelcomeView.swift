import SwiftUI

struct WelcomeView: View {
    @Environment(YTTVAuthManager.self) private var auth
    let continueAsGuest: () -> Void

    #if os(tvOS)
    private let iconSize: CGFloat = 160
    private let columnWidth: CGFloat = 700
    #else
    private let iconSize: CGFloat = 92
    private let columnWidth: CGFloat = 370
    #endif

    var body: some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(spacing: 24) {
                    VStack(spacing: 8) {
                        Image("WelcomeIcon")
                            .resizable()
                            .frame(width: iconSize, height: iconSize)
                            .shadow(color: .black.opacity(0.09), radius: 5, y: 3)
                            .padding(.bottom, 10)
                            .accessibilityHidden(true)
                        Text("Cathode")
                            .font(.largeTitle.bold())
                            .accessibilityAddTraits(.isHeader)
                        if let activation = auth.pendingActivation {
                            activationCode(activation)
                        } else {
                            Text("Sign in for your YouTube feed and subscriptions.")
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: columnWidth * 0.62)
                        }
                    }
                    // Anchor the title to the viewport as the instructions below it change.
                    .padding(.top, max(16, geometry.size.height * 0.35 - iconSize))
                    Spacer(minLength: 0)
                    actions
                }
                .frame(maxWidth: columnWidth)
                .padding(.horizontal, 26)
                .padding(.bottom, 16)
                .frame(maxWidth: .infinity, minHeight: geometry.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .multilineTextAlignment(.center)
        #if os(macOS)
        .frame(minWidth: 400, minHeight: 480)
        #elseif os(tvOS)
        .onExitCommand(perform: auth.isSigningIn ? { auth.cancelSignIn() } : nil)
        #endif
    }

    @ViewBuilder
    private func activationCode(_ activation: YTTVAuthManager.ActivationInfo) -> some View {
        #if os(tvOS)
        Text("On your phone or computer, enter this code at youtube.com/activate.")
            .foregroundStyle(.secondary)
        #else
        Text("Enter this code at youtube.com/activate.")
            .foregroundStyle(.secondary)
        #endif
        Text(activation.userCode)
            .font(.system(.title, design: .monospaced, weight: .bold))
            .padding(.vertical, 6)
            #if !os(tvOS)
            .textSelection(.enabled)
            #endif
        status("Waiting for YouTube…")
    }

    private var actions: some View {
        VStack(spacing: 10) {
            if let error = auth.error {
                Text(error.localizedDescription)
                    .foregroundStyle(.secondary)
                    .padding(.bottom, 6)
            }
            if let activation = auth.pendingActivation {
                #if !os(tvOS)
                Link(destination: activation.verificationURL) {
                    actionTitle("Open Activation Page")
                }
                .buttonStyle(.glassProminent)
                .tint(.accentColor)
                #endif
            } else {
                Button(action: auth.beginSignIn) {
                    let title: LocalizedStringKey = auth.error == nil ? "Sign in with YouTube" : "Try Again"
                    actionTitle(title, isLoading: auth.isSigningIn)
                }
                .buttonStyle(.glassProminent)
                .tint(.accentColor)
                .disabled(auth.isSigningIn)
            }

            if auth.isSigningIn {
                secondaryButton("Cancel", action: auth.cancelSignIn)
            } else {
                secondaryButton("Continue as Guest", action: continueAsGuest)
            }
        }
        .controlSize(.large)
        .buttonBorderShape(.capsule)
    }

    private func actionTitle(_ title: LocalizedStringKey, isLoading: Bool = false) -> some View {
        HStack(spacing: 8) {
            if isLoading {
                ProgressView()
                    .controlSize(.regular)
                    .tint(.primary)
                    .accessibilityHidden(true)
            }
            Text(isLoading ? "Signing in…" : title)
        }
        .font(.headline)
        .frame(maxWidth: .infinity, minHeight: 26)
        .animation(nil, value: isLoading)
    }

    private func secondaryButton(_ title: LocalizedStringKey, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.body.weight(.medium))
                .frame(minHeight: 44)
        }
        #if !os(tvOS)
        .buttonStyle(.plain)
        #endif
    }

    private func status(_ title: LocalizedStringKey) -> some View {
        HStack {
            ProgressView()
                .controlSize(.small)
            Text(title)
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }
}
