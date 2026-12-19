import AVKit
import CryptoKit
import Observation
import Photos
import SwiftUI

private struct DuplicateGroup: Identifiable {
    let id: String
    let assets: [PHAsset]

    var removableAssets: [PHAsset] {
        Array(assets.dropFirst())
    }
}

@MainActor
@Observable
private final class PhotoLibraryViewModel {
    enum AccessState: Equatable {
        case needsPermission
        case authorized
        case denied
    }

    private(set) var assets: [PHAsset] = []
    private(set) var queuedForDeletion: [PHAsset] = []
    private(set) var duplicateGroups: [DuplicateGroup] = []
    private(set) var accessState: AccessState = .needsPermission
    private(set) var isDeleting = false
    private(set) var isScanningDuplicates = false
    var errorMessage: String?

    var currentAsset: PHAsset? {
        assets.first
    }

    var reviewedCount: Int {
        queuedForDeletion.count
    }

    func checkCurrentAccess() {
        switch PHPhotoLibrary.authorizationStatus(for: .readWrite) {
        case .authorized, .limited:
            accessState = .authorized
            loadAssets()
        case .denied, .restricted:
            accessState = .denied
        case .notDetermined:
            accessState = .needsPermission
        @unknown default:
            accessState = .denied
        }
    }

    func requestAccess() async {
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        let resolvedStatus: PHAuthorizationStatus

        if status == .notDetermined {
            resolvedStatus = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
        } else {
            resolvedStatus = status
        }

        switch resolvedStatus {
        case .authorized, .limited:
            accessState = .authorized
            loadAssets()
        case .denied, .restricted:
            accessState = .denied
        case .notDetermined:
            accessState = .needsPermission
        @unknown default:
            accessState = .denied
        }
    }

    func keepCurrentAsset() {
        advanceCurrentAsset()
    }

    func queueCurrentAssetForDeletion() {
        guard let currentAsset else { return }
        queuedForDeletion.append(currentAsset)
        advanceCurrentAsset()
    }

    func restoreFromDeletionQueue(_ asset: PHAsset) {
        queuedForDeletion.removeAll { $0.localIdentifier == asset.localIdentifier }
    }

    func scanForDuplicates() async {
        guard !isScanningDuplicates else { return }

        isScanningDuplicates = true
        defer { isScanningDuplicates = false }

        var groupsByFingerprint: [String: [PHAsset]] = [:]

        for asset in assets where asset.mediaType == .image {
            guard !Task.isCancelled, let data = await imageData(for: asset) else { continue }

            let fingerprint = SHA256.hash(data: data)
                .map { String(format: "%02x", $0) }
                .joined()
            groupsByFingerprint[fingerprint, default: []].append(asset)
        }

        duplicateGroups = groupsByFingerprint
            .filter { $0.value.count > 1 }
            .map { DuplicateGroup(id: $0.key, assets: $0.value) }
            .sorted { $0.assets.count > $1.assets.count }
    }

    func queueDuplicateExtras(in group: DuplicateGroup) {
        let existingIDs = Set(queuedForDeletion.map(\.localIdentifier))
        let assetsToQueue = group.removableAssets.filter { !existingIDs.contains($0.localIdentifier) }

        queuedForDeletion.append(contentsOf: assetsToQueue)

        let queuedIDs = Set(assetsToQueue.map(\.localIdentifier))
        assets.removeAll { queuedIDs.contains($0.localIdentifier) }
        duplicateGroups.removeAll { duplicateGroup in
            duplicateGroup.assets.contains { queuedIDs.contains($0.localIdentifier) }
        }
    }

    func deleteQueuedAssets() async {
        guard !queuedForDeletion.isEmpty else { return }

        isDeleting = true
        defer { isDeleting = false }

        do {
            let assetsToDelete = queuedForDeletion
            try await PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.deleteAssets(assetsToDelete as NSArray)
            }

            queuedForDeletion.removeAll()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func loadAssets() {
        let options = PHFetchOptions()
        options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)]

