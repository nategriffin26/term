// Ported from Hex ios/HEXShared/ParakeetLoadGuard.swift.
#if os(iOS)
import Foundation
import Synchronization

/// Notes a speech-model load that ended with the process itself. iOS ends an app that passes
/// its memory limit while Core ML compiles a model, and a launch that loaded it again at once
/// would end the same way every time. After two interrupted loads in a row on one build (or a
/// load that found too little memory), the model is set aside for a day and only for this
/// build, so dictation takes Apple's speech recognition instead. An app update starts the
/// count again: iOS ends the old build for it, mid-load or not.
struct ParakeetLoadGuard {
    /// How long a set-aside load stays set aside.
    static let setAsideDuration: TimeInterval = 24 * 60 * 60
    /// The models whose launch this process has counted.
    private static let noted = Mutex<Set<String>>([])

    private let model: String
    private let loadingKey: String
    private let interruptionsKey: String
    /// The build that last counted or began a load, so another build's strikes don't carry over.
    private let countBuildKey: String
    private let setAsideAtKey: String
    private let setAsideBuildKey: String
    private let defaults: UserDefaults
    private let build: String
    private let now: () -> Date

    /// `model` names the keys, in the app's own defaults.
    init(
        model: String,
        defaults: UserDefaults = .standard,
        build: String = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "",
        now: @escaping () -> Date = Date.init
    ) {
        self.model = model
        loadingKey = "\(model).loadStartedAt"
        interruptionsKey = "\(model).loadInterruptions"
        countBuildKey = "\(model).loadCountBuild"
        setAsideAtKey = "\(model).setAsideAt"
        setAsideBuildKey = "\(model).setAsideBuild"
        self.defaults = defaults
        self.build = build
        self.now = now
    }

    /// `noteLaunch`, the first time this process loads the model.
    func noteLaunchOnce() {
        guard Self.noted.withLock({ $0.insert(model).inserted }) else { return }
        noteLaunch()
    }

    /// Once per launch: a load still marked as running belonged to a process that ended.
    /// The second in a row sets the model aside.
    func noteLaunch() {
        if defaults.string(forKey: countBuildKey) != build {
            // An update (or the first launch of a build that keeps this): what an older build
            // counted, a load iOS ended to install this one included, is no evidence here.
            defaults.removeObject(forKey: loadingKey)
            defaults.removeObject(forKey: interruptionsKey)
            defaults.set(build, forKey: countBuildKey)
            return
        }
        guard defaults.object(forKey: loadingKey) != nil else { return }
        defaults.removeObject(forKey: loadingKey)
        let interruptions = defaults.integer(forKey: interruptionsKey) + 1
        defaults.set(interruptions, forKey: interruptionsKey)
        if interruptions >= 2 {
            setAside()
        }
    }

    /// Set aside now: two loads in a row ended the process, or one found too little memory,
    /// within the last day and on this build.
    var lastLoadWasInterrupted: Bool {
        guard let at = defaults.object(forKey: setAsideAtKey) as? Double,
              defaults.string(forKey: setAsideBuildKey) == build else { return false }
        return now().timeIntervalSince1970 - at < Self.setAsideDuration
    }

    func begin() {
        defaults.set(now().timeIntervalSince1970, forKey: loadingKey)
        defaults.set(build, forKey: countBuildKey)
    }

    /// Too little memory left to load: set aside for a day so dictation takes another engine.
    func setAside() {
        defaults.set(now().timeIntervalSince1970, forKey: setAsideAtKey)
        defaults.set(build, forKey: setAsideBuildKey)
    }

    /// A load that returned, loaded or not; only a loaded one clears what came before.
    func end(loaded: Bool) {
        defaults.removeObject(forKey: loadingKey)
        if loaded {
            forget()
        }
    }

    /// Forgets interrupted loads.
    func forget() {
        for key in [loadingKey, interruptionsKey, countBuildKey, setAsideAtKey, setAsideBuildKey] {
            defaults.removeObject(forKey: key)
        }
    }
}
#endif
