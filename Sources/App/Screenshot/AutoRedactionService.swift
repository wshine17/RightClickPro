import CoreGraphics
import Foundation
import Vision

// MARK: - PII Categories & Pure Offline Detector

public enum PIICategory: String, CaseIterable, Sendable {
    case phone
    case email
    case idCard
    case bankCard
    case apiKey
    case ipv4

    public var displayName: String {
        switch self {
        case .phone: return "手机号"
        case .email: return "邮箱"
        case .idCard: return "身份证号"
        case .bankCard: return "银行卡号"
        case .apiKey: return "密钥 / Token"
        case .ipv4: return "IP 地址"
        }
    }
}

public struct PIIMatch: Equatable, Sendable {
    public let category: PIICategory
    public let matchedText: String
    public let range: Range<String.Index>
}

public enum PIIDetector {
    private static let patterns: [(PIICategory, NSRegularExpression)] = {
        let specs: [(PIICategory, String)] = [
            (.apiKey, #"(?:sk-[A-Za-z0-9_-]{16,}|ghp_[A-Za-z0-9]{20,}|AKIA[0-9A-Z]{16}|AIza[0-9A-Za-z_-]{20,})"#),
            (.email, #"[A-Za-z0-9_%+-]+(?:\h*[.．]\h*[A-Za-z0-9_%+-]+)*\h*[@＠]\h*[A-Za-z0-9-]+(?:\h*[.．]\h*[A-Za-z0-9-]+)*\h*[.．]\h*[A-Za-z]{2,}"#),
            (.idCard, #"(?<!\d)[1-9]\d{5}(?:19|20)\d{2}(?:0[1-9]|1[0-2])(?:0[1-9]|[12]\d|3[01])\d{3}[\dXx](?!\d)"#),
            (.phone, #"(?<!\d)(?:[+＋]?86[\h-]*)?1[3-9]\d[\h-]?\d{4}[\h-]?\d{4}(?!\d)"#),
            (.bankCard, #"(?<!\d)(?:\d[\s-]?){16,19}(?!\d)"#),
            (.ipv4, #"(?<!\d)(?:(?:25[0-5]|2[0-4]\d|1?\d?\d)\.){3}(?:25[0-5]|2[0-4]\d|1?\d?\d)(?!\d)"#),
        ]
        return specs.compactMap { category, pattern in
            guard let regex = try? NSRegularExpression(pattern: pattern, options: []) else { return nil }
            return (category, regex)
        }
    }()

    public static func detectMatches(in text: String) -> [PIIMatch] {
        guard !text.isEmpty else { return [] }
        let fullRange = NSRange(text.startIndex..<text.endIndex, in: text)
        var matches: [PIIMatch] = []
        var usedRanges: [Range<String.Index>] = []

        for (category, regex) in patterns {
            let found = regex.matches(in: text, options: [], range: fullRange)
            for m in found {
                guard let swiftRange = Range(m.range, in: text) else { continue }
                // Avoid overlapping lower-priority matches inside an already matched token/ID.
                if usedRanges.contains(where: { $0.overlaps(swiftRange) }) { continue }
                let raw = String(text[swiftRange])
                if category == .bankCard {
                    let digits = raw.filter { $0.isNumber }
                    guard (16...19).contains(digits.count), passesLuhn(digits) else { continue }
                }
                usedRanges.append(swiftRange)
                matches.append(PIIMatch(category: category, matchedText: raw, range: swiftRange))
            }
        }
        return matches.sorted { $0.range.lowerBound < $1.range.lowerBound }
    }

    public static func passesLuhn(_ digitsOnly: String) -> Bool {
        let chars = digitsOnly.compactMap { $0.wholeNumberValue }
        guard chars.count >= 12 else { return false }
        var sum = 0
        for (idx, digit) in chars.reversed().enumerated() {
            if idx % 2 == 1 {
                let doubled = digit * 2
                sum += doubled > 9 ? doubled - 9 : doubled
            } else {
                sum += digit
            }
        }
        return sum % 10 == 0
    }
}

// MARK: - Offline Vision PII Redaction Service

public enum AutoRedactionService {
    /// Scans `cgImage` locally via Vision OCR and returns top-left `logicalSize` rects covering detected PII.
    public static func detectRedactionRects(in cgImage: CGImage, logicalSize: CGSize) async throws -> [(PIICategory, CGRect)] {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let req = VNRecognizeTextRequest()
                req.recognitionLevel = .accurate
                req.recognitionLanguages = ["zh-Hans", "zh-Hant", "en-US"]
                req.usesLanguageCorrection = false
                let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
                do {
                    try handler.perform([req])
                    let observations = req.results ?? []
                    var results: [(PIICategory, CGRect)] = []
                    for obs in observations {
                        guard let candidate = obs.topCandidates(1).first else { continue }
                        let lineText = candidate.string
                        let matches = PIIDetector.detectMatches(in: lineText)
                        for match in matches {
                            let box: CGRect
                            if let subBox = try? candidate.boundingBox(for: match.range)?.boundingBox {
                                box = subBox
                            } else {
                                box = obs.boundingBox
                            }
                            let topLeft = CGRect(
                                x: box.minX * logicalSize.width,
                                y: (1.0 - box.maxY) * logicalSize.height,
                                width: box.width * logicalSize.width,
                                height: box.height * logicalSize.height
                            )
                            let padded = topLeft.insetBy(dx: -3, dy: -3)
                                .intersection(CGRect(origin: .zero, size: logicalSize))
                            if padded.width >= 4 && padded.height >= 4 {
                                results.append((match.category, padded))
                            }
                        }
                    }
                    continuation.resume(returning: results)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }
}
