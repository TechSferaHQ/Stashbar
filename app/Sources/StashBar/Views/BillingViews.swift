import AppKit
import SwiftUI

// Trial + Lifetime screens (480 × 620), used by onboarding and by the stand-alone billing window.
// Copy and layout follow the approved designs ("Trial & Lifetime" in Figma).

/// Ink button: text colour background, page colour label (inverts in dark mode).
struct InkButtonStyle: ButtonStyle {
    var height: CGFloat = 48
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(14, .medium)
            .foregroundColor(Tok.bg)
            .frame(maxWidth: .infinity)
            .frame(height: height)
            .background(RoundedRectangle(cornerRadius: Radius.control).fill(Tok.text))
            .opacity(configuration.isPressed ? 0.85 : 1)
            .contentShape(Rectangle())
    }
}

/// Drives "open Polar checkout → wait → done" for both the trial and the one-time Lifetime purchase.
@MainActor
final class CheckoutFlow: ObservableObject {
    enum Phase { case offer, opening, waiting, noCard, failed }
    @Published var phase: Phase = .offer
    var onActive: @MainActor () -> Void = {}
    private var poll: Task<Void, Never>?

    func start() {
        phase = .opening
        Task {
            do {
                let opened = try await Billing.shared.startCheckout()
                if !opened { onActive(); return }
                phase = .waiting
                poll?.cancel()
                poll = Task { [weak self] in
                    let ok = await Billing.shared.waitForCheckout()
                    guard let self, !Task.isCancelled else { return }
                    if ok { self.finish() } else if self.phase == .waiting { self.phase = .noCard }
                }
            } catch {
                phase = .failed
            }
        }
    }

    func checkNow() {
        Task {
            await Billing.shared.refresh()
            if Billing.shared.isActive { finish() } else { phase = .noCard }
        }
    }

    func reset() { poll?.cancel(); phase = .offer }

    private func finish() {
        poll?.cancel()
        NSApp.activate(ignoringOtherApps: true)
        onActive()
    }
}

// MARK: Building blocks

struct BillingTile: View {
    let icon: String
    var accent = false
    var size: CGFloat = 56
    var body: some View {
        Icon(name: icon, size: size * 0.42, color: accent ? Palette.ink : Tok.text)
            .frame(width: size, height: size)
            .background(RoundedRectangle(cornerRadius: Radius.control).fill(accent ? Palette.accent : Tok.surface))
    }
}

private struct BillingPage<Content: View>: View {
    var step: String?
    var top: CGFloat = 12
    @ViewBuilder let content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Spacer().frame(height: top)
            if let step { Text(step).font(12).foregroundColor(Tok.muted) }
            content
        }
        .padding(.horizontal, 40).padding(.top, 8).padding(.bottom, 28)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Tok.bg)
    }
}

private struct BillTitle: View {
    let text: String
    var size: CGFloat = 36
    var body: some View { Text(text).heading(size).foregroundColor(Tok.text).fixedSize(horizontal: false, vertical: true) }
}

private struct BillBody: View {
    let text: String
    var body: some View {
        Text(text).font(14).foregroundColor(Tok.muted).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
    }
}

private struct Rows: View {
    let rows: [(String, String)]
    var body: some View {
        VStack(spacing: 0) {
            ForEach(rows.indices, id: \.self) { i in
                HStack {
                    Text(rows[i].0).font(13).foregroundColor(Tok.muted)
                    Spacer()
                    Text(rows[i].1).font(13, .medium).foregroundColor(Tok.text)
                }
                .padding(.vertical, 12)
                .overlay(alignment: .top) { Rectangle().fill(Tok.line).frame(height: 1) }
            }
        }
    }
}

private struct SurfaceBox<Content: View>: View {
    @ViewBuilder let content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 8) { content }
            .padding(.horizontal, 16).padding(.vertical, 12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(RoundedRectangle(cornerRadius: Radius.control).fill(Tok.surface))
    }
}

private struct NoteBox: View {
    let icon: String
    let text: String
    var body: some View {
        HStack(alignment: .top, spacing: 10) {
            Icon(name: icon, size: 14).padding(.top, 2)
            Text(text).font(13).foregroundColor(Tok.muted).fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 16).padding(.vertical, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(RoundedRectangle(cornerRadius: Radius.control).fill(Tok.surface))
    }
}

private struct LinkButton: View {
    let title: String
    let action: () -> Void
    var body: some View {
        Button(title, action: action).buttonStyle(.plain).font(12).foregroundColor(Tok.muted).underline()
    }
}

private struct PolarNote: View {
    var cancelLine = true
    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Icon(name: "lock", size: 13, color: Tok.muted).opacity(0.7).padding(.top, 2)
            Text(cancelLine
                 ? "Checkout opens in your browser on Polar, our payment partner. Stashbar never sees your card. Cancel within 7 days and you pay nothing."
                 : "Checkout opens in your browser on Polar. Stashbar never sees your card.")
                .font(12).foregroundColor(Tok.muted).fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct ArrowButton: View {
    let title: String
    let action: () -> Void
    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) { Text(title); Icon(name: "arrow-right", size: 16, color: Palette.ink) }
        }
        .buttonStyle(PrimaryButtonStyle(height: 44))
        .keyboardShortcut(.defaultAction)
    }
}

