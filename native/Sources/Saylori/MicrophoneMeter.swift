import Combine

/// Updated several times a second. Kept apart from SessionModel so that a meter
/// reading redraws only the meter, never the captions or the meeting library.
@MainActor final class MicrophoneMeter: ObservableObject {
    @Published private(set) var rmsDB = -120.0
    @Published private(set) var passing = false
    func update(rmsDB: Double? = nil, passing: Bool? = nil) {
        if let rmsDB, rmsDB != self.rmsDB { self.rmsDB = rmsDB }
        if let passing, passing != self.passing { self.passing = passing }
    }
}
