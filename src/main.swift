import Foundation
import LocalAuthentication
import Security

let programName = "lpw"
// The Makefile reads this line to fill in the bundle's version, so the two
// cannot drift. Keep the format `let version = "x.y.z"`.
let version = "1.1.0"
let account = NSUserName()

let exitError: Int32 = 1
let exitNotFound: Int32 = 2
let exitCancelled: Int32 = 3
let exitUsage: Int32 = 64

let usageText = """
Usage: \(programName) add <item name>                  Prompt for a password and store it
       \(programName) read [-s sep] <item name>...  Print the stored passwords
       \(programName) view <item name>                 Show the item's details
       \(programName) del <item name>                  Delete the stored password
       \(programName) list                             List the stored item names
       \(programName) export                           Write every password to stdout
       \(programName) import [-f]                      Read an export from stdin
       \(programName) version                          Print the version

Given several names, read asks for Touch ID once and prints the passwords in
order, separated by a NUL byte. Use -s to choose another separator, and -- to
end the options before a name that starts with a dash.

Passwords live in the data protection keychain under the account "\(account)".
Each item carries a Touch ID access control, so macOS itself demands Touch ID,
or your login password where Touch ID is unavailable, before releasing a
password to any process.

Exit codes: 0 ok, 1 error, 2 no such item, 3 cancelled, 64 usage.
"""

func emit(_ text: String, to handle: FileHandle) {
    handle.write(Data(text.utf8))
}

func fail(_ message: String, _ code: Int32 = exitError) -> Never {
    emit("\(programName): \(message)\n", to: FileHandle.standardError)
    exit(code)
}

func describe(_ status: OSStatus) -> String {
    (SecCopyErrorMessageString(status, nil) as String?) ?? "OSStatus \(status)"
}

// MARK: - Terminal input

private var savedTerminal: termios?

private func restoreTerminal() {
    guard var saved = savedTerminal else { return }
    tcsetattr(STDIN_FILENO, TCSAFLUSH, &saved)
    savedTerminal = nil
}

func readPassword(_ prompt: String) -> String {
    var term = termios()
    guard tcgetattr(STDIN_FILENO, &term) == 0 else { fail("could not read terminal settings") }
    savedTerminal = term

    signal(SIGINT) { _ in
        restoreTerminal()
        _exit(130)
    }

    term.c_lflag &= ~tcflag_t(ECHO)
    tcsetattr(STDIN_FILENO, TCSAFLUSH, &term)
    defer {
        restoreTerminal()
        signal(SIGINT, SIG_DFL)
    }

    emit(prompt, to: FileHandle.standardError)
    let line = readLine(strippingNewline: true) ?? ""
    emit("\n", to: FileHandle.standardError)
    return line
}

// Redirected stdin is taken whole, minus one trailing line ending, so a
// password that is not valid UTF-8 or that ends in whitespace survives intact.
func collectPassword(_ name: String) -> Data {
    guard isatty(STDIN_FILENO) == 1 else {
        var data = FileHandle.standardInput.readDataToEndOfFile()
        if data.last == 0x0A { data.removeLast() }
        if data.last == 0x0D { data.removeLast() }
        guard !data.isEmpty else { fail("no password on standard input") }
        return data
    }

    let password = readPassword("Password for '\(name)': ")
    guard !password.isEmpty else { fail("password cannot be empty") }
    guard password == readPassword("Retype password: ") else { fail("passwords do not match") }
    return Data(password.utf8)
}

func confirm(_ prompt: String) -> Bool {
    emit(prompt, to: FileHandle.standardError)
    guard let reply = readLine(strippingNewline: true)?.lowercased() else { return false }
    return reply == "y" || reply == "yes"
}

// MARK: - Keychain

func itemQuery(_ name: String) -> [String: Any] {
    [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: name,
        kSecAttrAccount as String: account,
        kSecUseDataProtectionKeychain as String: true,
    ]
}

// Looks for the item without asking for the password data, so it never
// prompts. An item that exists but needs authentication reports
// errSecInteractionNotAllowed, which still means it is there.
func itemExists(_ name: String) -> Bool {
    var query = itemQuery(name)
    query[kSecReturnAttributes as String] = true

    let context = LAContext()
    context.interactionNotAllowed = true
    query[kSecUseAuthenticationContext as String] = context

    return SecItemCopyMatching(query as CFDictionary, nil) != errSecItemNotFound
}