// MARK: Screens

/// 3 · Start your free trial (card required, $0 today) — and 3a / 3c / 3d while checkout runs.
struct TrialOfferScreen: View {
    @ObservedObject var flow: CheckoutFlow
    var step: String? = "STEP 3 OF 5"
    var onQuit: (() -> Void)? = nil

    private func quit() { if let onQuit { onQuit() } else { NSApp.terminate(nil) } }

    var body: some View {
        switch flow.phase {
        case .offer, .opening: offer
        case .waiting: CheckoutWaitingScreen(flow: flow, step: step)
        case .noCard: noCard
        case .failed: CheckoutFailedScreen(step: step, onRetry: { flow.start() }, onQuit: { quit() })
        }
    }

    private var offer: some View {
        BillingPage(step: step) {
            VStack(alignment: .leading, spacing: 8) {
                BillTitle(text: "Start your 7-day free trial.", size: 34)
                BillBody(text: "Add a card to unlock Stashbar. Nothing is charged today.")
            }
            VStack(alignment: .leading, spacing: 0) {
                timeline("credit-card", "TODAY", "Add a card, pay $0", "Every feature unlocks straight away.", on: true, last: false)
                timeline("bell", "DAY 6", "We remind you", "An email and a note in the menu bar, a day before.", on: false, last: false)
                timeline("lock-open", "DAY 7", "\(Billing.price) once, Lifetime", "One payment, yours for good. No subscription.", on: false, last: true)
            }
            SurfaceBox {
                HStack { Text("Due today").font(13).foregroundColor(Tok.text); Spacer(); Text("$0.00").font(13, .medium).foregroundColor(Tok.text) }
                HStack { Text("In 7 days").font(13).foregroundColor(Tok.muted); Spacer(); Text(Billing.price).font(13).foregroundColor(Tok.muted) }
            }
            Spacer()
            Button { flow.start() } label: {
                HStack(spacing: 8) {
                    if flow.phase == .opening { ProgressView().controlSize(.small) }
                    Text(flow.phase == .opening ? "Opening Polar…" : "Add card with Polar")
                    if flow.phase != .opening { Icon(name: "external-link", size: 15, color: Tok.bg) }
                }
            }
            .buttonStyle(InkButtonStyle())
            .disabled(flow.phase == .opening)
            .keyboardShortcut(.defaultAction)
            PolarNote()
        }
    }

