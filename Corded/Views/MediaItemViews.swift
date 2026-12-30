import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct MediaGridItemView: View {
    let item: MediaItem
    let thumbnail: NSImage?
    let durationText: String?
    let isSelected: Bool
    let onTap: () -> Void
    let onAppearLoadThumbnail: () -> Void
    let onDragExport: () -> NSItemProvider

    @State private var isHovered = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        ZStack {
            // Edge-to-edge media canvas
            GeometryReader { geo in
                if let thumbnail {
                    Image(nsImage: thumbnail)
                        .resizable()
                        .scaledToFill()
                        .frame(width: geo.size.width, height: geo.size.height)
                        .clipped()
                } else if item.kind == .video {
                    cinemaVideoPlaceholder
                        .frame(width: geo.size.width, height: geo.size.height)
                } else {
                    minimalPhotoPlaceholder
                        .frame(width: geo.size.width, height: geo.size.height)
                }
            }
            .aspectRatio(4.0 / 3.0, contentMode: .fit)

            // Subtle bottom vignette for crisp badge legibility over bright photos
            LinearGradient(
                colors: [.clear, .clear, .black.opacity(0.55)],
                startPoint: .top,
                endPoint: .bottom
            )
            .allowsHitTesting(false)

            // Top-left subtle filename chip on hover (keeps cards ultra-clean at rest)
            VStack {
                HStack(alignment: .top) {
                    if isHovered || thumbnail == nil {
                        Text(item.sanitizedFilename)
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.white.opacity(0.92))
                            .lineLimit(1)
                            .truncationMode(.middle)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(.black.opacity(0.52), in: Capsule())
                            .transition(.opacity)
                    }

                    Spacer(minLength: 6)

                    // Top-right smooth circular selection ring (shown on hover or when selected)
                    ZStack {
                        Circle()
                            .fill(isSelected ? PDTheme.selectionRing : Color.black.opacity(0.38))
                            .frame(width: 22, height: 22)
                        Circle()
                            .strokeBorder(isSelected ? PDTheme.selectionRing : Color.white.opacity(0.85), lineWidth: 1.5)
                            .frame(width: 22, height: 22)
                        if isSelected {
                            Image(systemName: "checkmark")
                                .font(.system(size: 10.5, weight: .bold))
                                .foregroundStyle(PDTheme.onSelectionRingInk)
                        }
                    }
                    .opacity(isSelected || isHovered ? 1.0 : 0.0)
                    .scaleEffect(isSelected ? 1.0 : (isHovered ? 0.96 : 0.85))
                    .animation(.snappy(duration: 0.16), value: isSelected)
                    .animation(.easeOut(duration: 0.14), value: isHovered)
                }

                Spacer()

                // Bottom-left floating duration & size pill
                HStack {
                    HStack(spacing: 4) {
                        if item.kind == .video {
                            Image(systemName: "play.fill")
                                .font(.system(size: 8.5, weight: .bold))
                        }
                        if let durationText {
                            Text(durationText)
                                .font(.system(size: 10, weight: .semibold).monospacedDigit())
                            Text("·")
                                .font(.system(size: 10, weight: .bold))
                                .opacity(0.7)
                        }
                        Text(item.formattedSize)
                            .font(.system(size: 10, weight: .medium).monospacedDigit())
                    }
                    .foregroundStyle(.white.opacity(0.95))
                    .padding(.horizontal, 7.5)
                    .padding(.vertical, 3.5)
                    .background(.black.opacity(0.62), in: Capsule())
                    .overlay(
                        Capsule()
                            .strokeBorder(Color.white.opacity(0.14), lineWidth: 0.5)
                    )

                    Spacer()

                    if item.kind == .video && thumbnail != nil && !item.fileExtension.isEmpty {
                        Text(item.fileExtension)
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(.white.opacity(0.85))
                            .padding(.horizontal, 5.5)
                            .padding(.vertical, 2.5)
                            .background(.black.opacity(0.55), in: Capsule())
                    }
                }
            }
            .padding(8)
        }
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(
                    isSelected
                        ? PDTheme.selectionRing
                        : (isHovered ? Color.primary.opacity(scheme == .dark ? 0.30 : 0.28) : PDTheme.hairline(scheme)),
                    lineWidth: isSelected ? 2.25 : 0.75
                )
        )
        .shadow(
            color: isSelected
                ? PDTheme.selectionRing.opacity(0.22)
                : Color(nsColor: .shadowColor).opacity(isHovered ? 0.22 : 0.10),
            radius: isHovered || isSelected ? 10 : 4,
            y: isHovered ? 4 : 2
        )
        .scaleEffect(isHovered ? 1.012 : 1.0)
        .animation(.snappy(duration: 0.18), value: isHovered)
        .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .onHover { hovering in
            isHovered = hovering
        }
        .onTapGesture(perform: onTap)
        .onAppear(perform: onAppearLoadThumbnail)
        .onDrag(onDragExport)
        .help("\(item.sanitizedFilename) • \(item.formattedSize) • \(item.formattedDate)")
    }

    /// Bespoke dark cinema-ingest gradient card with subtle filmstrip sprockets (no bright purple icons).
    private var cinemaVideoPlaceholder: some View {
        ZStack {
            PDTheme.videoCardGradient

            // Subtle cinema filmstrip perforation ticks along top & bottom edges
            VStack {
                filmstripEdge
                Spacer()
                filmstripEdge
            }
            .padding(.vertical, 6)
            .padding(.horizontal, 10)
            .opacity(0.22)

            // Center frosted glass play medallion + codec tag
            VStack(spacing: 6) {
                ZStack {
                    Circle()
                        .fill(.white.opacity(0.10))
                        .frame(width: 36, height: 36)
                    Circle()
                        .strokeBorder(.white.opacity(0.22), lineWidth: 0.75)
                        .frame(width: 36, height: 36)
                    Image(systemName: "play.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.90))
                        .offset(x: 1)
                }

                Text(item.fileExtension)
                    .font(.system(size: 9.5, weight: .semibold))
                    .tracking(1.0)
                    .foregroundStyle(.white.opacity(0.55))
            }
        }
    }

    private var filmstripEdge: some View {
        HStack(spacing: 8) {
            ForEach(0..<8, id: \.self) { _ in
                RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                    .fill(Color.white)
                    .frame(width: 7, height: 3.5)
            }
        }
        .frame(maxWidth: .infinity)
    }

    private var minimalPhotoPlaceholder: some View {
        ZStack {
            PDTheme.photoCardGradient
            VStack(spacing: 5) {
                Image(systemName: "photo")
                    .font(.system(size: 20, weight: .light))
                    .foregroundStyle(.white.opacity(0.35))
                Text(item.fileExtension)
                    .font(.system(size: 9.5, weight: .semibold))
                    .tracking(0.8)
                    .foregroundStyle(.white.opacity(0.42))
            }
        }
    }
}

