import Foundation

// Command lines carry API keys and passwords often enough that they are hidden before leaving the Mac for an assistant.
// All the arguments are matched as one marked-up line, because a flag and its value can be two arguments, two words of a
// script, two strings in a JSON list, or part of one long title that npx gave itself.
enum CommandRedactor {
    private static let hidden = "[hidden]"
    // Assistants are shown far less than this, and one process can carry a megabyte of arguments. Each argument has its own
    // limit, so a long Java classpath doesn't use up the scan before the class name after it.
    private static let maxScannedBytes = 4_096
    private static let maxArgumentBytes = 1_024

    // Private-use characters that mark up the line. An argument opens with `value`, or with `line` when it holds a
    // command line of its own, and closes with `end`. `mask` stands for hidden text until every rule has run.
    private static let value = "\u{E000}"
    private static let line = "\u{E001}"
    private static let end = "\u{E002}"
    private static let mask = "\u{E003}"
    // These follow a name that belongs to a secret: a --flag, a ?name in a web address, or any other.
    private static let flagged = "\u{E004}"
    private static let queried = "\u{E005}"
    private static let named = "\u{E006}"
    // This follows a single-letter flag that takes a password, such as mysql's -p.
    private static let password = "\u{E007}"
    // A ' inside '…' in a script, written as '\'' or '"'"'. A script inside that one does the same to each of those quotes.
    private static let apostrophe = "\u{E008}"

    private typealias Rule = (pattern: NSRegularExpression, template: String)

    static func redact(_ arguments: [String]) -> [String] {
        guard let first = arguments.first else { return [] }
        // A title has lost its quotes, so a secret with spaces in it can only be taken to run on to the next flag.
        let isTitle = first.contains(where: \.isWhitespace) && !first.hasPrefix("/")
        let text = NSMutableString()
        var budget = maxScannedBytes
        var isLine = true
        for argument in arguments {
            let bytes = argument.utf8.prefix(min(budget, maxArgumentBytes))
            let scanned = String(decoding: bytes, as: UTF8.self).unicodeScalars.filter { !("\u{E000}"..."\u{E008}").contains($0) }
            budget -= bytes.count
            text.append((isLine ? line : value) + (bytes.isEmpty && !argument.isEmpty ? mask : String(scanned)) + end)
            isLine = bytes.first == UInt8(ascii: "-") && bytes.last == UInt8(ascii: "c") && String(scanned).wholeMatch(of: /-\w*c/) != nil
        }
        apply(names, to: text)
        markPasswordFlags(in: text)
        apply(isTitle ? titleValues : values, to: text)
        return (text as String).unicodeScalars.split(separator: "\u{E002}", omittingEmptySubsequences: false).dropLast().map { String($0.dropFirst()) }
    }

    private static func apply(_ rules: [Rule], to text: NSMutableString) {
        for rule in rules {
            rule.pattern.replaceMatches(in: text, range: NSRange(location: 0, length: text.length), withTemplate: rule.template)
        }
    }

    private static func markPasswordFlags(in text: NSMutableString) {
        let string = text as String
        let range = NSRange(location: 0, length: text.length)
        let characters = Array(string.utf16)
        var marks: Set<Int> = []
        for (tool, steps) in passwordFlags {
            let steps = steps.map { step in
                Dictionary(uniqueKeysWithValues: step.matches(in: string, range: range).map { ($0.range.lowerBound, $0.range.upperBound) })
            }
            guard steps.allSatisfy({ !$0.isEmpty }) else { continue }
            for name in tool.matches(in: string, range: range) {
                marks.formUnion(passwordFlags(in: characters, after: name.range.upperBound, steps: steps))
            }
        }
        for mark in marks.sorted(by: >) { text.insert(password, at: mark) }
    }

