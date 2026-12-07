import Combine
import CoreDomain
import Foundation
import StoreKit

/// Pro entitlement, derived from StoreKit and cached in UserDefaults.
///
/// The cache is what the UI reads at launch so Pro surfaces don't flicker off
/// while StoreKit is consulted — it is never the authority. `refreshEntitlements`
/// re-derives from `Transaction.currentEntitlements` on every start, which is what
/// picks up a refund, and a purchase made on another device, without the user
/// having to open the paywall and without trusting a flag that anything with
/// filesystem access could flip.
public final class EntitlementRepositoryImpl: EntitlementRepository, @unchecked Sendable {

    /// The App Store Connect product ID. Same string as the Play Console one.
    public static let productID = "ioniq_telemetry_pro"

    private let defaults = UserDefaults.standard
    private let isProKey = "entitlement_isPro"
    private let tokenKey = "entitlement_token"
    private let lock = NSLock()
    private let _isPro: CurrentValueSubject<Bool, Never>
    private var updateListener: Task<Void, Never>?

    public var isPro: AnyPublisher<Bool, Never> { _isPro.eraseToAnyPublisher() }

    public init() {
        _isPro = CurrentValueSubject(defaults.bool(forKey: isProKey))
        // Keep entitlement changes flowing even when the user never opens the
        // paywall. Purchases, refunds, and approvals can arrive after launch.
        updateListener = Task { [weak self] in
            for await result in Transaction.updates {
                guard let self else { return }
                guard case .verified(let transaction) = result else { continue }
                guard transaction.productID == Self.productID else { continue }
                let now = Date()
                let active = transaction.revocationDate == nil &&
                    (transaction.expirationDate == nil || transaction.expirationDate! > now)
                if active {
                    await self.setPro(true, token: String(transaction.id))
                } else {
                    _ = await self.refreshEntitlements()
                }
                await transaction.finish()
            }
        }
    }

    deinit { updateListener?.cancel() }

    public func setPro(_ isPro: Bool, token: String?) async {
        lock.withLock {
            defaults.set(isPro, forKey: isProKey)
            if let token {
                defaults.set(token, forKey: tokenKey)
            } else if !isPro {
                defaults.removeObject(forKey: tokenKey)
            }
            _isPro.value = isPro
        }
    }

    /// Recomputes Pro from what StoreKit currently considers active.
    ///
    /// `currentEntitlements` is served from the on-device transaction store, so this
    /// is correct offline; unverified transactions are skipped rather than trusted,
    /// and a cached UserDefaults flag is never preserved when StoreKit confirms no
    /// verified active entitlement exists.
    @discardableResult
    public func refreshEntitlements() async -> Bool {
        var entitled = false
        let now = Date()
        for await result in Transaction.currentEntitlements {
            guard case .verified(let transaction) = result else { continue }
            let active = transaction.revocationDate == nil &&
                (transaction.expirationDate == nil || transaction.expirationDate! > now)
            if transaction.productID == Self.productID, active {
                entitled = true
            }
        }

        if !entitled,
           let result = await Transaction.latest(for: Self.productID),
           case .verified(let transaction) = result {
            let active = transaction.revocationDate == nil &&
                (transaction.expirationDate == nil || transaction.expirationDate! > now)
            entitled = active
        }

        await setPro(entitled, token: nil)
        return entitled
    }
}