struct MediaListRowView: View {
    let item: MediaItem
    let thumbnail: NSImage?
    let durationText: String?
    let isSelected: Bool
    let onTap: () -> Void
    let onAppearLoadThumbnail: () -> Void
    let onDragExport: () -> NSItemProvider

    @State private var isHovered = false
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        HStack(spacing: 12) {
            ZStack {
                Circle()
                    .fill(isSelected ? PDTheme.selectionRing : Color.clear)
                    .frame(width: 18, height: 18)
                Circle()
                    .strokeBorder(isSelected ? PDTheme.selectionRing : Color.secondary.opacity(0.45), lineWidth: 1.4)
                    .frame(width: 18, height: 18)
                if isSelected {
                    Image(systemName: "checkmark")
                        .font(.system(size: 9.5, weight: .bold))
                        .foregroundStyle(PDTheme.onSelectionRingInk)
                }
            }

            ZStack {
                if let thumbnail {
                    Image(nsImage: thumbnail)
                        .resizable()
                        .scaledToFill()
                } else if item.kind == .video {
                    PDTheme.videoCardGradient
                    Image(systemName: "play.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.85))
                } else {
                    PDTheme.photoCardGradient
                    Image(systemName: "photo")
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.55))
                }
            }
            .frame(width: 48, height: 34)
            .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(PDTheme.hairline(scheme), lineWidth: 0.5))

            VStack(alignment: .leading, spacing: 2) {
                Text(item.sanitizedFilename)
                    .font(.system(size: 12.5, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                HStack(spacing: 6) {
                    Text(item.fileExtension)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                    if let durationText {
                        Text("· \(durationText)")
                            .font(.system(size: 10.5).monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Spacer()

            Text(item.formattedDate)
                .font(.system(size: 11.5).monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .frame(minWidth: 120, alignment: .trailing)

            Text(item.formattedSize)
                .font(.system(size: 12, weight: .medium).monospacedDigit())
                .foregroundStyle(.primary.opacity(0.85))
                .frame(width: 78, alignment: .trailing)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(
                    isSelected
                        ? PDTheme.selectionRing.opacity(scheme == .dark ? 0.14 : 0.12)
                        : (isHovered ? PDTheme.cardSurface(scheme) : Color.clear)
                )
        )
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
        .onTapGesture(perform: onTap)
        .onAppear(perform: onAppearLoadThumbnail)
        .onDrag(onDragExport)
        .help("\(item.sanitizedFilename) • \(item.formattedSize) • \(item.formattedDate)")
    }
}
