import SwiftUI
import UniformTypeIdentifiers

enum IPhoneAdvancedCopy {
    static let navigationTitle = "Advanced"

    static let addressHeader = "Connect by address"
    static let addressPlaceholder = "Host name or IP address"
    static let addressAccessibilityLabel = "iPhone address"
    static let connectTitle = "Connect"
    static let connectHint = "Connects to this iPhone"
    static let connectNeedsPairingHint = "Pair an iPhone or import a pairing file first"
    static let addressNeedsPairingFooter = "Pair an iPhone or import a pairing file first."
    static let addressFooter =
        "Enter a local or private-network address. Leave out the port to try default ports."
    static let invalidAddress = "The address is invalid. Enter a host name or IP address."

    static let pairingFileHeader = "Pairing file"
    static let importPairingTitle = "Import pairing file"
    static let importPairingHint = "Opens Files to choose a pairing file"
    static let replacePairingDialogTitle = "Replace saved pairing?"
    static let replacePairingDialogMessage = "The file you choose replaces the pairing on this iPad."
    static let replacePairingConfirmTitle = "Choose file"
    static let removePairingTitle = "Remove saved pairing"
    static let removePairingDialogTitle = "Remove saved pairing?"
    static let removePairingDialogMessage = "You’ll need to pair again to connect."
    static let removeConfirmTitle = "Remove"
    static let cancelTitle = "Cancel"
    static let updatingPairingProgress = "Updating pairing…"
    static let pairingFileFooter =
        "Only needed if you already have a .plist pairing file. After importing, this app deletes the original file when it can."
    static let keyOpenFailed = "The file couldn’t be opened. Choose the pairing file again."
    static let keyChangeFailed = "The pairing couldn’t be changed. Unlock this iPad and try again."

    static let developerImageHeader = "Developer image"
    static let imageInUseLabel = "Image in use"
    static let replaceImageHint = "Opens Files to choose a developer image folder"
    static let removeImageHint = "Asks before removing the saved developer image from this iPad"
    static let developerImageBuiltInFooter =
        "A developer image is built into this app. Replace it only if a newer iOS version needs one."
    static let developerImageSavedFooter =
        "A custom developer image is saved on this iPad. Replace it only if a newer iOS version needs one."
    static let developerImageMissingFooter =
        "No developer image is available. Choose a developer image folder."
    static let deleteFolderReminder = "You can delete the original folder now."
    static let imageSavedAnnouncement = "Developer image saved."
    static let imageOpenFailed = "The folder couldn’t be opened. Choose the developer image folder again."
    static let imageRemoveFailed = "The developer image couldn’t be removed from this iPad. Try again."
    static let imageSaveFailed =
        "The developer image couldn’t be saved. Check the available space on this iPad and try again."

    static func developerImageFooter(for status: IPhoneImageStatus) -> String? {
        switch status {
        case .builtIn, .fallback, .savedWithBuiltIn:
            return developerImageBuiltInFooter
        case .saved:
            return developerImageSavedFooter
        case .missing, .invalid:
            return developerImageMissingFooter
        case .checking, .adding, .removing:
            return nil
        }
    }

    static var allStaticText: [String] {
        [
            navigationTitle, addressHeader, addressPlaceholder, addressAccessibilityLabel,
            connectTitle, connectHint, connectNeedsPairingHint, addressNeedsPairingFooter,
            addressFooter, invalidAddress, pairingFileHeader, importPairingTitle,
            importPairingHint, replacePairingDialogTitle, replacePairingDialogMessage,
            replacePairingConfirmTitle, removePairingTitle, removePairingDialogTitle,
            removePairingDialogMessage, removeConfirmTitle, cancelTitle, updatingPairingProgress,
            pairingFileFooter, keyOpenFailed, keyChangeFailed, developerImageHeader,
            imageInUseLabel, replaceImageHint, removeImageHint, developerImageBuiltInFooter,
            developerImageSavedFooter, developerImageMissingFooter,
            deleteFolderReminder, imageSavedAnnouncement, imageOpenFailed,
            imageRemoveFailed, imageSaveFailed
        ]
    }
}

@MainActor struct IPhoneDirectAdvancedView: View {
    @Binding var address: String
    let keyPresent: Bool
    let keyStored: Bool
    let keyChanging: Bool
    let image: IPhoneImageStatus
    let importedImage: Bool
    let canConnect: Bool
    let changingFiles: Bool
    let notice: String?
    let reminder: String?
    let onAddressChanged: () -> Void
    let onConnectTyped: () -> Void
    let onImportKey: (URL) -> Void
    let onImportKeyFailed: () -> Void
    let onRemoveKey: () -> Void
    let onImportImage: (URL) -> Void
    let onImportImageFailed: () -> Void
    let onRemoveImage: () -> Void

