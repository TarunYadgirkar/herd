import Darwin
import Foundation
import HerdMCPKit
import Testing
@testable import Herd

// Every secret below is made up and contains FAKE, so a leak is any answer that still has FAKE in it.
@Suite struct CommandRedactionTests {
    struct Case: CustomTestStringConvertible, Sendable {
        let arguments: [String]
        let kept: [String]

        init(_ arguments: String..., kept: [String] = []) {
            self.arguments = arguments
            self.kept = kept
        }

        var testDescription: String { arguments.joined(separator: " ").prefix(120).description }
    }

    static let oneString: [Case] = [
        Case("npm exec @upstash/context7-mcp@latest --api-key ctx7sk-FAKE1234", "", "", kept: ["npm exec @upstash/context7-mcp@latest --api-key"]),
        Case("npm exec @stripe/mcp --tools=all --api-key=sk_test_FAKE1234", kept: ["@stripe/mcp --tools=all --api-key="]),
        Case("npm exec foo --API-KEY\tFAKE1 --port 3000", kept: ["--port 3000"]),
        Case("npm exec foo --password FAKE horse FAKE --port 3000", kept: ["--port 3000"]),
        Case("npm exec foo --password it's FAKE --port 3000", kept: ["npm exec foo --password"]),
        Case("npm exec foo postgres://user:FAKE1", kept: ["npm exec foo postgres://"]),
        Case("npm exec mcp-remote https://h.dev/sse --header Authorization: Bearer FAKE1 --port 3000", kept: ["https://h.dev/sse", "--port 3000"]),
        Case("npm exec mcp-remote https://h.dev/sse --header Authorization:Bearer FAKE1 --port 3000", kept: ["https://h.dev/sse", "--port 3000"]),
        Case("npm exec mcp-remote --header X-Custom: FAKE1 https://h.dev/sse", kept: ["https://h.dev/sse"]),
        Case("npm exec foo --authorization Bearer FAKE1 --port 3000", kept: ["--port 3000"]),
        Case("sh", "-c", "server --token FAKE1 --port 3000", kept: ["sh -c server --token", "--port 3000"]),
        Case("sh", "-c", "API_KEY=FAKE1 npm run dev", kept: ["API_KEY=", "npm run dev"]),
        Case("sh", "-c", "export TOKEN='FAKE a FAKE'; node server.js", kept: ["export TOKEN=", "node server.js"]),
        Case("sh", "-c", "server --token \"FAKE one FAKE\" --port 3000", kept: ["--port 3000"]),
        Case("sh", "-c", "server --token='FAKE one FAKE' --port 3000", kept: ["--port 3000"]),
        Case("sh", "-c", "server '--token' 'FAKE one FAKE' --port 3000", kept: ["--port 3000"]),
        Case("sh", "-c", "server --token FAKE\\ one\\ FAKE --port 3000", kept: ["--port 3000"]),
        Case("sh", "-c", "server --token ab\"FAKE one FAKE\" --port 3000", kept: ["--port 3000"]),
        Case("bash", "-lc", "sh -c 'server --token \"FAKE one FAKE\" --port 3000'", kept: ["--port 3000"]),
        Case("bash", "-lc", "sh -c \"server --token \\\"FAKE one FAKE\\\" --port 3000\"", kept: ["--port 3000"]),
        Case("sh", "-c", "cd /app\nserver \\\n  --token \\\n  FAKE1", kept: ["cd /app"]),
        Case("sh", "-c", "curl -H \"Authorization: Bearer FAKE1\" https://x.dev", kept: ["https://x.dev"]),
        Case("sh", "-c", "curl -H 'X-Custom: FAKE one FAKE' https://x.dev", kept: ["https://x.dev"]),
        Case("sh", "-c", "curl -u admin:FAKE1 https://x.dev", kept: ["https://x.dev"]), // gitleaks:allow
        Case("python3", "-c", "import x\napi_key = 'FAKE one FAKE'\nx.run(token=\"FAKE2\", port=3000)", kept: ["import x"]),
    ]

    static let addresses: [Case] = [
        Case("app", "mongodb://user:FAKE1@host/app?authSource=admin", kept: ["mongodb://", "@host/app"]),
        Case("app", "https://host/mcp?profile=dev&api_key=FAKE1&page=2", kept: ["https://host/mcp?profile=dev&api_key=", "&page=2"]),
        Case("app", "https://host/mcp?token=FAKE1&profile=dev&sig=FAKE2", kept: ["profile=dev"]),
        Case("app", "https://host/cb#access_token=FAKE1&state=4", kept: ["https://host/cb#access_token=", "&state=4"]),
        Case("app", "redis://:FAKE1@host:6379/0", kept: ["@host:6379/0"]),
        Case("app", "https://FAKE1@github.com/org/repo", kept: ["@github.com/org/repo"]),
        Case("app", "https://x-access-token:FAKE1@github.com/org/repo", kept: ["@github.com/org/repo"]),
        Case("app", "postgres://user:FAKE/FAKE@host/db", kept: ["@host/db"]),
        Case("app", "postgres://user:FAKE#FAKE?FAKE@host/db", kept: ["@host/db"]),
        Case("app", "postgres://user:FAKE@FAKE/x@host/db", kept: ["@host/db"]),
        Case("app", "--db=postgres://user:FAKE1@host/db", kept: ["--db=postgres://", "@host/db"]),
        Case("app", "--brokers=amqp://a:FAKE1@h1,amqp://b:FAKE2@h2", kept: ["@h2"]),
        Case("curl", "--proxy", "user:FAKE1@proxy.dev:8080", "https://x.dev", kept: ["@proxy.dev:8080 https://x.dev"]),
        Case("curl", "https://hooks.slack.com/services/T000/B000/FAKE1", kept: ["https://hooks.slack.com/services/"]),
        Case("sh", "-c", "app 'https://host/mcp?profile=dev&api_key=FAKE1' --port 3000", kept: ["profile=dev", "--port 3000"]),
        Case("npm exec foo https://user:FAKE1@host/pkg.tgz --port 3000", "", kept: ["@host/pkg.tgz --port 3000"]),
    ]