        let fetchedAssets = PHAsset.fetchAssets(with: options)
        var loadedAssets: [PHAsset] = []
        fetchedAssets.enumerateObjects { asset, _, _ in
            loadedAssets.append(asset)
        }
        assets = loadedAssets
    }

    private func imageData(for asset: PHAsset) async -> Data? {
        await withCheckedContinuation { continuation in
            let options = PHImageRequestOptions()
            options.isNetworkAccessAllowed = true
            options.version = .current

            PHImageManager.default().requestImageDataAndOrientation(for: asset, options: options) { data, _, _, _ in
                continuation.resume(returning: data)
            }
        }
    }

    private func advanceCurrentAsset() {
        guard !assets.isEmpty else { return }
        assets.removeFirst()
    }
}

struct ContentView: View {
    @State private var library = PhotoLibraryViewModel()
    @State private var showsDeletionConfirmation = false

    var body: some View {
        NavigationStack {
            Group {
                switch library.accessState {
                case .needsPermission:
                    PermissionView {
                        Task {
                            await library.requestAccess()
                        }
                    }
                case .authorized:
                    ReviewScreen(
                        asset: library.currentAsset,
                        queuedAssets: library.queuedForDeletion,
                        duplicateGroups: library.duplicateGroups,
                        isDeleting: library.isDeleting,
                        isScanningDuplicates: library.isScanningDuplicates,
                        onKeep: library.keepCurrentAsset,
                        onDelete: library.queueCurrentAssetForDeletion,
                        onRestore: library.restoreFromDeletionQueue,
                        onFindDuplicates: {
                            Task {
                                await library.scanForDuplicates()
                            }
                        },
                        onQueueDuplicateExtras: library.queueDuplicateExtras,
                        onDeleteAll: {
                            showsDeletionConfirmation = true
                        }
                    )
                case .denied:
                    AccessDeniedView {
                        Task {
                            await library.requestAccess()
                        }
                    }
                }
            }
            .navigationTitle("Swipe Sort")
            .toolbar {
                if library.accessState == .authorized {
                    ToolbarItem(placement: .topBarTrailing) {
                        Text("\(library.reviewedCount) queued")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .task {
            library.checkCurrentAccess()
        }
        .alert(
            "Delete queued items?",
            isPresented: $showsDeletionConfirmation
        ) {
            Button("Delete \(library.reviewedCount) Items", role: .destructive) {
                Task {
                    await library.deleteQueuedAssets()
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("The queued photos and videos will be removed from your photo library.")
        }
        .alert(
            "Couldn’t delete items",
            isPresented: Binding(
                get: { library.errorMessage != nil },
                set: { if !$0 { library.errorMessage = nil } }
            )
        ) {
            Button("OK", role: .cancel) {
                library.errorMessage = nil
            }
        } message: {
            Text(library.errorMessage ?? "")
        }
    }
}

private struct PermissionView: View {
    let requestAccess: () -> Void

    var body: some View {
        VStack(spacing: 28) {
            PhotoLibraryIllustration()

            VStack(spacing: 10) {
                Text("Make room for what matters")
                    .font(.title.bold())
                    .multilineTextAlignment(.center)

                Text("Quickly review your photos and videos. Keep the good ones and queue the rest for deletion.")
                    .font(.body)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
            }

            Button(action: requestAccess) {
                Label("Allow Photo Access", systemImage: "photo.badge.plus")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
        }
        .padding(28)
        .frame(maxWidth: 460)
    }
}

private struct PhotoLibraryIllustration: View {
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 34)
                .fill(
                    LinearGradient(
                        colors: [.purple.opacity(0.85), .blue.opacity(0.7)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                .frame(width: 190, height: 150)
                .shadow(color: .blue.opacity(0.25), radius: 18, y: 10)

            Image(systemName: "photo.stack.fill")
                .font(.system(size: 64, weight: .medium))
                .symbolRenderingMode(.hierarchical)
                .foregroundStyle(.white)

            Image(systemName: "sparkles")
                .font(.title)
                .foregroundStyle(.yellow)
                .offset(x: 90, y: -60)
        }
        .accessibilityHidden(true)
    }
}

private struct AccessDeniedView: View {
    let requestAccess: () -> Void

    var body: some View {
        ContentUnavailableView {
            Label("Photo Access Is Off", systemImage: "photo.badge.exclamationmark")
        } description: {
            Text("Allow photo-library access in Settings to sort and delete items.")
        } actions: {
            Button("Check Access Again", action: requestAccess)
                .buttonStyle(.bordered)
        }
    }
}

private struct ReviewScreen: View {
    let asset: PHAsset?
    let queuedAssets: [PHAsset]
    let duplicateGroups: [DuplicateGroup]
    let isDeleting: Bool
    let isScanningDuplicates: Bool
    let onKeep: () -> Void
    let onDelete: () -> Void
    let onRestore: (PHAsset) -> Void
    let onFindDuplicates: () -> Void
    let onQueueDuplicateExtras: (DuplicateGroup) -> Void
    let onDeleteAll: () -> Void

    var body: some View {
        ScrollView {
            VStack(spacing: 24) {
                ReviewHeader(
                    hasItemToReview: asset != nil,
                    queuedCount: queuedAssets.count
                )

                if let asset {
                    SwipeCard(
                        asset: asset,
                        onKeep: onKeep,
                        onDelete: onDelete
                    )
                } else {
                    ContentUnavailableView(
                        "All Caught Up",
                        systemImage: "checkmark.circle",
                        description: Text("There are no more items to review.")
                    )
                    .frame(height: 260)
                }

                ReviewInstructions()

                DuplicateFinder(
                    groups: duplicateGroups,
                    isScanning: isScanningDuplicates,
                    onFindDuplicates: onFindDuplicates,
                    onQueueExtras: onQueueDuplicateExtras
                )

                DeletionQueue(
                    assets: queuedAssets,
                    isDeleting: isDeleting,
                    onRestore: onRestore,
                    onDeleteAll: onDeleteAll
                )
            }
            .padding()
        }
    }
}

private struct ReviewHeader: View {
    let hasItemToReview: Bool
    let queuedCount: Int

    var body: some View {
        HStack(spacing: 14) {
            Image(systemName: hasItemToReview ? "hand.draw.fill" : "checkmark.seal.fill")
                .font(.title2)
                .foregroundStyle(hasItemToReview ? .blue : .green)
                .frame(width: 46, height: 46)
                .background(
                    (hasItemToReview ? Color.blue : Color.green).opacity(0.12),
                    in: Circle()
                )

            VStack(alignment: .leading, spacing: 3) {
                Text(hasItemToReview ? "Your next memory" : "Review complete")
                    .font(.headline)

                Text(hasItemToReview ? "Swipe it away or use the buttons below." : "Your deletion queue is ready when you are.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 0)

            if queuedCount > 0 {
                Text("\(queuedCount)")
                    .font(.subheadline.bold())
                    .monospacedDigit()
                    .padding(10)
                    .background(.red.opacity(0.12), in: Circle())
                    .foregroundStyle(.red)
                    .accessibilityLabel("\(queuedCount) items queued for deletion")
            }
        }
        .padding()
        .background(.thinMaterial, in: RoundedRectangle(cornerRadius: 22))
    }
}

private struct SwipeCard: View {
    let asset: PHAsset
    let onKeep: () -> Void
    let onDelete: () -> Void

    @State private var horizontalOffset: CGFloat = 0

    var body: some View {
        VStack(spacing: 16) {
            GeometryReader { proxy in
                AssetPreview(asset: asset)
                    .frame(width: min(proxy.size.width, 280), height: min(proxy.size.width, 280))
                    .clipShape(RoundedRectangle(cornerRadius: 26))
                    .overlay(alignment: .topLeading) {
                        actionBadge(title: "KEEP", color: .green)
                            .opacity(horizontalOffset > 25 ? 1 : 0)
                    }
                    .overlay(alignment: .topTrailing) {
                        actionBadge(title: "QUEUE", color: .red)
                            .opacity(horizontalOffset < -25 ? 1 : 0)
                    }
                    .rotationEffect(.degrees(horizontalOffset / 18))
                    .offset(x: horizontalOffset)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .gesture(
                        DragGesture()
                            .onChanged { value in
                                horizontalOffset = value.translation.width
                            }
                            .onEnded { value in
                                if value.translation.width > 90 {
                                    onKeep()
                                } else if value.translation.width < -90 {
                                    onDelete()
                                }

                                withAnimation(.snappy) {
                                    horizontalOffset = 0
                                }
                            }
                    )
                    .accessibilityLabel(asset.mediaType == .video ? "Video to review" : "Photo to review")
                    .accessibilityHint("Swipe right to keep or left to add to the deletion queue.")
            }
            .frame(height: 280)

            HStack(spacing: 24) {
                Button(action: onDelete) {
                    Label("Queue", systemImage: "trash")
                }
                .buttonStyle(.bordered)
                .tint(.red)

                Button(action: onKeep) {
                    Label("Keep", systemImage: "checkmark")
                }
                .buttonStyle(.borderedProminent)
                .tint(.green)
            }
        }
    }

    private func actionBadge(title: String, color: Color) -> some View {
        Text(title)
            .font(.caption.weight(.bold))
            .padding(8)
            .background(color.opacity(0.9), in: Capsule())
            .foregroundStyle(.white)
            .padding(14)
    }
}

private struct AssetPreview: View {
    let asset: PHAsset

    var body: some View {
        if asset.mediaType == .video {
            AssetVideoPlayer(asset: asset)
        } else {
            AssetThumbnail(asset: asset)
        }
    }
}

private struct AssetVideoPlayer: View {
    let asset: PHAsset

    @State private var player: AVPlayer?

    var body: some View {
        ZStack {
            if let player {
                VideoPlayer(player: player)
            } else {
                Rectangle()
                    .fill(.tertiary)
                    .overlay {
                        ProgressView()
                    }
            }
        }
        .task(id: asset.localIdentifier) {
            let videoAsset = await loadVideoAsset(for: asset)
            guard !Task.isCancelled, let videoAsset else { return }

            let player = AVPlayer(playerItem: AVPlayerItem(asset: videoAsset))
            player.volume = 0.3
            self.player = player
            player.play()
        }
        .onDisappear {
            player?.pause()
            player = nil
        }
    }

    private func loadVideoAsset(for asset: PHAsset) async -> AVAsset? {
        await withCheckedContinuation { continuation in
            let options = PHVideoRequestOptions()
            options.deliveryMode = .automatic
            options.isNetworkAccessAllowed = true

            PHImageManager.default().requestAVAsset(forVideo: asset, options: options) { asset, _, _ in
                continuation.resume(returning: asset)
            }
        }
    }
}

private struct ReviewInstructions: View {
    var body: some View {
        HStack(spacing: 20) {
            Label("Right to keep", systemImage: "arrow.right")
                .foregroundStyle(.green)
            Label("Left to queue", systemImage: "arrow.left")
                .foregroundStyle(.red)
        }
        .font(.subheadline)
    }
}

private struct DuplicateFinder: View {
    let groups: [DuplicateGroup]
    let isScanning: Bool
    let onFindDuplicates: () -> Void
    let onQueueExtras: (DuplicateGroup) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Label("Duplicate Photos", systemImage: "rectangle.on.rectangle")
                    .font(.headline)

                Spacer()

                if isScanning {
                    ProgressView()
                        .controlSize(.small)
                }
            }

            Text("Find exact matching photos, then keep one copy and queue the extras.")
                .font(.subheadline)
                .foregroundStyle(.secondary)

            Button(action: onFindDuplicates) {
                Label(
                    isScanning ? "Scanning Your Library…" : "Find Duplicate Photos",
                    systemImage: "magnifyingglass"
                )
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .disabled(isScanning)

            if groups.isEmpty, !isScanning {
                Text("No duplicate groups found yet.")
                    .font(.footnote)
                    .foregroundStyle(.tertiary)
            } else {
                ForEach(groups) { group in
                    DuplicateGroupCard(group: group, onQueueExtras: onQueueExtras)
                }
            }
        }
        .padding()
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 18))
    }
}

private struct DuplicateGroupCard: View {
    let group: DuplicateGroup
    let onQueueExtras: (DuplicateGroup) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ScrollView(.horizontal) {
                HStack(spacing: 10) {
                    ForEach(group.assets, id: \.localIdentifier) { asset in
                        AssetThumbnail(asset: asset)
                            .frame(width: 74, height: 74)
                            .clipShape(RoundedRectangle(cornerRadius: 14))
                            .overlay {
                                RoundedRectangle(cornerRadius: 14)
                                    .stroke(.white.opacity(0.35), lineWidth: 1)
                            }
                    }
                }
            }

            HStack {
                Text("\(group.assets.count) exact matches")
                    .font(.subheadline.weight(.semibold))

                Spacer()

                Button("Queue Extras", systemImage: "trash") {
                    onQueueExtras(group)
                }
                .buttonStyle(.bordered)
                .tint(.red)
                .accessibilityHint("Keeps the first photo and queues the remaining duplicates for deletion.")
            }
        }
        .padding(12)
        .background(.background.opacity(0.75), in: RoundedRectangle(cornerRadius: 16))
    }
}

private struct DeletionQueue: View {
    let assets: [PHAsset]
    let isDeleting: Bool
    let onRestore: (PHAsset) -> Void
    let onDeleteAll: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Deletion Queue", systemImage: "folder.badge.minus")
                    .font(.headline)
                Spacer()
                Text("\(assets.count)")
                    .foregroundStyle(.secondary)
            }

            if assets.isEmpty {
                Text("Swipe left to add photos or videos here.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            } else {
                ScrollView(.horizontal) {
                    HStack(spacing: 10) {
                        ForEach(assets, id: \.localIdentifier) { asset in
                            AssetThumbnail(asset: asset)
                                .frame(width: 68, height: 68)
                                .clipShape(RoundedRectangle(cornerRadius: 12))
                                .overlay(alignment: .topTrailing) {
                                    Button {
                                        onRestore(asset)
                                    } label: {
                                        Image(systemName: "arrow.uturn.backward.circle.fill")
                                            .font(.title3)
                                            .symbolRenderingMode(.palette)
                                            .foregroundStyle(.white, .black.opacity(0.55))
                                    }
                                    .padding(4)
                                    .accessibilityLabel("Restore item")
                                }
                        }
                    }
                }

                Button(role: .destructive, action: onDeleteAll) {
                    Label("Done — Delete All Queued", systemImage: "trash.fill")
                }
                .buttonStyle(.borderedProminent)
                .disabled(isDeleting)
            }
        }
        .padding()
        .background(.quaternary, in: RoundedRectangle(cornerRadius: 18))
    }
}

private struct AssetThumbnail: View {
    let asset: PHAsset

    @State private var image: UIImage?

    var body: some View {
        ZStack {
            if let image {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                Rectangle()
                    .fill(.tertiary)
                    .overlay {
                        ProgressView()
                    }
            }

            if asset.mediaType == .video {
                Image(systemName: "video.fill")
                    .padding(7)
                    .background(.black.opacity(0.55), in: Circle())
                    .foregroundStyle(.white)
                    .padding(8)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
            }
        }
        .clipped()
        .task(id: asset.localIdentifier) {
            let options = PHImageRequestOptions()
            options.deliveryMode = .opportunistic
            options.isNetworkAccessAllowed = true

            let targetSize = CGSize(width: 560, height: 560)
            PHCachingImageManager.default().requestImage(
                for: asset,
                targetSize: targetSize,
                contentMode: .aspectFill,
                options: options
            ) { image, _ in
                self.image = image
            }
        }
    }
}

#Preview {
    ContentView()
}