    // Finds where a tool's password flags end in the rest of its command. A ; & | or new line ends the command unless it is
    // quoted, but which quotes open and which close can't always be told: one may end the tool's own path, or be escaped for a
    // script inside this one. So every reading is followed, and the command ends once it has ended in all of them.
    private static func passwordFlags(in text: [unichar], after start: Int, steps: [[Int: Int]]) -> [Int] {
        // The quote each reading is inside of.
        var readings: Set<unichar> = [outside]
        if let next = text[start...].first(where: { $0 != backslash && !nameMarks.contains($0) }), quotes.contains(next) { readings.insert(next) }
        var steps = steps[...]
        var flags: [Int] = []
        var isOwnArgument = true
        var index = start
        while index < text.count {
            if let end = steps.first?[index], isOwnArgument || text[index - 1] == argumentStart {
                if steps.count > 1 { steps.removeFirst() } else { flags.append(end) }
                // After sshpass -p comes a command that may have a -p of its own.
                if !flags.isEmpty, readings == [outside] { break }
            }
            let character = text[index]
            index += 1
            guard isOwnArgument else { continue }
            if character == argumentEnd {
                isOwnArgument = false
                readings = [outside]
            } else if character == backslash, index < text.count, text[index] != backslash, text[index] != argumentEnd {
                if quotes.contains(text[index]) { readings.formUnion(passing(text[index], in: readings)) }
                index += 1
            } else if quotes.contains(character) {
                readings = passing(character, in: readings)
            } else if separators.contains(character) {
                readings.remove(outside)
                if readings.isEmpty { break }
            }
        }
        return flags
    }

    private static func passing(_ quote: unichar, in readings: Set<unichar>) -> Set<unichar> {
        Set(readings.map { $0 == quote ? outside : $0 == outside ? quote : $0 })
    }

    private static let outside: unichar = 0
    private static let backslash = "\\".utf16.first
    private static let argumentStart = value.utf16.first
    private static let argumentEnd = end.utf16.first
    private static let quotes = Set("\"'\(apostrophe)".utf16)
    private static let separators = Set(";&|\n".utf16)
    private static let nameMarks = Set("\(flagged)\(queried)\(named)".utf16)

    // MARK: Pieces of the patterns

    // Any character but these, within one argument.
    private static func not(_ characters: String) -> String { "[^\(characters)\(value)-\(end)]" }

