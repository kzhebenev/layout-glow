import AppKit
import Carbon

// MARK: - Клавиши и раскладки

struct Stroke {
    let keycode: CGKeyCode
    let shift: Bool
    let caps: Bool
}

// MARK: - Поля для паролей

func isPasswordField<S: Sequence>(subrole: String?, hints: S) -> Bool where S.Element == String {
    if subrole == "AXSecureTextField" { return true }
    return hints.contains {
        let hint = $0.lowercased()
        return hint.contains("secure") || hint.contains("password") || hint.contains("пароль")
    }
}

// До 6.5 раскладка запоминалась и для полей пароля
func withoutPasswordFields(_ layouts: [String: String]) -> [String: String] {
    layouts.filter { !$0.key.hasSuffix(":AXSecureTextField") }
}

// MARK: - Удержание ввода на время замены

// Замена слова занимает до полусекунды: стереть, вставить, дождаться
// приложения. Раньше нажатия в это время шли в текст как есть — в старой
// раскладке и куда придётся: перед вставкой («lдолго»), после неё
// («долго lb») или терялись из буфера слова, и следующее слово чинилось
// наполовину («кfr» вместо «как»). Теперь перехват на это время забирает
// нажатия себе и отдаёт их приложению после замены, уже в новой раскладке.
// Класс живёт на двух потоках (перехват и главный), поэтому всё под замком.
struct HeldKey: Equatable {
    let keycode: Int64
    let flags: UInt64
    let down: Bool
    let autorepeat: Bool
}

final class InputGate {
    private let lock = NSLock()
    private var holding = false
    private var held: [HeldKey] = []
    private var heldDown = Set<Int64>()
    private var deadline: TimeInterval = 0
    private var heldTotal = 0

    var isHolding: Bool { lock.lock(); defer { lock.unlock() }; return holding }
    var heldCount: Int { lock.lock(); defer { lock.unlock() }; return heldTotal }

    // Начать удержание. Срок — страховка: если замена зависла, перехват
    // сам заметит просрочку и попросит отдать накопленное
    func begin(now: TimeInterval, limit: TimeInterval) {
        lock.lock()
        holding = true
        deadline = now + limit
        lock.unlock()
    }

    enum Verdict { case pass, hold, holdExpired }

    // Решение по нажатию. `passed` вызывается под замком для пропущенных
    // нажатий: так порядок «пропущено до начала удержания» сохраняется
    // и для того, кто их потом разбирает
    func offer(_ key: HeldKey, now: TimeInterval, passed: () -> Void = {}) -> Verdict {
        lock.lock()
        defer { lock.unlock() }
        guard holding else { passed(); return .pass }
        // Отпускание клавиши, нажатой до удержания, приложение должно увидеть
        if !key.down && !heldDown.contains(key.keycode) { return .pass }
        if key.down { heldDown.insert(key.keycode) } else { heldDown.remove(key.keycode) }
        held.append(key)
        heldTotal += 1
        return now > deadline ? .holdExpired : .hold
    }

    // Забрать накопленное. Пусто — удержание снимается в том же замке,
    // поэтому между «забрал последнее» и «отпустил» ничего не проскочит
    func takeOrRelease() -> [HeldKey] {
        lock.lock()
        defer { lock.unlock() }
        if held.isEmpty {
            holding = false
            heldDown.removeAll()
            return []
        }
        let batch = held
        held.removeAll()
        return batch
    }
}

// Что из набранного во время замены считать началом следующего слова:
// всё после последнего пробела
func strokesAfterLastSpace(_ strokes: [Stroke]) -> [Stroke] {
    guard let index = strokes.lastIndex(where: { $0.keycode == 49 }) else { return strokes }
    return Array(strokes[(index + 1)...])
}

// Дефис и апостроф внутри слова допустимы: «дабл-шифт» разбирается по частям
let wordSeparators: Set<Character> = ["-", "'", "\u{2019}"]

