# Smoke-tests a service package on Windows the way Flock runs it: unpack (dropping a single
# top-level folder, as Flock does), initialise a data directory, start on 127.0.0.1, talk to it
# with its own client, shut down. With $env:SIGNER_WINDOWS set, the main executable must carry a valid
# Authenticode signature whose subject matches that regex (the vendor's, for mirrored packages).
# Valkey has its own, more thorough test: scripts/smoke-valkey.ps1.
# Usage: scripts/windows/smoke-service.ps1 -Package <name> -Archive <zip>
param(
    [Parameter(Mandatory)] [string] $Package,
    [Parameter(Mandatory)] [string] $Archive
)
$ErrorActionPreference = 'Stop'

$tmp = Join-Path $env:RUNNER_TEMP "smoke-$Package"
if (Test-Path $tmp) { Remove-Item -Recurse -Force $tmp }
$D = Join-Path $tmp 'pkg'
# Forward slashes: MySQL, MariaDB and MongoDB all accept them, and they need no escaping.
$data = (Join-Path $tmp 'data') -replace '\\', '/'
New-Item -ItemType Directory -Force $D, $data | Out-Null
$results = [System.Collections.Generic.List[string]]::new()
$failed = $false

function Check([string] $name, [scriptblock] $test) {
    # Printed as it starts, so a check that hangs shows up in the log.
    Write-Output "$(Get-Date -Format HH:mm:ss) $name"
    try { $r = & $test; $results.Add("| $name | ✓ $r |") }
    catch { $results.Add("| $name | ✗ $($_.Exception.Message) |"); $script:failed = $true }
}
# Arguments go in as one array: passed loose to a PowerShell function, -h127.0.0.1 and
# --version would be taken apart as PowerShell's own parameter syntax.
function Invoke-Native([string] $exe, [string[]] $arguments) {
    $out = & $exe @arguments 2>&1 | Out-String
    if ($LASTEXITCODE) { throw "exit $LASTEXITCODE`: $($out.Trim() | Select-Object -Last 1)" }
    $out.Trim()
}
function Wait-Port([int] $port, $proc, [string] $log) {
    for ($i = 0; $i -lt 300; $i++) {
        $c = [System.Net.Sockets.TcpClient]::new()
        try { $c.Connect('127.0.0.1', $port); return } catch { Start-Sleep -Milliseconds 200 } finally { $c.Dispose() }
        if ($proc.HasExited) { break }
    }
    $tail = if (Test-Path $log) { (Get-Content $log -Tail 5) -join ' / ' } else { '' }
    throw "nothing listening on $port`: $tail"
}
function Wait-Http([string] $url) {
    for ($i = 0; $i -lt 300; $i++) {
        try { return Invoke-RestMethod $url -TimeoutSec 2 } catch { Start-Sleep -Milliseconds 200 }
    }
    throw "$url did not answer"
}
function Start-Server([string] $exe, [string[]] $arguments) {
    Start-Process -FilePath $exe -ArgumentList $arguments -PassThru -NoNewWindow `
        -RedirectStandardOutput "$tmp/out.log" -RedirectStandardError "$tmp/err.log"
}
function Stop-Server($proc) {
    if (-not $proc.HasExited) { Stop-Process -Id $proc.Id -Force }
    $proc.WaitForExit(10000) | Out-Null
}

# Windows' own tar (bsdtar, unpacks zip): GNU tar from Git would take D:\... for a remote host.
& "$env:SystemRoot/System32/tar.exe" -xf $Archive -C $D
if ($LASTEXITCODE) { throw "could not unpack $Archive" }
$entries = @(Get-ChildItem $D)
if ($entries.Count -eq 1 -and $entries[0].PSIsContainer) { $D = $entries[0].FullName }
$results.Add("| package | $(Split-Path -Leaf $Archive) |")

if ($env:SIGNER_WINDOWS) {
    $main = @{ mysql = 'bin/mysqld.exe'; mongodb = 'bin/mongod.exe'; node = 'node.exe' }[$Package]
    Check "Authenticode signature of $main" {
        $sig = Get-AuthenticodeSignature (Join-Path $D $main)
        if ($sig.Status -ne 'Valid') { throw "status $($sig.Status)" }
        if ($sig.SignerCertificate.Subject -notmatch $env:SIGNER_WINDOWS) { throw "signed by $($sig.SignerCertificate.Subject)" }
        $sig.SignerCertificate.Subject
    }
}

switch ($Package) {
    'postgres' {
        $bin = Join-Path $D 'bin'
        # initdb creates the data directory itself: on one that exists it fails to set permissions.
        Remove-Item -Recurse -Force $data
        Check 'initdb' { Invoke-Native "$bin/initdb.exe" @('-D', $data, '-U', 'postgres', '--auth=trust', '-E', 'UTF8', '--locale=C') | Out-Null }
        # Through pg_ctl: the runner is an administrator, and postgres.exe refuses to run as one;
        # pg_ctl starts it with administrator rights dropped.
        # Not through Invoke-Native: the server pg_ctl starts inherits its output handles, so
        # capturing them waits as long as the server runs. Wait for pg_ctl itself only.
        Check 'start (pg_ctl)' {
            $ctl = Start-Process -FilePath "$bin/pg_ctl.exe" -PassThru -NoNewWindow `
                -ArgumentList 'start', '-w', '-t', '60', '-D', $data, '-l', "$tmp/server.log", '-o', '"-p 54329 -c listen_addresses=127.0.0.1"' `
                -RedirectStandardOutput "$tmp/pg_ctl.out" -RedirectStandardError "$tmp/pg_ctl.err"
            if (-not $ctl.WaitForExit(90000)) { throw 'pg_ctl start did not return' }
            if ($ctl.ExitCode) { throw "pg_ctl start: exit $($ctl.ExitCode): $((Get-Content "$tmp/pg_ctl.err", "$tmp/server.log" -ErrorAction SilentlyContinue) -join ' / ')" }
            Wait-Port 54329 $ctl "$tmp/server.log"
        }
        $psql = @('-h', '127.0.0.1', '-p', '54329', '-U', 'postgres', '-v', 'ON_ERROR_STOP=1', '-At')
        Check 'query' { Invoke-Native "$bin/psql.exe" ($psql + @('-c', 'select version()')) }
        Check 'contrib extensions (pgcrypto, pg_trgm, hstore, citext)' {
            Invoke-Native "$bin/psql.exe" ($psql + @('-c', 'create extension pgcrypto; create extension pg_trgm; create extension hstore; create extension citext',
                '-c', "select encode(digest('flock', 'sha256'), 'hex'), gen_random_uuid(), similarity('flock', 'block'), 'a=>1'::hstore, 'A'::citext = 'a'")) | Out-Null
        }
        Check 'headers and import library for extensions' {
            $server = (Invoke-Native "$bin/pg_config.exe" @('--includedir-server')).Trim()
            $libdir = (Invoke-Native "$bin/pg_config.exe" @('--libdir')).Trim()
            # utils/pg_locale.h includes ICU's <unicode/ucol.h>, which the package has to ship.
            foreach ($f in (Join-Path $server 'postgres.h'), (Join-Path $server 'fmgr.h'), (Join-Path $server 'utils/pg_locale.h'),
                (Join-Path $server 'unicode/ucol.h'), (Join-Path $libdir 'postgres.lib')) {
                if (-not (Test-Path $f)) { throw "no $f" }
            }
        }
        # ICU: a non-deterministic collation (what a MySQL *_ci collation becomes), compared through it.
        Check 'ICU collation (case-insensitive compare)' {
            $r = Invoke-Native "$bin/psql.exe" ($psql + @('-c', "create collation unicode_ci (provider = icu, locale = 'und-u-ks-level2', deterministic = false)",
                '-c', "select 'Flock' = 'FLOCK' collate unicode_ci"))
            if (($r -split "`n")[-1].Trim() -ne 't') { throw "got: $r" }
        }
        Check 'createdb' { Invoke-Native "$bin/createdb.exe" @('-h', '127.0.0.1', '-p', '54329', '-U', 'postgres', 'flock') }
        Check 'pg_dump | pg_restore' {
            Invoke-Native "$bin/pg_dump.exe" @('-h', '127.0.0.1', '-p', '54329', '-U', 'postgres', '-Fc', '-f', "$tmp/dump", 'postgres')
            Invoke-Native "$bin/pg_restore.exe" @('-l', "$tmp/dump") | Out-Null
        }
        Check 'pg_ctl stop' { Invoke-Native "$bin/pg_ctl.exe" @('stop', '-D', $data, '-m', 'fast') | Out-Null }
    }
    { $_ -in 'mysql', 'mariadb' } {
        $bin = Join-Path $D 'bin'
        if ($Package -eq 'mariadb') {
            # mariadb-install-db creates the data directory itself.
            Remove-Item -Recurse -Force $data
            Check 'install-db' {
                Invoke-Native "$bin/mariadb-install-db.exe" @("--datadir=$data") | Out-Null
                if (-not (Test-Path "$data/mysql")) { throw 'no system tables in the data directory' }
            }
            $server = "$bin/mariadbd.exe"; $client = "$bin/mariadb.exe"; $admin = "$bin/mariadb-admin.exe"
            $serverArgs = @('--no-defaults', "--basedir=$D", "--datadir=$data")
        } else {
            Check 'initialize' { Invoke-Native "$bin/mysqld.exe" @('--no-defaults', '--initialize-insecure', "--basedir=$D", "--datadir=$data") | Out-Null }
            $server = "$bin/mysqld.exe"; $client = "$bin/mysql.exe"; $admin = "$bin/mysqladmin.exe"
            $serverArgs = @('--no-defaults', "--basedir=$D", "--datadir=$data", '--mysqlx=OFF')
        }
        $p = Start-Server $server ($serverArgs + @('--port=33069', '--bind-address=127.0.0.1'))
        Check 'start' { Wait-Port 33069 $p "$tmp/err.log" }
        $sql = @('--no-defaults', '-h127.0.0.1', '-P33069', '-uroot')
        Check 'query' {
            Invoke-Native $client ($sql + @('-e', 'create database flock; create table flock.t (id int primary key, v json) engine=innodb; insert into flock.t values (1, json_object(''a'', 1))')) | Out-Null
            # The last line: MariaDB 11.4+ clients warn about TLS verification first.
            ((Invoke-Native $client ($sql + @('-N', '-e', 'select version()'))) -split "`n")[-1].Trim()
        }
        Check 'shutdown' { Invoke-Native $admin ($sql + @('shutdown')) | Out-Null; if (-not $p.WaitForExit(30000)) { throw 'did not exit' } }
    }
    'mongodb' {
        Check 'version' { ((Invoke-Native "$D/bin/mongod.exe" @('--version')) -split "
")[0] }
        $p = Start-Server "$D/bin/mongod.exe" @('--dbpath', $data, '--port', '27029', '--bind_ip', '127.0.0.1')
        Check 'accepts connections' { Wait-Port 27029 $p "$tmp/out.log" }
        Stop-Server $p
    }
    'rabbitmq' {
        # Everything a node writes goes where the environment says (RABBITMQ_BASE would be
        # %APPDATA%\RabbitMQ). epmd (Erlang's port mapper, which outlives the node) gets a port of
        # its own, so it never meets another Erlang's on 4369. No ERLANG_HOME: the package's
        # commands have to find the Erlang next to them.
        # From a folder with a space in its name, as a user's profile can have.
        New-Item -ItemType Directory -Force "$tmp\with space" | Out-Null
        Move-Item $D "$tmp\with space\pkg"
        $D = "$tmp\with space\pkg"
        $base = "$tmp\with space\base"
        New-Item -ItemType Directory -Force $base | Out-Null
        Set-Content "$base\rabbitmq.conf" "listeners.tcp.default = 127.0.0.1:56729`nmanagement.tcp.ip = 127.0.0.1`nmanagement.tcp.port = 15679"
        $env:ERLANG_HOME = $null
        $env:RABBITMQ_BASE = $base
        $env:RABBITMQ_NODENAME = 'flock-smoke@localhost'
        $env:RABBITMQ_DIST_PORT = '25679'
        $env:RABBITMQ_CONFIG_FILE = "$base\rabbitmq.conf"
        $env:RABBITMQ_ENABLED_PLUGINS_FILE = "$base\enabled_plugins"
        $env:ERL_EPMD_ADDRESS = '127.0.0.1'
        $env:ERL_EPMD_PORT = '43699'
        $ctl = "$D\bin\rabbitmqctl.bat"
        $erts = (Get-ChildItem "$D\erlang" -Directory -Filter 'erts-*')[0].FullName
        # The expression has no double quotes in it: they don't survive every PowerShell's way of passing arguments.
        Check 'its own Erlang (OTP, OpenSSL)' {
            Invoke-Native "$D\erlang\bin\erl.exe" @('-noshell', '-eval', 'io:put_chars([erlang:system_info(otp_release), 32, element(3, hd(crypto:info_lib()))]), halt().')
        }
        Check 'version' { $v = ((Invoke-Native $ctl @('version')) -split "`n")[-1].Trim(); if ($v -notmatch '^\d+\.\d+\.\d+$') { throw "printed $v" }; $v }
        Check 'enable the management plugin' { Invoke-Native "$D\bin\rabbitmq-plugins.bat" @('enable', '--offline', 'rabbitmq_management') | Out-Null }
        $p = Start-Server $env:ComSpec @('/c', "`"$D\bin\rabbitmq-server.bat`"")
        Check 'start' { Wait-Port 56729 $p "$tmp/out.log" }
        Check 'await startup' { Invoke-Native $ctl @('await_startup', '--timeout', '60') | Out-Null }
        Check 'status' { Invoke-Native $ctl @('status') | Out-Null }
        # AMQP 0-9-1, which PHP's clients speak: the server answers the protocol header with
        # Connection.Start, which begins with what it can do.
        Check 'AMQP 0-9-1 handshake' {
            $c = [System.Net.Sockets.TcpClient]::new('127.0.0.1', 56729)
            try {
                $s = $c.GetStream(); $s.ReadTimeout = 5000
                $s.Write([byte[]](0x41, 0x4D, 0x51, 0x50, 0, 0, 9, 1), 0, 8)
                $buf = [byte[]]::new(100); $n = 0
                while ($n -lt 100) { $r = $s.Read($buf, $n, 100 - $n); if ($r -le 0) { break }; $n += $r }
                if ([System.Text.Encoding]::ASCII.GetString($buf, 0, $n) -notmatch 'capabilities') { throw "no Connection.Start in the first $n bytes" }
            } finally { $c.Dispose() }
        }
        # Through the management API, as guest (which may only log in from this machine): a durable
        # queue, and a delayed message the way Laravel's queue drivers do it (a queue whose messages
        # expire into the real one).
        $auth = @{ Authorization = 'Basic ' + [Convert]::ToBase64String([Text.Encoding]::ASCII.GetBytes('guest:guest')) }
        function Api([string] $method, [string] $path, [string] $body) {
            Invoke-RestMethod -Method $method "http://127.0.0.1:15679/api/$path" -Headers $auth -ContentType 'application/json' -Body $body
        }
        function Publish([string] $queue, [string] $payload) {
            $r = Api Post 'exchanges/%2F/amq.default/publish' "{`"properties`":{`"delivery_mode`":2},`"routing_key`":`"$queue`",`"payload`":`"$payload`",`"payload_encoding`":`"string`"}"
            if (-not $r.routed) { throw "$payload was not routed to $queue" }
        }
        function Get-Message([string] $queue, [string] $payload) {
            $r = @(Api Post "queues/%2F/$queue/get" '{"count":1,"ackmode":"ack_requeue_false","encoding":"auto"}')
            if ($r.Count -ne 1 -or $r[0].payload -ne $payload) { throw "expected $payload in $queue, got $($r | ConvertTo-Json -Compress)" }
        }
        Check 'management API' { Wait-Http 'http://127.0.0.1:15679/' | Out-Null }
        Check 'declare a durable queue' { Api Put 'queues/%2F/flock' '{"durable":true}' | Out-Null }
        Check 'declare a quorum queue' { Api Put 'queues/%2F/flock.quorum' '{"durable":true,"arguments":{"x-queue-type":"quorum"}}' | Out-Null }
        Check 'declare a delay queue' {
            Api Put 'queues/%2F/flock.delay' '{"durable":true,"arguments":{"x-dead-letter-exchange":"","x-dead-letter-routing-key":"flock","x-message-ttl":500}}' | Out-Null
        }
        Check 'publish and get' { Publish 'flock' 'works'; Get-Message 'flock' 'works' }
        Check 'a delayed message arrives' { Publish 'flock.delay' 'later'; Start-Sleep -Seconds 2; Get-Message 'flock' 'later' }
        Check 'stop' { Invoke-Native $ctl @('stop') | Out-Null; if (-not $p.WaitForExit(60000)) { throw 'did not exit' } }
        # epmd only goes once the node's name is gone from it.
        Check 'stop epmd' {
            for ($i = 0; $i -lt 50; $i++) {
                & "$erts\bin\epmd.exe" -kill 2>&1 | Out-Null
                if (-not (Get-Process epmd -ErrorAction SilentlyContinue | Where-Object { $_.Path -like "$D*" })) { return }
                Start-Sleep -Milliseconds 200
            }
            throw 'epmd is still running'
        }
        # Whatever a failed check left behind would keep the runner's job open.
        Get-Process erl, epmd, werl -ErrorAction SilentlyContinue | Where-Object { $_.Path -like "$D*" } | Stop-Process -Force -ErrorAction SilentlyContinue
        Stop-Server $p
    }
    'meilisearch' {
        $p = Start-Server "$D/meilisearch.exe" @('--db-path', "$data/data.ms", '--http-addr', '127.0.0.1:7709', '--env', 'development', '--no-analytics')
        Check 'health' { Wait-Http 'http://127.0.0.1:7709/health' | Out-Null; (Invoke-RestMethod 'http://127.0.0.1:7709/version').pkgVersion }
        Check 'index a document' {
            Invoke-RestMethod -Method Post 'http://127.0.0.1:7709/indexes/flock/documents' -ContentType 'application/json' -Body '[{"id":1,"name":"flock"}]' | Out-Null
        }
        Stop-Server $p
    }
    'rustfs' {
        $p = Start-Server "$D/rustfs.exe" @('server', '--address', '127.0.0.1:9109', '--access-key', 'rustfsadmin', '--secret-key', 'rustfsadmin', $data)
        Check 'listens' { Wait-Port 9109 $p "$tmp/err.log" }
        Stop-Server $p
    }
    'cloudflared' {
        # Flock needs --allowed-mail (protected quick tunnels): without it a share would be unprotected.
        Check 'cloudflared' { ((Invoke-Native "$D/cloudflared.exe" @('--version')) -split "`n")[0] }
        Check 'has --allowed-mail' { if (-not ((Invoke-Native "$D/cloudflared.exe" @('tunnel', '--help')) -match '--allowed-mail')) { throw 'no --allowed-mail' } }
    }
    'node' {
        Check 'node' { Invoke-Native "$D/node.exe" @('-e', 'console.log(process.version, require(''crypto'').createHash(''sha256'').update(''x'').digest(''hex'').length)') }
        Check 'npm' { Invoke-Native "$D/npm.cmd" @('--version') }
    }
    'php' {
        $php = Join-Path $D 'php.exe'
        Check 'php' { ((Invoke-Native $php @('-n', '-v')) -split "`n")[0] }
        Check 'thread safe' { $zts = Invoke-Native $php @('-n', '-r', 'echo PHP_ZTS;'); if ($zts -ne '1') { throw "PHP_ZTS is $zts" } }
        Check 'php-cgi' { ((Invoke-Native (Join-Path $D 'php-cgi.exe') @('-n', '-v')) -split "`n")[0] }
        # The bundled extensions Laravel apps load: compiled in (zip, up to PHP 8.1) or a DLL in
        # ext/ (gd was php_gd2.dll before PHP 8.0).
        $exts = 'curl', 'fileinfo', 'gd', 'intl', 'mbstring', 'openssl', 'pdo_mysql', 'pdo_pgsql', 'pdo_sqlite', 'sodium', 'zip'
        Check 'bundled extensions' {
            $builtin = (Invoke-Native $php @('-n', '-m')) -split "`r?`n"
            $flags = @('-n', '-d', "extension_dir=$(Join-Path $D 'ext')")
            foreach ($e in $exts) {
                if ($builtin -contains $e) { continue }
                if ($e -eq 'gd' -and -not (Test-Path (Join-Path $D 'ext/php_gd.dll'))) { $e = 'gd2' }
                $flags += @('-d', "extension=$e")
            }
            $out = Invoke-Native $php ($flags + @('-r', 'echo implode(",", get_loaded_extensions());'))
            if ($out -match 'Warning|Unable to load') { throw $out }
            $missing = $exts | Where-Object { $out -notmatch "(^|,)$_(,|$)" }
            if ($missing) { throw "not loaded: $($missing -join ', ')" }
            "$($exts.Count) loaded"
        }
    }
    'rust' {
        # Only the package and Windows itself on PATH, as Flock's shims run it: the toolchain has to
        # build with the LLVM-MinGW it ships, not with the runner's Visual Studio or MinGW.
        $env:PATH = "$D\bin;$D\llvm-mingw\bin;$env:SystemRoot\System32;$env:SystemRoot"
        $env:CARGO_HOME = "$tmp\cargo"
        $env:CARGO_TARGET_DIR = "$tmp\target"
        Check 'rustc' { Invoke-Native "$D/bin/rustc.exe" @('--version') }
        Check 'cargo' { Invoke-Native "$D/bin/cargo.exe" @('--version') }
        Check 'host' { ((Invoke-Native "$D/bin/rustc.exe" @('-vV')) -split "`n" | Select-String '^host:').ToString() }
        Check 'cargo new' { Invoke-Native "$D/bin/cargo.exe" @('new', '--quiet', '--vcs', 'none', "$tmp\hello") }
        Check 'builds and runs a program' {
            $out = Invoke-Native "$D/bin/cargo.exe" @('run', '--quiet', '--manifest-path', "$tmp\hello\Cargo.toml")
            if ($out -ne 'Hello, world!') { throw "printed $out" }
            $out
        }
        # Crates with C and assembly in them, which a Laravel for Rust app has: built with the
        # package's own C compiler.
        Check 'builds crates with C code (mimalloc, ring)' {
            Invoke-Native "$D/bin/cargo.exe" @('add', '--quiet', '--manifest-path', "$tmp\hello\Cargo.toml", 'mimalloc@0.1', 'ring@0.17') | Out-Null
            Set-Content "$tmp\hello\src\main.rs" @'
#[global_allocator]
static GLOBAL: mimalloc::MiMalloc = mimalloc::MiMalloc;

fn main() {
    let digest = ring::digest::digest(&ring::digest::SHA256, b"flock");
    println!("{}", digest.as_ref().len());
}
'@
            $out = Invoke-Native "$D/bin/cargo.exe" @('run', '--quiet', '--manifest-path', "$tmp\hello\Cargo.toml")
            if ($out -ne '32') { throw "printed $out" }
            'SHA-256 through ring, allocated by mimalloc'
        }
        Check 'clippy' { Invoke-Native "$D/bin/cargo.exe" @('clippy', '--version') }
        Check 'rustfmt' { Invoke-Native "$D/bin/cargo.exe" @('fmt', '--version') }
    }
    'go' {
        # Only the package and Windows itself on PATH and no GOROOT, as Flock's shims run it; never
        # another toolchain, which Go would download when asked for a newer one.
        $env:PATH = "$D\bin;$env:SystemRoot\System32;$env:SystemRoot"
        $env:GOROOT = $null
        $env:GOTOOLCHAIN = 'local'
        $env:GOPATH = "$tmp\gopath"
        $env:GOCACHE = "$tmp\gocache"
        $env:GOFLAGS = '-modcacherw'
        Check 'go' { Invoke-Native "$D/bin/go.exe" @('version') }
        Check 'its own standard library' {
            $root = Invoke-Native "$D/bin/go.exe" @('env', 'GOROOT')
            if ((Resolve-Path $root).Path -ne (Resolve-Path $D).Path) { throw "GOROOT is $root" }
            $root
        }
        Check 'builds and runs a program' {
            New-Item -ItemType Directory "$tmp\hello" | Out-Null
            Set-Content "$tmp\hello\go.mod" "module hello`n"
            Set-Content "$tmp\hello\main.go" @'
package main

import (
	"crypto/sha256"
	"fmt"
)

func main() {
	fmt.Println(len(sha256.Sum256([]byte("flock"))))
}
'@
            Push-Location "$tmp\hello"
            try { $out = Invoke-Native "$D/bin/go.exe" @('run', '.') } finally { Pop-Location }
            if ($out -ne '32') { throw "printed $out" }
            $out
        }
        Check 'gofmt' { Invoke-Native "$D/bin/gofmt.exe" @('-l', "$tmp\hello\main.go") | Out-Null; 'formats' }
    }
    'laravel-cli' {
        Check 'laravel' { $v = Invoke-Native "$D/laravel.exe" @('--version'); if ($v -notmatch '^Laravel CLI ') { throw "printed $v" }; $v }
        Check 'creates Laravel for Rust apps' { if (-not ((Invoke-Native "$D/laravel.exe" @('new', '--help')) -match '--rust')) { throw 'no --rust' } }
        Check 'creates Laravel for Go apps' { if (-not ((Invoke-Native "$D/laravel.exe" @('new', '--help')) -match '--go')) { throw 'no --go' } }
    }
    default { $results.Add("| $Package | ✗ no smoke test |"); $failed = $true }
}

$table = @("### $Package", '', '| check | result |', '|---|---|') + $results
$table | Write-Output
if ($env:GITHUB_STEP_SUMMARY) { $table | Add-Content $env:GITHUB_STEP_SUMMARY -Encoding utf8 }
if ($failed) { exit 1 }