    private static let any = not("")
    private static let quote = #"\\{0,9}(?:"""|'''|["'`\#(apostrophe)])"#
    // A quote with nothing but punctuation after it closes something opened earlier, such as a JSON string.
    private static let closing = #"\\{0,9}["'`\#(apostrophe)](?=[\s,;:)\]}\#(end)])"#
    private static func unclosed(_ stops: String) -> String { #"(?:(?!\#(closing))\#(not(stops)))"# }
    private static let letter = unclosed(#"\s"#)
    // What comes before the first | only saves time.
    private static let word =
        #"(?:\#(not(#"\s$\\"'`\#(apostrophe)"#))++|(?!\#(closing))(?:\\++\#(any)|"(?:\\\#(any)|\#(not(#""\\"#)))*\\?"|\$'(?:\\\#(any)|\#(not(#"'\\"#)))*'|'\#(not("'"))*'|\$\(\#(not("()"))*\)|\#(not(#"\s"#))))++"#
    private static let untilNextFlag = #"(?:(?!\s+(?:--?[a-z]|\w[\w+.-]*://))\#(any))++"#
    // The same quote again, unless a backslash escapes it.
    private static let endQuote = #"(?<!\\)(?:(?:\\\\){1,9}(?=["'`]))?\k<q>"#
    private static let quotedText = #"(?<q>\#(quote))(?:(?!\#(endQuote))\#(any))*+(?:\#(endQuote))?"#
    private static let quoted = #"\#(quotedText)(?:(?<=["'`\#(apostrophe)])(?=[\w\\"'$\#(apostrophe)])\#(word))?"#

    private static let secret = #"(?=[tspkacbjom])(?:token(?!i[sz]|(?<=max[\w-]{0,20}token)s)|secret|(?<!by|com|tres)pass(?!enger|ive|-?through|port|ed|es|ing|with)"#
        + #"|(?<=[_;&?-])pwd|key(?!board|map|word|checking)|auth(?!or(?!i[sz]))|cred|bearer|cookie|session|jwt|mnemonic|(?<![a-z])(?:pat|otp|pw)(?![a-z]))"#
    private static let secretName = #"[\w.%-]*\#(secret)[\[\]\w.%-]*+"#
    private static let anyName = "[\(flagged)-\(named)]"
    private static let anyMark = "[\(flagged)-\(password)]"
    private static let ownName = "[\(flagged)\(named)]"
    // A colon with a space after it, or a name sure enough to do without one, unlike key:generate or app:main.
    private static let header = #"\#(ownName):(?:(?=\s)|(?<=(?:authorization|cookie|passw(?:or)?d|passphrase|(?<![a-z])pass|[\w-](?:key|token|secret))\#(ownName):))"#

    private static let nextArgument = "(?:\(end)[\(value)\(line)])+"
    private static let shellOperator = #"(?:&&|\|\|?|[;<>&]|\d?>\S*)\s"#
    private static let gap = #"(?:\#(nextArgument)|\\*["'`]?(?:\s|\\\n)++(?:<<<\s*)?(?!\#(shellOperator))|\\*["'`]\s*,\s*)"#
    private static let scheme = "(?:(?:basic|bearer|digest|token)\(anyName)?\(gap))?"
    // Another flag means the one before it took no value, and a mask with only punctuation after it is a value already hidden.
    private static let isValue = #"(?!\#(mask)[,;)\]}\#(end)]|\\*["'`]?\#(mask)\#(flagged)|\\*["'`]?(?-i:-[A-Za-z]|--\#(flagWords))[=\s"'`\\\#(end)\#(flagged)-\#(password)]"#
        + #"|\\*["'`]?-(?-i:\#(flagWords))\#(flagged)(?:=|\#(gap)(?!\\*["'`]?-)))"#
    // Words such as jwtSecret, db_password and api-key, which a random secret is not made of.
    private static let flagWords = "[a-z][a-z-]*+(?:[_.]?[A-Z]?[a-z-]+)*+"
    private static let notPort = #"(?!\d{1,5}(?:[/?#\s,;)\]}"'`\#(end)]))"#
    // Docker's -p 3306:3306 or -p $PORT:3306
    private static let port = #"(?:[\d.]+|\$\{?\w*port\w*\}?)"#
    private static let portMapping = #"\\*["'`]?\#(port)(?::\#(port)){1,2}(?:/\w+)?(?:\\*["'`\#(apostrophe)])*[\s,;)\]}\#(end)]"#
    // A Python package and its versions, as in pip install -U 'uvicorn[standard]>=0.2,<1'
    private static let requirement = #"\\*["'`]?[\w.-]+(?:\[[\w.,-]+\])?(?:[<>=!~]=?[\w.*]+,?)+\\*["'`]?[\s\#(end)]"#
    // Between a value and the name after it, within one JSON object, XML tag or YAML entry.
    private static let besideName = #"(?:(?!\n\s*-)\#(not("{}<>"))){0,300}?(?<![\w-])(?:name|key\#(named)?)\\*["'`]?\s*[:=]\s*\\*["'`]?[\w.%/-]*\#(named)"#
    // The rest of the word holds one of these, and isn't an address.
    private static func has(_ marks: String) -> String { #"(?=\\*["'`]?\#(not(#"\s"# + marks))*[\#(marks)](?!//))"# }
    // The switches curl lets -u and -H be joined to, as in -sSLu, without the ones that spell -gpu or rsync's -aH.
    private static let switches = "[#0-9fgijklqsvGIJLMNORSZ]*"

    private static func argument(or unquoted: String) -> String { "(?:(?<=[\(value)\(line)])\(any)+|\(quoted)|\(unquoted))" }

    private static let nameEnd = #"(?![\w.:-])"#
    private static let tool = #"(?:(?<=[\s;&|(/"'`\\\#(value)\#(line)\#(apostrophe)]|\\[nt])"#
        // In --rsh='mysql -p' the tool is run, and in -e DB_HOST=mysql -p 3000 it is only a name.
        + #"|(?<==)(?<=[\#(value)"'\#(apostrophe)][\w.-]{1,60}=)(?=[\w-]+\#(named)?\s))(?<!-name(?:\s|\#(end)\#(value)))"#
        // In ssh mysql -p 2222 the name is another computer's.
        + #"(?!(?<=ssh(?:\s|\#(end)\#(value)))[\w-]+\#(gap)(?-i:-p)\#(gap)\d{1,5}[\s\#(end)])"#

    // Tools whose password flag is a single letter that means something harmless elsewhere. The flag, and the subcommand it
    // belongs to, can come anywhere later in the same command.
    private static let passwordFlags: [(tool: NSRegularExpression, steps: [NSRegularExpression])] = [
        (#"mysql(?:dump|admin|import|check|show|sh|slap|binlog|pump|_upgrade)?|mariadb(?:-\w+)?|mycli|cqlsh|supabase|sshpass"#
            + "|mongo(?:sh|dump|restore|export|import)?|yt-dlp|altool|7z[az]?|(?:un)?rar", nil, "-p"),
        ("twine|poetry|uv", "upload|publish", "-p"),
        ("zip|unzip|sqlcmd|mosquitto_(?:pub|sub)|ssh-keygen", nil, "-P"),
        ("ssh-keygen", nil, "-N"),
        ("openssl", #"enc|aes-[\w-]+"#, "-[kK]"),
        ("https?|xhs?", nil, #"-a(?![\w-]*\#(flagged))"#),
        // curl reads cookies from the file named here unless there is an = in it.
        ("curl", nil, #"-\#(switches)b(?=\#(gap)?\\*["'`]?[\w.%-]+\#(named)?=)"#),
        ("gh", "secret", "(?:-b|--body)=?|<<<"),
        ("sudo", #"-\w*S"#, "<<<"),
        ("kubectl|oc", "secrets?", #"-p(?![\w-]*\#(flagged))|--patch=?"#),
        ("aws|az", "put-parameter|keyvault", "--value=?"),
        ("docker|podman|nerdctl|buildah|skopeo|helm|oras|crane|oc|cf|az", "login", "-p"),
        ("security", "(?:unlock|create)-keychain|set-keychain-password|add-(?:generic|internet)-password", "-p"),
        ("security", "set-keychain-password", "-o"),
        ("security", #"set-[\w-]*partition-list"#, "-k"),
        ("security", "import|export", "-P"),
        (#"security|ldap\w+"#, nil, "-w"),
        ("(?:redis|valkey)-(?:cli|benchmark)", nil, "-a"),
        ("(?:redis|valkey)-cli", nil, "(?i:auth)\(named)(?=\(gap))"),
    ].compactMap { (name: String, subcommand: String?, flag: String) in
        let steps = [subcommand.map { "(?:\($0))\(nameEnd)" }, flag].compactMap(\.self)
        guard let tool = try? NSRegularExpression(pattern: "\(tool)(?>\(name))\(nameEnd)(?!/)", options: .caseInsensitive) else { return nil }
        return (tool, steps.compactMap { try? NSRegularExpression(pattern: #"(?<=[\s"'\#(apostrophe)\#(value)])(?:\#($0))"#) })
    }

    // MARK: Rules

    // The // of an address, with a scheme or without one as in //me:password@server/share.
    private static let slashes = #"(?<![^\s:="'`\#(value)\#(line)\#(apostrophe)])//"#
    // Addresses: user:password@ even with / ? # or @ in the password, a lone token@, and a login cut off before its @.
    private static let addresses: [(kept: String, secret: String)] = [
        (#"\#(value)\#(not(#"\s"'{"#))*?://(?!\[)"#, #"\#(unclosed("/?#:@"))*:\#(notPort)(?:(?!://)\#(unclosed("")))*(?=@)"#),
        (#"\#(slashes)(?!\[)"#, #"\#(unclosed(#"\s/?#:@"#))*:\#(notPort)(?:(?!\#(slashes))\#(letter))*(?=@)"#),
        (#"://(?!git@)"#, #"\#(unclosed(#"\s/?#@"#))+(?=@)"#),
        (#"://(?!\[)\#(unclosed(#"\s/?#:@"#))*:\#(notPort)(?![*$])"#, "\(letter)+"),
        (#"hooks\.slack\.com/\w+/|discord(?:app)?\.com/api/webhooks/|api\.telegram\.org/bot|rtmps?://\#(unclosed(#"\s/"#))+/[\w-]+/"#, "\(letter)+"),
    ]

    private static let names = compile(["'", apostrophe].map { (#"\#($0)\\*"\#($0)\\*"\#($0)|\#($0)\\+\#($0)\#($0)"#, apostrophe) } + addresses.map(hiding) + [
        (#"((?<=[?&#])(?:\#(secretName)|[\w.%-]*(?<![a-z])sig(?:nature)?(?==)))"#, "$1\(queried)"),
        (#"((?<![\w.%?&#-])(?!--?no-)-\#(secretName))"#, "$1\(flagged)"),
        (#"((?<![\w.%?&#-])\#(secretName))(?!\#(flagged))"#, "$1\(named)"),
        // In {"key": "API_KEY", "value": "value"} and the other way round, "key" holds a name and not a secret.
        (#"(?<=["'`]key)\#(named)(?=\\*["'`]\s*:\s*\\*["'`][\w.%/-]+\#(named)\\*["'`])"#
            + #"(?:(?=\#(not("{}")){0,300}["'`]value\\*["'`]\s*:)|(?<=["'`]value\\{0,9}["'`]\s{0,9}:\#(not("{}")){0,300}))"#, ""),
    ])

    private static let values = makeValues(unquoted: word)
    private static let titleValues = makeValues(unquoted: untilNextFlag)

    private static func makeValues(unquoted: String) -> [Rule] {
        let secretValue = argument(or: unquoted)
        // Two of these first look ahead for a name or an @ they need later, only to give up sooner.
        let values: [(kept: String, secret: String)] = [
            // In --token -a1Key2 the last word may be the secret, or a flag with a secret after it, so its mark is kept for that.
            (#"\#(flagged)\#(gap)\#(isValue)\\*["'`\#(apostrophe)]?"#, "(?:" + [(value, end), (#""'`\#(apostrophe)"#, #"\\"'`\#(apostrophe)"#), (#"\s"#, #"=\s"#)]
                .map { #"(?<=[\#($0)])-[\[\]\w.%-]+(?=\#(flagged)[\#($1)])"# }.joined(separator: "|") + ")"),
            // echo password | docker login --password-stdin
            (#"(?<![\w-])(?:echo|printf)\s++"#, #"(?:(?!\s?\||(?:echo|printf)\s)(?:\#(quotedText)|\#(not("|;&\n"))))++(?=\s?\|\s*(?:sudo\s(?:[^|;&]{0,99}\s)?(?-i:-\w*S)|[^|;&]{0,200}(?:password-stdin|chpasswd|--with-token|secret\#(named)\s+set)))"#),
            // Any value of a Kubernetes secret, but not of a config map.
            (#"--from-literal(?:=|\#(gap))(?<=secret\#(named)[\s\S]{1,400})"#, #"(?:(?<=\#(value)(?:--from-literal=)?)\#(any)+|\#(quoted)|\#(word))"#),
            (#"(?:identified\s+(?:with\s+\S{1,60}\s+)?(?:by|as)(?:\s+password\#(named))?|password\#(named)\s+for\s[^=;]{1,99}=)\s*\#(isValue)"#, "(?:\(quoted)|\(word))"),
            // Docker's -p maps a port, even when the image or container is called mysql.
            (#"(?i:auth)\#(named)\#(password)\#(gap)"#, #"\#(secretValue)(?:\#(gap)\#(word))?"#),
            (#"(?<q>\#(quote))-\w\#(password)"#, #"(?:(?!\#(endQuote))\#(any))+"#),
            (#"\#(password)(?:\#(gap)\#(isValue))?+(?!\#(portMapping))"#, #"(?:(?<=\#(value)-\w\#(password))\#(any)+|\#(secretValue))"#),
            // key="NAME" value="value", name="value", "name": "value", ["name"] = 'value', {"name": "NAME", "value": "value"},
            // {"value": "value", "name": "NAME"}, ["--name", "value"], set_name("value")
            (#"(?<![\w-])value\\*["'`]?\s*[:=](?=\#(any)*\#(named))\s*"#, #"(?:\#(quoted)|\#(not("\n}\"'`"))++)(?=\#(besideName))"#),
            (#"\#(anyName)\\*["'`]?\s+value\s*[:=]\s*"#, #"(?:\#(quoted)|\#(not("\n"))+)"#),
            (#"\#(anyName)\\*["'`\])}]*\s*(?:(?::[\w\s.|\[\]]{1,40}(?==))?!?[:=]+>?|(?:\|\||\?\?|or\b)=?)\s*"#, quoted),
            (#"\#(anyName)\\*["'`]\s*,\#(not("{}")){0,300}?["'`]value\\*["'`]\s*:\s*"#, #"(?:\#(quoted)|\#(not(#"\s,}\]"'`"#))+)"#),
            (#"(?:\#(flagged)|\(\\*["'`][\w.%-]+\#(named))\\*["'`]\s*,\s*\#(isValue)"#, quoted),
            (#"(?<=(?:key|token|secret|pass(?:word)?|auth)\#(named))\((?=\s*\\*["'`])"#, #"(?:\#(quotedText)|\#(not("()")))+"#),
            (#"\#(anyName)\\*["'`]?\s*[:=]\s*(?=[\[{])"#, "\(any)+"),
            (#"\#(anyName)\\*["'`]\s*:\s*"#, #"\#(not(#"\s,}\]"'`"#))+"#),
            (#"headers\\*["'`]?\s*[:=(]\s*"#, #"\{(?:\#(quotedText)|\#(not("{}")))*\}?"#),
            // A line of YAML: "password: my pass"
            (#"\n[ -]*+[\w.%-]*+\#(ownName):[ ]+"#, #"(?:\#(quoted)|\#(not("\n"))+)"#),
            // ?name=value&other=1, and a form body with spaces in it, where the rest can't be told apart.
            (#"\#(value)\#(not(#"\s"'`{"#))*?\#(queried)=(?=\#(any)*\s)"#, "\(any)+"),
            ("\(queried)=", "\(unclosed(#"&\s"#))+"),
            // Database settings: "Server=db;Password=my pass;"
            (#";[\w.-]+\#(named)="#, "\(not(";"))+"),
            // An argument that is one name=value or "Header: value" belongs to the secret to its end.
            (#"\#(value)\#(not(#"\s"'`{"#))*?(?:\#(ownName)=|\#(header))"#, "\(any)+"),
            (#"\#(value)(?:-(?-i:\#(switches)H)[\w-]+:|-(?-i:\#(switches)[uU])\#(not(#"\s:=/"#))*:|[\w.-]*header\#(anyName)?=|--(?:proxy-)?user=(?=\#(any)*:))"#, "\(any)+"),
            (#"(?<q>\#(quote))[\w.%-]*(?:\#(ownName)=|\#(header))"#, #"(?:(?!\#(endQuote))\#(any))+"#),
            (#"(?:\#(ownName):\#(nextArgument)|\#(header)\s*)(?!//)\#(scheme)\#(isValue)"#, secretValue),
            // A header or login is only a secret when it has two parts, so python -u and next -H stay readable.
            (#"(?:(?<![\w-])-(?-i:\#(switches)H)|headers?\#(anyName)?)(?:\#(gap)|=)\#(isValue)\#(has(":="))"#, argument(or: untilNextFlag)),
            (#"(?<![\w-])(?:-(?-i:\#(switches)[uU])(?:\#(gap)|=|)|--(?:cert|(?:proxy-)?user)(?:\#(gap)|=))\#(isValue)(?!\#(requirement))\#(has(":,%"))"#, secretValue),
            (#"\#(flagged)\#(gap)\#(scheme)\#(isValue)"#, secretValue),
            (#"(?:authtoken|requirepass|masterauth|(?<!\w)_auth|_(?:key|token|secret|password)|(?<![\w.-])(?:password|bearer))\#(named)\#(gap)(?:is\s+)?(?!(?:value)?[:=]>?\s|\\*["'`][\w.-]*\\*["'`]\s*:)\#(isValue)"#, secretValue),
            (#"(?<![\w-])(?:setenv|set\#(gap)-\w*x\w*)\#(gap)[\w-]+\#(named)\#(gap)"#, secretValue),
            (#"\#(ownName)(?:\+?=|\\*["'`]?\s+[:=][=>]?\s+)\#(scheme)"#, unquoted),
            // user:password@host with nothing before it.
            (#"(?<![\w/.@:%+-])(?!(?:npm|jsr|workspace|file|pkg|github|gitlab):)"#, #"[\w.%+-]+\#(anyName)?:(?![/"'`])(?=\#(not(#"\s@"#))*+@)\#(letter)+(?=@(?!sha\d)[\w\[])"#),
            // Well-known token shapes, wherever they appear.
            (#"(?<![a-z0-9])"#, #"(?-i:(?:sk-|[prs]k_(?:live|test)_|whsec_|gh[opsur]_|github_pat_|glpat-|xox[a-z]-|xapp-|tskey-|AKIA|ASIA|AIza|ya29\.|eyJ)[\w.-]{8,}"#
                + #"|(?:npm_|hf_)[A-Za-z0-9]{20,})"#),
        ]
        return compile(values.map(hiding) + [(anyMark, ""), (mask, hidden), (apostrophe, #"'\\''"#)])
    }

    private static func hiding(_ rule: (kept: String, secret: String)) -> (String, String) {
        ("(\(rule.kept))\(rule.secret)", "$1\(mask)")
    }

    private static func compile(_ rules: [(pattern: String, template: String)]) -> [Rule] {
        rules.compactMap { pattern, template in
            (try? NSRegularExpression(pattern: pattern, options: .caseInsensitive)).map { ($0, template) }
        }
    }
}
