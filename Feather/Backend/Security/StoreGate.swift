//
//  StoreGate.swift
//  AppMaster
//
//  Locks the store: it only opens on a device whose UDID is registered on the platform with an
//  active subscription.
//
//  First launch: welcome screen -> "one step left" -> Safari installs a configuration profile
//  (it only reads the UDID, nothing stays on the device) -> the platform checks the UDID ->
//  the store opens. After that the store stays open, and the subscription is re-checked in
//  the background on every launch (an expired / disabled subscription locks it again).
//
//  Platform side: Supabase Edge Function `store-gate` + table `gate_sessions`.
//

import SwiftUI
import UIKit

@MainActor
final class StoreGate: ObservableObject {
	static let shared = StoreGate()

	enum State: Equatable {
		/// first launch, nothing verified yet: the welcome screens
		case onboarding
		/// the "one step left" screen (profile not installed yet / waiting for the person)
		case activation
		/// the store opens
		case allowed
	}

	enum Problem: Error, Equatable {
		case noDevice        // the profile was not installed (yet)
		case noSubscription  // UDID is not registered on the platform
		case inactive        // registered, but the subscription is not active
		case network         // could not reach the platform
	}

	// MARK: Keys
	nonisolated static let referralKey = "AppMaster.gate.referral"
	private static let _sessionKey = "AppMaster.gate.session"
	private static let _verifiedAtKey = "AppMaster.gate.verifiedAt"
	private static let _pointsKey = "AppMaster.gate.points"

	private static let _endpoint = "https://seemtaruyoixqdfdqwfv.supabase.co/functions/v1/store-gate"
	/// The subscription website (the same one subscribers use): it installs the profile that reads
	/// the UDID and then sends the person back to the store (appmaster://verified).
	private static let _site = "https://appmaster.app"
	/// how long the store keeps opening when the platform can't be reached
	private static let _offlineGrace: TimeInterval = 72 * 3600

	// MARK: Published
	@Published private(set) var state: State
	@Published private(set) var problem: Problem?
	@Published private(set) var isChecking = false
	@Published private(set) var referralCode: String
	@Published private(set) var points: Int

	private var _didOpenSafari = false

	private init() {
		let defaults = UserDefaults.standard
		let verified = defaults.object(forKey: Self._verifiedAtKey) != nil
		state = verified ? .allowed : .onboarding
		referralCode = defaults.string(forKey: Self.referralKey) ?? ""
		points = defaults.integer(forKey: Self._pointsKey)
	}

	var isAllowed: Bool { state == .allowed }

	// MARK: Session
	private var _session: String {
		let defaults = UserDefaults.standard
		if let existing = defaults.string(forKey: Self._sessionKey), existing.count == 32 { return existing }
		let created = (0..<2).map { _ in String(format: "%016llx", UInt64.random(in: UInt64.min...UInt64.max)) }.joined()
		defaults.set(created, forKey: Self._sessionKey)
		return created
	}

	// MARK: Flow
	func continueFromWelcome() {
		problem = nil
		state = .activation
	}

	/// "تحقق من الاشتراك": opens Safari on the subscription website's profile (UDID), exactly like a new
	/// subscriber does. After the profile is installed the website sends the person back to the store.
	func startActivation() {
		problem = nil
		guard let url = URL(string: "\(Self._site)/enroll?from=store&session=\(_session)") else { return }
		_didOpenSafari = true
		UIApplication.shared.open(url)
	}

	/// The device is known but not subscribed yet: the website's activation page (code, name, phone...).
	func openSubscriptionPage() {
		guard let url = URL(string: "\(Self._site)/login.html?session=\(_session)") else { return }
		_didOpenSafari = true
		UIApplication.shared.open(url)
	}

	/// The person came back to the store (or tapped "I installed it, check now")
	func appBecameActive() {
		guard state != .allowed else {
			Task { await check(silent: true) }
			return
		}
		guard _didOpenSafari || state == .activation else { return }
		Task { await check(silent: false) }
	}

	func handleVerifiedURL() {
		Task { await check(silent: false) }
	}

	/// Asks the platform. `silent` = the store is already open, so nothing is shown unless it must lock.
	func check(silent: Bool) async {
		guard !isChecking else { return }
		isChecking = true
		defer { isChecking = false }

		let defaults = UserDefaults.standard
		let hasSession = defaults.string(forKey: Self._sessionKey) != nil
		guard hasSession else {
			if !silent { problem = .noDevice }
			return
		}

		let result = await _request()
		switch result {
		case .success(let info):
			defaults.set(Date(), forKey: Self._verifiedAtKey)
			if !info.referral.isEmpty {
				defaults.set(info.referral, forKey: Self.referralKey)
				referralCode = info.referral
			}
			defaults.set(info.points, forKey: Self._pointsKey)
			points = info.points
			problem = nil
			state = .allowed

		case .failure(let reason):
			switch reason {
			case .network:
				// offline: a store that was verified recently keeps opening
				if
					silent || state == .allowed,
					let last = defaults.object(forKey: Self._verifiedAtKey) as? Date,
					Date().timeIntervalSince(last) < Self._offlineGrace
				{
					return
				}
				if state == .allowed {
					_lock(.network)
				} else if !silent {
					problem = .network
				}
			case .noDevice:
				if state == .allowed { _lock(.noDevice) } else if !silent { problem = .noDevice }
			case .noSubscription, .inactive:
				if state == .allowed { _lock(reason) } else { problem = reason }
			}
		}
	}

	/// Subscription ended / was removed: the store locks again on the "one step left" screen.
	private func _lock(_ reason: Problem) {
		UserDefaults.standard.removeObject(forKey: Self._verifiedAtKey)
		problem = reason
		state = .activation
	}

	// MARK: Network
	private struct _Info { let referral: String; let points: Int }

	private func _request() async -> Result<_Info, Problem> {
		guard let url = URL(string: Self._endpoint) else { return .failure(.network) }
		var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
		request.httpMethod = "POST"
		request.setValue("application/json", forHTTPHeaderField: "Content-Type")
		request.httpBody = try? JSONSerialization.data(withJSONObject: ["action": "check", "session": _session])

		guard
			let (data, response) = try? await URLSession.shared.data(for: request),
			let status = (response as? HTTPURLResponse)?.statusCode,
			status == 200,
			let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
		else {
			return .failure(.network)
		}

		if (json["ok"] as? Bool) == true {
			let code = (json["referral_code"] as? String) ?? ""
			let points = (json["points"] as? Int) ?? Int((json["points"] as? Double) ?? 0)
			return .success(_Info(referral: code, points: points))
		}

		switch json["reason"] as? String {
		case "no_device": return .failure(.noDevice)
		case "inactive": return .failure(.inactive)
		default: return .failure(.noSubscription)
		}
	}
}

// MARK: - Branding helper
enum StoreBranding {
	/// The store's own icon, read from its Info.plist (nil when it can't be found)
	static var appIcon: UIImage? {
		guard
			let icons = Bundle.main.infoDictionary?["CFBundleIcons"] as? [String: Any],
			let primary = icons["CFBundlePrimaryIcon"] as? [String: Any],
			let files = primary["CFBundleIconFiles"] as? [String],
			let name = files.last
		else { return nil }
		return UIImage(named: name)
	}
}