    static let separate: [Case] = [
        Case("app", "--token", "FAKE one FAKE", "--port", "3000", kept: ["--port 3000"]),
        Case("app", "--token", "-FAKE1", "--port", "3000", kept: ["--port 3000"]),
        Case("app", "--password=FAKE one FAKE", "--port", "3000", kept: ["--port 3000"]),
        Case("env", "PASSWORD=FAKE one FAKE", "node", "x.js", kept: ["node x.js"]),
        Case("app", "--auth", "Basic", "FAKE1", "--port", "3000", kept: ["--port 3000"]),
        Case("app", "--pass", "FAKE1", kept: ["app --pass"]),
        Case("app", "--passphrase", "FAKE1", kept: ["app --passphrase"]),
        Case("env", "DB_PASS=FAKE1", "MYSQL_PWD=FAKE2", "PORT=3000", "app", kept: ["PORT=3000 app"]),
        Case("openssl", "enc", "-pass", "pass:FAKE1", "-in", "a.txt", kept: ["-in a.txt"]),
        Case("docker", "run", "--env=API_KEY=FAKE1", "-eGITHUB_TOKEN=FAKE2", "node:20", kept: ["--env=API_KEY=", "node:20"]),
        Case("helm", "install", "--set=replicas=2,auth.password=FAKE1", kept: ["replicas=2,auth.password="]),
        Case("dotnet", "build", "/p:Password=FAKE1", kept: ["/p:Password="]),
        Case("npm", "config", "set", "//registry.npmjs.org/:_authToken=FAKE1", kept: ["//registry.npmjs.org/:_authToken="]),
        Case("app", "Server=db;User Id=sa;Password=FAKE one FAKE;", kept: ["Server=db;User Id=sa;Password="]),
        Case("curl", "--header=Authorization: Bearer FAKE1", "https://x.dev", kept: ["https://x.dev"]),
        Case("curl", "-HX-Api-Key: FAKE1", "https://x.dev", kept: ["https://x.dev"]),
        Case("curl", "-H", "X-Custom: FAKE1", "https://x.dev", kept: ["https://x.dev"]),
        Case("curl", "-u", "admin:FAKE one FAKE", "https://x.dev", kept: ["https://x.dev"]),
        Case("curl", "-uadmin:FAKE1", "https://x.dev", kept: ["https://x.dev"]),
        Case("curl", "-d", "user=a&password=FAKE one FAKE", "https://x.dev", kept: ["user=a&password=", "https://x.dev"]),
        Case("http", "GET", "x.dev", "Cookie: a=FAKE1; b=FAKE2", kept: ["GET x.dev Cookie:"]),
        Case("http", "GET", "x.dev", "Authorization:", "Bearer FAKE1", kept: ["GET x.dev Authorization:"]),
        Case("mysql", "-uroot", "-pFAKE1", "app", kept: ["mysql -uroot -p"]),
        Case("/opt/homebrew/bin/sshpass", "-p", "FAKE1", "ssh", "me@host", kept: ["ssh me@host"]),
        Case("redis-cli", "-a", "FAKE1", "ping", kept: ["ping"]),
        Case("ldapsearch", "-x", "-w", "FAKE1", "-b", "dc=x", kept: ["ldapsearch -x -w", "-b dc=x"]),
        Case("docker", "login", "-u", "me", "-p", "FAKE1", "ghcr.io", kept: ["docker login -u me -p", "ghcr.io"]),
        Case("sh", "-c", "cd /x && mysql -uroot -pFAKE1 app", kept: ["cd /x && mysql -uroot -p"]),
        Case("app", "--header", "X-Custom=FAKE1", "--port", "3000", kept: ["--port 3000"]),
        Case("curl", "-sku", "admin:FAKE1", "https://x.dev", kept: ["curl -sku", "https://x.dev"]),
        Case("curl", "-fsSLuadmin:FAKE1", "https://x.dev", kept: ["https://x.dev"]),
        Case("curl", "-skH", "X-Custom: FAKE1", "-LH", "X-Other: FAKE2", "https://x.dev", kept: ["curl -skH", "https://x.dev"]),
        Case("sh", "-c", "while :; do curl -sfH 'X-Custom: FAKE1' https://x.dev; sleep 5; done", kept: ["https://x.dev; sleep 5; done"]),
    ]

