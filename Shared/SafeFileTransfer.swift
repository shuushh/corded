import Foundation

enum SafeTransferError: LocalizedError {
    case invalidFilename
    case pathTraversalDetected
    case destinationNotDirectory
    case atomicCommitFailed(String)

    var errorDescription: String? {
        switch self {
        case .invalidFilename:
            return "The remote file name is empty or invalid."
        case .pathTraversalDetected:
            return "Blocked an unsafe path outside the selected destination folder."
        case .destinationNotDirectory:
            return "The selected destination is not a valid folder."
        case .atomicCommitFailed(let detail):
            return "Could not finalize transferred file: \(detail)"
        }
    }
}

enum DuplicateResolutionPolicy: String, CaseIterable, Identifiable {
    case skipMatchingOrRename = "Skip Exact Duplicates / Keep Both"
    case alwaysRename = "Always Keep Both"

    var id: String { rawValue }
}

enum SafeFileTransfer {
    /// Strictly sanitizes a remote filename from a connected device to prevent directory traversal,
    /// absolute path escapes, null bytes, or invalid HFS/APFS characters.
    static func sanitizeFilename(_ rawName: String) -> String {
        // Take only the last path component after normalizing both slash styles
        let normalized = rawName.replacingOccurrences(of: "\\", with: "/")
        var candidate = URL(fileURLWithPath: normalized).lastPathComponent

        // Strip null bytes and ASCII control characters
        candidate = String(candidate.unicodeScalars.filter { scalar in
            scalar.value >= 0x20 && scalar.value != 0x7F
        })

        // Replace remaining forbidden path characters
        candidate = candidate
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: ":", with: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        // Reject traversal tokens and hidden dotfiles
        while candidate.hasPrefix(".") {
            candidate.removeFirst()
        }
        candidate = candidate.replacingOccurrences(of: "..", with: "_")

        if candidate.isEmpty || candidate == "." || candidate == ".." {
            return "IMG_\(UUID().uuidString.prefix(8))"
        }

        // Clamp filename length safely under APFS 255-byte component limit
        // (leaving headroom for `.<name>.<8-char>.corded.part` and ` (99999)` suffixes)
        if candidate.utf8.count > 220 {
            let ns = candidate as NSString
            var ext = ns.pathExtension
            let stem = ext.isEmpty ? candidate : ns.deletingPathExtension

            if ext.utf8.count > 32 {
                ext = truncateUTF8(ext, maxBytes: 32)
            }
            let reservedForExt = ext.isEmpty ? 0 : (ext.utf8.count + 1)
            let maxStemBytes = max(1, 220 - reservedForExt)
            let truncatedStem = truncateUTF8(stem, maxBytes: maxStemBytes)
            candidate = ext.isEmpty ? truncatedStem : "\(truncatedStem).\(ext)"
            if candidate.isEmpty || candidate == "." {
                candidate = "IMG_\(UUID().uuidString.prefix(8))"
            }
        }

        return candidate
    }

    /// Truncates a string on whole extended grapheme cluster boundaries so its UTF-8 byte length
    /// never exceeds `maxBytes`.
    private static func truncateUTF8(_ string: String, maxBytes: Int) -> String {
        guard maxBytes > 0 else { return "" }
        if string.utf8.count <= maxBytes { return string }
        var result = ""
        var byteCount = 0
        for ch in string {
            let chBytes = ch.utf8.count
            if byteCount + chBytes > maxBytes { break }
            result.append(ch)
            byteCount += chBytes
        }
        return result
    }

    /// Quotes a remote path or argument with strict POSIX single-quoting for Android's
    /// `/system/bin/sh` (`adb shell` / `adb exec-out`), preventing word splitting and shell injection.
    static func posixShellQuote(_ argument: String) -> String {
        "'" + argument.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Validates that `candidateURL` resolves strictly inside `destinationDirectory`.
    /// Resolves symlinks on the existing parent directory so APFS case-normalization
    /// (e.g. `/Users/sigita` vs `/Users/Sigita`) never triggers a false negative on non-existent target files.
    static func ensureContained(url candidateURL: URL, inside destinationDirectory: URL) throws {
        let baseStd = destinationDirectory.standardizedFileURL.resolvingSymlinksInPath()
        let parentStd = candidateURL.standardizedFileURL.deletingLastPathComponent().resolvingSymlinksInPath()
        let targetStd = parentStd.appendingPathComponent(candidateURL.lastPathComponent, isDirectory: false)

        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: baseStd.path, isDirectory: &isDir), isDir.boolValue else {
            throw SafeTransferError.destinationNotDirectory
        }

        // Reject any residual traversal segments explicitly
        let components = candidateURL.standardizedFileURL.pathComponents
        guard !components.contains("..") else {
            throw SafeTransferError.pathTraversalDetected
        }

        let basePrefix = (baseStd.path.hasSuffix("/") ? baseStd.path : baseStd.path + "/").lowercased()
        guard targetStd.path.lowercased().hasPrefix(basePrefix) else {
            throw SafeTransferError.pathTraversalDetected
        }
    }

