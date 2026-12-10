import Foundation

public struct CaptionSegment: Equatable, Sendable {
    public let text: String
    public let speakerID: String?

    public init(text: String, speakerID: String? = nil) {
        self.text = text
        self.speakerID = speakerID
    }
}

/// One speaker, as told apart across the whole transcript. A provider numbers speakers
/// per stream in order of appearance, so "2" in one stream and "2" in the next can be
/// different people; `scope` says which stream a number came from.
public struct SpeakerKey: Hashable, Sendable {
    public let scope: Int
    public let id: String

    public init(scope: Int, id: String) {
        self.scope = scope
        self.id = id
    }
}

public struct TranscriptChunk: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let createdAt: Date
    public let text: String
    public let speakerID: String?
    /// The provider stream `speakerID` was numbered in; see `SpeakerKey`.
    public let speakerScope: Int

    public init(
        id: UUID = UUID(),
        createdAt: Date = Date(),
        text: String,
        speakerID: String? = nil,
        speakerScope: Int = 0
    ) {
        self.id = id
        self.createdAt = createdAt
        self.text = text
        self.speakerID = speakerID
        self.speakerScope = speakerScope
    }

    public var speaker: SpeakerKey? {
        speakerID.map { SpeakerKey(scope: speakerScope, id: $0) }
    }
}

public struct VolatileCaption: Equatable, Sendable {
    public let id: String
    public let text: String
    public let speakerID: String?
    /// The provider stream `speakerID` was numbered in; see `SpeakerKey`.
    public let speakerScope: Int
    public let updatedAt: Date

    public init(
        id: String = "volatile-tail",
        text: String,
        speakerID: String? = nil,
        speakerScope: Int = 0,
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.text = text
        self.speakerID = speakerID
        self.speakerScope = speakerScope
        self.updatedAt = updatedAt
    }

    public var speaker: SpeakerKey? {
        speakerID.map { SpeakerKey(scope: speakerScope, id: $0) }
    }
}

public enum CaptionLine: Identifiable, Equatable, Sendable {
    case finalized(TranscriptChunk)
    case volatile(VolatileCaption)

    public var id: String {
        switch self {
        case .finalized(let chunk):
            return "final-\(chunk.id.uuidString)"
        case .volatile(let caption):
            return caption.id
        }
    }

    public var text: String {
        switch self {
        case .finalized(let chunk):
            return chunk.text
        case .volatile(let caption):
            return caption.text
        }
    }

    public var isVolatile: Bool {
        if case .volatile = self {
            return true
        }
        return false
    }

    public var speakerID: String? {
        switch self {
        case .finalized(let chunk):
            return chunk.speakerID
        case .volatile(let caption):
            return caption.speakerID
        }
    }

    public var speakerScope: Int {
        switch self {
        case .finalized(let chunk):
            return chunk.speakerScope
        case .volatile(let caption):
            return caption.speakerScope
        }
    }

    public var speaker: SpeakerKey? {
        speakerID.map { SpeakerKey(scope: speakerScope, id: $0) }
    }

    /// When the line was finalized, or last revised if still volatile.
    public var timestamp: Date {
        switch self {
        case .finalized(let chunk):
            return chunk.createdAt
        case .volatile(let caption):
            return caption.updatedAt
        }
    }
}
