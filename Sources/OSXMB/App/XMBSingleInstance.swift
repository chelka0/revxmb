import Foundation
#if canImport(Darwin)
import Darwin
#endif

// ============================================================================
// OSXMB — Single Instance (уже запущенный клиент)
// ----------------------------------------------------------------------------
// Просьба пользователя: «сделай проверку на уже запущенный клиент — если он уже запущен, то выдай ошибку».
//
// Второй экземпляр нарисовал бы вторые обои поверх первых (два desktop-level окна, два рендерера, двойная нагрузка на
// GPU), поэтому копия, которой блокировка не досталась, показывает ошибку и завершается, ничего не создавая: ни окон,
// ни значка в меню-баре, ни настроек не сохраняет.
//
// Механизм — `flock(LOCK_EX | LOCK_NB)` на файле `~/Library/Application Support/OSXMB/osxmb.lock` (рядом с библиотекой
// конфигов, `XMBConfiguratorModel.libraryDirectory`):
//   * блокировка снимается ядром при любом завершении процесса, в том числе при падении и `kill -9` — «залипших»
//     блокировок после сбоя не бывает (в отличие от PID-файла без flock или от поиска по bundle id);
//   * срабатывает и для двух разных копий приложения (например, одна в `/Applications`, другая в `~/Downloads`), у
//     которых поиск по bundle id ничего бы не нашёл;
//   * атомарна, поэтому два одновременных запуска решаются корректно: один получает блокировку, второй — ошибку.
// В файл пишется PID владельца, чтобы вторая копия могла назвать его в ошибке.
//
// `--selftest` (CI) блокировку не берёт и не проверяет: он не создаёт окон. Если файл блокировки создать не удалось
// (нет прав, странная ФС) — приложение запускается как обычно и лишь пишет причину в stderr: отказывать в запуске из-за
// непроверенной блокировки хуже, чем рискнуть вторым экземпляром.
// ============================================================================

/// Outcome of the single-instance check at launch.
public enum XMBSingleInstanceOutcome: Equatable {
    /// This copy owns the lock: run normally.
    case acquired
    /// Another copy is already running: show `XMBSingleInstanceLock.report` and quit.
    case alreadyRunning(pid: pid_t?, lockPath: String)
    /// The lock could not be checked at all (permissions, filesystem): run anyway, only log `reason`.
    case unavailable(reason: String, lockPath: String)
}

/// Texts of the "already running" error: the dialog for the user and the line for the console / Console.app.
public struct XMBSingleInstanceReport: Equatable {
    public var title: String
    public var message: String
    public var consoleLine: String

    public init(title: String, message: String, consoleLine: String) {
        self.title = title
        self.message = message
        self.consoleLine = consoleLine
    }
}

/// Per-user lock that keeps a single OSXMB client on screen. Create one per process and keep it alive (`XMBAppDelegate`
/// owns it); the kernel drops the lock when the process dies.
public final class XMBSingleInstanceLock {
    public static let fileName = "osxmb.lock"

    /// `~/Library/Application Support/OSXMB/osxmb.lock` — the same base directory as the config library.
    public static var defaultLockURL: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Library/Application Support")
        return base.appendingPathComponent("OSXMB", isDirectory: true).appendingPathComponent(fileName)
    }

    /// Descriptor of the held lock (`-1` = not held).
    private var descriptor: Int32 = -1
    /// Path this lock was taken on (kept for the error text).
    public private(set) var lockPath: String?

    public var isHeld: Bool {
        descriptor >= 0
    }

    public init() {}

    deinit {
        release()
    }

    /// Takes the lock (never waits): `at` defaults to `defaultLockURL`, the self-test passes a temporary path.
    @discardableResult
    public func acquire(at url: URL? = nil) -> XMBSingleInstanceOutcome {
        let target = url ?? Self.defaultLockURL
        let path = target.path
        lockPath = path
        guard descriptor < 0 else {
            return .acquired  // already ours
        }

        let directory = target.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            return .unavailable(reason: "cannot create \(directory.path): \(error.localizedDescription)", lockPath: path)
        }

        // Create when missing, never truncate: the current owner's PID must survive our open
        let opened = open(path, O_RDWR | O_CREAT, mode_t(0o644))
        guard opened >= 0 else {
            return .unavailable(reason: "cannot open \(path): errno \(errno)", lockPath: path)
        }
        guard flock(opened, LOCK_EX | LOCK_NB) == 0 else {
            let failure = errno
            close(opened)
            if failure == EWOULDBLOCK {
                return .alreadyRunning(pid: Self.pidOfHolder(at: target), lockPath: path)
            }
            return .unavailable(reason: "cannot lock \(path): errno \(failure)", lockPath: path)
        }

        descriptor = opened
        // Publish our PID so the next copy can name it in the error
        ftruncate(opened, 0)
        lseek(opened, 0, SEEK_SET)
        let pidText = "\(getpid())\n"
        pidText.withCString { pointer in
            _ = write(opened, pointer, strlen(pointer))
        }
        return .acquired
    }

    /// Gives the lock up (also called from `deinit`). The file itself stays: deleting it would race with a copy that
    /// has just opened it.
    public func release() {
        guard descriptor >= 0 else {
            return
        }
        flock(descriptor, LOCK_UN)
        close(descriptor)
        descriptor = -1
    }

    /// PID written by the current owner, `nil` when it is missing, unreadable, garbage or no longer alive.
    public static func pidOfHolder(at url: URL) -> pid_t? {
        guard let text = try? String(contentsOf: url, encoding: .utf8) else {
            return nil
        }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let pid = pid_t(trimmed), pid > 0 else {
            return nil
        }
        // A leftover PID of a process that is gone: `kill(pid, 0)` fails with ESRCH (EPERM means it is alive)
        if kill(pid, 0) == 0 || errno == EPERM {
            return pid
        }
        return nil
    }

    /// Texts of the error shown by a copy that did not get the lock.
    public static func report(pid: pid_t?, lockPath: String) -> XMBSingleInstanceReport {
        let who = pid.map { " (PID \($0))" } ?? ""
        return XMBSingleInstanceReport(
            title: "OSXMB уже запущен",
            message: "Обои рисует другой экземпляр приложения\(who). Закройте его через значок OSXMB в меню-баре → "
                + "«Выход» (или ⌘Q), а затем запустите приложение снова.\n\n"
                + "Второй экземпляр закрыт, ничего не меняя: окна обоев, значок в меню-баре и настройки не тронуты.\n"
                + "Защита от повторного запуска: \(lockPath)",
            consoleLine: "OSXMB: another instance is already running\(who); lock \(lockPath). "
                + "This copy draws nothing and exits."
        )
    }
}
