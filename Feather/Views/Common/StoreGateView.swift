//
//  StoreGateView.swift
//  AppMaster
//
//  What the person sees while the store is locked (see StoreGate):
//  1) the animated intro (آمن · سريع · فوري) on white, then straight to step 2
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
				StoreIntroView { gate.continueFromWelcome() }
					.ignoresSafeArea()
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

// MARK: - 2) One step left / subscription ended
private struct _ActivationPage: View {
	@ObservedObject var gate: StoreGate

	private var _message: String? {
		switch gate.problem {
		case .noDevice?:
			return "لم يتم تثبيت ملف التعريف بعد. اضغط «تحقق من الاشتراك» وثبّته من الإعدادات."
		case .noSubscription?:
			return "هذا الجهاز غير مسجّل بعد. اضغط «إكمال الاشتراك» لإدخال كود التفعيل، أو تواصل معنا."
		case .network?:
			return "تعذّر الاتصال بالخادم. تأكد من الإنترنت وحاول مرة أخرى."
		case .inactive?, .revoked?, nil:
			return nil
		}
	}

	private var _canContact: Bool {
		gate.problem == .noSubscription || gate.isExpired
	}

	private func _openSupport() {
		if let url = URL(string: AppMasterConfig.supportURL) { UIApplication.shared.open(url) }
	}

	var body: some View {
		VStack(spacing: 0) {
			Spacer(minLength: 24)

			ZStack {
				Circle()
					.fill(gate.isExpired ? Color(red: 1.0, green: 0.94, blue: 0.93) : Color(red: 0.93, green: 0.95, blue: 1.0))
					.frame(width: 132, height: 132)
				Text(verbatim: gate.isExpired ? "⏳" : "🔐")
					.font(.system(size: 62))
			}

			Text(verbatim: gate.isExpired ? "انتهى اشتراكك" : "تبقت خطوة واحدة لتفعيل اشتراكك")
				.font(.system(size: 28, weight: .heavy))
				.foregroundStyle(Color.black)
				.multilineTextAlignment(.center)
				.padding(.top, 28)
				.padding(.horizontal, 28)

			Text(verbatim: gate.isExpired
				? "تواصل مع الدعم لتجديد اشتراكك، وسيفتح المتجر مباشرة بعد التجديد."
				: "سيتم فتح Safari لتثبيت ملف التعريف. ثبّته من الإعدادات وسيعيدك إلى المتجر تلقائيًا.")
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
				if gate.isExpired {
					_BlackButton(title: "تواصل مع الدعم") {
						UIImpactFeedbackGenerator(style: .medium).impactOccurred()
						_openSupport()
					}
					Button {
						Task { await gate.check(silent: false) }
					} label: {
						Text(verbatim: gate.isChecking ? "جارٍ التحقق…" : "تحقق مرة أخرى")
							.font(.system(size: 15, weight: .semibold))
							.foregroundStyle(Color.black.opacity(0.7))
							.padding(.vertical, 6)
					}
					.buttonStyle(.plain)
					.disabled(gate.isChecking)
				} else {
					_BlackButton(title: "تحقق من الاشتراك", isLoading: gate.isChecking) {
						UIImpactFeedbackGenerator(style: .medium).impactOccurred()
						switch gate.problem {
						case .noSubscription?, .network?:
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

					if _canContact {
						Button {
							_openSupport()
						} label: {
							Text(verbatim: "تواصل مع الدعم")
								.font(.system(size: 15, weight: .semibold))
								.foregroundStyle(Color.black.opacity(0.7))
								.padding(.vertical, 6)
						}
						.buttonStyle(.plain)
					}
				}
			}
			.padding(.horizontal, 28)
			.padding(.bottom, 24)
		}
		.animation(.easeInOut(duration: 0.25), value: gate.problem)
	}
}
