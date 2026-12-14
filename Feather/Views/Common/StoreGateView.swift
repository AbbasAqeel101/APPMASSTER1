//
//  StoreGateView.swift
//  AppMaster
//
//  What the person sees while the store is locked (see StoreGate):
//  1) white welcome screen: "آمن" / "سريع" / "فوري" appear one after another, then "متابعة"
//  2) "تبقت خطوة واحدة لتفعيل اشتراكك" + "تحقق من الاشتراك" (opens Safari to install the profile)
//

import SwiftUI
import UIKit

struct StoreGateView: View {
	@ObservedObject var gate: StoreGate

	var body: some View {
		ZStack {
			Color.white.ignoresSafeArea()

			switch gate.state {
			case .onboarding:
				_WelcomePage(gate: gate)
					.transition(.opacity)
			default:
				_ActivationPage(gate: gate)
					.transition(.opacity)
			}
		}
		.animation(.easeInOut(duration: 0.35), value: gate.state)
		.environment(\.layoutDirection, .rightToLeft)
		.preferredColorScheme(.light)
	}
}

// MARK: - Shared bits
private struct _BlackButton: View {
	let title: String
	var isLoading = false
	let action: () -> Void

	var body: some View {
		Button(action: action) {
			ZStack {
				Text(verbatim: title)
					.font(.system(size: 18, weight: .bold))
					.opacity(isLoading ? 0 : 1)
				if isLoading {
					ProgressView().tint(.white)
				}
			}
			.foregroundStyle(.white)
			.frame(maxWidth: .infinity)
			.frame(height: 56)
			.background(Capsule().fill(Color.black))
		}
		.buttonStyle(.plain)
		.disabled(isLoading)
	}
}

private struct _Logo: View {
	var size: CGFloat = 84

	var body: some View {
		Group {
			if let icon = StoreBranding.appIcon {
				Image(uiImage: icon).resizable().scaledToFill()
			} else {
				Image(systemName: "shield.lefthalf.filled")
					.font(.system(size: size * 0.45, weight: .semibold))
					.foregroundStyle(.white)
					.frame(maxWidth: .infinity, maxHeight: .infinity)
					.background(Color.black)
			}
		}
		.frame(width: size, height: size)
		.clipShape(RoundedRectangle(cornerRadius: size * 0.23, style: .continuous))
		.shadow(color: .black.opacity(0.12), radius: 14, y: 6)
	}
}

// MARK: - 1) Welcome
private struct _WelcomePage: View {
	@ObservedObject var gate: StoreGate

	private struct Item: Identifiable {
		let id: Int
		let emoji: String
		let word: String
		let tint: Color
	}

	private let _items: [Item] = [
		Item(id: 0, emoji: "🛡️", word: "آمن", tint: Color(red: 0.90, green: 0.95, blue: 1.00)),
		Item(id: 1, emoji: "⚡️", word: "سريع", tint: Color(red: 1.00, green: 0.96, blue: 0.84)),
		Item(id: 2, emoji: "🚀", word: "فوري", tint: Color(red: 0.95, green: 0.91, blue: 1.00))
	]

	@State private var _shown = 0
	@State private var _logoShown = false

	var body: some View {
		VStack(spacing: 0) {
			Spacer(minLength: 24)

			_Logo()
				.scaleEffect(_logoShown ? 1 : 0.7)
				.opacity(_logoShown ? 1 : 0)

			Spacer(minLength: 36)

			VStack(spacing: 18) {
				ForEach(_items) { item in
					HStack(spacing: 18) {
						Text(verbatim: item.emoji)
							.font(.system(size: 40))
							.frame(width: 74, height: 74)
							.background(
								RoundedRectangle(cornerRadius: 22, style: .continuous).fill(item.tint)
							)
						Text(verbatim: item.word)
							.font(.system(size: 38, weight: .heavy))
							.foregroundStyle(Color.black)
						Spacer(minLength: 0)
					}
					.padding(.horizontal, 34)
					.opacity(_shown > item.id ? 1 : 0)
					.offset(y: _shown > item.id ? 0 : 22)
					.scaleEffect(_shown > item.id ? 1 : 0.96, anchor: .trailing)
				}
			}

			Spacer(minLength: 24)

			_BlackButton(title: "متابعة") {
				UIImpactFeedbackGenerator(style: .medium).impactOccurred()
				gate.continueFromWelcome()
			}
			.padding(.horizontal, 28)
			.padding(.bottom, 24)
			.opacity(_shown >= _items.count ? 1 : 0.0)
			.allowsHitTesting(_shown >= _items.count)
		}
		.task {
			withAnimation(.spring(response: 0.6, dampingFraction: 0.8)) { _logoShown = true }
			for index in 1...(_items.count) {
				try? await Task.sleep(nanoseconds: 650_000_000)
				withAnimation(.spring(response: 0.55, dampingFraction: 0.82)) { _shown = index }
				UIImpactFeedbackGenerator(style: .light).impactOccurred()
			}
		}
		.animation(.easeOut(duration: 0.4), value: _shown)
	}
}