// Знаки, на которых слово считается законченным и проверяется.
// Годятся только те, что остаются знаками в обеих раскладках: клавиши
// «;» и «,» в русской дают «ж» и «б», поэтому проверка идёт через
// punctuationInBothLayouts, иначе слово рвётся посреди буквы.
let boundaryChars: Set<Character> = [",", ";", "!", "?", ")", "]", "}", "\u{00AB}", "\u{00BB}"]

// Знаки, встречающиеся внутри путей, доменов и адресов: на них слово
// не проверяется, чтобы не калечить «com.apple» и «kz@devkz.ru»
let identifierChars: Set<Character> = [".", "/", ":", "@", "_", "\\", "#", "&", "=", "+", "~", "%", "$"]

// Спеллчекер считает валидной любую одиночную букву,
// поэтому однобуквенные слова разрешены только по списку
let singleLetterWords: [String: Set<String>] = [
    "ru": ["я", "в", "и", "к", "с", "у", "а", "о"],
    "en": ["a", "i"],
]

func currentLayoutFullID() -> String {
    guard let src = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue(),
          let ptr = TISGetInputSourceProperty(src, kTISPropertyInputSourceID) else { return "" }
    return Unmanaged<CFString>.fromOpaque(ptr).takeUnretainedValue() as String
}

func currentLayout() -> String {
    let id = currentLayoutFullID()
    return id.components(separatedBy: ".").last ?? id
}

func sourceID(_ s: TISInputSource) -> String {
    guard let p = TISGetInputSourceProperty(s, kTISPropertyInputSourceID) else { return "" }
    return Unmanaged<CFString>.fromOpaque(p).takeUnretainedValue() as String
}

func sourceName(_ s: TISInputSource) -> String {
    guard let p = TISGetInputSourceProperty(s, kTISPropertyLocalizedName) else { return "" }
    return Unmanaged<CFString>.fromOpaque(p).takeUnretainedValue() as String
}

func sourceLang(_ s: TISInputSource) -> String {
    if let p = TISGetInputSourceProperty(s, kTISPropertyInputSourceLanguages),
       let langs = Unmanaged<CFArray>.fromOpaque(p).takeUnretainedValue() as? [String],
       let first = langs.first { return first }
    return "en"
}

func enabledLayouts() -> [TISInputSource] {
    let filter = [kTISPropertyInputSourceCategory as String: kTISCategoryKeyboardInputSource as String,
                  kTISPropertyInputSourceIsSelectCapable as String: true] as CFDictionary
    guard let cfList = TISCreateInputSourceList(filter, false)?.takeRetainedValue() else { return [] }
    return cfList as NSArray as! [TISInputSource]
}

func currentSource() -> TISInputSource? {
    TISCopyCurrentKeyboardInputSource()?.takeRetainedValue()
}

func otherLayout() -> TISInputSource? {
    let cur = currentLayoutFullID()
    return enabledLayouts().first(where: { sourceID($0) != cur })
}

func layout(withID id: String) -> TISInputSource? {
    enabledLayouts().first(where: { sourceID($0) == id })
}

// Раскладка меняется редко, а разбирать её нужно на каждое нажатие.
// Системный вызов тут дорогой: без кэша обработчик перестаёт успевать,
// macOS отключает перехват, и приложение слепнет посреди набора
private var layoutDataCache: [String: Data] = [:]

func keyboardLayoutData(for source: TISInputSource) -> Data? {
    let id = sourceID(source)
    if let cached = layoutDataCache[id] { return cached }
    guard let pointer = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return nil }
    let data = Unmanaged<CFData>.fromOpaque(pointer).takeUnretainedValue() as Data
    layoutDataCache[id] = data
    return data
}

