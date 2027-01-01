// iOS-only for now: this target is UIKit/SwiftUI-for-iOS and is compiled out on macOS, where
// only NeutrinoCore, NeutrinoAuth, NeutrinoCrypto and NeutrinoOOXML are built. See Package.swift.
#if os(iOS)

import SwiftUI
import VisionKit
import LocalAuthentication
import NeutrinoAuth
import NeutrinoCrypto

// MARK: - AddTVView
//
// The phone's half of setting up a TV: scan the code on the TV, agree, and it is signed in with this
// account's key. The exchange itself, and what it refuses, is `TVPairing`.
//
// The middle step is the one that matters. Scanning is not consent — a code can be put in front of a
// camera by anybody — so nothing is requested from the server and nothing is sealed until the person
// has read what the TV will be able to open and passed Face ID or the passcode.
//
// An app that presents this needs `NSLocalNetworkUsageDescription`, `NSCameraUsageDescription` and
// `NSFaceIDUsageDescription`.

public struct AddTVView: View {

    @Binding private var isPresented: Bool
    @EnvironmentObject private var authService: AuthService

    private enum Step {
        case scanning
        case confirming(TVPairingOffer)
        case sending(TVPairingOffer)
        case sent(TVPairingOffer)
        case failed(String)
    }

    @State private var step: Step = .scanning
    @State private var work: Task<Void, Never>?

    public init(isPresented: Binding<Bool>) {
        self._isPresented = isPresented
    }

    public var body: some View {
        NavigationStack {
            Group {
                switch step {
                case .scanning:              scanStep
                case .confirming(let offer): confirmStep(offer)
                case .sending(let offer):    message("Setting up \(Self.label(offer))…", busy: true)
                case .sent(let offer):       sentStep(offer)
                case .failed(let reason):    failedStep(reason)
                }
            }
            .navigationTitle("Add a TV")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if case .sent = step {} else {
                        Button("Cancel") { isPresented = false }
                    }
                }
            }
        }
        .onDisappear { work?.cancel() }
    }

    // MARK: Step 1 — scan

    @ViewBuilder
    private var scanStep: some View {
        if DataScannerViewController.isSupported {
            QRScannerView { payload in
                DispatchQueue.main.async { read(payload) }
            }
            .ignoresSafeArea(edges: .bottom)
            .overlay(alignment: .bottom) {
                Text("Open Neutrino Photos on your TV and scan the code it shows.")
                    .font(.footnote)
                    .multilineTextAlignment(.center)
                    .padding()
                    .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 12))
                    .padding(.horizontal, 24)
                    .padding(.bottom, 32)
            }
        } else {
            #if targetEnvironment(simulator)
            // The Simulator has no camera; the code is JSON, so it can be pasted during development.
            Button("Paste the TV's code") { read(UIPasteboard.general.string ?? "") }
                .buttonStyle(.borderedProminent)
            #else
            message("This device can't scan codes, so it can't set up a TV.", busy: false)
            #endif
        }
    }

    private func read(_ payload: String) {
        do {
            step = .confirming(try TVPairing.parseOffer(payload))
        } catch {
            step = .failed(error.localizedDescription)
        }
    }

    // MARK: Step 2 — agree

    private func confirmStep(_ offer: TVPairingOffer) -> some View {
        ScrollView {
            VStack(spacing: 20) {
                Image(systemName: "tv").font(.system(size: 56)).foregroundStyle(.tint).accessibilityHidden(true)
                Text("Set up \(Self.label(offer))?").font(.title2.bold()).multilineTextAlignment(.center)
                Text("The TV will be signed in to your account and hold your encryption key. Anyone using it can see your photos, and the key opens all your encrypted Neutrino files.")
                    .multilineTextAlignment(.center)
                Text("Only continue if you're looking at this code on your own TV. You can remove the TV later in Devices and sessions.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                Button {
                    work = Task { await send(offer) }
                } label: {
                    Text("Set Up TV").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
            }
            .padding(24)
        }
    }

    // MARK: Step 3 — send

    @MainActor
    private func send(_ offer: TVPairingOffer) async {
        guard await Self.ownerIsPresent() else { return }
        step = .sending(offer)
        do {
            guard let userID = await authService.currentUserID() else { throw AuthError.invalidCredentials }
            // Before the code is asked for: a phone with no key has nothing to send.
            let keyring = try TVPairing.deviceKeyring(forUserID: userID)
            let code = try await authService.authorizeDevice(clientID: offer.cid, challenge: offer.cc)
            let body = try TVPairing.seal(keyring: keyring, code: code, server: AuthService.baseURL, to: offer)
            try await TVPairing.deliver(body, to: offer)
            step = .sent(offer)
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled else { return }
            step = .failed(error.localizedDescription)
        }
    }

    /// Face ID, Touch ID or the passcode. A phone with no passcode has nothing to ask for, and
    /// anyone holding it can already open the library, so it goes ahead.
    private static func ownerIsPresent() async -> Bool {
        let context = LAContext()
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
            return error?.code == LAError.passcodeNotSet.rawValue
        }
        return (try? await context.evaluatePolicy(.deviceOwnerAuthentication,
                                                  localizedReason: "Send your encryption key to your TV.")) ?? false
    }

    // MARK: Step 4 — done

    private func sentStep(_ offer: TVPairingOffer) -> some View {
        CenteredScrollView { VStack(spacing: 20) {
            Image(systemName: "checkmark.circle.fill").font(.system(size: 56)).foregroundStyle(.green).accessibilityHidden(true)
            Text("Finish on your TV").font(.title2.bold())
            Text("\(Self.label(offer)) is showing your account. Press OK on the remote to finish.")
                .multilineTextAlignment(.center)
            Button("Done") { isPresented = false }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
        }
        .padding(24) }
    }

    private func failedStep(_ reason: String) -> some View {
        CenteredScrollView { VStack(spacing: 20) {
            Image(systemName: "exclamationmark.triangle").font(.system(size: 48)).foregroundStyle(.orange).accessibilityHidden(true)
            Text(reason).multilineTextAlignment(.center)
            Button("Scan Again") { step = .scanning }
                .buttonStyle(.borderedProminent)
        }
        .padding(24) }
    }

    private func message(_ text: String, busy: Bool) -> some View {
        VStack(spacing: 16) {
            if busy { ProgressView() }
            Text(text).multilineTextAlignment(.center)
        }
        .padding(24)
    }

    /// The TV's name for itself, which whoever made the code chose: one short line, whatever it says.
    private static func label(_ offer: TVPairingOffer) -> String {
        let name = offer.name.components(separatedBy: .newlines).joined(separator: " ")
            .trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? "this TV" : "“\(name.prefix(40))”"
    }
}

#endif
