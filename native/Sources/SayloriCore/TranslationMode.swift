import Foundation

public enum TranslationMode:String,Codable,CaseIterable,Sendable {
    case local, cohereNano = "cohere-nano", doubao

    public init?(selection: String) {
        self.init(rawValue: selection == "cohere" ? "cohere-nano" : selection)
    }

    public var isCohere: Bool { self == .cohereNano }
    public var isLocal:Bool { self != .doubao }
    public var requiresCredentials:Bool { self == .doubao }
    public var label:String {
        switch self {
        case .local: return "Apple 本地"
        case .cohereNano: return "Cohere Nano"
        case .doubao: return "豆包云端"
        }
    }
    public var title:String {
        switch self {
        case .local: return "本地模型（Apple）"
        case .cohereNano: return "本地模型（Cohere Transcribe 2 Nano，预览与定稿）"
        case .doubao: return label
        }
    }
    public var detail:String {
        switch self {
        case .local: return "Apple 识别英语并在本机翻译"
        case .cohereNano: return "Nano 负责预览和定稿，Apple 在本机翻译"
        case .doubao: return "声音发送至豆包，按服务用量计费"
        }
    }
}

/// Stable source finals must survive newer partial hypotheses. A failed/slow
/// translator stops explicitly rather than silently dropping archive sentences.
public struct LocalTranslationQueue:Sendable {
    private var finals:[CaptionSegment]=[]
    private var draft:CaptionSegment?
    public init(){}
    public var hasFinal:Bool{!finals.isEmpty}
    public var count:Int{finals.count+(draft == nil ? 0:1)}
    public mutating func discardDraft(_ id: UUID) {
        if draft?.id == id { draft = nil }
    }
    public mutating func enqueue(_ item:CaptionSegment)throws {
        if item.sourceFinal {
            if draft?.id==item.id{draft=nil}
            if let i=finals.firstIndex(where:{$0.id==item.id}){finals[i]=item}
            else{
                guard finals.count<32 else{throw SayError.message("本地翻译处理积压，已停止该路收听；已收到的文字仍会保存。")}
                finals.append(item)
            }
        }else{draft=item}
    }
    public mutating func next()->CaptionSegment? {
        if !finals.isEmpty{return finals.removeFirst()}
        defer{draft=nil};return draft
    }
    public mutating func removeAll(){finals=[];draft=nil}
}