    private func timeline(_ icon: String, _ when: String, _ what: String, _ hint: String, on: Bool, last: Bool) -> some View {
        HStack(alignment: .top, spacing: 14) {
            VStack(spacing: 6) {
                BillingTile(icon: icon, accent: on, size: 34)
                if !last { Rectangle().fill(Tok.line).frame(width: 1).frame(maxHeight: .infinity) }
            }
            VStack(alignment: .leading, spacing: 3) {
                Text(when).font(12).foregroundColor(Tok.muted)
                Text(what).font(14, .medium).foregroundColor(Tok.text)
                Text(hint).font(13).foregroundColor(Tok.muted).fixedSize(horizontal: false, vertical: true)
            }
            .padding(.bottom, last ? 0 : 14)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var noCard: some View {
        BillingPage(step: step) {
            BillingTile(icon: "credit-card")
            VStack(alignment: .leading, spacing: 10) {
                BillTitle(text: "A card is needed to start the trial.", size: 34)
                BillBody(text: "The checkout closed before a card was added, so nothing was charged and the trial hasn’t started.")
            }
            NoteBox(icon: "info", text: "You pay $0 today and can cancel any time in the first 7 days. If you cancel, you’re never charged.")
            Spacer()
            Button { flow.start() } label: {
                HStack(spacing: 8) { Text("Try again with Polar"); Icon(name: "external-link", size: 15, color: Tok.bg) }
            }
            .buttonStyle(InkButtonStyle())
            .keyboardShortcut(.defaultAction)
            HStack { Spacer(); LinkButton(title: "Quit Stashbar") { quit() }; Spacer() }
        }
    }
}

/// 3a · Finish in your browser.
struct CheckoutWaitingScreen: View {
    @ObservedObject var flow: CheckoutFlow
    var step: String?
    @ObservedObject private var store = Store.shared

    var body: some View {
        BillingPage(step: step) {
            ProgressView().controlSize(.large).frame(width: 56, height: 56, alignment: .leading)
            VStack(alignment: .leading, spacing: 10) {
                BillTitle(text: "Finish in your browser.")
                BillBody(text: "Complete the Polar checkout we just opened. This window moves on by itself once it’s done.")
            }
            if let email = store.account?.email {
                SurfaceBox {
                    HStack { Text("Account").font(13).foregroundColor(Tok.muted); Spacer(); Text(email).font(13).foregroundColor(Tok.muted).lineLimit(1) }
                }
            }
            Spacer()
            HStack(spacing: 10) {
                Button { Billing.shared.reopenCheckout() } label: {
                    HStack(spacing: 8) { Icon(name: "external-link", size: 15); Text("Open checkout again") }
                }
                .buttonStyle(OutlineButtonStyle(height: 46, fullWidth: true))
                Button("I’m done — check") { flow.checkNow() }
                    .buttonStyle(PrimaryButtonStyle(height: 46, fullWidth: true))
                    .keyboardShortcut(.defaultAction)
            }
        }
    }
}

/// 3d · Couldn't open checkout.
struct CheckoutFailedScreen: View {
    var step: String?
    let onRetry: () -> Void
    let onQuit: () -> Void
    var body: some View {
        BillingPage(step: step) {
            BillingTile(icon: "triangle-alert")
            VStack(alignment: .leading, spacing: 10) {
                BillTitle(text: "Couldn’t open checkout.", size: 34)
                BillBody(text: "We couldn’t reach Polar just now. Nothing changed and nothing was charged.")
            }
            NoteBox(icon: "wifi-off", text: "Check your internet connection, then try again. If it keeps happening, email us from Settings → About.")
            Spacer()
            Button(action: onRetry) {
                HStack(spacing: 8) { Text("Try again"); Icon(name: "refresh-cw", size: 15, color: Tok.bg) }
            }
            .buttonStyle(InkButtonStyle())
            .keyboardShortcut(.defaultAction)
            HStack { Spacer(); LinkButton(title: "Quit Stashbar", action: onQuit); Spacer() }
        }
    }
}

/// 3b · Your trial is on.
struct TrialStartedScreen: View {
    var step: String? = "STEP 3 OF 5"
    let onContinue: () -> Void
    @ObservedObject private var billing = Billing.shared
    var body: some View {
        BillingPage(step: step) {
            BillingTile(icon: "circle-check", accent: true)
            VStack(alignment: .leading, spacing: 10) {
                BillTitle(text: "Your trial is on.", size: 40)
                BillBody(text: "Every feature is unlocked for 7 days. We’ll remind you a day before anything is charged.")
            }
            Rows(rows: [("Trial ends", billing.trialEndLong), ("Then", "\(Billing.price) once · Lifetime")])
            Spacer()
            HStack { Spacer(); ArrowButton(title: "Continue", action: onContinue) }
        }
    }
}

/// 3e · Your free trial has been used — and the generic "buy Lifetime" screen (refunds).
struct BuyLifetimeScreen: View {
    @ObservedObject var flow: CheckoutFlow
    var step: String? = "STEP 3 OF 5"
    var refunded = false
    var onOtherAccount: () -> Void = {}
    @ObservedObject private var store = Store.shared

    var body: some View {
        switch flow.phase {
        case .waiting: CheckoutWaitingScreen(flow: flow, step: step)
        case .failed: CheckoutFailedScreen(step: step, onRetry: { flow.start() }, onQuit: { NSApp.terminate(nil) })
        default: offer
        }
    }

    private var offer: some View {
        BillingPage(step: step) {
            BillingTile(icon: "hourglass")
            VStack(alignment: .leading, spacing: 10) {
                BillTitle(text: refunded ? "Buy Lifetime to keep stashing." : "Your free trial has been used.", size: 34)
                BillBody(text: refunded
                     ? "Your Lifetime purchase was refunded, so stashing is paused. Your links are safe and still open and search."
                     : "\(store.account?.email ?? "This account") already had its 7-day trial. Buy Lifetime once to keep using Stashbar on every Mac.")
            }
            SurfaceBox {
                HStack { Text("Due today").font(13).foregroundColor(Tok.text); Spacer(); Text(Billing.price).font(13, .medium).foregroundColor(Tok.text) }
                Text("Lifetime · one payment, no subscription").font(13).foregroundColor(Tok.muted)
            }
            if flow.phase == .noCard {
                NoteBox(icon: "info", text: "The checkout closed before the payment finished. Nothing was charged.")
            }
            Spacer()
            Button { flow.start() } label: {
                HStack(spacing: 8) {
                    if flow.phase == .opening { ProgressView().controlSize(.small) }
                    Text(flow.phase == .opening ? "Opening Polar…" : "Buy Lifetime with Polar")
                    if flow.phase != .opening { Icon(name: "external-link", size: 15, color: Tok.bg) }
                }
            }
            .buttonStyle(InkButtonStyle())
            .disabled(flow.phase == .opening)
            .keyboardShortcut(.defaultAction)
            PolarNote(cancelLine: false)
            HStack {
                LinkButton(title: "Use a different account", action: onOtherAccount)
                Spacer()
                LinkButton(title: "Already paid? Restore purchase") { flow.checkNow() }
            }
        }
    }
}

/// 3f · Lifetime is already yours.
struct LifetimeActiveScreen: View {
    var step: String? = "STEP 3 OF 5"
    let onContinue: () -> Void
    @ObservedObject private var billing = Billing.shared
    @ObservedObject private var store = Store.shared
    var body: some View {
        BillingPage(step: step) {
            BillingTile(icon: "circle-check", accent: true)
            VStack(alignment: .leading, spacing: 10) {
                BillTitle(text: "Lifetime is already yours.")
                BillBody(text: "This account owns Lifetime, so there’s nothing to pay. Every feature is unlocked on this Mac.")
            }
            Rows(rows: [("Plan", "Lifetime"), ("Account", store.account?.email ?? "")])
            Spacer()
            HStack { Spacer(); ArrowButton(title: "Continue", action: onContinue) }
        }
    }
}

// MARK: Stand-alone billing window

@MainActor
final class BillingModel: ObservableObject {
    @Published var screen: BillingScreen = .startTrial
    let flow = CheckoutFlow()
    init() { flow.onActive = { [weak self] in self?.activated() } }

    func show(_ s: BillingScreen) { flow.reset(); trialStarted = false; screen = s }

    private func activated() {
        let b = Billing.shared
        if b.state == .lifetime { screen = screen == .startTrial ? .lifetimeUnlocked : .paymentWentThrough }
        else { screen = .lifetimeUnlocked; trialStarted = true }
    }
    @Published var trialStarted = false
}

struct BillingRoot: View {
    @ObservedObject var model: BillingModel
    var body: some View {
        Group {
            switch model.screen {
            case .startTrial:
                TrialOfferScreen(flow: model.flow, step: nil, onQuit: close)
            case .buyLifetime:
                BuyLifetimeScreen(flow: model.flow, step: nil, refunded: Billing.shared.state == .refunded,
                                  onOtherAccount: { close(); Windows.shared.showSettings(section: .account, from: .links) })
            case .trialEnded: TrialEndedScreen(onBuy: { model.show(.buyLifetime) }, onClose: close)
            case .cardDeclined: CardDeclinedScreen(onClose: close)
            case .connect: ConnectScreen(onClose: close)
            case .lifetimeUnlocked:
                if model.trialStarted { TrialStartedScreen(step: nil, onContinue: close) } else { LifetimeUnlockedScreen(onDone: close) }
            case .paymentWentThrough: PaymentWentThroughScreen(onDone: close)
            }
        }
        .frame(minWidth: 480, maxWidth: .infinity, minHeight: 620, maxHeight: .infinity)
        .ignoresSafeArea()
    }

    private func close() { Windows.shared.closeBilling() }
}

/// Day 7 · You're on Lifetime.
struct LifetimeUnlockedScreen: View {
    let onDone: () -> Void
    @ObservedObject private var billing = Billing.shared
    @ObservedObject private var store = Store.shared
    var body: some View {
        BillingPage(top: 28) {
            BillingTile(icon: "circle-check", accent: true)
            VStack(alignment: .leading, spacing: 10) {
                BillTitle(text: "You’re on Lifetime.", size: 40)
                BillBody(text: "Your trial ended and Lifetime is yours for good, on every Mac you sign in to. Thanks for supporting Stashbar.")
            }
            Rows(rows: [("Paid", billing.amountText), ("Date", billing.paidText), ("Receipt", "Sent to \(store.account?.email ?? "your email")")])
            Spacer()
            Button("Done", action: onDone).buttonStyle(PrimaryButtonStyle(height: 48, fullWidth: true)).keyboardShortcut(.defaultAction)
        }
    }
}

/// Payment went through (after a declined card, or a buy-now purchase).
struct PaymentWentThroughScreen: View {
    let onDone: () -> Void
    @ObservedObject private var billing = Billing.shared
    @ObservedObject private var store = Store.shared
    var body: some View {
        BillingPage(top: 28) {
            BillingTile(icon: "circle-check", accent: true)
            VStack(alignment: .leading, spacing: 10) {
                BillTitle(text: "Payment went through.", size: 38)
                BillBody(text: "Thanks — Lifetime is active and stashing is back on, on every Mac you sign in to.")
            }
            Rows(rows: [("Paid", billing.amountText), ("Date", billing.paidText), ("Receipt", "Sent to \(store.account?.email ?? "your email")")])
            Spacer()
            Button("Done", action: onDone).buttonStyle(PrimaryButtonStyle(height: 48, fullWidth: true)).keyboardShortcut(.defaultAction)
        }
    }
}

/// Card declined on day 7 (dark window, like the design).
struct CardDeclinedScreen: View {
    let onClose: () -> Void
    @ObservedObject private var store = Store.shared
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Spacer().frame(height: 24)
            Icon(name: "credit-card", size: 24, color: .white)
                .frame(width: 56, height: 56)
                .background(RoundedRectangle(cornerRadius: Radius.control).fill(Palette.graphite))
            Text("We couldn’t charge\nyour card.").heading(38).foregroundColor(.white)
            Text("Your trial ended, but the \(Billing.price) payment for Lifetime didn’t go through. Your \(store.active.count) links are safe and still open and search. Stashing is paused until it’s sorted.")
                .font(15).foregroundColor(Palette.mutedOnDark).lineSpacing(3).fixedSize(horizontal: false, vertical: true)
            Spacer()
            Button { Task { await Billing.shared.openPortal() } } label: {
                HStack(spacing: 8) { Icon(name: "external-link", size: 15, color: Palette.ink); Text("Update card on Polar") }
            }
            .buttonStyle(PrimaryButtonStyle(height: 48, fullWidth: true))
            .keyboardShortcut(.defaultAction)
            HStack {
                Button("Check again") { Task { await Billing.shared.refresh(); if Billing.shared.isActive { onClose() } } }
                    .buttonStyle(.plain).font(12).foregroundColor(Palette.mutedOnDark).underline()
                Spacer()
                Button("Export my links") { ImportExport.export(store.links, format: .json) }
                    .buttonStyle(.plain).font(12).foregroundColor(Palette.mutedOnDark).underline()
            }
        }
        .padding(.horizontal, 40).padding(.top, 16).padding(.bottom, 32)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(Palette.charcoal)
    }
}