// Что дадут эти клавиши в указанной раскладке
func translate(_ strokes: [Stroke], via source: TISInputSource) -> String {
    guard let data = keyboardLayoutData(for: source) else { return "" }
    return data.withUnsafeBytes { buf -> String in
        guard let layout = buf.bindMemory(to: UCKeyboardLayout.self).baseAddress else { return "" }
        var result = ""
        var deadKeys: UInt32 = 0
        for s in strokes {
            var chars = [UniChar](repeating: 0, count: 4)
            var length = 0
            UCKeyTranslate(layout, s.keycode, UInt16(kUCKeyActionDown),
                           s.shift ? (UInt32(shiftKey) >> 8) & 0xFF : 0,
                           UInt32(LMGetKbdType()), UInt32(kUCKeyTranslateNoDeadKeysBit),
                           &deadKeys, 4, &length, &chars)
            var piece = String(utf16CodeUnits: chars, count: length)
            if s.caps && !s.shift { piece = piece.uppercased() }
            result += piece
        }
        return result
    }
}

// Посимвольная карта одной раскладки в другую (для конвертации выделенного текста)
func charMap(from a: TISInputSource, to b: TISInputSource) -> [Character: Character] {
    var map = [Character: Character]()
    for code in 0...50 {
        for shift in [false, true] {
            let s = [Stroke(keycode: CGKeyCode(code), shift: shift, caps: false)]
            let from = translate(s, via: a)
            let to = translate(s, via: b)
            if let cf = from.first, let ct = to.first, from.count == 1, to.count == 1, cf != ct {
                map[cf] = ct
            }
        }
    }
    return map
}

// MARK: - Разбор слов

func isValidWord(_ word: String, lang: String) -> Bool {
    guard !word.isEmpty else { return false }
    let r = NSSpellChecker.shared.checkSpelling(of: word, startingAt: 0, language: lang,
                                                wrap: false, inSpellDocumentWithTag: 0, wordCount: nil)
    return r.location == NSNotFound
}

// Буквы, между которыми допустимы дефис и апостроф
func isWordLike(_ s: String) -> Bool {
    guard let first = s.first, let last = s.last, first.isLetter, last.isLetter,
          s.allSatisfy({ $0.isLetter || wordSeparators.contains($0) }) else { return false }
    return true
}

// Только буквы (плюс дефис и апостроф) — значит, это слово,
// а не часть пути, адреса или команды с аргументами
func isPureWord(_ s: String) -> Bool {
    !s.isEmpty && s.allSatisfy { $0.isLetter || wordSeparators.contains($0) }
}

// Отделяет хвост из знаков препинания: «привет...» -> («привет», «...»)
func trailingPunctuation(_ s: String) -> (word: String, tail: String) {
    var word = s
    var tail = ""
    while let last = word.last, !last.isLetter, !wordSeparators.contains(last) {
        tail.insert(last, at: tail.startIndex)
        word.removeLast()
    }
    return (word, tail)
}

// Знак ли это в обеих раскладках: «;» в английской — знак, а в русской «ж»,
// и такую клавишу нельзя считать концом слова
func punctuationInBothLayouts(_ stroke: Stroke, _ a: TISInputSource, _ b: TISInputSource) -> Bool {
    let first = translate([stroke], via: a).first
    let second = translate([stroke], via: b).first
    return !(first?.isLetter ?? false) && !(second?.isLetter ?? false)
}

// Какими клавишами набрать этот символ в указанной раскладке
func stroke(for character: Character, in source: TISInputSource) -> Stroke? {
    let target = String(character)
    for code in 0...50 {
        for shift in [false, true] {
            let s = Stroke(keycode: CGKeyCode(code), shift: shift, caps: false)
            if translate([s], via: source) == target { return s }
        }
    }
    return nil
}

func wordParts(_ s: String) -> [String] {
    s.split(whereSeparator: { wordSeparators.contains($0) }).map(String.init)
}