func touchIDAccessControl() -> SecAccessControl {
    var accessError: Unmanaged<CFError>?
    guard let access = SecAccessControlCreateWithFlags(
        nil,
        kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
        .userPresence,
        &accessError
    ) else {
        let reason = (accessError?.takeRetainedValue() as Error?)?.localizedDescription
            ?? "unknown error"
        fail("could not set up Touch ID protection: \(reason)")
    }
    return access
}

// Pass a context to reuse one authentication across several keychain calls in
// the same process. See exportItems().
func authenticate(reason: String, using context: LAContext = LAContext()) {
    var availabilityError: NSError?
    guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &availabilityError) else {
        fail(availabilityError?.localizedDescription ?? "Touch ID is not available")
    }

    let semaphore = DispatchSemaphore(value: 0)
    var authorised = false
    var message = "authentication failed"
    var code = exitError

    context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) { success, error in
        authorised = success
        if let error {
            message = error.localizedDescription
            switch (error as? LAError)?.code {
            case .userCancel, .appCancel, .systemCancel:
                code = exitCancelled
            default:
                break
            }
        }
        semaphore.signal()
    }
    semaphore.wait()

    guard authorised else { fail(message, code) }
}

// MARK: - Commands

func addItem(_ name: String) {
    let replacing = itemExists(name)
    if replacing {
        guard isatty(STDIN_FILENO) == 1 else { fail("'\(name)' already exists") }
        guard confirm("'\(name)' already exists. Replace it? [y/N] ") else {
            fail("cancelled", exitCancelled)
        }
    }

    authenticate(reason: "store the password for '\(name)' in your keychain")

    let password = collectPassword(name)
    let access = touchIDAccessControl()

    if replacing {
        let status = SecItemDelete(itemQuery(name) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            fail("could not replace '\(name)': \(describe(status))")
        }
    }

    var item = itemQuery(name)
    item[kSecAttrLabel as String] = name
    item[kSecValueData as String] = password
    item[kSecAttrAccessControl as String] = access

    let status = SecItemAdd(item as CFDictionary, nil)
    guard status == errSecSuccess else { fail("could not store '\(name)': \(describe(status))") }
    recordAdded(name)
}

// Returns nil when there is no such item.
func fetchPassword(_ name: String, using context: LAContext) -> Data? {
    var query = itemQuery(name)
    query[kSecReturnData as String] = true
    query[kSecMatchLimit as String] = kSecMatchLimitOne
    query[kSecUseAuthenticationContext as String] = context

    var result: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &result)

    switch status {
    case errSecSuccess:
        guard let data = result as? Data else { fail("'\(name)' does not hold data") }
        return data
    case errSecItemNotFound:
        return nil
    case errSecUserCanceled:
        fail("cancelled", exitCancelled)
    default:
        fail("could not read '\(name)': \(describe(status))")
    }
}

func writePasswords(_ passwords: [Data], separatedBy separator: Data) {
    var output = Data()
    for (index, password) in passwords.enumerated() {
        if index > 0 { output.append(separator) }
        output.append(password)
    }
    FileHandle.standardOutput.write(output)
    // A newline is for a human reading the terminal. Redirected output
    // stays byte for byte what was stored.
    if isatty(STDOUT_FILENO) == 1 {
        emit("\n", to: FileHandle.standardOutput)
    }
}

func readItem(_ name: String) {
    let context = LAContext()
    context.localizedReason = "read the password for '\(name)' from your keychain"

    guard let password = fetchPassword(name, using: context) else {
        fail("no password found for '\(name)'", exitNotFound)
    }
    writePasswords([password], separatedBy: Data())
}

func readItems(_ names: [String], separatedBy separator: Data) {
    for name in names where !itemExists(name) {
        fail("no password found for '\(name)'", exitNotFound)
    }

    // One authentication covers every read below. See exportItems().
    let context = LAContext()
    context.touchIDAuthenticationAllowableReuseDuration =
        LATouchIDAuthenticationMaximumAllowableReuseDuration
    authenticate(reason: "read \(count(names.count)) from your keychain", using: context)

    let passwords = names.map { name in
        guard let password = fetchPassword(name, using: context) else {
            fail("no password found for '\(name)'", exitNotFound)
        }
        guard password.range(of: separator) == nil else {
            fail("the password for '\(name)' contains the separator. Choose another with -s",
                exitUsage)
        }
        return password
    }
    writePasswords(passwords, separatedBy: separator)
}