/// Trial ended (cancelled before day 7, or never paid).
struct TrialEndedScreen: View {
    let onBuy: () -> Void
    let onClose: () -> Void
    @ObservedObject private var store = Store.shared
    var body: some View {
        BillingPage(top: 28) {
            BillingTile(icon: "hourglass")
            VStack(alignment: .leading, spacing: 10) {
                BillTitle(text: "Your trial has ended.", size: 38)
                BillBody(text: "Nothing was charged. Your \(store.active.count) links are safe and still open and search. Stashing is paused.")
            }
            SurfaceBox {
                HStack { Text("Lifetime").font(13, .medium).foregroundColor(Tok.text); Spacer(); Text("\(Billing.price) once").font(13, .medium).foregroundColor(Tok.text) }
                Text("Every Mac you sign in to · no subscription").font(13).foregroundColor(Tok.muted)
            }
            Spacer()
            Button(action: onBuy) {
                HStack(spacing: 8) { Text("Buy Lifetime with Polar"); Icon(name: "external-link", size: 15, color: Tok.bg) }
            }
            .buttonStyle(InkButtonStyle())
            .keyboardShortcut(.defaultAction)
            HStack {
                LinkButton(title: "Not now", action: onClose)
                Spacer()
                LinkButton(title: "Export my links") { ImportExport.export(store.links, format: .json) }
            }
        }
    }
}