    @State private var importingKey = false

    var body: some View {
        Form {
            if let notice {
                Section {
                    IPhoneDirectBanner(message: notice, tone: .error)
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)
                }
            } else if let reminder {
                Section {
                    IPhoneDirectBanner(message: reminder, tone: .warning)
                        .listRowInsets(EdgeInsets())
                        .listRowBackground(Color.clear)
                }
            }
            AdvancedAddressSection(
                address: $address,
                keyPresent: keyPresent,
                canConnect: canConnect,
                changingFiles: changingFiles,
                onAddressChanged: onAddressChanged,
                onConnectTyped: onConnectTyped
            )
            AdvancedPairingFileSection(
                keyStored: keyStored,
                keyChanging: keyChanging,
                changingFiles: changingFiles,
                onRequestImportKey: { importingKey = true },
                onRemoveKey: onRemoveKey
            )
            AdvancedDeveloperImageSection(
                image: image,
                importedImage: importedImage,
                changingFiles: changingFiles,
                onImportImage: onImportImage,
                onImportImageFailed: onImportImageFailed,
                onRemoveImage: onRemoveImage
            )
        }
        .environment(\.defaultMinListRowHeight, 44)
        .navigationTitle(IPhoneAdvancedCopy.navigationTitle)
        .navigationBarTitleDisplayMode(.inline)
        // Kept off the form itself: an outer importer can hide the image importer inside it.
        .background {
            Color.clear.fileImporter(isPresented: $importingKey, allowedContentTypes: [.propertyList]) { result in
                switch result {
                case .success(let url): onImportKey(url)
                case .failure: onImportKeyFailed()
                }
            }
        }
    }
}

@MainActor private struct AdvancedAddressSection: View {
    @Binding var address: String
    let keyPresent: Bool
    let canConnect: Bool
    let changingFiles: Bool
    let onAddressChanged: () -> Void
    let onConnectTyped: () -> Void

