import Foundation

/// Every turn of a meeting in the order received, one entry per caption identity.
public struct CaptionState: Sendable {
    private var storage: [CaptionSegment] = []
    private var streamClocks:[String:Date]=[:]
    public init() {}
    public var segments:[CaptionSegment]{storage.filter{!$0.source.isEmpty || !$0.translation.isEmpty}}
    /// Read backwards and stop once the visible window is filled; archives still
    /// use `segments` so a long meeting never loses its earlier turns.
    public func recentSegments(limit:Int)->[CaptionSegment] {
        guard limit>0 else{return []}
        return Array(storage.reversed().lazy.filter{!$0.source.isEmpty || !$0.translation.isEmpty}.prefix(limit).reversed())
    }
    public mutating func setStreamClock(_ id:String,startedAt:Date){
        guard streamClocks[id]==nil else{return};streamClocks[id]=startedAt
        for i in storage.indices where storage[i].sessionID==id{storage[i].audioEpoch=startedAt.timeIntervalSince1970}
    }
    public mutating func classifyMicrophone(_ id:String,using classify:(CaptionSegment)->Bool){
        for i in storage.indices.suffix(16) where storage[i].sessionID==id{storage[i].weakPlaybackLeak=classify(storage[i])}
    }
    public mutating func measurePlayback(_ id:String,using measure:(CaptionSegment)->Double){
        for i in storage.indices.suffix(16) where storage[i].sessionID==id{storage[i].playbackConfidence=measure(storage[i])}
    }
    public var current: CaptionSegment? { storage.last{!$0.source.isEmpty || !$0.translation.isEmpty} }
    public var source: String { current?.source ?? "" }
    // Compatibility for diagnostics: the newest received translation, not necessarily the latest source.
    public var translation: String { storage.last(where:{!$0.translation.isEmpty})?.translation ?? "" }
    public var isFinal: Bool { storage.last(where:{!$0.translation.isEmpty})?.translationFinal ?? false }
    public var previous: String { storage.reversed().lazy.filter{!$0.translation.isEmpty}.dropFirst().first?.translation ?? "" }
    public var context: [CaptionSegment] { Array(recentSegments(limit:4).dropLast()) }
    // Keep the slot so a late translation of the same draft cannot reappear.
    // Empty slots are excluded from both presentation and persistence.
    @discardableResult
    public mutating func withdrawDraft(_ id: UUID, sessionID: String) -> Bool {
        guard let index = storage.lastIndex(where: { $0.id == id && $0.sessionID == sessionID }),
              !storage[index].sourceFinal, !storage[index].translationFinal else { return false }
        storage[index].source = ""
        storage[index].translation = ""
        storage[index].sourceFinal = true
        return true
    }
    /// Full local snapshots have stable IDs; a delayed draft cannot overwrite a final.
    public mutating func upsertLocal(_ value:CaptionSegment){
        guard value.hasReadableTranslation || value.source.rangeOfCharacter(from: .alphanumerics) != nil else { return }
        var item=value;item.audioEpoch=streamClocks[item.sessionID]?.timeIntervalSince1970 ?? item.audioEpoch
        if let i=storage.lastIndex(where:{$0.id==item.id}){
            let old=storage[i]
            guard !old.translationFinal || item.translationFinal else{return}
            guard !old.sourceFinal || item.sourceFinal else{return}
            // An in-flight translation of a shorter draft can finish after ASR
            // has extended the same turn. Its readable pair is cached by the UI.
            if !item.sourceFinal {
                guard item.endMS >= old.endMS else { return }
                // Recognition can also correct a word without changing its
                // timestamps. A translation of the former hypothesis must
                // not restore the old words to the meeting record.
                if item.endMS == old.endMS, item.hasReadableTranslation, item.source != old.source { return }
            }
            item.receivedAt=old.receivedAt
            if item.translation.isEmpty && item.source == old.source {
                item.translation = old.translation
                item.translationStarted = old.translationStarted
                item.previewUpdatedAt = old.previewUpdatedAt
            }
            storage[i]=item
        }else{storage.append(item)}
    }
}