// MARK: - 2) One step left
private struct _ActivationPage: View {
	@ObservedObject var gate: StoreGate

	private var _message: String? {
		switch gate.problem {
		case .noDevice?:
			return "لم يتم تثبيت ملف التعريف بعد. اضغط «تحقق من الاشتراك» وثبّته من الإعدادات."
		case .noSubscription?:
			return "هذا الجهاز غير مسجّل بعد. اضغط «إكمال الاشتراك» لإدخال كود التفعيل، أو تواصل معنا."
		case .inactive?:
			return "اشتراكك غير فعّال حاليًا. تواصل معنا لتجديده."
		case .network?:
			return "تعذّر الاتصال بالخادم. تأكد من الإنترنت وحاول مرة أخرى."
		case nil:
			return nil
		}
	}

	private var _canContact: Bool {
		gate.problem == .noSubscription || gate.problem == .inactive
	}

	var body: some View {
		VStack(spacing: 0) {
			Spacer(minLength: 24)

			ZStack {
				Circle()
					.fill(Color(red: 0.93, green: 0.95, blue: 1.0))
					.frame(width: 132, height: 132)
				Text(verbatim: "🔐")
					.font(.system(size: 62))
			}

			Text(verbatim: "تبقت خطوة واحدة لتفعيل اشتراكك")
				.font(.system(size: 28, weight: .heavy))
				.foregroundStyle(Color.black)
				.multilineTextAlignment(.center)
				.padding(.top, 28)
				.padding(.horizontal, 28)

			Text(verbatim: "سيتم فتح Safari لتثبيت ملف التعريف. ثبّته من الإعدادات ثم عُد إلى المتجر وسيفتح تلقائيًا.")
				.font(.system(size: 15))
				.foregroundStyle(Color.black.opacity(0.55))
				.multilineTextAlignment(.center)
				.lineSpacing(4)
				.padding(.top, 12)
				.padding(.horizontal, 36)

			if let message = _message {
				Text(verbatim: message)
					.font(.system(size: 14, weight: .semibold))
					.foregroundStyle(Color(red: 0.85, green: 0.25, blue: 0.2))
					.multilineTextAlignment(.center)
					.padding(.top, 18)
					.padding(.horizontal, 36)
					.transition(.opacity)
			}

			Spacer(minLength: 24)

			VStack(spacing: 12) {
				_BlackButton(title: "تحقق من الاشتراك", isLoading: gate.isChecking) {
					UIImpactFeedbackGenerator(style: .medium).impactOccurred()
					switch gate.problem {
					case .noSubscription?, .inactive?, .network?:
						// the device is already known: just ask the platform again
						Task { await gate.check(silent: false) }
					default:
						gate.startActivation()
					}
				}

				if gate.problem == .noDevice {
					Button {
						Task { await gate.check(silent: false) }
					} label: {
						Text(verbatim: "ثبّتُّ الملف، تحقق الآن")
							.font(.system(size: 15, weight: .semibold))
							.foregroundStyle(Color.black.opacity(0.7))
							.padding(.vertical, 6)
					}
					.buttonStyle(.plain)
				}

				if gate.problem == .noSubscription {
					Button {
						gate.openSubscriptionPage()
					} label: {
						Text(verbatim: "إكمال الاشتراك")
							.font(.system(size: 15, weight: .semibold))
							.foregroundStyle(Color.black.opacity(0.7))
							.padding(.vertical, 6)
					}
					.buttonStyle(.plain)
				}

				if _canContact, let url = URL(string: AppMasterConfig.supportURL) {
					Button {
						UIApplication.shared.open(url)
					} label: {
						Text(verbatim: "تواصل مع الدعم")
							.font(.system(size: 15, weight: .semibold))
							.foregroundStyle(Color.black.opacity(0.7))
							.padding(.vertical, 6)
					}
					.buttonStyle(.plain)
				}
			}
			.padding(.horizontal, 28)
			.padding(.bottom, 24)
		}
		.animation(.easeInOut(duration: 0.25), value: gate.problem)
	}
}