/// 14 days offline: connect to check the plan.
struct ConnectScreen: View {
    let onClose: () -> Void
    @ObservedObject private var billing = Billing.shared
    @ObservedObject private var store = Store.shared
    var body: some View {
        BillingPage(top: 28) {
            BillingTile(icon: "wifi-off")
            VStack(alignment: .leading, spacing: 10) {
                BillTitle(text: "Connect to keep stashing.", size: 38)
                BillBody(text: "Stashbar hasn’t been able to check your plan for 14 days. Your links still open and search. Connect to the internet and we’ll check again by ourselves.")
            }
            Rows(rows: [("Last checked", Billing.date.string(from: billing.plan?.checkedAt ?? Date()))])
            Spacer()
            Button {
                Task { await billing.refresh(); if !billing.offline { onClose() } }
            } label: {
                HStack(spacing: 8) {
                    if billing.checking { ProgressView().controlSize(.small) } else { Icon(name: "refresh-cw", size: 15, color: Palette.ink) }
                    Text("Check again")
                }
            }
            .buttonStyle(PrimaryButtonStyle(height: 48, fullWidth: true))
            .keyboardShortcut(.defaultAction)
            HStack { Spacer(); LinkButton(title: "Export my links") { ImportExport.export(store.links, format: .json) }; Spacer() }
        }
    }
}

