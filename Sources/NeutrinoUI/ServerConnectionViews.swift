// iOS-only for now, as the rest of this target. See Package.swift.
#if os(iOS)

import SwiftUI
import NeutrinoCore

// MARK: - ServerRow

/// The server an app is signed in to, for its Settings: says so when the connection isn't encrypted.
public struct ServerRow: View {

    private let connection = ServerConnection.current

    public init() {}

    public var body: some View {
        LabeledContent("Server", value: connection.name)
        if connection.safety != .secure {
            Label("Not secure: this connection isn\u{2019}t encrypted.", systemImage: "lock.open.fill")
                .font(.footnote)
                .foregroundStyle(.orange)
                .accessibilityIdentifier("serverNotSecure")
        }
    }
}

// MARK: - Warnings

extension View {

    /// Asks before an unencrypted server is used. `pending` is what to do once it is accepted.
    func unencryptedServerWarning(_ connection: ServerConnection,
                                  pending: Binding<(() -> Void)?>) -> some View {
        alert(connection.warningTitle,
              isPresented: Binding(get: { pending.wrappedValue != nil },
                                   set: { if !$0 { pending.wrappedValue = nil } }),
              presenting: pending.wrappedValue) { action in
            Button("Use Anyway", role: .destructive) {
                connection.acceptUnencrypted()
                action()
            }
            Button("Cancel", role: .cancel) {}
        } message: { _ in
            Text(connection.warning)
        }
    }

    /// The same warning for someone who was signed in before the apps asked. Shown once.
    func unencryptedServerNotice() -> some View { modifier(UnencryptedServerNotice()) }
}

private struct UnencryptedServerNotice: ViewModifier {

    @State private var isPresented = false
    private let connection = ServerConnection.current

    func body(content: Content) -> some View {
        content
            .onAppear { isPresented = connection.needsConsent }
            .alert(connection.warningTitle, isPresented: $isPresented) {
                Button("Keep Using It") { connection.acceptUnencrypted() }
            } message: {
                Text(connection.warning + " To stop using this server, sign out in Settings.")
            }
    }
}

#endif