// Details of an item, none of which is secret. It still needs a Touch ID check:
// the data protection keychain gates an access controlled item for matching,
// not merely for its data, so an attributes-only query authenticates too.
func viewItem(_ name: String) {
    var query = itemQuery(name)
    query[kSecReturnAttributes as String] = true
    query[kSecMatchLimit as String] = kSecMatchLimitOne

    let context = LAContext()
    context.localizedReason = "show the details of '\(name)'"
    query[kSecUseAuthenticationContext as String] = context

    var result: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &result)

    switch status {
    case errSecSuccess:
        guard let attributes = result as? [String: Any] else {
            fail("unexpected keychain payload")
        }
        report(name, attributes)
    case errSecItemNotFound:
        fail("no password found for '\(name)'", exitNotFound)
    case errSecUserCanceled:
        fail("cancelled", exitCancelled)
    default:
        fail("could not inspect '\(name)': \(describe(status))")
    }
}

private let accessibilityNames: [(CFString, String)] = [
    (kSecAttrAccessibleWhenUnlockedThisDeviceOnly, "when unlocked, this device only"),
    (kSecAttrAccessibleWhenUnlocked, "when unlocked"),
    (kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly, "after first unlock, this device only"),
    (kSecAttrAccessibleAfterFirstUnlock, "after first unlock"),
    (kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly, "when a passcode is set, this device only"),
]

private func report(_ name: String, _ attributes: [String: Any]) {
    let stamp = DateFormatter()
    stamp.dateFormat = "yyyy-MM-dd HH:mm:ss"

    var rows: [(String, String)] = [("name", name)]

    if let label = attributes[kSecAttrLabel as String] as? String, label != name {
        rows.append(("label", label))
    }
    rows.append(("account", attributes[kSecAttrAccount as String] as? String ?? "-"))
    if attributes[kSecAttrAccessControl as String] != nil {
        rows.append(("protection", "Secure Enclave, user presence"))
    }
    if let accessible = attributes[kSecAttrAccessible as String] as? String {
        let readable = accessibilityNames.first { accessible == $0.0 as String }?.1
        rows.append(("readable", readable ?? accessible))
    }
    rows.append(("access group", attributes[kSecAttrAccessGroup as String] as? String ?? "-"))
    rows.append((
        "syncs to iCloud",
        (attributes[kSecAttrSynchronizable as String] as? Bool ?? false) ? "yes" : "no"
    ))
    if let created = attributes[kSecAttrCreationDate as String] as? Date {
        rows.append(("created", stamp.string(from: created)))
    }
    if let modified = attributes[kSecAttrModificationDate as String] as? Date {
        rows.append(("modified", stamp.string(from: modified)))
    }

    let width = rows.map { $0.0.count }.max() ?? 0
    for (key, value) in rows {
        print(key.padding(toLength: width, withPad: " ", startingAt: 0) + "  " + value)
    }
}

// MARK: - Name index
//
// Reading the attributes of a Touch ID protected item costs about 2.4 seconds,
// so enumerating them to list names takes that long per stored password. The
// names are therefore mirrored in one plain item, which reads instantly. It
// holds no password data, only the names, and lives in the same access group as
// everything else.

let indexService = ".lpw-index"

func indexQuery() -> [String: Any] {
    [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: indexService,
        kSecAttrAccount as String: account,
        kSecUseDataProtectionKeychain as String: true,
    ]
}

func readIndex() -> [String]? {
    var query = indexQuery()
    query[kSecReturnData as String] = true
    query[kSecMatchLimit as String] = kSecMatchLimitOne

    var result: CFTypeRef?
    guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
          let data = result as? Data,
          let names = try? JSONDecoder().decode([String].self, from: data)
    else {
        return nil
    }
    return names
}

func writeIndex(_ names: [String]) {
    let sorted = names.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    guard let data = try? JSONEncoder().encode(sorted) else { return }

    let status = SecItemUpdate(
        indexQuery() as CFDictionary,
        [kSecValueData as String: data] as CFDictionary
    )
    if status == errSecSuccess { return }

    if status == errSecItemNotFound {
        var item = indexQuery()
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        let addStatus = SecItemAdd(item as CFDictionary, nil)
        if addStatus != errSecSuccess {
            emit("\(programName): warning: could not write the name index: "
                + "\(describe(addStatus))\n", to: FileHandle.standardError)
        }
        return
    }

    emit("\(programName): warning: could not update the name index: \(describe(status))\n",
         to: FileHandle.standardError)
}