// Осмысленно ли это на данном языке: каждая часть — словарное слово,
// системная команда или однобуквенное слово из списка
func meaningful(_ s: String, lang: String, commands: Set<String> = []) -> Bool {
    let base = String(lang.prefix(2)).lowercased()
    let parts = wordParts(s)
    guard !parts.isEmpty else { return false }
    return parts.allSatisfy { part in
        let lower = part.lowercased()
        if commands.contains(lower) { return true }
        if part.count == 1 { return singleLetterWords[base]?.contains(lower) ?? false }
        return isValidWord(part, lang: lang)
    }
}

// IP-адрес или номер версии: три и более групп цифр через точку,
// возможен порт. Набранное в русской раскладке выглядит как
// «192ю168ю2ю1» — словом это никогда не будет, и правило безопасно
func looksLikeDottedNumber(_ s: String) -> Bool {
    // Хвостовые знаки допустимы: «1.8.6.» в конце предложения — тот же номер
    var trimmed = s
    while let last = trimmed.last, !last.isNumber { trimmed.removeLast() }
    guard !trimmed.isEmpty else { return false }
    let body = trimmed.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
    guard let address = body.first, !address.isEmpty else { return false }
    if body.count == 2 {
        let port = body[1]
        guard !port.isEmpty, port.allSatisfy({ $0.isNumber }) else { return false }
    }
    let groups = address.split(separator: ".", omittingEmptySubsequences: false)
    guard groups.count >= 3 else { return false }
    return groups.allSatisfy { group in
        !group.isEmpty && group.count <= 3 && group.allSatisfy { $0.isNumber }
    }
}

// MARK: - Решение об автоисправлении

struct Decision {
    let correct: Bool
    let reason: String
}

func correctionDecision(typed: String, converted: String,
                        srcLang: String, dstLang: String,
                        commands: Set<String> = [], exceptions: Set<String> = [],
                        capsOn: Bool = false) -> Decision {
    if exceptions.contains(typed.lowercased()) {
        return Decision(correct: false, reason: "в списке исключений")
    }
    // Адреса вроде «192ю168ю2ю1» правим до проверки на «слово целиком»:
    // словом они не являются, но починить их надо
    if looksLikeDottedNumber(converted) && !looksLikeDottedNumber(typed) {
        return Decision(correct: true, reason: "адрес или номер версии")
    }
    // Аббревиатура (HD, СКЗИ): всё заглавными и Caps Lock не был включён
    if !capsOn, typed.rangeOfCharacter(from: .letters) != nil, typed == typed.uppercased() {
        return Decision(correct: false, reason: "аббревиатура")
    }
    guard isWordLike(converted) else {
        return Decision(correct: false, reason: "не слово целиком")
    }
    if meaningful(typed, lang: srcLang, commands: commands) {
        return Decision(correct: false, reason: "валидно в \(srcLang)")
    }
    guard meaningful(converted, lang: dstLang, commands: commands) else {
        return Decision(correct: false, reason: "«\(converted)» невалидно в \(dstLang)")
    }
    return Decision(correct: true, reason: "исправлено")
}

// Сколько слов с конца набрано не в той раскладке. Нужно, чтобы
// конвертация строки не портила начало команды: «git commit -m ntrcn»
// должно превратиться в «git commit -m текст», а не целиком в кириллицу
func wrongLayoutSuffix(typedWords: [String], convertedWords: [String],
                       srcLang: String, dstLang: String, commands: Set<String> = []) -> Int {
    guard typedWords.count == convertedWords.count else { return 0 }
    var count = 0
    for index in stride(from: typedWords.count - 1, through: 0, by: -1) {
        let typed = typedWords[index]
        let converted = convertedWords[index]
        if typed.isEmpty { break }
        // Слово, осмысленное как есть, трогать нельзя: это команда или текст
        if meaningful(typed, lang: srcLang, commands: commands) { break }
        // И результат должен быть похож на слово, а не на мусор
        guard isWordLike(converted) || looksLikeDottedNumber(converted) else { break }
        count += 1
    }
    return count
}

