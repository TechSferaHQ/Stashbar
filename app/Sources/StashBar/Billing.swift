import AppKit
import Foundation

/// Plan states reported by /api/billing/status (see api/_lib/billing.js).
enum PlanState: String, Codable {
    case none
    case trial
    case trialCancelled = "trial_cancelled"
    case lifetime
    case paymentFailed = "payment_failed"
    case expired
    case refunded
}

struct Plan: Codable, Equatable {
    var billingOn: Bool
    var state: PlanState
    var trialUsed: Bool
    var trialEndsAt: Date?
    var paidAt: Date?
    var amount: Double?
    var currency: String?
    var refundedAt: Date?
    var checkedAt: Date
}

/// Billing windows that can be shown on their own (outside onboarding).
enum BillingScreen: Equatable {
    case startTrial, buyLifetime, trialEnded, cardDeclined, connect, lifetimeUnlocked, paymentWentThrough
}

enum BillingError: LocalizedError {
    case offline, notSignedIn, off, unavailable(String)
    var errorDescription: String? {
        switch self {
        case .offline: return "Can’t reach Stashbar right now. Check your connection."
        case .notSignedIn: return "Sign in again to continue."
        case .off: return "Payments aren’t switched on yet."
        case .unavailable: return "Polar didn’t respond. Nothing was charged — try again."
        }
    }
}

/// Trial + Lifetime state, cached on disk so the app keeps working offline for 14 days.
@MainActor
final class Billing: ObservableObject {
    static let shared = Billing()
    static let offlineGrace: TimeInterval = 14 * 86_400
    static let price = "$99.99"

    @Published private(set) var plan: Plan?
    @Published private(set) var offline = false
    @Published private(set) var checking = false
    @Published private(set) var checkoutURL: URL?

    private let fileURL = Storage.dir.appendingPathComponent("plan.json")

    private init() {
        plan = Storage.read(Plan.self, from: fileURL)
    }

    // MARK: Derived

    var billingOn: Bool { plan?.billingOn ?? false }

    /// Trial-cancelled turns into expired once its end date passes, even before the server says so.
    var state: PlanState {
        guard let p = plan else { return PlanState.none }
        if p.state == .trialCancelled, let end = p.trialEndsAt, end < Date() { return .expired }
        return p.state
    }

    var graceExpired: Bool {
        guard offline, let p = plan, p.billingOn else { return false }
        return Date().timeIntervalSince(p.checkedAt) > Self.offlineGrace
    }

    var isActive: Bool {
        switch state {
        case .trial, .trialCancelled, .lifetime: return true
        default: return false
        }
    }

    /// Stashing, adding and importing need a signed-in account and an active plan.
    /// Unknown (never checked) or billing switched off keeps everything unlocked.
    var canStash: Bool {
        guard Store.shared.isSignedIn else { return false }
        guard let p = plan, p.billingOn else { return true }
        if graceExpired { return false }
        return isActive
    }

    var daysLeft: Int {
        guard let end = plan?.trialEndsAt else { return 0 }
        return max(0, Int(ceil(end.timeIntervalSinceNow / 86_400)))
    }

    var trialEndText: String { Self.day.string(from: plan?.trialEndsAt ?? Date()) }
    var trialEndLong: String { Self.dayLong.string(from: plan?.trialEndsAt ?? Date()) }
    var paidText: String { Self.date.string(from: plan?.paidAt ?? Date()) }
    var amountText: String {
        guard let a = plan?.amount else { return Self.price }
        let cur = (plan?.currency ?? "USD").uppercased()
        return cur == "USD" ? String(format: "$%.2f", a) : String(format: "%.2f %@", a, cur)
    }

    /// The screen to show when someone tries to stash without an active plan.
    var paywall: BillingScreen {
        if graceExpired { return .connect }
        switch state {
        case .paymentFailed: return .cardDeclined
        case .expired: return .trialEnded
        case .refunded: return .buyLifetime
        default: return (plan?.trialUsed ?? false) ? .buyLifetime : .startTrial
        }
    }

    static let day: DateFormatter = { let f = DateFormatter(); f.dateFormat = "EEE d MMM"; return f }()
    static let dayLong: DateFormatter = { let f = DateFormatter(); f.dateFormat = "EEEE d MMMM"; return f }()
    static let date: DateFormatter = { let f = DateFormatter(); f.dateFormat = "d MMM yyyy"; return f }()

    // MARK: Server

