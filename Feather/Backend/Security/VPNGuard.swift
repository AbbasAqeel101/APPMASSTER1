//
//  VPNGuard.swift
//  AppMaster
//
//  Blocks the whole store while a VPN / proxy is active (these are what link
//  sniffers use). A full-screen window above everything (sheets included) shows
//  the warning (an alert-style card: icon + warning sign, big title, small text) and
//  disappears when the VPN / proxy is turned off.
//

import SwiftUI
import UIKit
import CFNetwork
import NimbleViews

@MainActor
final class VPNGuard {
	static let shared = VPNGuard()

	private var _window: UIWindow?
	private var _timer: Timer?

	private init() {}

	func start() {
		guard _timer == nil else { return }
		_check()
		_timer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
			Task { @MainActor in self?._check() }
		}
		NotificationCenter.default.addObserver(
			forName: UIApplication.didBecomeActiveNotification,
			object: nil,
			queue: .main
		) { [weak self] _ in
			Task { @MainActor in self?._check() }
		}
	}

	private func _check() {
		if Self.isActive() {
			_show()
		} else {
			_hide()
		}
	}

	private func _show() {
		guard _window == nil else { return }
		guard let scene = UIApplication.shared.connectedScenes
			.compactMap({ $0 as? UIWindowScene })
			.first else { return }

		let window = UIWindow(windowScene: scene)
		window.windowLevel = .alert + 1
		let controller = UIHostingController(rootView: VPNBlockView())
		controller.view.backgroundColor = .clear
		window.backgroundColor = .clear
		window.rootViewController = controller
		window.makeKeyAndVisible()
		_window = window
	}

	private func _hide() {
		guard let window = _window else { return }
		window.isHidden = true
		_window = nil
	}

	/// True while a VPN tunnel or a proxy is in use.
	nonisolated static func isActive() -> Bool {
		// 1) tunnel interfaces that carry an IPv4 address (system utun interfaces have none)
		var list: UnsafeMutablePointer<ifaddrs>?
		if getifaddrs(&list) == 0 {
			defer { freeifaddrs(list) }
			var pointer = list
			while let item = pointer {
				let name = String(cString: item.pointee.ifa_name)
				let isTunnel = ["utun", "ppp", "ipsec", "tap", "tun"].contains { name.hasPrefix($0) }
				if isTunnel,
				   item.pointee.ifa_flags & UInt32(IFF_UP) != 0,
				   let address = item.pointee.ifa_addr,
				   address.pointee.sa_family == UInt8(AF_INET) {
					return true
				}
				pointer = item.pointee.ifa_next
			}
		}

		guard let settings = CFNetworkCopySystemProxySettings()?.takeRetainedValue() as? [String: Any] else {
			return false
		}

		// 2) VPN interfaces listed by the system network settings
		if let scoped = settings["__SCOPED__"] as? [String: Any] {
			for key in scoped.keys {
				let value = key.lowercased()
				if value.contains("tap") || value.contains("tun") || value.contains("ppp") || value.contains("ipsec") {
					return true
				}
			}
		}

		// 3) a proxy (manual or automatic)
		for key in ["HTTPEnable", "HTTPSEnable", "SOCKSEnable", "ProxyAutoConfigEnable"] {
			if (settings[key] as? NSNumber)?.boolValue == true { return true }
		}
		return false
	}
}

struct VPNBlockView: View {
	private var _isArabic: Bool {
		(Bundle.main.preferredLocalizations.first ?? "en").hasPrefix("ar")
	}

	private var _title: String { _isArabic ? "تحذير" : "Warning" }

	private var _message: String {
		_isArabic
			? "يبدو ان هناك VPN يعمل اثناء تصفحك مما يؤثر على وظائف التطبيق ، الرجاء إيقافه وإعادة فتح المتجر"
			: "A VPN seems to be running while you browse, which affects how the app works. Please turn it off and reopen the store."
	}

	/// The store's own icon (falls back to a shield when it can't be read)
	private var _appIcon: UIImage? { StoreBranding.appIcon }

	var body: some View {
		ZStack {
			// dims and blurs the store behind (still blocks every touch, the window is above everything)
			Color.black.opacity(0.55).ignoresSafeArea()

			VStack(spacing: 14) {
				ZStack(alignment: .bottomTrailing) {
					Group {
						if let icon = _appIcon {
							Image(uiImage: icon)
								.resizable()
								.scaledToFill()
						} else {
							Image(systemName: "shield.lefthalf.filled")
								.font(.system(size: 38, weight: .semibold))
								.foregroundStyle(.white)
								.frame(maxWidth: .infinity, maxHeight: .infinity)
								.background(Color(white: 0.2))
						}
					}
					.frame(width: 68, height: 68)
					.clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))

					Image(systemName: "exclamationmark.triangle.fill")
						.font(.system(size: 24, weight: .bold))
						.symbolRenderingMode(.palette)
						.foregroundStyle(.black, Color.yellow)
						.padding(3)
						.background(Circle().fill(Color(white: 0.12)))
						.offset(x: 8, y: 8)
				}
				.padding(.top, 4)

				Text(verbatim: _title)
					.font(.system(size: 24, weight: .bold))
					.foregroundStyle(.white)

				Text(verbatim: _message)
					.font(.system(size: 14))
					.foregroundStyle(.white.opacity(0.7))
					.multilineTextAlignment(.center)
					.lineSpacing(3)
					.fixedSize(horizontal: false, vertical: true)
			}
			.padding(.horizontal, 26)
			.padding(.vertical, 26)
			.frame(maxWidth: 320)
			.background(
				RoundedRectangle(cornerRadius: 28, style: .continuous)
					.fill(Color(white: 0.11))
					.overlay(
						RoundedRectangle(cornerRadius: 28, style: .continuous)
							.strokeBorder(Color.white.opacity(0.08), lineWidth: 1)
					)
			)
			.shadow(color: .black.opacity(0.5), radius: 30, y: 10)
			.padding(.horizontal, 30)
		}
		.environment(\.layoutDirection, _isArabic ? .rightToLeft : .leftToRight)
		.preferredColorScheme(.dark)
	}
}