    private var hasText: Bool {
        !address.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    var body: some View {
        Section {
            TextField(IPhoneAdvancedCopy.addressPlaceholder, text: $address)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)
                .textContentType(.URL)
                .submitLabel(.go)
                .onSubmit { if canConnect && hasText { onConnectTyped() } }
                .onChange(of: address) { _, _ in onAddressChanged() }
                .accessibilityLabel(IPhoneAdvancedCopy.addressAccessibilityLabel)
                .frame(minHeight: 44)
                .disabled(!keyPresent || changingFiles)
            Button(action: onConnectTyped) {
                Text(IPhoneAdvancedCopy.connectTitle)
                    .fontWeight(.semibold)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .disabled(!canConnect || !hasText)
            .accessibilityHint(keyPresent ? IPhoneAdvancedCopy.connectHint : IPhoneAdvancedCopy.connectNeedsPairingHint)
        } header: {
            Text(IPhoneAdvancedCopy.addressHeader)
                .accessibilityAddTraits(.isHeader)
        } footer: {
            VStack(alignment: .leading, spacing: 4) {
                if !keyPresent {
                    Text(IPhoneAdvancedCopy.addressNeedsPairingFooter)
                }
                Text(IPhoneAdvancedCopy.addressFooter)
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }
}

@MainActor private struct AdvancedPairingFileSection: View {
    let keyStored: Bool
    let keyChanging: Bool
    let changingFiles: Bool
    let onRequestImportKey: () -> Void
    let onRemoveKey: () -> Void

    private struct DeferredImportTrigger: Equatable {
        let pending: Bool
        let dialogOpen: Bool
    }

    @State private var confirmingReplace = false
    @State private var pendingImportAfterDialog = false
    @State private var confirmingRemoval = false

    var body: some View {
        Section {
            if keyChanging {
                updatingRow
            } else {
                importRow
                if keyStored {
                    removeRow
                }
            }
        } header: {
            Text(IPhoneAdvancedCopy.pairingFileHeader)
                .accessibilityAddTraits(.isHeader)
        } footer: {
            Text(IPhoneAdvancedCopy.pairingFileFooter)
                .fixedSize(horizontal: false, vertical: true)
        }
        .disabled(changingFiles)
    }

    private func openDeferredKeyImporter() async {
        guard pendingImportAfterDialog, !confirmingReplace else { return }
        do { try await Task.sleep(for: .milliseconds(350)) } catch {
            pendingImportAfterDialog = false
            return
        }
        guard !Task.isCancelled, pendingImportAfterDialog else { return }
        pendingImportAfterDialog = false
        if !changingFiles && !keyChanging {
            onRequestImportKey()
        }
    }

    private var updatingRow: some View {
        HStack(spacing: 10) {
            ProgressView().accessibilityHidden(true)
            Text(IPhoneAdvancedCopy.updatingPairingProgress)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private var importRow: some View {
        Button {
            if keyStored {
                confirmingReplace = true
            } else {
                onRequestImportKey()
            }
        } label: {
            Text(IPhoneAdvancedCopy.importPairingTitle)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
        }
        .accessibilityHint(IPhoneAdvancedCopy.importPairingHint)
        .confirmationDialog(
            IPhoneAdvancedCopy.replacePairingDialogTitle,
            isPresented: $confirmingReplace,
            titleVisibility: .visible
        ) {
            Button(IPhoneAdvancedCopy.replacePairingConfirmTitle) {
                pendingImportAfterDialog = true
            }
            Button(IPhoneAdvancedCopy.cancelTitle, role: .cancel) {}
        } message: {
            Text(IPhoneAdvancedCopy.replacePairingDialogMessage)
        }
        .task(id: DeferredImportTrigger(pending: pendingImportAfterDialog, dialogOpen: confirmingReplace)) {
            await openDeferredKeyImporter()
        }
    }

    private var removeRow: some View {
        Button(role: .destructive) { confirmingRemoval = true } label: {
            Text(IPhoneAdvancedCopy.removePairingTitle)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
        }
        .confirmationDialog(
            IPhoneAdvancedCopy.removePairingDialogTitle,
            isPresented: $confirmingRemoval,
            titleVisibility: .visible
        ) {
            Button(IPhoneAdvancedCopy.removeConfirmTitle, role: .destructive, action: onRemoveKey)
            Button(IPhoneAdvancedCopy.cancelTitle, role: .cancel) {}
        } message: {
            Text(IPhoneAdvancedCopy.removePairingDialogMessage)
        }
    }
}

@MainActor private struct AdvancedDeveloperImageSection: View {
    let image: IPhoneImageStatus
    let importedImage: Bool
    let changingFiles: Bool
    let onImportImage: (URL) -> Void
    let onImportImageFailed: () -> Void
    let onRemoveImage: () -> Void

    @State private var importingImage = false
    @State private var confirmingRemoval = false

    var body: some View {
        Section {
            LabeledContent(IPhoneAdvancedCopy.imageInUseLabel, value: image.displayValue)
                .frame(minHeight: 44)
            if let progress = image.progress {
                HStack(spacing: 10) {
                    ProgressView().accessibilityHidden(true)
                    Text(progress).fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .accessibilityElement(children: .combine)
            } else {
                Button { importingImage = true } label: {
                    Text(image.replaceButtonTitle)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                        .contentShape(Rectangle())
                }
                .accessibilityHint(IPhoneAdvancedCopy.replaceImageHint)
                .fileImporter(isPresented: $importingImage, allowedContentTypes: [.folder]) { result in
                    switch result {
                    case .success(let url): onImportImage(url)
                    case .failure: onImportImageFailed()
                    }
                }
                if image.canRemove {
                    removeRow
                }
            }
        } header: {
            Text(IPhoneAdvancedCopy.developerImageHeader)
                .accessibilityAddTraits(.isHeader)
        } footer: {
            developerImageFooter
        }
        .disabled(changingFiles)
    }

    @ViewBuilder private var developerImageFooter: some View {
        let footerText = IPhoneAdvancedCopy.developerImageFooter(for: image)
        let showDeleteReminder = importedImage && (image == .saved || image == .savedWithBuiltIn)
        if showDeleteReminder || footerText != nil {
            VStack(alignment: .leading, spacing: 4) {
                if showDeleteReminder {
                    Text(IPhoneAdvancedCopy.deleteFolderReminder)
                }
                if let footerText {
                    Text(footerText)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var removeRow: some View {
        Button(role: .destructive) { confirmingRemoval = true } label: {
            Text(image.removeButtonTitle)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
        }
        .accessibilityHint(IPhoneAdvancedCopy.removeImageHint)
        .confirmationDialog(
            image.removeDialogTitle,
            isPresented: $confirmingRemoval,
            titleVisibility: .visible
        ) {
            Button(image.removeConfirmTitle, role: .destructive, action: onRemoveImage)
            Button(IPhoneAdvancedCopy.cancelTitle, role: .cancel) {}
        } message: {
            Text(image.removalMessage)
        }
    }
}