    func refresh() async {
        guard Store.shared.isSignedIn else { reset(); return }
        checking = true
        defer { checking = false }
        do {
            let json = try await call("GET", "status")
            let old = plan
            let new = Self.decode(json)
            plan = new
            offline = false
            Storage.write(new, to: fileURL)
            announce(from: old, to: new)
        } catch BillingError.notSignedIn {
            offline = false
        } catch {
            // Offline or our server/Polar is down: keep the saved plan (14-day grace).
            offline = true
        }
    }

    /// Opens Polar's checkout in the browser. Returns false when the account already owns Lifetime.
    @discardableResult
    func startCheckout() async throws -> Bool {
        let json = try await call("POST", "checkout")
        if json["state"] as? String == "lifetime" { await refresh(); return false }
        guard let s = json["url"] as? String, let url = URL(string: s) else { throw BillingError.unavailable("no url") }
        checkoutURL = url
        NSWorkspace.shared.open(url)
        return true
    }

    func reopenCheckout() {
        if let url = checkoutURL { NSWorkspace.shared.open(url) }
    }

    /// Polar's customer portal: update card, cancel or resume the trial, receipts.
    func openPortal() async {
        do {
            let json = try await call("POST", "portal")
            guard let s = json["url"] as? String, let url = URL(string: s) else { throw BillingError.unavailable("no url") }
            NSWorkspace.shared.open(url)
        } catch {
            Store.shared.celebrate("Couldn’t open Polar — try again")
        }
    }

    /// Ends a running trial before the account is deleted, so nothing is ever charged.
    func cancelForDeletion() async {
        _ = try? await call("POST", "cancel")
    }

    func reset() {
        plan = nil
        offline = false
        checkoutURL = nil
        try? FileManager.default.removeItem(at: fileURL)
    }

    /// Shows the right window when stashing is blocked.
    func presentPaywall() {
        if !Store.shared.isSignedIn {
            Windows.shared.showOnboarding(startAtSignIn: true)
        } else {
            Windows.shared.showBilling(paywall)
        }
    }

    /// Polls until checkout finishes (trial started or Lifetime bought), up to ~10 minutes.
    func waitForCheckout() async -> Bool {
        for _ in 0..<200 {
            try? await Task.sleep(nanoseconds: 3_000_000_000)
            if Task.isCancelled { return false }
            await refresh()
            if isActive { return true }
        }
        return false
    }

    // MARK: Helpers

    /// One-time windows when the plan changes in the background (day 7 charge, card fixed, trial over).
    private func announce(from old: Plan?, to new: Plan) {
        guard let old, Prefs.shared.onboarded, old.state != new.state, new.billingOn else { return }
        switch (old.state, new.state) {
        case (.trial, .lifetime), (.trialCancelled, .lifetime): Windows.shared.showBilling(.lifetimeUnlocked)
        case (_, .lifetime): Windows.shared.showBilling(.paymentWentThrough)
        case (_, .paymentFailed): Windows.shared.showBilling(.cardDeclined)
        case (.trialCancelled, .expired), (.trial, .expired): Windows.shared.showBilling(.trialEnded)
        default: break
        }
    }

    private func call(_ method: String, _ path: String) async throws -> [String: Any] {
        let token: String
        do { token = try await AuthService.shared.validIDToken() }
        catch AuthError.network { throw BillingError.offline }
        catch { throw BillingError.notSignedIn }
        var req = URLRequest(url: Config.website.appendingPathComponent("api/billing/\(path)"))
        req.httpMethod = method
        req.timeoutInterval = 20
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if method == "POST" {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = Data("{}".utf8)
        }
        let data: Data
        let resp: URLResponse
        do { (data, resp) = try await URLSession.shared.data(for: req) } catch { throw BillingError.offline }
        let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        switch code {
        case 200..<300: return json
        case 401: throw BillingError.notSignedIn
        case 503: throw BillingError.off
        default: throw BillingError.unavailable(json["error"] as? String ?? "HTTP \(code)")
        }
    }

    private static let iso: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()
    private static let isoPlain = ISO8601DateFormatter()

    private static func when(_ v: Any?) -> Date? {
        guard let s = v as? String else { return nil }
        return iso.date(from: s) ?? isoPlain.date(from: s)
    }

    private static func decode(_ j: [String: Any]) -> Plan {
        Plan(billingOn: (j["billing"] as? String) == "on",
             state: PlanState(rawValue: j["state"] as? String ?? "none") ?? PlanState.none,
             trialUsed: j["trialUsed"] as? Bool ?? false,
             trialEndsAt: when(j["trialEndsAt"]),
             paidAt: when(j["paidAt"]),
             amount: (j["amount"] as? NSNumber)?.doubleValue,
             currency: j["currency"] as? String,
             refundedAt: when(j["refundedAt"]),
             checkedAt: Date())
    }
}
