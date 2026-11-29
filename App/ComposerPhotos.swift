import PhotosUI
import SwiftUI
import UIKit

/// A photo waiting in the composer, already scaled and encoded for sending.
struct ComposerPhoto: Identifiable, Sendable {
    static let limit = 4
    /// Autolith scales larger images down to this size anyway.
    static let maximumDimension: CGFloat = 2048

    let id = UUID()
    let jpeg: Data
    let thumbnail: UIImage

    private init?(_ image: UIImage) {
        let longest = max(image.size.width, image.size.height)
        guard longest > 0 else { return nil }
        let scale = min(1, Self.maximumDimension / longest)
        let size = CGSize(width: (image.size.width * scale).rounded(), height: (image.size.height * scale).rounded())
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        // Drawing applies the photo's orientation, so the JPEG is upright without metadata.
        let upright = UIGraphicsImageRenderer(size: size, format: format).image { _ in
            image.draw(in: CGRect(origin: .zero, size: size))
        }
        guard let jpeg = upright.jpegData(compressionQuality: 0.8) else { return nil }
        self.jpeg = jpeg
        thumbnail = upright.preparingThumbnail(of: CGSize(width: 192, height: 192 * size.height / size.width)) ?? upright
    }

    /// Prepare a photo away from the main thread.
    static func prepare(_ image: UIImage) async -> ComposerPhoto? {
        await Task.detached(priority: .userInitiated) { ComposerPhoto(image) }.value
    }

    static func prepare(_ data: Data) async -> ComposerPhoto? {
        await Task.detached(priority: .userInitiated) { UIImage(data: data).flatMap(ComposerPhoto.init) }.value
    }
}

/// The composer's attach button: choose photos from the library or take one with the camera.
struct ComposerPhotoButton: View {
    @Binding var photos: [ComposerPhoto]
    let enabled: Bool
    @State private var choosing = false
    @State private var capturing = false
    @State private var chosen: [PhotosPickerItem] = []

    var body: some View {
        Menu {
            Button("Photo Library", systemImage: "photo.on.rectangle") { choosing = true }
            if UIImagePickerController.isSourceTypeAvailable(.camera) {
                Button("Take Photo", systemImage: "camera") { capturing = true }
            }
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 20, weight: .semibold))
                .frame(width: 48, height: 48)
                .contentShape(Circle())
                .modifier(ComposerCircleGlass())
        }
        .disabled(!enabled || photos.count >= ComposerPhoto.limit)
        .accessibilityLabel("Attach photos")
        .accessibilityIdentifier("composer-attach")
        .photosPicker(isPresented: $choosing, selection: $chosen,
                      maxSelectionCount: max(1, ComposerPhoto.limit - photos.count), matching: .images)
        .onChange(of: chosen) { _, items in
            guard !items.isEmpty else { return }
            chosen = []
            Task {
                for item in items where photos.count < ComposerPhoto.limit {
                    guard let data = try? await item.loadTransferable(type: Data.self),
                          let photo = await ComposerPhoto.prepare(data) else { continue }
                    photos.append(photo)
                }
            }
        }
        .fullScreenCover(isPresented: $capturing) {
            CameraPicker { image in
                Task { if let photo = await ComposerPhoto.prepare(image), photos.count < ComposerPhoto.limit { photos.append(photo) } }
            }
            .ignoresSafeArea()
        }
    }
}

/// Thumbnails of the photos that go with the next message.
struct ComposerPhotoStrip: View {
    @Binding var photos: [ComposerPhoto]

    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                ForEach(photos) { photo in
                    Image(uiImage: photo.thumbnail)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 64, height: 64)
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                        .accessibilityLabel("Attached photo")
                        .overlay(alignment: .topTrailing) {
                            Button { photos.removeAll { $0.id == photo.id } } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .symbolRenderingMode(.palette)
                                    .foregroundStyle(.white, .black.opacity(0.6))
                                    .font(.title3)
                            }
                            .buttonStyle(.plain)
                            .padding(3)
                            .accessibilityLabel("Remove photo")
                        }
                }
            }
            .padding(.top, 4)
        }
        .scrollIndicators(.hidden)
    }
}

struct ComposerCircleGlass: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26.0, macOS 26.0, *) {
            content.glassEffect(.regular.interactive(), in: .circle)
        } else {
            content.background(.regularMaterial, in: Circle())
        }
    }
}

/// The system camera, returning one photo.
struct CameraPicker: UIViewControllerRepresentable {
    let take: (UIImage) -> Void
    @Environment(\.dismiss) private var dismiss

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let picker = UIImagePickerController()
        picker.sourceType = .camera
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ picker: UIImagePickerController, context: Context) {}

    @MainActor final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        private let parent: CameraPicker
        init(_ parent: CameraPicker) { self.parent = parent }

        func imagePickerController(_ picker: UIImagePickerController,
                                   didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            if let image = info[.originalImage] as? UIImage { parent.take(image) }
            parent.dismiss()
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) { parent.dismiss() }
    }
}
