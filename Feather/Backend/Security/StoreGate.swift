//
//  StoreGate.swift
//  AppMaster
//
//  Locks the store: it only opens on a device whose UDID is registered on the platform with an
//  active subscription.
//
//  First launch: animated intro -> "one step left" -> Safari installs a configuration profile
//  (it only reads the UDID, nothing stays on the device) -> the platform checks the UDID ->
//  the store opens. After that the store stays open. v59: the subscription is re-checked ONCE at
//  every cold launch and then at most every 20 minutes while the store is used (never in a loop);
//  if the subscriber is no longer in the dashboard / is disabled, the store locks with
//  "انتهى اشتراكك، تواصل مع الدعم".
//
//  Platform side: Supabase Edge Function `store-gate` + table `gate_sessions`.
//

import SwiftUI
import UIKit

@MainActor
final class StoreGate: ObservableObject {
	static let shared = StoreGate()

	enum State: Equatable {
		/// first launch, nothing verified yet: the animated intro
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
		case revoked         // was subscribed, but is no longer in the dashboard
		case network         // could not reach the platform
	}

	// MARK: Keys
	nonisolated static let referralKey = "AppMaster.gate.referral"
	private nonisolated static let _sessionKey = "AppMaster.gate.session"
	private static let _verifiedAtKey = "AppMaster.gate.verifiedAt"
	private static let _pointsKey = "AppMaster.gate.points"
	private static let _nameKey = "AppMaster.gate.name"
	private static let _planKey = "AppMaster.gate.plan"
	private static let _udidKey = "AppMaster.gate.udid"
	private static let _deviceKey = "AppMaster.gate.device"
	nonisolated static let profileNameKey = "AppMaster.profileName"

	private static let _endpoint = "https://seemtaruyoixqdfdqwfv.supabase.co/functions/v1/store-gate"
	/// The subscription website (the same one subscribers use): it installs the profile that reads
	/// the UDID and then sends the person back to the store (appmaster://verified).
	private static let _site = "https://appmaster.app"
	/// how long the store keeps opening when the platform can't be reached
	private static let _offlineGrace: TimeInterval = 72 * 3600
	/// while the store is open the platform is asked again only after this long (plus once per cold launch)
	private static let _recheckInterval: TimeInterval = 20 * 60

	// MARK: Published
	@Published private(set) var state: State
	@Published private(set) var problem: Problem?
	@Published private(set) var isChecking = false
	@Published private(set) var referralCode: String
	@Published private(set) var points: Int
	/// the subscriber's name / plan as they are in the dashboard (cached for offline use)
	@Published private(set) var subscriberName: String
	@Published private(set) var planName: String
	@Published private(set) var udid: String
	@Published private(set) var deviceName: String

	private var _didOpenSafari = false
	private var _launchChecked = false

	/// the lock screen for a subscription that ended / was removed
	var isExpired: Bool { problem == .inactive || problem == .revoked }

	private init() {
		let defaults = UserDefaults.standard
		let verified = defaults.object(forKey: Self._verifiedAtKey) != nil
		state = verified ? .allowed : .onboarding
		referralCode = defaults.string(forKey: Self.referralKey) ?? ""
		points = defaults.integer(forKey: Self._pointsKey)
		subscriberName = defaults.string(forKey: Self._nameKey) ?? ""
		planName = defaults.string(forKey: Self._planKey) ?? ""
		udid = defaults.string(forKey: Self._udidKey) ?? ""
		deviceName = defaults.string(forKey: Self._deviceKey) ?? ""
	}

	var isAllowed: Bool { state == .allowed }

	/// The session id the platform knows this device by (nil before the first verification).
	nonisolated static var sessionID: String? {
		let value = UserDefaults.standard.string(forKey: _sessionKey)
		return (value?.count == 32) ? value : nil
	}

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
			// smart re-check: once per cold launch, then only when the last answer is older than 20 minutes
			let last = (UserDefaults.standard.object(forKey: Self._verifiedAtKey) as? Date) ?? .distantPast
			let due = !_launchChecked || Date().timeIntervalSince(last) > Self._recheckInterval
			_launchChecked = true
			if due { Task { await check(silent: true) } }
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
			// the name / plan from the dashboard (shown in Profile)
			subscriberName = info.name
			planName = info.plan
			defaults.set(info.name, forKey: Self._nameKey)
			defaults.set(info.plan, forKey: Self._planKey)
			if !info.udid.isEmpty {
				udid = info.udid
				deviceName = info.device
				defaults.set(info.udid, forKey: Self._udidKey)
				defaults.set(info.device, forKey: Self._deviceKey)
			}
			if (defaults.string(forKey: Self.profileNameKey) ?? "").isEmpty, !info.name.isEmpty {
				defaults.set(info.name, forKey: Self.profileNameKey)
			}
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
			case .noSubscription, .inactive, .revoked:
				if state == .allowed { _lock(reason) } else { problem = reason }
			}
		}
	}

	/// Subscription ended / was removed: the store locks again on the "one step left" screen.
	private func _lock(_ reason: Problem) {
		UserDefaults.standard.removeObject(forKey: Self._verifiedAtKey)
		// it was subscribed before: "not registered" means it was removed from the dashboard
		let mapped: Problem = (reason == .noSubscription) ? .revoked : reason
		problem = mapped
		state = .activation
	}

	// MARK: Certificate files
	enum CertificateError: Error { case missing, failed }

	/// The subscriber's own certificate files, written to a temporary folder for the share sheet.
	func certificateFiles() async throws -> [URL] {
		guard let url = URL(string: Self._endpoint), let session = Self.sessionID else { throw CertificateError.failed }
		var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
		request.httpMethod = "POST"
		request.setValue("application/json", forHTTPHeaderField: "Content-Type")
		request.httpBody = try? JSONSerialization.data(withJSONObject: ["action": "certificate", "session": session])

		guard
			let (data, _) = try? await URLSession.shared.data(for: request),
			let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
		else { throw CertificateError.failed }
		guard (json["ok"] as? Bool) == true else {
			throw (json["reason"] as? String) == "no_certificate" ? CertificateError.missing : CertificateError.failed
		}
		guard
			let p12 = (json["p12"] as? String).flatMap({ Data(base64Encoded: $0) }),
			let profile = (json["mobileprovision"] as? String).flatMap({ Data(base64Encoded: $0) })
		else { throw CertificateError.failed }

		let folder = FileManager.default.temporaryDirectory.appendingPathComponent("certificate", isDirectory: true)
		try? FileManager.default.removeItem(at: folder)
		try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

		var files = [
			folder.appendingPathComponent("certificate.p12"),
			folder.appendingPathComponent("profile.mobileprovision"),
		]
		try p12.write(to: files[0])
		try profile.write(to: files[1])
		if let password = json["password"] as? String, !password.isEmpty {
			files.append(folder.appendingPathComponent("password.txt"))
			try Data(password.utf8).write(to: files[2])
		}
		return files
	}

	// MARK: Network
	private struct _Info { let referral: String; let points: Int; let name: String; let plan: String; let udid: String; let device: String }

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
			let name = ((json["name"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
			let plan = ((json["plan"] as? String) ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
			let udid = (json["udid"] as? String) ?? ""
			let device = (json["device_name"] as? String) ?? ""
			return .success(_Info(referral: code, points: points, name: name, plan: plan, udid: udid, device: device))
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