// The slow path, used to build the index the first time and whenever it has
// gone missing.
func enumerateNames() -> [String] {
    let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrAccount as String: account,
        kSecUseDataProtectionKeychain as String: true,
        kSecMatchLimit as String: kSecMatchLimitAll,
        kSecReturnAttributes as String: true,
    ]

    var result: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &result)
    switch status {
    case errSecSuccess:
        return ((result as? [[String: Any]]) ?? [])
            .compactMap { $0[kSecAttrService as String] as? String }
            .filter { $0 != indexService }
    case errSecItemNotFound:
        return []
    default:
        fail("could not list passwords: \(describe(status))")
    }
}

func recordAdded(_ name: String) {
    var names = readIndex() ?? enumerateNames()
    guard !names.contains(name) else { return }
    names.append(name)
    writeIndex(names)
}

func recordRemoved(_ name: String) {
    var names = readIndex() ?? enumerateNames()
    names.removeAll { $0 == name }
    writeIndex(names)
}

func listItems() {
    var names = readIndex()
    if names == nil {
        let enumerated = enumerateNames()
        writeIndex(enumerated)
        names = enumerated
    }

    let sorted = (names ?? []).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    if sorted.isEmpty {
        emit("no passwords stored\n", to: FileHandle.standardError)
    }
    for name in sorted {
        print(name)
    }
}

func deleteItem(_ name: String) {
    guard itemExists(name) else { fail("no password found for '\(name)'", exitNotFound) }

    if isatty(STDIN_FILENO) == 1 {
        guard confirm("Delete '\(name)'? [y/N] ") else { fail("cancelled", exitCancelled) }
    }

    authenticate(reason: "delete the password for '\(name)' from your keychain")

    let status = SecItemDelete(itemQuery(name) as CFDictionary)
    switch status {
    case errSecSuccess:
        recordRemoved(name)
        emit("Deleted '\(name)'.\n", to: FileHandle.standardError)
    case errSecItemNotFound:
        fail("no password found for '\(name)'", exitNotFound)
    default:
        fail("could not delete '\(name)': \(describe(status))")
    }
}

// MARK: - Backup
//
// Keychain items cannot be copied off this Mac: they are bound to the Secure
// Enclave and stored WhenUnlockedThisDeviceOnly, so a file level backup of the
// keychain restores nothing. The only backup is reading the passwords back out
// and writing them somewhere else, which is what these two do.

private struct Archive: Codable {
    let tool: String
    let version: String
    let exported: String
    let account: String
    let items: [Entry]

    struct Entry: Codable {
        let name: String
        let data: String
    }
}

func exportItems() {
    guard isatty(STDOUT_FILENO) == 0 else {
        fail("refusing to write passwords to the terminal. Pipe them somewhere "
            + "encrypted, such as '\(programName) export | age -r KEY > lpw.age'")
    }

    let names = (readIndex() ?? enumerateNames())
        .sorted { $0.localizedStandardCompare($1) == .orderedAscending }
    guard !names.isEmpty else { fail("no passwords stored") }

    // One authentication covers every read below, as long as they all use this
    // context and finish inside its reuse window.
    let context = LAContext()
    context.touchIDAuthenticationAllowableReuseDuration =
        LATouchIDAuthenticationMaximumAllowableReuseDuration
    authenticate(
        reason: "export \(count(names.count)) from your keychain",
        using: context
    )

    var entries: [Archive.Entry] = []
    for name in names {
        guard let data = fetchPassword(name, using: context) else {
            emit("\(programName): warning: '\(name)' is in the index but not in the "
                + "keychain, skipping\n", to: FileHandle.standardError)
            continue
        }
        entries.append(Archive.Entry(name: name, data: data.base64EncodedString()))
    }

    guard !entries.isEmpty else { fail("nothing could be read") }

    let archive = Archive(
        tool: programName,
        version: version,
        exported: ISO8601DateFormatter().string(from: Date()),
        account: account,
        items: entries
    )

    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    guard let json = try? encoder.encode(archive) else { fail("could not build the export") }

    FileHandle.standardOutput.write(json)
    emit("\n", to: FileHandle.standardOutput)
}