// MARK: - Файловые словари

func supportDirectory() -> URL {
    let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("LayoutGlow")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

// Рабочие файлы: журналы, история, буфер. В режиме дымовых тестов
// уходят в отдельную папку, иначе прогон затирает историю пользователя
func runtimeDirectory() -> URL {
    guard CommandLine.arguments.contains("--smoke-test") else { return supportDirectory() }
    let dir = supportDirectory().appendingPathComponent("smoke")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

// Папка в iCloud Drive: словари, общие для всех маков
func iCloudDirectory() -> URL? {
    let base = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs")
    guard FileManager.default.fileExists(atPath: base.path) else { return nil }
    let dir = base.appendingPathComponent("LayoutGlow")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

// Куда класть словари сейчас: локально или в iCloud
func dictionaryDirectory(iCloud: Bool) -> URL {
    (iCloud ? iCloudDirectory() : nil) ?? supportDirectory()
}

// Список слов: по строке на слово, «#» — комментарий. Перечитывается при изменении файла.
final class WordFile {
    let url: URL
    private let header: String
    private var mtime: Date?
    private(set) var words: Set<String> = []

    init(name: String, header: String, defaults: [String] = [], directory: URL? = nil) {
        self.url = (directory ?? supportDirectory()).appendingPathComponent(name)
        self.header = header
        if !FileManager.default.fileExists(atPath: url.path) {
            let body = ([header] + defaults).joined(separator: "\n") + "\n"
            try? body.write(to: url, atomically: true, encoding: .utf8)
        }
        reload(force: true)
    }

    func reload(force: Bool = false) {
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        let modified = attrs?[.modificationDate] as? Date
        if !force, let modified, let mtime, modified == mtime { return }
        mtime = modified
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return }
        words = Set(text.split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty && !$0.hasPrefix("#") }
            .map { $0.lowercased() })
    }

    func add(_ word: String) {
        let w = word.lowercased()
        guard !words.contains(w) else { return }
        words.insert(w)
        if let handle = try? FileHandle(forWritingTo: url) {
            handle.seekToEndOfFile()
            handle.write((w + "\n").data(using: .utf8)!)
            try? handle.close()
            mtime = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
        }
    }

    func replaceAll(_ list: [String]) {
        let comments = (try? String(contentsOf: url, encoding: .utf8))?
            .split(separator: "\n", omittingEmptySubsequences: false)
            .prefix { $0.trimmingCharacters(in: .whitespaces).hasPrefix("#") }
            .map(String.init) ?? []
        try? (comments + list).joined(separator: "\n").appending("\n")
            .write(to: url, atomically: true, encoding: .utf8)
        reload(force: true)
    }

    func remove(_ word: String) {
        let w = word.lowercased()
        words.remove(w)
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return }
        let kept = text.split(separator: "\n", omittingEmptySubsequences: false)
            .filter { $0.trimmingCharacters(in: .whitespaces).lowercased() != w }
        try? (kept.joined(separator: "\n")).write(to: url, atomically: true, encoding: .utf8)
        reload(force: true)
    }
}

// Словарь вставок: строки вида «ключ = текст»
final class SnippetFile {
    let url: URL
    private var mtime: Date?
    private(set) var items: [String: String] = [:]

    init(name: String, header: String, defaults: [String] = [], directory: URL? = nil) {
        self.url = (directory ?? supportDirectory()).appendingPathComponent(name)
        if !FileManager.default.fileExists(atPath: url.path) {
            let body = ([header] + defaults).joined(separator: "\n") + "\n"
            try? body.write(to: url, atomically: true, encoding: .utf8)
        }
        reload(force: true)
    }