    // A tool can sit behind docker exec, env or ssh, or anywhere in a script.
    static let wrapped: [Case] = [
        Case("docker", "exec", "-it", "db", "mysql", "-uroot", "-pFAKE1", "app", kept: ["docker exec -it db mysql -uroot", "app"]),
        Case("kubectl", "exec", "-it", "pod", "--", "mysqldump", "-e", "a; b", "-pFAKE one FAKE", "app", kept: ["-e a; b", "app"]),
        Case("docker", "exec", "-it", "m", "mongosh", "-u", "me", "-p", "FAKE1", "app", kept: ["mongosh -u me -p", "app"]),
        Case("mongo", "-u", "me", "-p", "FAKE1", "app", kept: ["mongo -u me -p", "app"]),
        Case("mongodump", "-p", "FAKE1", "--out", "/x", kept: ["--out /x"]),
        Case("env", "A=1", "mysql", "-pFAKE1", kept: ["env A=1 mysql"]),
        Case("ssh", "h", "mysql -uroot -pFAKE1 app", kept: ["ssh h mysql -uroot", "app"]),
        Case("rsync", "-e", "sshpass -p FAKE1 ssh", "a", "b", kept: ["rsync -e sshpass -p", "ssh a b"]),
        Case("sh", "-c", "cd /x\nmysql -uroot -e 'a; b' \\\n  -pFAKE1 app\nsleep 9", kept: ["cd /x\nmysql -uroot", "app\nsleep 9"]),
        Case("sh", "-c", "while true; do mysql '-pFAKE1' app; sleep 1; done", kept: ["app; sleep 1; done"]),
        Case("docker", "login", "-u", "me", "-pFAKE1", "ghcr.io", kept: ["docker login -u me", "ghcr.io"]),
        Case("redis-cli", "-h", "h", "AUTH", "FAKE1", kept: ["redis-cli -h h AUTH"]),
        Case("sh", "-c", "redis-cli auth me FAKE1 && sleep 9", kept: ["&& sleep 9"]),
        Case("sh", "-c", "security unlock-keychain -p FAKE1 ~/x.keychain && xcodebuild archive", kept: ["~/x.keychain && xcodebuild archive"]),
        Case("security", "create-keychain", "-pFAKE1", "x.keychain", kept: ["x.keychain"]),
        Case("security", "set-keychain-password", "-o", "FAKE1", "-p", "FAKE2", "x.keychain", kept: ["x.keychain"]),
        Case("security", "set-key-partition-list", "-S", "apple:", "-k", "FAKE1", "x.keychain", kept: ["-S apple: -k", "x.keychain"]),
        Case("security", "import", "x.p12", "-k", "x.keychain", "-P", "FAKE1", "-A", kept: ["import x.p12 -k x.keychain -P", "-A"]),
        // Nearly a port, a port mapping or a version, but not quite.
        Case("sshpass", "-p", "3306:3306FAKE1", "ssh", "h", kept: ["ssh h"]),
        Case("sh", "-c", "sshpass -p '$FAKE1:3306' ssh h", kept: ["ssh h"]),
        Case("docker", "exec", "ssh", "mysql", "-p2222FAKE1", "app", kept: ["app"]),
        Case("lftp", "-u", "me,FAKE1", "ftp://h", kept: ["ftp://h"]),
        Case("app", "-U", "me>=1,FAKE1", "x", kept: ["x"]),
        Case("rsync", "-az", "--rsh=sshpass -p FAKE1 ssh -p 2222", "a", "me@h:/x", kept: ["--rsh=sshpass -p", "ssh -p 2222 a me@h:/x"]),
        Case("ssh", "-o", "ProxyCommand=sshpass -p FAKE1 ssh -W %h:%p jump", "h", kept: ["ssh -W %h:%p jump h"]),
        Case("env", "GIT_SSH_COMMAND=sshpass -pFAKE1 ssh", "git", "pull", kept: ["ssh git pull"]),
        Case("sh", "-c", "env 'RSYNC_RSH=sshpass -p FAKE1 ssh' rsync a b", kept: ["rsync a b"]),
        Case("app", "--db.cmd=mysql -uroot -pFAKE1 app", kept: ["--db.cmd=mysql -uroot", "app"]),
        Case("sh", "-c", #"\mysql -uroot -pFAKE1 app"#, kept: [#"\mysql -uroot"#, "app"]),
    ]

    // An on/off flag has no value, so what follows it is the next flag and not a secret.
    static let afterASwitch: [Case] = [
        Case("server", "--enable-auth", "--jwtSecret", "FAKE1", "--port", "3000", kept: ["--enable-auth --jwtSecret", "--port 3000"]),
        Case("server", "--oauth", "--db_password=FAKE one FAKE", "--port", "3000", kept: ["--oauth --db_password=", "--port 3000"]),
        Case("keytool", "-genkeypair", "-storepass", "FAKE1", "-keypass", "FAKE2", kept: ["-genkeypair -storepass", "-keypass"]),
        Case("sh", "-c", "server --enable-auth --jwtSecret \"FAKE one FAKE\" --port 3000", kept: ["--enable-auth --jwtSecret", "--port 3000"]),
        Case("npm exec foo --oauth --apiKey FAKE one FAKE --port 3000", kept: ["--oauth --apiKey", "--port 3000"]),
        Case("claude", "--mcp-config", #"{"args":["-y","foo","--oauth","--apiKey","FAKE1","--port"]}"#, kept: [#""--oauth","--apiKey""#, "--port"]),
        // A secret can start with a dash and hold one of these words itself.
        Case("app", "--token", "-FAKEkey9", "--port", "3000", kept: ["--port 3000"]),
        Case("app", "--password", "--FAKEtoken"),
        Case("app", "--password", "-FAKE-key-1", "--logLevel", "debug", kept: ["app --password"]),
        Case("app", "--password", "-FAKEkey9", "host", kept: ["app --password"]),
        Case("app", "--password", "-FAKEkey one FAKE", kept: ["app --password"]),
        Case("app", "--password", "-FAKEkey\"FAKE", "--port", "3000", kept: ["app --password", "--port 3000"]),
        Case("app", "--token", "-FAKEkey+/FAKE=", "--port", "3000", kept: ["--port 3000"]),
        Case("claude", "--mcp-config", #"{"args":["--oauth","--API_KEY","FAKE1","--port"]}"#, kept: ["--port"]),
        Case("server", "--enable-auth", "--jwtSecret", "-FAKE1", "--port", "3000", kept: ["--port 3000"]),
        Case("sh", "-c", "server --enable-auth --jwtSecret -FAKE1 --port 3000", kept: ["--port 3000"]),
    ]

    static let everydayTools: [Case] = [
        Case("sh", "-c", "echo 'FAKE|FAKE' | docker login -u me --password-stdin ghcr.io", kept: ["echo", "| docker login -u me --password-stdin"]),
        Case("sh", "-c", "printf '%s' FAKE1 | gh auth login --with-token && sleep 9", kept: ["| gh auth login --with-token && sleep 9"]),
        Case("sh", "-c", "date; echo FAKE1 | sudo -kS whoami", kept: ["date; echo", "| sudo -kS whoami"]),
        Case("sh", "-c", "docker login --password-stdin <<< 'FAKE one FAKE'", kept: ["docker login --password-stdin"]),
        Case("kubectl", "create", "secret", "generic", "db", "--from-literal=a=FAKE one FAKE", "--from-literal", "b=FAKE2", "-n", "app", kept: ["generic db --from-literal=", "-n app"]),
        Case("sh", "-c", "kubectl create secret generic db --from-literal='a=FAKE one FAKE' -n app", kept: ["-n app"]),
        Case("mysql", "-e", "CREATE USER 'me'@'%' IDENTIFIED BY 'FAKE1'; SELECT 1", kept: ["CREATE USER 'me'@'%' IDENTIFIED BY", "; SELECT 1"]),
        Case("mysql", "-e", "ALTER USER 'me'@'h' IDENTIFIED WITH mysql_native_password BY 'FAKE one FAKE'", kept: ["ALTER USER 'me'@'h' IDENTIFIED WITH"]),
        Case("mysql", "-e", "SET PASSWORD FOR 'me'@'h' = 'FAKE1'", kept: ["SET PASSWORD"]),
        Case("mysqlbinlog", "-uroot", "-pFAKE1", "x.000001", kept: ["mysqlbinlog -uroot -p", "x.000001"]),
        Case("redis-cli", "CONFIG", "SET", "requirepass", "FAKE1", kept: ["redis-cli CONFIG SET requirepass"]),
        Case("valkey-cli", "-a", "FAKE1", "ping", kept: ["valkey-cli -a", "ping"]),
        Case("curl", "-b", "sid=FAKE1; other=FAKE2", "https://x.dev", kept: ["curl -b", "https://x.dev"]),
        Case("curl", "--cert", "c.pem:FAKE1", "https://x.dev", kept: ["curl --cert", "https://x.dev"]),
        Case("http", "-a", "me:FAKE1", "x.dev", kept: ["http -a", "x.dev"]),
        Case("ssh-keygen", "-p", "-P", "FAKE1", "-N", "FAKE2", "-f", "k", kept: ["ssh-keygen -p -P", "-N", "-f k"]),
        Case("gh", "secret", "set", "NAME", "--body", "FAKE1", "-R", "o/r", kept: ["gh secret set NAME --body", "-R o/r"]),
        Case("gh", "secret", "set", "NAME", "-bFAKE1", kept: ["gh secret set NAME -b"]),
        Case("aws", "ssm", "put-parameter", "--name", "/x/db", "--value", "FAKE1", "--type", "SecureString", kept: ["--name /x/db --value", "--type SecureString"]),
        Case("ffmpeg", "-i", "in.mp4", "-f", "flv", "rtmp://live.x.dev/app/FAKE1", kept: ["-f flv rtmp://live.x.dev/app/"]),
        Case("ffmpeg", "-headers", "X-Custom: FAKE1", "-i", "https://x.dev/a.m3u8", kept: ["ffmpeg -headers", "-i https://x.dev/a.m3u8"]),
        Case("mount_smbfs", "//me:FAKE1@h/s", "/mnt", kept: ["@h/s /mnt"]),
        Case("mount_smbfs", "//me:FAKE//FAKE@h/s", "/mnt", kept: ["@h/s /mnt"]),
        Case("node", "-e", "const k = process.env.API_KEY || 'FAKE1'; process.env.TOKEN ??= 'FAKE2'; go()", kept: ["const k = process.env.API_KEY", "; go()"]),
        Case("node", "-e", "fetch('https://x.dev', { headers: { 'x-custom': 'FAKE1' } })", kept: ["fetch('https://x.dev', { headers:"]),
        Case("python3", "-c", "k = os.environ.get('API_KEY') or 'FAKE1'\ngo()", kept: ["os.environ.get('API_KEY') or", "go()"]),
        Case("codex", "-c", #"mcp_servers.x.http_headers={"X-Custom"="FAKE1"}"#, kept: ["mcp_servers.x.http_headers="]),
        Case("sh", "-c", "DB_PW=FAKE1 TOKEN+=FAKE2 npm start", kept: ["DB_PW=", "npm start"]),
        Case("fish", "-c", "set -gx TOKEN 'FAKE one FAKE'; npm start", kept: ["set -gx TOKEN", "; npm start"]),
        Case("app", "https://h.dev/?user=me&pwd=FAKE1&page=2", kept: ["user=me&pwd=", "&page=2"]),
        Case("zip", "-r", "-P", "FAKE1", "x.zip", "a", kept: ["zip -r -P", "x.zip a"]),
        Case("7z", "x", "-pFAKE1", "a.7z", kept: ["7z x -p", "a.7z"]),
        Case("openssl", "enc", "-aes-256-cbc", "-k", "FAKE1", "-in", "a", kept: ["-aes-256-cbc -k", "-in a"]),
        Case("sh", "-c", "printf %s FAKE1 | gh secret set NAME; gh secret set NAME <<< FAKE2", kept: ["| gh secret set NAME; gh secret set NAME <<<"]),
        Case("sh", "-c", "sudo -S whoami <<< 'FAKE one FAKE'", kept: ["sudo -S whoami <<<"]),
        Case("ngrok", "http", "-authtoken", "FAKE1", "8080", kept: ["ngrok http -authtoken", "8080"]),
        Case("kubectl", "exec", "app", "-n", "secret", "--", "java", "-password", "FAKE1", kept: ["java -password"]),
        Case("kubectl", "patch", "secret", "db", "-p", #"{"data": {"a": "FAKE1"}}"#, kept: ["kubectl patch secret db -p"]),
        Case("supabase", "db", "push", "-p", "FAKE1", kept: ["supabase db push -p"]),
        Case("npm", "config", "set", "_auth", "FAKE1", kept: ["npm config set _auth"]),
        Case("curl", "-sb", "sid=FAKE1", "https://x.dev", kept: ["curl -sb", "https://x.dev"]),
        Case("sh", "-c", "TOKEN=$(echo FAKE1 | base64) npm start", kept: ["TOKEN=", "npm start"]),
        Case("sh", "-c", "if [ \"$TOKEN\" = FAKE1 ] || [[ $TOKEN == FAKE2 ]]; then go; fi", kept: ["; then go; fi"]),
        Case("node", "-e", "if (token !== 'FAKE1') go()", kept: ["if (token !==", ") go()"]),
        Case("anvil", "--mnemonic", "FAKE one FAKE", "--port", "8545", kept: ["anvil --mnemonic", "--port 8545"]),
        Case("twine", "upload", "-u", "me", "-p", "FAKE1", "dist/x", kept: ["twine upload -u me -p", "dist/x"]),
    ]

    // The quote that closes a tool's path, and an escaped or lone one, must not pass for the start of quoted text.
    static let quotedTools: [Case] = [
        Case("sh", "-c", #""/Applications/MAMP/Library/bin/mysqldump" -u root -p"FAKE1" app > "/x/a.sql" && sleep 9"#, kept: ["-u root -p", "&& sleep 9"]),
        Case("sh", "-c", "'/x/my sql/mysql' -uroot -p'FAKE1' app", kept: ["-uroot -p", "app"]),
        Case("sh", "-c", #""$HOME/bin/mysql" -uroot -pFAKE1 -e "select 1""#, kept: [#"-e "select 1""#]),
        Case("sh", "-c", #""/opt/homebrew/bin/sshpass" -p "FAKE1" ssh "me@host""#, kept: [#"ssh "me@host""#]),
        Case("sh", "-c", #""/usr/local/bin/docker" login -u "me" -p "FAKE1" ghcr.io"#, kept: [#"login -u "me" -p"#, "ghcr.io"]),
        Case("sh", "-c", #"docker "login" -u me -p "FAKE1" ghcr.io"#, kept: ["ghcr.io"]),
        Case("sh", "-c", #""redis-cli" -a "FAKE1" monitor; "redis-cli" AUTH "FAKE2""#, kept: ["monitor"]),
        Case("sh", "-c", #""/usr/bin/security" unlock-keychain -p "FAKE1" "x.keychain""#, kept: [#""x.keychain""#]),
        Case("sh", "-c", #""/x/mysql" -e "a; b" -p"FAKE1" app"#, kept: [#"-e "a; b""#, "app"]),
        Case("sh", "-c", #"mysql -h it\'s -pFAKE1 -e 'x'"#, kept: ["-e 'x'"]),
        Case("sh", "-c", #"mysql -h it\'s -e "a; b" -p'FAKE1' -u don\'t"#, kept: [#"-e "a; b""#]),
        Case("sh", "-c", #"mysql -e a\;b -p"FAKE1" app"#, kept: ["app"]),
        Case("sh", "-c", #"mysql -e "say \"hi\"; go" -p"FAKE1" app"#, kept: ["app"]),
        Case("sh", "-c", #"mysql -h "x -pFAKE1 app"#, kept: ["app"]),
        Case("sh", "-c", #"mysql -p"FAKE1\" FAKE2" app"#, kept: ["app"]),
        Case("sh", "-c", #"mysql -px"FAKE1\" FAKE2" app"#, kept: ["app"]),
        Case("sh", "-c", #"mysql "-pFAKE one FAKE" app"#, kept: ["app"]),
        Case("bash", "-lc", #"sh -c "mysql -pFAKE\\ FAKE app""#, kept: ["app"]),
        Case("bash", "-lc", #"sh -c "sshpass -p 'FAKE'\"'\"' FAKE' ssh h""#, kept: ["ssh h"]),
        Case("bash", "-lc", #"sh -c "\"/x/mysql\" -e \"a; b\" -p\"FAKE1\" app""#, kept: ["app"]),
        Case("bash", "-lc", #"sh -c ''\''/x/mysql'\'' -e '\''a; b'\'' -p'\''FAKE1'\'' app'"#, kept: ["app"]),
        Case("ssh", "h", #""/x/mysql" -uroot"#, "-pFAKE1", "app", kept: ["app"]),
        Case("ssh", "h", #"bash -lc 'ssh h '"'"'mysql -e "it'"'"'"'"'"'"'"'"'s; ok" -pFAKE1 app'"'"''"#, kept: ["app"]),
        Case("app", #"{"args":["-c","set -e\nsshpass -p \"FAKE1\" ssh h"]}"#, kept: ["ssh h"]),
        Case("node", "-e", #"exec(`"mysql" -uroot -p"FAKE1" app`)"#, kept: ["app"]),
    ]

    // Hiding the word beside the secret instead would make the answer look safe.
    static let besideTheName: [Case] = [
        Case("app", "db_password : FAKE1", kept: ["db_password :"]),
        Case("claude", "-p", "my password is FAKE1", kept: ["my password is"]),
        Case("app", "- name: API_KEY\n  value: FAKE one FAKE\n- name: PORT\n  value: 3000", kept: ["name: API_KEY\n  value:", "name: PORT\n  value: 3000"]),
        Case("app", "host: h\n  password: FAKE one FAKE\nport: 3000", kept: ["host: h\n  password:", "port: 3000"]),
        Case("app", #"<add key="Password" value="FAKE1"/>"#, kept: ["/>"]),
        Case("python3", "-c", "x.set_api_key(\"FAKE1\"); y.set_password('me', 'FAKE2'); go()", kept: ["x.set_api_key(", "; go()"]),
    ]

    static let json: [Case] = [
        Case("app", #"--config={"apiKey":"FAKE1","port":3000}"#, kept: [#""port":3000"#]),
        Case("app", "--env", #"{"API_TOKEN": "FAKE one \"FAKE\" two FAKE", "PORT": 3000}"#, kept: [#""PORT": 3000"#]),
        Case("app", #"{"auth":{"user":"FAKE1","value":"FAKE2"}}"#, kept: [#"{"auth":"#]),
        Case("app", #"{"keys":["FAKE1","FAKE2"]}"#, kept: [#"{"keys":"#]),
        Case("app", #"{"password":12345,"name":"FA"}"#, kept: [#""name":"FA""#]),
        Case(
            "claude", "--mcp-config",
            #"{"mcpServers":{"c7":{"command":"npx","args":["-y","@upstash/context7-mcp","--api-key","FAKE1","--port","3000"],"env":{"C7_KEY":"FAKE2"}}}}"#,
            kept: [#""command":"npx""#, "@upstash/context7-mcp", #""--port","3000""#]
        ),
        Case("claude", "--mcp-config", #"{"args":["--header","Authorization: Bearer FAKE1","--port"]}"#, kept: ["--port"]),
        Case("sh", "-c", #"app --config "{\"apiKey\":\"FAKE1\",\"port\":3000}" --watch"#, kept: ["--watch"]),
        Case("node", "-e", "start({ apiKey: 'FAKE1', password: \"FAKE2\", port: 3000 })", kept: ["port: 3000"]),
    ]

    // The name of a secret is harmless, and hiding it instead of the value would make the answer look safe.
    static let pairs: [Case] = [
        Case("app", #"[{"key":"API_KEY","value":"FAKE1"},{"key":"PORT","value":"3000"}]"#, kept: [#""key":"API_KEY""#, #""value":"3000""#]),
        Case("app", #"{"key": "API_KEY", "type": "plain", "value": "FAKE one FAKE", "port": 3000}"#, kept: [#""type": "plain""#, #""port": 3000"#]),
        Case("app", #"{"Name":"DB_PASSWORD","Value":12345,"x":"FA"}"#, kept: [#""Name":"DB_PASSWORD""#, #""x":"FA""#]),
        Case("app", #"{"value":"FAKE1","key":"API_KEY"}"#, kept: [#""key":"API_KEY""#]),
        Case("app", #"[{"value": "FAKE one FAKE", "type": "plain", "name": "API_KEY"}, {"value": "3000", "name": "PORT"}]"#, kept: [#""type": "plain""#, #""value": "3000""#]),
        Case("sh", "-c", #"app "{\"key\":\"API_KEY\",\"value\":\"FAKE1\"}" "{\"value\":\"FAKE2\",\"key\":\"API_KEY\"}" --watch"#, kept: ["--watch"]),
        Case("app", #"<add value="FAKE1" key="Password"/>"#, kept: ["<add value="]),
        Case("app", #"{"value":"FAKE1","defaultValue":"","name":"API_KEY"}"#, kept: [#""defaultValue":"","name":"API_KEY""#]),
        Case("app", #"{"value":"FAKE1","description":"Default value: x","name":"API_KEY"}"#, kept: [#""name":"API_KEY""#]),
        Case("app", #"<add value="FAKE1" altvalue="b" key="API_KEY"/>"#, kept: ["<add value="]),
        Case("app", #"{"key":"FAKE1","value":3}"#, kept: [#""value":3"#]),
        Case("app", #"{"password":"FAKE1","value":"x"}"#),
        Case("app", "password => FAKE1", kept: ["password =>"]),
    ]

    static let shapes: [Case] = [
        Case("run", "sk_live_FAKE12345678"), // gitleaks:allow
        Case("run", "sk-ant-api03-FAKE12345678"), Case("run", "github_pat_FAKE12345678"),
        Case("run", "glpat-FAKE12345678"), Case("run", "AIzaFAKE12345678"), Case("run", "xoxb-FAKE12345678"),
        Case("run", "AKIAFAKE12345678"), Case("run", "eyJFAKE12345678.eyJFAKE.FAKE"), Case("run", "hf_FAKEFAKEFAKEFAKEFAKEFAKEFAKE"),
    ]

    @Test(arguments: [oneString, addresses, separate, wrapped, afterASwitch, everydayTools, quotedTools, besideTheName, json, pairs, shapes].flatMap(\.self))
    func aSecretNeverLeaves(_ test: Case) {
        let shown = MCPFormat.command(test.arguments)
        #expect(!shown.contains("FAKE"))
        for text in test.kept { #expect(shown.contains(text), "\(shown)") }
    }

    @Test(arguments: [
        ["node", "server.js", "--port", "3000", "--host", "0.0.0.0"],
        ["python3", "-u", "main.py"],
        ["python3", "-m", "http.server", "8000"],
        ["next", "dev", "-H", "0.0.0.0", "-p", "3000"],
        ["docker", "run", "--name", "mysql", "-p", "3306:3306", "-v", "/data:/data", "-e", "PORT=3000", "mysql:8"],
        ["docker", "run", "-d", "--name", "mongo", "-p", "27017", "mongo:7"],
        ["sh", "-c", "docker run -v /data/mysql -p 127.0.0.1:3306:3306 mysql"],
        ["sh", "-c", "mysql -uroot app < x.sql\nssh -p 2222 me@host; mysql app; ssh -p 2222 me@host"],
        ["sh", "-c", "docker run -v db:/var/lib/mysql -p \"3306:3306\" -p '127.0.0.1:33060:33060' mysql:8"],
        ["sh", "-c", "docker run -v db:/var/lib/mysql -p $PORT:3306 mysql:8"],
        ["sh", "-c", "docker run -v db:/var/lib/mysql -p \"${DB_PORT}:3306\" mysql:8"],
        ["docker", "run", "-e", "DB_HOST=mysql", "-p", "3000", "app"],
        ["docker", "run", "--network=mysql", "-p", "3306", "app"],
        ["docker", "run", "--name=mysql", "-p", "3306", "mysql:8"],
        ["sh", "-c", "DB_CLIENT=mysql next dev -p 3000"],
        ["sh", "-c", "docker run -e \"DB_HOST=mysql\" -p 3000 app"],
        ["server", "--enable-auth", "--logLevel", "debug"],
        ["sh", "-c", "server --enable-auth \\\n  --port 3000"],
        ["ssh", "-o", "StrictHostKeyChecking=no", "me@host"],
        ["node", "/Users/me/supabase/node_modules/.bin/next", "dev", "-p", "3000"],
        ["docker", "compose", "-f", "supabase/docker-compose.yml", "-p", "myproj", "up"],
        ["find", ".", "-name", "http", "-a", "-type", "f"],
        ["ssh", "mysql", "-p", "2222"],
        ["sh", "-c", "ssh mysql -p 2222 'tail -f x.log'"],
        ["sh", "-c", "mysql \"app\" < x.sql; ssh \"me@host\" -p 2222"],
        ["pip", "install", "-U", "uvicorn[standard]>=0.2,<1"],
        ["sh", "-c", "pip install -U 'uvicorn[standard]>=0.2,<1' && uvicorn app:main"],
        ["security", "find-identity", "-v", "-p", "codesigning"],
        ["security", "find-generic-password", "-w", "-s", "app"],
        ["rsync", "-aH", "me@host:/x", "/y"],
        ["curl", "-sSfL", "http://localhost:3000/x"],
        ["app", "-gpu", "0:1"],
        ["git", "clone", "git@github.com:org/repo.git"],
        ["git", "log", "--author", "me", "--oneline"],
        ["env", "TOKENIZERS_PARALLELISM=false", "vllm", "serve", "--max-tokens", "512", "--tokenizer", "gpt2"],
        ["kubectl", "create", "configmap", "x", "--from-literal=LOG_LEVEL=debug"],
        ["curl", "-b", "cookies.txt", "--cert", "/x/c.pem", "https://x.dev"],
        ["sh", "-c", "echo hello | tee x.log; docker login --help"],
        ["sh", "-c", "echo hello | sudo tee /etc/my-files; echo x | prettier --stdin-filepath a.ts"],
        ["uv", "run", "-p", "3.12", "x.py"],
        ["git", "clone", "ssh://git@github.com/org/repo"],
        ["npm exec @playwright/mcp@latest --port 3000"],
        ["npm", "install", "react@npm:preact@10", "npm:react@18.2.0"],
        ["curl", "http://localhost:3000/@vite/client", "http://[::1]:3000/", "https://unpkg.com/react@18/umd/react.js"],
        ["app", "postgres://localhost:5432/app", "https://h.dev/?page=2&sort=asc#top", "http://localhost:*"],
        ["cat", "tokens.txt", "auth.log", "/Users/me/keys/readme.md"],
        ["sh", "-c", "cd /app && npm run dev -- --port 3000 > 'out file.log' 2>&1"],
        ["uvicorn", "app:main", "--reload"],
        ["php", "artisan", "key:generate"],
        ["/Applications/Google Chrome.app/Contents/MacOS/Google Chrome", "--type=renderer", "--lang=en-US"],
        ["vitest", "--passWithNoTests", "src/"],
        ["serve", "--no-auth", "public/"],
        ["login", "-pf", "me"],
        ["env", "PWD=/Users/me/app", "node", "x.js"],
        ["app", #"{"port":3000,"host":"0.0.0.0","list":["a","b"]}"#],
        ["npm exec task-management-service --name Bob's --dir it's"],
    ])
    func ordinaryCommandsStayWhole(_ arguments: [String]) {
        #expect(MCPFormat.command(arguments) == arguments.joined(separator: " "))
    }

    @Test func aHugeArgumentIsHiddenToo() {
        let long = String(repeating: "FAKE ", count: 60_000)
        #expect(!MCPFormat.command(["app", "--password=\(long)"]).contains("FAKE"))
        #expect(!MCPFormat.command(["sh", "-c", "app --password=\"\(long)\""]).contains("FAKE"))
        #expect(!MCPFormat.command(["app", "https://user:\(long.replacing(" ", with: "/"))@host"]).contains("FAKE"))
    }

    // A backslash in an unclosed quote once doubled the time, so a long script could freeze the answer.
    @Test(arguments: [
        #"mysql -p"$X"""# + String(repeating: #"line\n"#, count: 18),
        "printf " + String(repeating: " ", count: 1_000),
        String(repeating: #"//:?\"#, count: 200),
        String(repeating: #"value="""#, count: 120),
    ])
    func noCommandLineIsSlow(_ line: String) throws {
        let times = (0..<4).map { _ in
            let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            _ = MCPFormat.command([line, line, line, line])
            return clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) - start
        }
        #expect(try #require(times.min()) < 15_000_000)
    }

    private func sample(_ pid: pid_t, _ arguments: [String], ppid: pid_t = 1, name: String = "node") -> ProcessSample {
        ProcessSample(
            id: "\(pid)@1", pid: pid, ppid: ppid, responsiblePid: pid, uid: getuid(), name: name, path: "/usr/local/bin/\(name)",
            arguments: arguments, startTime: Date(timeIntervalSince1970: 1), cpuPercent: 1, memoryBytes: 1_048_576, energyWatts: 0, diskReadBps: 0,
            diskWriteBps: 0, netInBps: 0, netOutBps: 0, gpuPercent: 0, threads: 1, isApproximate: false, isSuspended: false
        )
    }

    // Titles are built from the command line, so every tool that names a process could give away what the command hides.
    @Test(arguments: [
        ["node server --token FAKE1", ""],
        ["npm exec https://user:FAKE1@host/pkg.tgz", ""],
        ["npm exec https://user:12345FAKE@host/pkg.tgz", ""],
        ["node", "--api-key", "FAKE1", "server.js"],
        ["node", "redis://:FAKE1@host"],
        ["node", "postgres://user:x/FAKE1@host"],
        ["python3", "-m", "tool --token=FAKE1"],
    ])
    func titlesHideWhatCommandsHide(_ arguments: [String]) throws {
        let groups = AppGrouper(openFiles: { _ in [] }).group([sample(700, arguments), sample(701, arguments), sample(702, ["node", "x.js"], ppid: 700)], regularAppPids: [])
        let state = MCPSnapshot(system: SystemSnapshot(), groups: groups, ledger: ActivityLedger(), processCount: 3)
        let answers: [JSONValue] = try [
            MCPReadTools.systemOverview(state, disk: nil), MCPReadTools.batteryStatus(state), MCPReadTools.topApps(state, arguments: [:]),
            MCPReadTools.appDetails(state, arguments: ["app": .string(groups[0].id)]), MCPReadTools.findProcesses(state, arguments: ["query": "node"]),
            MCPReportTools.devProjects(state),
        ]
        for answer in answers {
            let text = String(decoding: try #require(JSONLine.encode(answer)), as: UTF8.self)
            #expect(!text.contains("FAKE"), "\(text)")
        }
        #expect(try MCPReadTools.findProcesses(state, arguments: ["query": "FAKE"])["matches"] == 0)
        #expect(try MCPReadTools.findProcesses(state, arguments: ["query": "x.js"])["matches"] == 1)
    }

    @Test(arguments: [
        ("node", ["npm exec @playwright/mcp@latest --token FAKE1", ""], "@playwright/mcp"),
        ("node", ["node", "/app/server.js", "--token", "FAKE1"], "server.js"),
        ("java", ["java", "-cp", String(repeating: "/lib/a.jar:", count: 2_000), "com.example.Main"], "Main"),
        ("Google Chrome", ["/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"], "Google Chrome"),
    ])
    func ordinaryTitlesStayWhole(_ name: String, _ arguments: [String], _ title: String) throws {
        let groups = AppGrouper(openFiles: { _ in [] }).group([sample(700, arguments, name: name)], regularAppPids: [])
        #expect(MCPReadTools.process(try #require(groups.first?.processes.first))["title"] == .string(title))
    }
}
