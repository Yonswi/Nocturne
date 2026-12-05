import Foundation

enum SleepCommand {
    static func run(_ path: String, _ arguments: [String]) throws -> String {
        let process = Process()
        let output = Pipe()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        process.environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LC_ALL": "C"]
        process.standardOutput = output
        process.standardError = output
        process.standardInput = FileHandle.nullDevice
        try process.run()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        try? output.fileHandleForReading.close()
        process.waitUntilExit()

        let message = String(decoding: data, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard process.terminationStatus == 0 else {
            throw Failure(message: message.isEmpty ? "Код ошибки \(process.terminationStatus)." : message)
        }
        return message
    }

    static func runGuardian(lease: URL, owner: Int32) throws {
        let lock = lease.deletingLastPathComponent().appendingPathComponent("nocturne-session.lock")
        _ = try run("/usr/bin/lockf", [
            "-k", "-t", "0", lock.path, "/bin/sh", "-c", guardian, "nocturne", lease.path, String(owner)
        ])
    }

    static func passwordlessAvailable() -> Bool {
        ["0", "1"].allSatisfy { value in
            let args = ["-n", "-k", "-ll", "-u", "root", "--", "/usr/bin/pmset", "-a", "disablesleep", value]
            guard let listing = try? run("/usr/bin/sudo", args) else { return false }
            return permitsWithoutPassword(listing)
        }
    }

    // sudo can successfully list PASSWD grants. Its last matching command tag wins.
    static func permitsWithoutPassword(_ listing: String) -> Bool {
        var permitted = false
        for line in listing.components(separatedBy: .newlines) {
            let field = line.trimmingCharacters(in: .whitespaces)
            if field.hasPrefix("Sudoers entry:") {
                permitted = false
            } else if field.hasPrefix("Options:") {
                for option in field.dropFirst("Options:".count).split(separator: ",") {
                    switch option.trimmingCharacters(in: .whitespaces) {
                    case "!authenticate": permitted = true
                    case "authenticate": permitted = false
                    default: break
                    }
                }
            }
        }
        return permitted
    }

    static func installPasswordlessRule() throws {
        let rulePath = "/private/etc/sudoers.d/nocturne_\(getuid())"
        if !FileManager.default.fileExists(atPath: rulePath) {
            _ = try administrator(["/bin/sh", "-c", installRule, "nocturne", String(getuid())])
        }
        guard passwordlessAvailable() else {
            throw Failure(message: "Правило установлено, но действующая политика sudo не разрешает обе команды без пароля.")
        }
    }

    private static func administrator(_ arguments: [String]) throws -> String {
        do {
            return try run("/usr/bin/osascript", [
                "-e", "on run argv",
                "-e", "do shell script (item 1 of argv) with administrator privileges",
                "-e", "end run",
                arguments.map(shellQuote).joined(separator: " "),
            ])
        } catch let failure as Failure where failure.message.contains("(-128)") {
            throw CancellationError()
        }
    }

    private static func shellQuote(_ argument: String) -> String {
        "'" + argument.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    // The guardian outlives the menu bar process and owns both writes to pmset.
    private static let guardian = #"""
    set -eu
    lease=$1
    owner=$2
    set_sleep() {
        /usr/bin/sudo -n -k -u root -- /usr/bin/pmset -a disablesleep "$1"
    }
    app_is_running() {
        [ -d "$lease" ] && kill -0 "$owner" 2>/dev/null
    }
    restore() {
        trap '' HUP INT TERM
        while :; do
            if set_sleep 0 >/dev/null 2>&1; then
                check=0
                sleep_is_disabled || check=$?
                [ "$check" -eq 1 ] && break
            fi
            /bin/sleep 3
        done
        if ! kill -0 "$owner" 2>/dev/null; then
            /bin/rm -f "$lease/ready"
            /bin/rmdir "$lease" 2>/dev/null || :
        fi
    }
    sleep_is_disabled() {
        settings=$(/usr/bin/pmset -g) || return 2
        printf '%s\n' "$settings" | /usr/bin/awk 'tolower($1) == "sleepdisabled" && ($2 == "0" || $2 == "1") { found=1; disabled=$2 } END { if (!found) exit 2; exit !disabled }'
    }
    app_is_running || exit 0
    check=0
    sleep_is_disabled || check=$?
    if [ "$check" -eq 0 ]; then
        printf '%s\n' 'SleepDisabled уже включён в macOS.' >&2
        exit 1
    fi
    if [ "$check" -ne 1 ]; then
        printf '%s\n' 'macOS не сообщила текущее состояние SleepDisabled.' >&2
        exit 1
    fi
    app_is_running || exit 0
    trap 'exit 143' HUP INT TERM
    trap restore EXIT
    if ! set_sleep 1; then
        check=0
        sleep_is_disabled || check=$?
        if [ "$check" -eq 1 ]; then trap - EXIT; fi
        exit 1
    fi
    for attempt in 1 2 3 4 5; do
        app_is_running || exit 0
        if sleep_is_disabled; then
            /usr/bin/touch "$lease/ready"
            kill -USR1 "$owner"
            break
        fi
        if [ "$attempt" -eq 5 ]; then
            printf '%s\n' 'macOS не подтвердила включение SleepDisabled.' >&2
            exit 1
        fi
        /bin/sleep 1
    done
    while app_is_running; do /bin/sleep 1; done
    """#

    private static let installRule = #"""
    set -eu
    directory=/private/etc/sudoers.d
    case "$1" in ''|*[!0-9]*) exit 1 ;; esac
    target=$directory/nocturne_$1
    [ -d "$directory" ] || exit 1
    temporary=$(/usr/bin/mktemp "$directory/.nocturne.XXXXXX")
    trap '/bin/rm -f "$temporary"' EXIT
    printf '#%s ALL=(root) NOPASSWD: /usr/bin/pmset -a disablesleep 0, /usr/bin/pmset -a disablesleep 1\n' "$1" > "$temporary"
    /usr/sbin/chown root:wheel "$temporary"
    /bin/chmod 0440 "$temporary"
    /usr/sbin/visudo -c -f "$temporary"
    if ! /bin/ln "$temporary" "$target"; then
        [ -f "$target" ] && [ ! -L "$target" ] && /usr/bin/cmp -s "$temporary" "$target"
    fi
    """#
}