    func reload(force: Bool = false) {
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        let modified = attrs?[.modificationDate] as? Date
        if !force, let modified, let mtime, modified == mtime { return }
        mtime = modified
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return }
        items = SnippetFile.parse(text)
    }

    static func parse(_ text: String) -> [String: String] {
        var result = [String: String]()
        for raw in text.split(separator: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#"),
                  let eq = line.firstIndex(of: "=") else { continue }
            let key = line[line.startIndex..<eq].trimmingCharacters(in: .whitespaces).lowercased()
            let value = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            if !key.isEmpty && !value.isEmpty { result[key] = value }
        }
        return result
    }

    func value(for key: String) -> String? { items[key.lowercased()] }

    // Переписываем файл целиком, сохраняя строки-комментарии сверху
    func replaceAll(_ pairs: [(String, String)]) {
        let comments = (try? String(contentsOf: url, encoding: .utf8))?
            .split(separator: "\n", omittingEmptySubsequences: false)
            .prefix { $0.trimmingCharacters(in: .whitespaces).hasPrefix("#") }
            .map(String.init) ?? []
        let body = pairs.map { "\($0.0) = \($0.1)" }
        try? (comments + body).joined(separator: "\n").appending("\n")
            .write(to: url, atomically: true, encoding: .utf8)
        reload(force: true)
    }

    // true, если файл изменился с прошлой проверки (нужно перерегистрировать сочетания)
    func reloadIfChanged() -> Bool {
        let before = items
        reload()
        return before != items
    }
}

// MARK: - Списки по умолчанию

let defaultCommands = [
    "ls", "cd", "pwd", "cp", "mv", "rm", "mkdir", "rmdir", "touch", "cat", "less", "more", "head", "tail",
    "grep", "egrep", "fgrep", "ripgrep", "rg", "find", "fd", "locate", "which", "whereis", "file", "stat",
    "chmod", "chown", "chgrp", "ln", "df", "du", "mount", "umount", "diskutil", "hdiutil", "fsck",
    "ps", "top", "htop", "kill", "killall", "pkill", "pgrep", "jobs", "bg", "fg", "nohup", "nice", "renice",
    "sudo", "su", "whoami", "id", "groups", "passwd", "chsh", "login", "logout", "exit",
    "echo", "printf", "read", "export", "env", "set", "unset", "alias", "unalias", "source", "eval",
    "sed", "awk", "cut", "sort", "uniq", "tr", "wc", "tee", "xargs", "diff", "patch", "comm", "join", "paste",
    "tar", "gzip", "gunzip", "zip", "unzip", "bzip2", "xz", "zstd",
    "curl", "wget", "ssh", "scp", "sftp", "rsync", "ping", "traceroute", "netstat", "lsof", "dig", "nslookup",
    "host", "ifconfig", "ipconfig", "route", "arp", "nc", "telnet", "iptables", "ufw", "openssl", "ssh-keygen",
    "git", "svn", "hg", "make", "cmake", "gcc", "clang", "swift", "swiftc", "xcodebuild", "xcrun", "lldb",
    "python", "python3", "pip", "pip3", "node", "npm", "npx", "yarn", "pnpm", "deno", "bun",
    "ruby", "gem", "bundle", "rails", "php", "composer", "java", "javac", "gradle", "maven", "mvn",
    "go", "cargo", "rustc", "rustup", "dotnet", "perl", "lua", "julia",
    "docker", "docker-compose", "podman", "kubectl", "helm", "minikube", "kubectx", "kubens",
    "terraform", "ansible", "vagrant", "packer", "pulumi",
    "brew", "port", "apt", "apt-get", "dpkg", "yum", "dnf", "rpm", "pacman", "snap", "flatpak",
    "systemctl", "service", "journalctl", "systemd", "launchctl", "crontab", "at", "screen", "tmux",
    "vim", "vi", "nvim", "nano", "emacs", "code", "open", "pbcopy", "pbpaste", "say", "defaults",
    "man", "info", "help", "history", "clear", "reset", "date", "cal", "uptime", "uname", "hostname",
    "sleep", "watch", "time", "timeout", "seq", "yes", "true", "false", "test",
    "jq", "yq", "sqlite3", "psql", "mysql", "mongo", "redis-cli",
    "softwareupdate", "spctl", "codesign", "xattr", "plutil", "networksetup", "scutil", "sw_vers",
    "caffeinate", "pmset", "system_profiler", "ioreg", "log", "dtrace", "sysctl", "tccutil",
]

