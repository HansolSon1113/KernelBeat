import Foundation
import Synchronization

/// 화면과 메시지의 언어. 시스템 언어와 관계없이 기본은 영어다.
public enum Language: String, Codable, Sendable, CaseIterable {
    case en, ko

    private static let chosen = Mutex<Language?>(nil)

    /// `KBEAT_LANG` 환경 변수, 저장된 설정, 영어 순으로 정한다.
    public static var current: Language {
        get {
            chosen.withLock { value in
                if let value { return value }
                let saved = (try? Data(contentsOf: Settings.file)).flatMap { try? JSONDecoder().decode(Settings.self, from: $0) }
                let found = ProcessInfo.processInfo.environment["KBEAT_LANG"].flatMap(Language.init) ?? saved?.language ?? .en
                value = found
                return found
            }
        }
        set { chosen.withLock { $0 = newValue } }
    }
}

/// 현재 언어의 문구를 고른다. 번역이 빠지지 않도록 두 언어를 한자리에 둔다.
public func tr(_ english: String, _ korean: String) -> String { Language.current == .ko ? korean : english }