// MARK: Popover and Library banners

/// Top of the menu-bar popover: trial countdown, or why stashing is paused.
struct PopoverPlanBanner: View {
    var close: () -> Void
    @ObservedObject private var billing = Billing.shared
    @ObservedObject private var store = Store.shared

    var body: some View {
        if !store.isSignedIn {
            EmptyView()
        } else if billing.billingOn {
            if billing.graceExpired {
                block(icon: "wifi-off", label: "OFFLINE · STASHING PAUSED", title: "Connect to keep stashing.", cta: "Check again", ext: false) {
                    Task { await billing.refresh() }
                }
            } else {
                switch billing.state {
                case .trial:
                    strip(icon: billing.daysLeft <= 1 ? "bell" : "clock",
                          text: billing.daysLeft <= 1 ? "Trial ends tomorrow · \(Billing.price) on \(billing.trialEndText)"
                                                      : "Trial · \(billing.daysLeft) days left · \(Billing.price) on \(billing.trialEndText)",
                          lime: billing.daysLeft > 1)
                case .trialCancelled:
                    strip(icon: "info", text: "Trial cancelled · unlocked until \(billing.trialEndText)", lime: false)
                case .paymentFailed:
                    block(icon: "credit-card", label: "PAYMENT FAILED · STASHING PAUSED", title: "Update your card to keep stashing.", cta: "Update card on Polar", ext: true) {
                        Task { await billing.openPortal() }
                    }
                case .expired, .refunded:
                    block(icon: "hourglass", label: billing.state == .refunded ? "REFUNDED · STASHING PAUSED" : "TRIAL ENDED · STASHING PAUSED",
                          title: "Buy Lifetime to keep stashing.", cta: "Buy Lifetime · \(Billing.price)", ext: true) {
                        close(); billing.presentPaywall()
                    }
                case .none:
                    block(icon: "lock", label: "STASHING PAUSED", title: "Start your 7-day free trial.", cta: billing.plan?.trialUsed == true ? "Buy Lifetime · \(Billing.price)" : "Start free trial", ext: false) {
                        close(); billing.presentPaywall()
                    }
                case .lifetime:
                    EmptyView()
                }
            }
        }
    }

    private func strip(icon: String, text: String, lime: Bool) -> some View {
        HStack(spacing: 10) {
            Icon(name: icon, size: 14, color: lime ? Palette.ink : Palette.accent)
            Text(text).font(12).foregroundColor(lime ? Palette.ink : .white).lineLimit(1)
            Spacer(minLength: 4)
            Button("Manage") { close(); Windows.shared.showSettings(section: .account, from: .popover) }
                .buttonStyle(.plain).font(12, .medium).foregroundColor(lime ? Palette.ink : Palette.accent).underline()
        }
        .padding(.horizontal, 14).padding(.vertical, 10)
        .background(lime ? Palette.accent : Palette.graphite)
    }

    private func block(icon: String, label: String, title: String, cta: String, ext: Bool, action: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) { Icon(name: icon, size: 12, color: Palette.accent); Text(label).font(12).foregroundColor(Palette.accent) }
            Text(title).heading(20).foregroundColor(.white)
            Text("Your links below still open and search as usual.").font(12).foregroundColor(Palette.mutedOnDark)
            Button(action: action) {
                HStack(spacing: 8) { Text(cta); if ext { Icon(name: "external-link", size: 14, color: Palette.ink) } }
            }
            .buttonStyle(PrimaryButtonStyle(height: 40, fullWidth: true))
        }
        .padding(18)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Palette.charcoal)
    }
}

/// Top of the Library window.
struct CanvasPlanBanner: View {
    @ObservedObject private var billing = Billing.shared
    @ObservedObject private var store = Store.shared