let defaultSnippets = [
    "# Вставки: «ключ = текст». Наберите ключ и нажмите Cmd+Option+0.",
    "# Числовые ключи 1-9 вставляются по Cmd+Option+цифра.",
    "кж = Константин Жебенев",
    "1 = kz@devkz.ru",
]

let defaultPresets = [
    "# Пресеты вставки: «номер = текст», вставляются по Ctrl+Option+Cmd+цифра.",
    "1 = kz@devkz.ru",
]

let exceptionsHeader = "# Слова, которые автоисправление не трогает. По строке на слово."
let commandsHeader = "# Системные команды: считаются словами, чтобы «пкуз» превращалось в «grep»."

// MARK: - Разбор сочетаний клавиш

// Клавиши по именам: коды виртуальных клавиш не зависят от раскладки
let namedKeycodes: [String: UInt32] = [
    "0": 29, "1": 18, "2": 19, "3": 20, "4": 21, "5": 23, "6": 22, "7": 26, "8": 28, "9": 25,
    "a": 0, "b": 11, "c": 8, "d": 2, "e": 14, "f": 3, "g": 5, "h": 4, "i": 34, "j": 38,
    "k": 40, "l": 37, "m": 46, "n": 45, "o": 31, "p": 35, "q": 12, "r": 15, "s": 1,
    "t": 17, "u": 32, "v": 9, "w": 13, "x": 7, "y": 16, "z": 6,
    "-": 27, "минус": 27, "=": 24, "равно": 24, "[": 33, "]": 30, ";": 41, "'": 39,
    ",": 43, ".": 47, "/": 44, "`": 50,
    "space": 49, "пробел": 49, "return": 36, "ввод": 36, "tab": 48, "escape": 53, "esc": 53,
    "f1": 122, "f2": 120, "f3": 99, "f4": 118, "f5": 96, "f6": 97, "f7": 98, "f8": 100,
    "f9": 101, "f10": 109, "f11": 103, "f12": 111,
]

struct Hotkey: Equatable {
    let keycode: UInt32
    let modifiers: UInt32
}

// «cmd+opt+-» -> код клавиши и модификаторы Carbon
func parseHotkey(_ text: String) -> Hotkey? {
    let parts = text.lowercased().split(separator: "+").map { $0.trimmingCharacters(in: .whitespaces) }
    guard let keyName = parts.last, !keyName.isEmpty else { return nil }
    var modifiers: UInt32 = 0
    for part in parts.dropLast() {
        switch part {
        case "cmd", "command", "команда": modifiers |= UInt32(cmdKey)
        case "opt", "option", "alt", "альт": modifiers |= UInt32(optionKey)
        case "ctrl", "control", "контрол": modifiers |= UInt32(controlKey)
        case "shift", "шифт": modifiers |= UInt32(shiftKey)
        default: return nil
        }
    }
    guard modifiers != 0, let keycode = namedKeycodes[keyName] else { return nil }
    return Hotkey(keycode: keycode, modifiers: modifiers)
}

// MARK: - Списки по умолчанию для правил и сочетаний