    /// Resolves a safe non-overwriting destination URL.
    /// Returns `(url, skippedAsDuplicate)`:
    /// - Never overwrites an existing file.
    /// - If policy is `.skipMatchingOrRename` and an existing file has the exact same non-zero size, returns `skippedAsDuplicate = true`.
    /// - Otherwise appends ` (1)`, ` (2)`, etc. before the extension (e.g. `IMG_0001 (1).JPG`).
    static func resolveNonOverwritingURL(
        in destinationDirectory: URL,
        rawFilename: String,
        expectedSize: Int64,
        policy: DuplicateResolutionPolicy = .skipMatchingOrRename
    ) throws -> (url: URL, skippedAsDuplicate: Bool) {
        let safeName = sanitizeFilename(rawFilename)
        guard !safeName.isEmpty else {
            throw SafeTransferError.invalidFilename
        }

        let fm = FileManager.default
        let primaryURL = destinationDirectory.appendingPathComponent(safeName, isDirectory: false)
        try ensureContained(url: primaryURL, inside: destinationDirectory)

        if !fm.fileExists(atPath: primaryURL.path) {
            return (primaryURL, false)
        }

        if policy == .skipMatchingOrRename, expectedSize > 0,
           let attrs = try? fm.attributesOfItem(atPath: primaryURL.path),
           let existingSize = attrs[.size] as? NSNumber,
           existingSize.int64Value == expectedSize {
            return (primaryURL, true)
        }

        let nsName = safeName as NSString
        let stem = nsName.deletingPathExtension
        let ext = nsName.pathExtension

        for index in 1...99_999 {
            let numberedName = ext.isEmpty ? "\(stem) (\(index))" : "\(stem) (\(index)).\(ext)"
            let numberedURL = destinationDirectory.appendingPathComponent(numberedName, isDirectory: false)
            try ensureContained(url: numberedURL, inside: destinationDirectory)
            if !fm.fileExists(atPath: numberedURL.path) {
                return (numberedURL, false)
            }
            if policy == .skipMatchingOrRename, expectedSize > 0,
               let attrs = try? fm.attributesOfItem(atPath: numberedURL.path),
               let existingSize = attrs[.size] as? NSNumber,
               existingSize.int64Value == expectedSize {
                return (numberedURL, true)
            }
        }

        let fallbackName = ext.isEmpty ? "\(stem)_\(UUID().uuidString.prefix(6))" : "\(stem)_\(UUID().uuidString.prefix(6)).\(ext)"
        let fallbackURL = destinationDirectory.appendingPathComponent(fallbackName, isDirectory: false)
        try ensureContained(url: fallbackURL, inside: destinationDirectory)
        return (fallbackURL, false)
    }

    /// Creates a unique `.part` URL inside the destination directory for atomic transfer.
    static func makeAtomicPartURL(in destinationDirectory: URL, sanitizedFilename: String) throws -> URL {
        let token = UUID().uuidString.prefix(8)
        let partName = ".\(sanitizedFilename).\(token).corded.part"
        let partURL = destinationDirectory.appendingPathComponent(partName, isDirectory: false)
        try ensureContained(url: partURL, inside: destinationDirectory)
        return partURL
    }

    /// Atomically promotes a completed `.part` file into its final non-overwriting path.
    /// Re-checks for collisions right before `moveItem` to eliminate TOCTOU overwrite races.
    @discardableResult
    static func commitAtomicPart(
        partURL: URL,
        in destinationDirectory: URL,
        rawFilename: String,
        expectedSize: Int64,
        policy: DuplicateResolutionPolicy = .skipMatchingOrRename
    ) throws -> (finalURL: URL, skippedAsDuplicate: Bool) {
        let fm = FileManager.default
        try ensureContained(url: partURL, inside: destinationDirectory)

        guard fm.fileExists(atPath: partURL.path) else {
            throw SafeTransferError.atomicCommitFailed("Temporary transfer file missing.")
        }

        let actualSize: Int64 = (try? fm.attributesOfItem(atPath: partURL.path)[.size] as? NSNumber)?.int64Value ?? expectedSize
        let maxAttempts = 16
        var lastError: Error?

        for _ in 0..<maxAttempts {
            let resolution = try resolveNonOverwritingURL(
                in: destinationDirectory,
                rawFilename: rawFilename,
                expectedSize: actualSize,
                policy: policy
            )

            if resolution.skippedAsDuplicate {
                try? fm.removeItem(at: partURL)
                return (resolution.url, true)
            }

            do {
                try fm.moveItem(at: partURL, to: resolution.url)
                return (resolution.url, false)
            } catch {
                let nsErr = error as NSError
                let isFileExists =
                    (nsErr.domain == NSCocoaErrorDomain && nsErr.code == NSFileWriteFileExistsError) ||
                    (nsErr.domain == NSPOSIXErrorDomain && nsErr.code == Int(EEXIST))
                if isFileExists {
                    lastError = error
                    continue
                }
                try? fm.removeItem(at: partURL)
                throw SafeTransferError.atomicCommitFailed(error.localizedDescription)
            }
        }

        try? fm.removeItem(at: partURL)
        throw SafeTransferError.atomicCommitFailed(
            lastError?.localizedDescription ?? "Could not resolve a unique filename after concurrent collisions."
        )
    }

    /// Cleans up a partial `.part` file on error or cancellation.
    static func cleanupPartFile(_ partURL: URL) {
        try? FileManager.default.removeItem(at: partURL)
    }

    /// Media file extension helper shared by iPhone, Android, and File Provider.
    static let photoExtensions: Set<String> = [
        "jpg", "jpeg", "heic", "heif", "png", "gif", "webp", "dng", "raw", "cr2", "cr3", "nef", "arw", "tif", "tiff", "bmp"
    ]

    static let videoExtensions: Set<String> = [
        "mp4", "mov", "m4v", "3gp", "mkv", "avi", "webm", "mts", "m2ts", "hevc"
    ]

    static func classifyMediaKind(filename: String) -> SharedMediaKind? {
        let ext = (filename as NSString).pathExtension.lowercased()
        if photoExtensions.contains(ext) {
            return .photo
        }
        if videoExtensions.contains(ext) {
            return .video
        }
        return nil
    }
}