    var body: some View {
        if store.isSignedIn, billing.billingOn {
            if billing.graceExpired {
                dark(icon: "wifi-off", title: "Couldn’t check your plan for 14 days.", sub: "Your links are read-only until Stashbar can connect.", cta: "Check again", ext: false) {
                    Task { await billing.refresh() }
                }
            } else {
                switch billing.state {
                case .trial:
                    HStack(spacing: 12) {
                        Icon(name: billing.daysLeft <= 1 ? "bell" : "clock", size: 15, color: Palette.ink)
                        Text(billing.daysLeft <= 1
                             ? "Your free trial ends tomorrow. Lifetime (\(Billing.price)) is charged on \(billing.trialEndText)."
                             : "\(billing.daysLeft) days left in your free trial. Lifetime (\(Billing.price)) is charged on \(billing.trialEndText).")
                            .font(13).foregroundColor(Palette.ink)
                        Spacer()
                        Button("Manage trial") { Windows.shared.showSettings(section: .account, from: .links) }
                            .buttonStyle(DarkButtonStyle(height: 32))
                    }
                    .padding(.horizontal, 16).padding(.vertical, 12)
                    .background(RoundedRectangle(cornerRadius: Radius.control).fill(Palette.accent))
                    .padding(.horizontal, 24).padding(.top, 36).padding(.bottom, -20)
                case .paymentFailed:
                    dark(icon: "credit-card", title: "We couldn’t charge your card for Lifetime.", sub: "Your links are read-only until the payment goes through.", cta: "Update card", ext: true) {
                        Task { await billing.openPortal() }
                    }
                case .expired, .refunded, .none:
                    dark(icon: "hourglass", title: billing.state == .none ? "Stashing is paused." : "Your free trial has ended.",
                         sub: billing.state == .none ? "Start your 7-day free trial to keep stashing." : "Links are read-only. Buy Lifetime once to keep stashing.",
                         cta: billing.state == .none && billing.plan?.trialUsed != true ? "Start free trial" : "Buy Lifetime · \(Billing.price)", ext: billing.state != .none) {
                        billing.presentPaywall()
                    }
                case .trialCancelled, .lifetime:
                    EmptyView()
                }
            }
        }
    }

    private func dark(icon: String, title: String, sub: String, cta: String, ext: Bool, action: @escaping () -> Void) -> some View {
        HStack(spacing: 12) {
            Icon(name: icon, size: 15, color: .white)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(13, .medium).foregroundColor(.white)
                Text(sub).font(12).foregroundColor(Palette.mutedOnDark)
            }
            Spacer()
            Button(action: action) {
                HStack(spacing: 6) { Text(cta); if ext { Icon(name: "external-link", size: 13, color: Palette.ink) } }
            }
            .buttonStyle(PrimaryButtonStyle(height: 36))
        }
        .padding(.horizontal, 16).padding(.vertical, 12)
        .background(RoundedRectangle(cornerRadius: Radius.control).fill(Palette.charcoal))
        .padding(.horizontal, 24).padding(.top, 36).padding(.bottom, -20)
    }
}

// MARK: Settings → Account plan card

struct PlanCard: View {
    @ObservedObject private var billing = Billing.shared