let defaultHotkeys = [
    "# Сочетания: «действие = клавиши». Модификаторы: cmd, opt, ctrl, shift.",
    "# Действия: строка, абзац, ключ, слот-1 ... слот-9.",
    "строка = cmd+opt+-",
    "абзац = cmd+opt+=",
    "ключ = cmd+opt+0",
    "слот-1 = cmd+opt+1",
    "слот-2 = cmd+opt+2",
    "слот-3 = cmd+opt+3",
    "слот-4 = cmd+opt+4",
    "слот-5 = cmd+opt+5",
    "слот-6 = cmd+opt+6",
    "слот-7 = cmd+opt+7",
    "слот-8 = cmd+opt+8",
    "слот-9 = cmd+opt+9",
    "буфер = ctrl+opt+cmd+v",
    "пресет-1 = ctrl+opt+cmd+1",
    "пресет-2 = ctrl+opt+cmd+2",
    "пресет-3 = ctrl+opt+cmd+3",
    "пресет-4 = ctrl+opt+cmd+4",
    "пресет-5 = ctrl+opt+cmd+5",
    "пресет-6 = ctrl+opt+cmd+6",
    "пресет-7 = ctrl+opt+cmd+7",
    "пресет-8 = ctrl+opt+cmd+8",
    "пресет-9 = ctrl+opt+cmd+9",
    "пресет-10 = ctrl+opt+cmd+0",
]

let defaultLayoutRules = [
    "# Правила раскладки: «идентификатор приложения = язык» (ru, en).",
    "# Правило сильнее запоминания: приложение всегда получит указанный язык.",
    "com.apple.Terminal = en",
    "com.googlecode.iterm2 = en",
    "com.termius.mac = en",
    "com.apple.dt.Xcode = en",
    "com.microsoft.VSCode = en",
]

// MARK: - Ссылки, адреса и национальные домены

// Похоже на ссылку, почту или путь: такое конвертировать нельзя
func looksTechnical(_ token: String) -> Bool {
    let t = token.lowercased()
    if t.contains("://") || t.hasPrefix("www.") || t.contains("@") { return true }
    if t.contains("/") || t.contains("\\") { return true }
    if t.contains(":") && t.contains(".") { return true }
    return false
}

// Домен, которому положено быть кириллицей: «.рф» либо он же, набранный
// не в той раскладке, — клавиши «ha» дают «рф»
func isNationalDomain(_ token: String) -> Bool {
    let t = token.lowercased()
    for suffix in [".рф", ".ha"] {
        if t.hasSuffix(suffix) { return true }
        if let range = t.range(of: suffix + "/") , !range.isEmpty { return true }
        if t.contains(suffix + "/") { return true }
    }
    return false
}

// Хост внутри ссылки: между «://» и первым «/» после него
func hostRange(in token: String) -> Range<String.Index>? {
    var start = token.startIndex
    if let scheme = token.range(of: "://") { start = scheme.upperBound }
    let rest = token[start...]
    let end = rest.firstIndex(of: "/") ?? token.endIndex
    return start < end ? start..<end : nil
}

// Конвертация текста с оглядкой на ссылки: обычные слова меняем,
// ссылки, почту и пути оставляем как есть, но кириллический домен
// внутри ссылки всё-таки чиним
func convertTextTokens(_ text: String, map: [Character: Character]) -> String {
    func convert(_ s: Substring) -> String { String(s.map { map[$0] ?? $0 }) }

    var result = ""
    var token = ""
    func flush() {
        guard !token.isEmpty else { return }
        if !looksTechnical(token) {
            result += convert(Substring(token))
        } else if isNationalDomain(token), let host = hostRange(in: token) {
            // В хосте точки и дефисы — разделители, а не буквы:
            // без этого «ujceckeub.ha» дало бы «госуслугиюрф»
            let parts = token[host].split(separator: ".", omittingEmptySubsequences: false)
            let converted = parts.map { part -> String in
                part.split(separator: "-", omittingEmptySubsequences: false)
                    .map { convert($0) }.joined(separator: "-")
            }.joined(separator: ".")
            result += token[token.startIndex..<host.lowerBound] + converted + token[host.upperBound...]
        } else {
            result += token
        }
        token = ""
    }
    for ch in text {
        if ch.isWhitespace || ch.isNewline {
            flush()
            result.append(ch)
        } else {
            token.append(ch)
        }
    }
    flush()
    return result
}