func importItems(force: Bool) {
    guard isatty(STDIN_FILENO) == 0 else {
        fail("nothing to import. Pipe an export in, such as "
            + "'age -d lpw.age | \(programName) import'")
    }

    let input = FileHandle.standardInput.readDataToEndOfFile()
    guard !input.isEmpty else { fail("nothing on standard input") }
    guard let archive = try? JSONDecoder().decode(Archive.self, from: input) else {
        fail("standard input is not an \(programName) export")
    }

    // Everything is decoded before anything is stored, so a damaged export
    // fails without leaving half of it in the keychain.
    var pending: [(name: String, data: Data)] = []
    for entry in archive.items {
        guard !entry.name.isEmpty else { fail("the export holds an item with no name") }
        guard entry.name != indexService else {
            fail("the export holds '\(indexService)', which is reserved")
        }
        guard let data = Data(base64Encoded: entry.data), !data.isEmpty else {
            fail("'\(entry.name)' does not hold valid base64 data")
        }
        pending.append((entry.name, data))
    }
    guard !pending.isEmpty else { fail("the export holds no passwords") }

    authenticate(reason: "import \(count(pending.count)) into your keychain")

    let access = touchIDAccessControl()
    var stored: [String] = []
    var skipped: [String] = []

    for (name, data) in pending {
        if itemExists(name) {
            guard force else {
                skipped.append(name)
                continue
            }
            let status = SecItemDelete(itemQuery(name) as CFDictionary)
            guard status == errSecSuccess || status == errSecItemNotFound else {
                fail("could not replace '\(name)': \(describe(status))")
            }
        }

        var item = itemQuery(name)
        item[kSecAttrLabel as String] = name
        item[kSecValueData as String] = data
        item[kSecAttrAccessControl as String] = access

        let status = SecItemAdd(item as CFDictionary, nil)
        guard status == errSecSuccess else {
            fail("could not store '\(name)': \(describe(status))")
        }
        stored.append(name)
    }

    if !stored.isEmpty {
        var names = readIndex() ?? enumerateNames()
        for name in stored where !names.contains(name) { names.append(name) }
        writeIndex(names)
    }

    emit("\(programName): imported \(count(stored.count))\n", to: FileHandle.standardError)
    if !skipped.isEmpty {
        emit("\(programName): skipped \(count(skipped.count)) that already existed: "
            + "\(skipped.joined(separator: ", "))\n", to: FileHandle.standardError)
        emit("\(programName): pass -f to replace them\n", to: FileHandle.standardError)
    }
}

func count(_ number: Int) -> String {
    "\(number) password\(number == 1 ? "" : "s")"
}

// MARK: - Entry point

let arguments = Array(CommandLine.arguments.dropFirst())

guard let command = arguments.first else {
    emit(usageText + "\n", to: FileHandle.standardError)
    exit(exitUsage)
}

func validatedName(_ name: String) -> String {
    guard !name.isEmpty else { fail("item name cannot be empty", exitUsage) }
    guard name != indexService else {
        fail("'\(indexService)' is reserved for \(programName)'s own use", exitUsage)
    }
    return name
}

switch command {
case "add", "view", "del":
    guard arguments.count == 2 else {
        fail("\(command) needs exactly one item name", exitUsage)
    }
    let name = validatedName(arguments[1])

    switch command {
    case "add": addItem(name)
    case "view": viewItem(name)
    default: deleteItem(name)
    }
case "read":
    var separator = Data([0])
    var names: [String] = []
    var remaining = arguments.dropFirst()
    var optionsEnded = false
    while let argument = remaining.popFirst() {
        if optionsEnded || !argument.hasPrefix("-") {
            names.append(validatedName(argument))
            continue
        }
        switch argument {
        case "--":
            optionsEnded = true
        case "-s", "--separator":
            guard let value = remaining.popFirst() else {
                fail("\(argument) needs a separator", exitUsage)
            }
            guard !value.isEmpty else { fail("the separator cannot be empty", exitUsage) }
            separator = Data(value.utf8)
        default:
            fail("unknown option '\(argument)'", exitUsage)
        }
    }

    switch names.count {
    case 0: fail("read needs at least one item name", exitUsage)
    case 1: readItem(names[0])
    default: readItems(names, separatedBy: separator)
    }
case "list":
    guard arguments.count == 1 else { fail("list takes no arguments", exitUsage) }
    listItems()
case "export":
    guard arguments.count == 1 else { fail("export takes no arguments", exitUsage) }
    exportItems()
case "import":
    var force = false
    for argument in arguments.dropFirst() {
        switch argument {
        case "-f", "--force": force = true
        default: fail("unknown option '\(argument)'", exitUsage)
        }
    }
    importItems(force: force)
case "version", "--version":
    print("\(programName) \(version)")
case "help", "-h", "--help":
    print(usageText)
default:
    emit("\(programName): unknown command '\(command)'\n", to: FileHandle.standardError)
    emit(usageText + "\n", to: FileHandle.standardError)
    exit(exitUsage)
}
