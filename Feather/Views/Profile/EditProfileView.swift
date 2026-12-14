//
//  EditProfileView.swift
//  AppMaster
//
//  Profile > Profile: change the photo, the display name, and share the
//  personal referral link. Stored locally for now; once the Profile screen
//  is wired to the company backend this should read/write the account
//  record tied to the device instead.
//

import SwiftUI
import PhotosUI
import NimbleViews

struct EditProfileView: View {
	@ObservedObject private var gate = StoreGate.shared
	@AppStorage("AppMaster.profileName") private var _profileName: String = ""
	@AppStorage("AppMaster.profilePhotoVersion") private var _photoVersion: Int = 0

	@State private var _pickerItem: PhotosPickerItem?
	@State private var _didCopyLink = false

	private var _hasPhoto: Bool {
		AppMasterProfile.loadPhoto() != nil
	}

	// MARK: Body
	var body: some View {
		NBList(.localized("Profile")) {
			_photoSection()

			Section(.localized("Name")) {
				TextField(.localized("Name"), text: $_profileName)
			}
			.appRowBackground()

			_referralSection()
		}
		.onChange(of: _pickerItem) { newItem in
			guard let newItem else { return }
			Task {
				if
					let data = try? await newItem.loadTransferable(type: Data.self),
					let image = UIImage(data: data)
				{
					AppMasterProfile.savePhoto(image)
					_photoVersion += 1
				}
				_pickerItem = nil
			}
		}
	}
}

// MARK: - Sections
extension EditProfileView {
	@ViewBuilder
	private func _photoSection() -> some View {
		Section {
			VStack(spacing: 12) {
				ProfileAvatarView(size: 104)

				PhotosPicker(selection: $_pickerItem, matching: .images) {
					Text(.localized("Change Photo"))
				}

				if _hasPhoto {
					Button(.localized("Remove Photo"), role: .destructive) {
						AppMasterProfile.deletePhoto()
						_photoVersion += 1
					}
					.font(AppFont.footnote)
				}
			}
			.frame(maxWidth: .infinity)
			.padding(.vertical, 8)
		}
		.listRowBackground(EmptyView())
	}

	@ViewBuilder
	private func _referralSection() -> some View {
		// AppMaster v58: only the plain code (letters + digits), not a link. The new subscriber types
		// it on the subscription page and both of them get a point.
		let code = gate.referralCode
		Section {
			Text(verbatim: code.isEmpty ? "—" : code)
				.font(.system(size: 22, weight: .bold, design: .monospaced))
				.foregroundStyle(code.isEmpty ? Color.secondary : Color.primary)
				.textSelection(.enabled)
				.frame(maxWidth: .infinity, alignment: .center)
				.padding(.vertical, 6)

			Button {
				UIPasteboard.general.string = code
				UINotificationFeedbackGenerator().notificationOccurred(.success)
				_didCopyLink = true
				DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
					_didCopyLink = false
				}
			} label: {
				Label {
					Text(.localized(_didCopyLink ? "Copied" : "Copy Code"))
				} icon: {
					Image(systemName: _didCopyLink ? "checkmark" : "doc.on.doc")
				}
			}
			.disabled(code.isEmpty)

			if !code.isEmpty {
				ShareLink(item: code) {
					Label(.localized("Share Code"), systemImage: "square.and.arrow.up")
				}
			}
		} header: {
			Text(.localized("Referral Code"))
		} footer: {
			Text(.localized("Share this code with a new subscriber. When they enter it on the subscription page, you both get a point."))
		}
		.appRowBackground()
	}
}
