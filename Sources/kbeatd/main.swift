import Foundation
import KBCore
import KBProtocol

setvbuf(stdout, nil, _IOLBF, 0)
signal(SIGPIPE, SIG_IGN)
signal(SIGHUP, SIG_IGN)
_ = setsid()        // 터미널에서 시작해도 Ctrl+C에 함께 꺼지지 않는다

do {
    try KBPaths.prepare()
    // 동시에 두 개가 떠서 소켓과 커널을 다투지 않게 한다.
    let lock = open(KBPaths.home.appending(path: "kbeatd.lock").path, O_CREAT | O_RDWR | O_CLOEXEC, 0o600)
    guard lock >= 0, flock(lock, LOCK_EX | LOCK_NB) == 0 else {
        print("already running")
        exit(0)
    }
    let daemon = try Daemon()
    daemon.start()
    print("\(Date().ISO8601Format()) started (pid \(getpid()))")
    dispatchMain()
} catch {
    print("failed to start: \(error.localizedDescription)")
    exit(1)
}