    var body: some View {
        if billing.billingOn {
            if billing.offline && !billing.graceExpired {
                soft(icon: "cloud-off", title: "Couldn’t check your plan", badge: "Offline",
                     text: "Using your saved plan: \(planName), checked \(RelativeTime.long(billing.plan?.checkedAt)). Stashbar keeps working offline for up to 14 days.") {
                    Button { Task { await billing.refresh() } } label: { HStack(spacing: 8) { Icon(name: "refresh-cw", size: 15); Text("Check again") } }
                        .buttonStyle(OutlineButtonStyle(height: 36))
                }
            } else {
                switch billing.state {
                case .trial: trialCard
                case .trialCancelled:
                    soft(icon: "info", title: "Trial cancelled", badge: "No charge",
                         text: "Everything stays unlocked until \(billing.trialEndText). After that, stashing pauses and your links stay readable.") {
                        Button("Resume trial") { Task { await billing.openPortal() } }.buttonStyle(PrimaryButtonStyle(height: 36))
                    }
                case .lifetime:
                    HStack(spacing: 16) {
                        BillingTile(icon: "circle-check", accent: true, size: 40)
                        VStack(alignment: .leading, spacing: 4) {
                            HStack(spacing: 8) { Text("Lifetime").font(14, .medium).foregroundColor(Tok.text); pill("Active", lime: true) }
                            Text(billing.plan?.paidAt == nil ? "Yours for good, on every Mac you sign in to" : "Paid \(billing.paidText) · \(billing.amountText)")
                                .font(12).foregroundColor(Tok.muted)
                        }
                        Spacer()
                        Button { Task { await billing.openPortal() } } label: { HStack(spacing: 8) { Icon(name: "receipt", size: 15); Text("View receipt") } }
                            .buttonStyle(OutlineButtonStyle(height: 36))
                    }
                    .padding(.horizontal, 22).padding(.vertical, 18)
                    .overlay(RoundedRectangle(cornerRadius: Radius.card).strokeBorder(Tok.line, lineWidth: 1))
                case .paymentFailed:
                    soft(icon: "credit-card", title: "Payment failed", badge: "Stashing paused",
                         text: "We couldn’t charge \(Billing.price) for Lifetime. Update your card and we’ll try again.") {
                        Button { Task { await billing.openPortal() } } label: { HStack(spacing: 8) { Text("Update card"); Icon(name: "external-link", size: 13, color: Palette.ink) } }
                            .buttonStyle(PrimaryButtonStyle(height: 36))
                    }
                case .refunded:
                    soft(icon: "rotate-ccw", title: "Lifetime refunded", badge: "Refunded",
                         text: "\(billing.amountText) went back to your card\(billing.plan?.refundedAt.map { " on " + Billing.day.string(from: $0) } ?? ""). Stashing is paused; your links stay readable.") {
                        Button { billing.presentPaywall() } label: { HStack(spacing: 8) { Icon(name: "external-link", size: 13, color: Palette.ink); Text("Buy Lifetime") } }
                            .buttonStyle(PrimaryButtonStyle(height: 36))
                    }
                case .expired:
                    soft(icon: "hourglass", title: "Trial ended", badge: "Stashing paused",
                         text: "Nothing was charged. Buy Lifetime once to keep stashing; your links stay readable.") {
                        Button { billing.presentPaywall() } label: { HStack(spacing: 8) { Icon(name: "external-link", size: 13, color: Palette.ink); Text("Buy Lifetime") } }
                            .buttonStyle(PrimaryButtonStyle(height: 36))
                    }
                case .none:
                    soft(icon: "lock", title: "No plan yet", badge: "Stashing paused",
                         text: billing.plan?.trialUsed == true ? "Buy Lifetime once to keep stashing." : "Start your 7-day free trial. You pay $0 today.") {
                        Button(billing.plan?.trialUsed == true ? "Buy Lifetime" : "Start free trial") { billing.presentPaywall() }
                            .buttonStyle(PrimaryButtonStyle(height: 36))
                    }
                }
            }
        }
    }

    private var planName: String {
        switch billing.state {
        case .lifetime: return "Lifetime"
        case .trial, .trialCancelled: return "Free trial"
        default: return "No plan"
        }
    }

    private var trialCard: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top, spacing: 16) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        Icon(name: "clock", size: 13, color: Palette.accent)
                        Text("FREE TRIAL · \(billing.daysLeft) DAY\(billing.daysLeft == 1 ? "" : "S") LEFT").font(12).foregroundColor(Palette.accent)
                    }
                    Text("Lifetime starts on \(billing.trialEndText).").heading(22).foregroundColor(.white)
                }
                Spacer()
                Button { Task { await billing.openPortal() } } label: {
                    HStack(spacing: 6) { Text("Manage on Polar"); Icon(name: "external-link", size: 13, color: Palette.ink) }
                }
                .buttonStyle(PrimaryButtonStyle(height: 42))
            }
            GeometryReader { g in
                ZStack(alignment: .leading) {
                    Capsule().fill(Palette.graphite)
                    Capsule().fill(Palette.accent).frame(width: g.size.width * CGFloat(max(0, min(7, 7 - billing.daysLeft))) / 7)
                }
            }
            .frame(height: 6)
            HStack {
                Text("\(Billing.price) on \(billing.trialEndText)").font(12).foregroundColor(Palette.mutedOnDark)
                Spacer()
                Button("Cancel trial") { Task { await billing.openPortal() } }.buttonStyle(.plain).font(12).foregroundColor(.white).underline()
            }
        }
        .padding(22)
        .background(RoundedRectangle(cornerRadius: Radius.card).fill(Palette.charcoal))
    }

    private func pill(_ t: String, lime: Bool = false) -> some View {
        Text(t).font(11, .medium).foregroundColor(lime ? Palette.ink : Tok.text)
            .padding(.horizontal, 8).frame(height: 22)
            .background(RoundedRectangle(cornerRadius: Radius.small).fill(lime ? Palette.accent : Tok.bg))
    }

    private func soft<B: View>(icon: String, title: String, badge b: String, text: String, @ViewBuilder button: () -> B) -> some View {
        HStack(spacing: 16) {
            BillingTile(icon: icon, size: 40)
                .background(RoundedRectangle(cornerRadius: Radius.control).fill(Tok.bg))
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) { Text(title).font(14, .medium).foregroundColor(Tok.text); pill(b) }
                Text(text).font(12).foregroundColor(Tok.muted).fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 12)
            button()
        }
        .padding(.horizontal, 22).padding(.vertical, 18)
        .background(RoundedRectangle(cornerRadius: Radius.card).fill(Tok.surface))
    }
}
