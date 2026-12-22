# Tests for the pure functions in packaging/install.ps1. Windows PowerShell 5.1, no modules needed:
#   powershell -NoProfile -ExecutionPolicy Bypass -File test\install-functions.ps1
# Only the function definitions are loaded (through the AST), so nothing in the install flow runs.
# Keep this file pure ASCII.

$ErrorActionPreference = 'Stop'
$script:Failures = 0
$script:Count = 0

function Assert-True([bool]$Condition, [string]$Message) {
    $script:Count++
    if (-not $Condition) {
        $script:Failures++
        Write-Host "FAIL: $Message" -ForegroundColor Red
    }
}

function Assert-Equal($Expected, $Actual, [string]$Message) {
    Assert-True ($Expected -eq $Actual) "$Message (expected '$Expected', got '$Actual')"
}

# Case-sensitive (-eq ignores case for strings).
function Assert-CEqual([string]$Expected, [string]$Actual, [string]$Message) {
    Assert-True ($Expected -ceq $Actual) "$Message (expected '$Expected', got '$Actual')"
}

$installPs1 = Join-Path (Join-Path (Split-Path -Parent $PSScriptRoot) 'packaging') 'install.ps1'
$tokens = $null
$errors = $null
$ast = [System.Management.Automation.Language.Parser]::ParseFile($installPs1, [ref]$tokens, [ref]$errors)
if ($errors.Count) { throw "install.ps1 does not parse: $($errors[0].Message)" }

$functions = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] }, $false)
foreach ($f in $functions) { . ([scriptblock]::Create($f.Extent.Text)) }

# ---- Test-LocalSqlHost ----
foreach ($h in @('localhost', 'LOCALHOST', '127.0.0.1', '::1', '.', '(local)', '(LOCAL)', 'sql-box01', 'SQL-BOX01', ' localhost ')) {
    Assert-True (Test-LocalSqlHost $h 'SQL-BOX01') "Test-LocalSqlHost '$h' should be local"
}
foreach ($h in @('sqlbox', '10.0.0.5', 'sql-box01.corp', '')) {
    Assert-True (-not (Test-LocalSqlHost $h 'SQL-BOX01')) "Test-LocalSqlHost '$h' should not be local"
}
Assert-True (-not (Test-LocalSqlHost 'x' '')) 'no computer name: only the fixed names are local'

# ---- Resolve-SqlInstance ----
$i = Resolve-SqlInstance '' '1433'
Assert-Equal 'MSSQLSERVER' $i.ServiceName 'default instance service'
Assert-Equal 'lpc:.' $i.DataSource 'default instance data source'
Assert-Equal 'MSSQLSERVER' $i.InstanceName 'default instance WMI name'
Assert-True (-not $i.IsNamed) 'default instance is not named'
Assert-True (-not $i.NeedsBrowser) 'default instance needs no Browser'

$i = Resolve-SqlInstance ' SQLEXPRESS ' ''
Assert-Equal 'MSSQL$SQLEXPRESS' $i.ServiceName 'named instance service'
Assert-Equal 'lpc:.\SQLEXPRESS' $i.DataSource 'named instance data source'
Assert-Equal 'SQLEXPRESS' $i.InstanceName 'named instance WMI name'
Assert-True $i.IsNamed 'named instance'
Assert-True $i.NeedsBrowser 'named instance, empty SQL_PORT: Browser needed'
Assert-True (Resolve-SqlInstance 'SQLEXPRESS' '1433').NeedsBrowser 'named instance, SQL_PORT 1433: Browser needed'
Assert-True (-not (Resolve-SqlInstance 'SQLEXPRESS' '49172').NeedsBrowser) 'named instance, fixed SQL_PORT: no Browser'

# ---- Test-SqlLoginName ----
Assert-True (Test-SqlLoginName 'backup_user') 'plain login name is valid'
Assert-True (Test-SqlLoginName "we]ird o'name") 'brackets and quotes are allowed (QUOTENAME handles them)'
Assert-True (-not (Test-SqlLoginName '')) 'empty login name is invalid'
Assert-True (-not (Test-SqlLoginName 'CORP\backup')) 'DOMAIN\user is invalid'
Assert-True (-not (Test-SqlLoginName ('a' * 129))) '129 characters is invalid'
Assert-True (-not (Test-SqlLoginName "a`tb")) 'control characters are invalid'

# ---- Split-DatabaseList ----
$dbs = Split-DatabaseList ' Sales, HR ,,'
Assert-Equal 2 $dbs.Count 'two databases'
Assert-Equal 'HR' $dbs[1] 'trimmed name'
Assert-Equal 0 (Split-DatabaseList '').Count 'empty list'

# ---- Test-SupportedWindows ----
Assert-True (Test-SupportedWindows 10 19045 1 'AMD64') 'Windows 10 x64'
Assert-True (Test-SupportedWindows 10 22631 1 'AMD64') 'Windows 11 x64'
Assert-True (Test-SupportedWindows 10 14393 3 'AMD64') 'Windows Server 2016'
Assert-True (Test-SupportedWindows 10 26100 3 'AMD64') 'Windows Server 2025'
Assert-True (Test-SupportedWindows 10 17763 2 'AMD64') 'Windows Server 2019 domain controller'
Assert-True (-not (Test-SupportedWindows 6 9600 3 'AMD64')) 'Windows Server 2012 R2 is not supported (Node 22)'
Assert-True (-not (Test-SupportedWindows 10 10240 3 'AMD64')) 'server build before 2016 is not supported'
Assert-True (-not (Test-SupportedWindows 10 19045 1 'x86')) '32-bit is not supported'
Assert-True (-not (Test-SupportedWindows 10 22631 1 'ARM64')) 'ARM64 is not supported'

# ---- Get-SqlLoginPlan ----
$p = Get-SqlLoginPlan 'backup_user' $false $false
Assert-Equal 'create' $p.Action 'both empty (default name), no login: create'
Assert-True $p.GeneratePassword 'both empty: generated password'
$p = Get-SqlLoginPlan 'app_backup' $true $false
Assert-Equal 'create' $p.Action 'given user + password, no login: create'
Assert-True (-not $p.GeneratePassword) 'given password is used, not generated'
Assert-True (Get-SqlLoginPlan 'app_backup' $false $false).GeneratePassword 'given user, no password, no login: generated password'
Assert-Equal 'use' (Get-SqlLoginPlan 'app_backup' $true $true).Action 'existing login with password: use it unchanged'
Assert-Equal 'use' (Get-SqlLoginPlan 'backup_user' $true $true).Action 'default login with password: use it'
Assert-Equal 'reset' (Get-SqlLoginPlan 'backup_user' $false $true).Action 'own default login without password: reset'
$p = Get-SqlLoginPlan 'sa' $false $true
Assert-Equal 'error' $p.Action 'existing foreign login without password: never reset its password'
Assert-True ($p.Message -match 'SQL_PASSWORD') 'error names SQL_PASSWORD'

# ---- New-SqlLoginPassword ----
$seen = @{}
for ($n = 0; $n -lt 1000; $n++) {
    $pw = New-SqlLoginPassword
    if ($pw.Length -ne 32) { Assert-True $false "password length $($pw.Length)"; break }
    if ($pw -cnotmatch '^[A-Za-z0-9]{32}$') { Assert-True $false "password charset: $pw"; break }
    if ($pw -cnotmatch '[A-Z]' -or $pw -cnotmatch '[a-z]' -or $pw -notmatch '[0-9]') { Assert-True $false "password classes: $pw"; break }
    $seen[$pw] = $true
}
Assert-Equal 1000 $seen.Count '1000 distinct valid passwords'
Assert-Equal 8 (New-SqlLoginPassword 8).Length 'custom length'

# ---- Select-SqlWmiNamespace ----
$ns = @(Select-SqlWmiNamespace @('ServerEvents', 'ComputerManagement13', 'ComputerManagement17', 'ComputerManagement15'))
Assert-Equal 3 $ns.Count 'all ComputerManagement namespaces'
Assert-Equal 'root\Microsoft\SqlServer\ComputerManagement17' $ns[0] 'newest first'
Assert-Equal 'root\Microsoft\SqlServer\ComputerManagement15' $ns[1] 'then the next'
Assert-Equal 'root\Microsoft\SqlServer\ComputerManagement13' $ns[2] 'oldest last'
Assert-Equal 2 @(Select-SqlWmiNamespace @('ComputerManagement9', 'ComputerManagement13')).Count 'numeric, not text, order'
Assert-Equal 'root\Microsoft\SqlServer\ComputerManagement13' @(Select-SqlWmiNamespace @('ComputerManagement9', 'ComputerManagement13'))[0] '13 is newer than 9'
Assert-Equal 0 @(Select-SqlWmiNamespace @('ServerEvents')).Count 'no ComputerManagement namespace'
Assert-Equal 0 @(Select-SqlWmiNamespace @()).Count 'no namespaces'

# ---- Get-TcpPortPlan ----
$p = Get-TcpPortPlan '' '1433'
Assert-Equal 'set' $p.Action 'no static port: set it'
Assert-Equal '1433' $p.Port 'set SQL_PORT'
Assert-Equal '1433' (Get-TcpPortPlan '' '').Port 'empty SQL_PORT means 1433'
Assert-Equal 'keep' (Get-TcpPortPlan '1433' '1433').Action 'same port: keep'
Assert-Equal 'keep' (Get-TcpPortPlan '1500, 1433' '1433').Action 'SQL_PORT among several ports: keep'
$p = Get-TcpPortPlan '1500' '1433'
Assert-Equal 'adopt' $p.Action 'other static port: adopt'
Assert-Equal '1500' $p.Port 'adopt the configured port'

# ---- Format-EnvValue / Set-EnvValue / Get-EnvValue ----
Assert-Equal 'C:\SQL\Backup' (Format-EnvValue 'C:\SQL\Backup') 'plain value stays unquoted'
Assert-Equal "'D:\SQL#Backups'" (Format-EnvValue 'D:\SQL#Backups') '"#" is single-quoted (envconfig.js refuses it unquoted)'
Assert-Equal "``D:\it's#x``" (Format-EnvValue "D:\it's#x") 'a value with a single quote goes in backticks'
Assert-Equal "' x'" (Format-EnvValue ' x') 'outer spaces are kept by quoting'
$threw = $false
try { Format-EnvValue "a'b``#" | Out-Null } catch { $threw = $true }
Assert-True $threw "a value with both ' and a backtick is refused"

$envTmp = [IO.Path]::GetTempFileName()
try {
    [IO.File]::WriteAllLines($envTmp, @('SQL_HOST=localhost', 'SQL_BACKUP_DIR='))
    foreach ($v in @('D:\SQL#Backups', 'C:\Program Files\Backup', "D:\it's#x", 'plain')) {
        Set-EnvValue $envTmp 'SQL_BACKUP_DIR' $v
        Assert-Equal $v (Get-EnvValue $envTmp 'SQL_BACKUP_DIR') "Set-EnvValue then Get-EnvValue round-trips '$v'"
    }
    Assert-Equal 'localhost' (Get-EnvValue $envTmp 'SQL_HOST') 'other keys are untouched'
    [IO.File]::WriteAllLines($envTmp, @('K=first', 'OTHER=1', 'export K=last'))
    Assert-Equal 'last' (Get-EnvValue $envTmp 'K') 'the last line counts, export is allowed (like envconfig.js)'
    Set-EnvValue $envTmp 'K' 'new'
    Assert-Equal 'OTHER=1|K=new' ([IO.File]::ReadAllLines($envTmp) -join '|') 'Set-EnvValue leaves one line of the setting'
} finally {
    Remove-Item -LiteralPath $envTmp -ErrorAction SilentlyContinue
}

# ---- Step 4: Get-MissingSettings / Test-KeyChangeNeedsConfirm ----
Assert-Equal 'SQL_DATABASES' (@(Get-MissingSettings '' '' $false $false) -join ',') 'empty SQL_DATABASES is missing'
Assert-Equal 'SQL_DATABASES' (@(Get-MissingSettings ' , ' '' $false $false) -join ',') 'only commas: SQL_DATABASES is missing'
Assert-Equal 0 @(Get-MissingSettings 'Sales' '' $false $false).Count 'SQL_BACKUP_DIR may be empty (read from SQL Server)'
Assert-Equal 'SQL_BACKUP_DIR' (@(Get-MissingSettings 'Sales' '' $false $true) -join ',') '-SkipSqlSetup needs SQL_BACKUP_DIR'
Assert-Equal 'SQL_DATABASES,SQL_BACKUP_DIR' (@(Get-MissingSettings '' ' ' $false $true) -join ',') 'both missing'
Assert-Equal 0 @(Get-MissingSettings 'Sales' 'D:\B' $false $true).Count '-SkipSqlSetup, all filled in'
Assert-Equal 0 @(Get-MissingSettings '' '' $true $true).Count '-RestoreOnly requires no SQL settings'

Assert-True (-not (Test-KeyChangeNeedsConfirm '' 'abc' $false)) 'no key before: nothing to confirm'
Assert-True (-not (Test-KeyChangeNeedsConfirm 'abc' 'abc' $false)) 'same key: nothing to confirm'
Assert-True (Test-KeyChangeNeedsConfirm 'abc' 'ABC' $false) 'keys are case-sensitive'
Assert-True (Test-KeyChangeNeedsConfirm 'abc' '' $false) 'erased key must be confirmed'
Assert-True (-not (Test-KeyChangeNeedsConfirm 'abc' 'xyz' $true)) '-RestoreOnly: another key is accepted'
Assert-True (Test-KeyChangeNeedsConfirm 'abc' '' $true) '-RestoreOnly: an erased key must be confirmed'

# ---- Initialize-EnvFile, with Notepad and the technician replaced ----
# $NotepadSaves: what each Notepad round saves ($null = closed without saving). $Answers: typed at CHANGE.
function Invoke-EnvFileTest([string]$Existing, [object[]]$NotepadSaves, [string[]]$Answers = @(), [switch]$RestoreOnly, [switch]$SkipSqlSetup, [switch]$CtrlC, [switch]$Delete) {
    $InstallDir = Join-Path ([IO.Path]::GetTempPath()) ([Guid]::NewGuid().ToString())
    $AppName = 'backup-manager'
    $EnvFile = Join-Path $InstallDir 'test.env'
    $Layout = @{ Client = '' }
    $DefaultSqlUser = 'backup_user'
    $t = @{ Opened = 0; Asked = 0; KeyAtQuestion = '' }
    function Get-SqlInstanceNames { }
    function Start-Process {
        if ($t.Opened -ge $NotepadSaves.Count) { throw 'Notepad was opened too often' }
        $save = $NotepadSaves[$t.Opened]
        $t.Opened++
        if ($null -ne $save) { [IO.File]::WriteAllText($EnvFile, $save) }
    }
    function Read-Host([string]$Prompt) {
        if ($Prompt -notmatch 'CHANGE') {
            if ($Delete) { Remove-Item -LiteralPath $EnvFile }
            if ($CtrlC) { throw 'ctrl-c' }
            return ''
        }
        $t.KeyAtQuestion = Get-EnvValue $EnvFile 'BACKUP_ENCRYPTION_KEY'
        $t.Asked++
        return $Answers[$t.Asked - 1]
    }
    $script:LogFile = $null
    $script:LogBuffer = New-Object 'System.Collections.Generic.List[string]'
    New-Item -ItemType Directory -Path $InstallDir | Out-Null
    try {
        [IO.File]::WriteAllText((Join-Path $InstallDir 'backup-manager.env.template'), "SQL_DATABASES=`nBACKUP_ENCRYPTION_KEY=`n")
        if ($Existing) { [IO.File]::WriteAllText($EnvFile, $Existing) }
        $err = ''
        try { Initialize-EnvFile } catch { $err = $_.Exception.Message }
        if ($err -and -not ($CtrlC -or $Delete)) { throw $err }
        if ($Delete) { return @{ Error = $err } }
        return @{
            Error = $err; Opened = $t.Opened; Asked = $t.Asked; KeyAtQuestion = $t.KeyAtQuestion
            Text = [IO.File]::ReadAllText($EnvFile)
            Key = Get-EnvValue $EnvFile 'BACKUP_ENCRYPTION_KEY'
            Databases = Get-EnvValue $EnvFile 'SQL_DATABASES'
            Log = $script:LogBuffer -join "`n"
        }
    } finally {
        Remove-Item -Recurse -Force $InstallDir
    }
}

$good = "SQL_DATABASES=Sales`nSQL_USER=u`nBACKUP_ENCRYPTION_KEY=OLDKEY`n"
$r = Invoke-EnvFileTest '' @("SQL_DATABASES=Sales`n")
Assert-Equal 1 $r.Opened 'first install opens Notepad'
Assert-True ($r.Log.Contains('Leave BACKUP_ENCRYPTION_KEY empty')) 'first install shows the key hint'
$r = Invoke-EnvFileTest '' @($null, "SQL_DATABASES=Sales`n")
Assert-Equal 2 $r.Opened 'closed without saving: Notepad opens again in the same run'
Assert-True ($r.Log.Contains('Still empty in the settings file: SQL_DATABASES.')) 'the empty setting is named'
$r = Invoke-EnvFileTest $good @($null)
Assert-Equal 1 $r.Opened 'reinstall opens Notepad'
Assert-CEqual $good $r.Text 'reinstall without a change leaves the file as it was'
Assert-Equal 0 $r.Asked 'reinstall without a change asks nothing about the key'
Assert-True (-not $r.Log.Contains('Leave BACKUP_ENCRYPTION_KEY empty')) 'reinstall does not say to leave the key empty'
Assert-True ($r.Log.Contains('Settings before Notepad') -and $r.Log.Contains('Settings after Notepad')) 'settings are logged before and after'
Assert-True ($r.Log.Contains('Warning: GOOGLE_EMAIL') -and $r.Log.Contains('Warning: HEALTHCHECK_URL')) 'empty optional settings only warn'
$r = Invoke-EnvFileTest $good @("SQL_DATABASES=Stock`nBACKUP_ENCRYPTION_KEY=NEWKEY`n") @('')
Assert-CEqual 'OLDKEY' $r.Key 'changed key, Enter: the old key is put back'
Assert-Equal 'Stock' $r.Databases 'the other edits are kept'
Assert-CEqual 'OLDKEY' $r.KeyAtQuestion 'the old key is already back while asking (Ctrl+C is safe)'
Assert-True (-not ($r.Log.Contains('OLDKEY') -or $r.Log.Contains('NEWKEY'))) 'keys are never logged'
$r = Invoke-EnvFileTest $good @("SQL_DATABASES=Sales`n") @('')
Assert-CEqual 'OLDKEY' $r.Key 'deleted key line, Enter: the old key is put back'
$r = Invoke-EnvFileTest $good @("SQL_DATABASES=Sales`nBACKUP_ENCRYPTION_KEY=NEWKEY`n") @('CHANGE')
Assert-CEqual 'NEWKEY' $r.Key 'CHANGE accepts the new key'
$r = Invoke-EnvFileTest $good @("SQL_DATABASES=Sales`nBACKUP_ENCRYPTION_KEY=`n") @('CHANGE')
Assert-CEqual '' $r.Key 'CHANGE accepts an erased key (step 5 generates one)'
$r = Invoke-EnvFileTest $good @("SQL_DATABASES=`nBACKUP_ENCRYPTION_KEY=`n", "SQL_DATABASES=Sales`nBACKUP_ENCRYPTION_KEY=`n") @('', '')
Assert-Equal 2 $r.Asked 'the key is guarded in every Notepad round'
Assert-CEqual 'OLDKEY' $r.Key 'the old key survives every round'
$r = Invoke-EnvFileTest $good @("SQL_DATABASES=`nBACKUP_ENCRYPTION_KEY=NEWKEY`n") -RestoreOnly
Assert-Equal 0 $r.Asked '-RestoreOnly: another key is accepted without asking'
Assert-CEqual 'NEWKEY' $r.Key '-RestoreOnly: the other key is kept'
Assert-True (-not $r.Log.Contains('HEALTHCHECK_URL is empty')) '-RestoreOnly: no HEALTHCHECK_URL warning'
$r = Invoke-EnvFileTest $good @("BACKUP_ENCRYPTION_KEY=`n") @('') -RestoreOnly
Assert-CEqual 'OLDKEY' $r.Key '-RestoreOnly: an erased key is put back'
$r = Invoke-EnvFileTest $good @($null, ($good + "SQL_BACKUP_DIR=D:\B`n")) -SkipSqlSetup
Assert-Equal 2 $r.Opened '-SkipSqlSetup: Notepad opens again until SQL_BACKUP_DIR is filled in'

foreach ($dup in @("BACKUP_ENCRYPTION_KEY=OLDKEY`nBACKUP_ENCRYPTION_KEY=NEWKEY`n", "BACKUP_ENCRYPTION_KEY=OLDKEY`nexport BACKUP_ENCRYPTION_KEY=NEWKEY`n", "BACKUP_ENCRYPTION_KEY=X`nBACKUP_ENCRYPTION_KEY=`n")) {
    $r = Invoke-EnvFileTest $good @("SQL_DATABASES=Sales`n$dup") @('')
    Assert-Equal 1 $r.Asked 'a second key line does not bypass the guard'
    Assert-CEqual "SQL_DATABASES=Sales BACKUP_ENCRYPTION_KEY=OLDKEY" (($r.Text -split '\r?\n' | Where-Object { $_ }) -join ' ') 'only the old key stays'
}
$r = Invoke-EnvFileTest $good @("SQL_DATABASES=`nBACKUP_ENCRYPTION_KEY=NEWKEY`n", "SQL_DATABASES=Sales`nBACKUP_ENCRYPTION_KEY=NEWKEY`n") @('CHANGE')
Assert-Equal 1 $r.Asked 'after CHANGE the new key is the guarded one'
Assert-CEqual 'NEWKEY' $r.Key 'the new key survives the second round'
$r = Invoke-EnvFileTest $good @("SQL_DATABASES=Stock`nBACKUP_ENCRYPTION_KEY=`n") -CtrlC
Assert-Equal 'ctrl-c' $r.Error 'Ctrl+C stops'
Assert-CEqual 'OLDKEY' $r.Key 'Ctrl+C puts the old key back'
Assert-Equal 'Stock' $r.Databases 'Ctrl+C keeps the other edits'
$r = Invoke-EnvFileTest $good @($null) -Delete
Assert-True ($r.Error.Contains('was deleted, moved or renamed')) 'a deleted settings file gives a clear message'
# Hints on a rerun
$r = Invoke-EnvFileTest "SQL_DATABASES=Sales`nSQL_HOST=otherbox`n" @($null)
Assert-True (-not $r.Log.Contains('Leave SQL_BACKUP_DIR empty')) 'remote SQL_HOST: not told to leave SQL_BACKUP_DIR empty'
Assert-True (-not $r.Log.Contains('leave both empty')) 'remote SQL_HOST: not told to leave the login empty'
Assert-True ($r.Log.Contains('SQL_HOST=otherbox is another machine')) 'remote SQL_HOST: told what to fill in'
$r = Invoke-EnvFileTest "SQL_DATABASES=Sales`n" @("SQL_DATABASES=Sales`nSQL_BACKUP_DIR=D:\B`n") -SkipSqlSetup
Assert-True (-not $r.Log.Contains('Required: SQL_DATABASES')) 'SQL_DATABASES filled in: not called required'
Assert-True (-not $r.Log.Contains('leave both empty')) '-SkipSqlSetup: not told to leave the login empty'
Assert-True ($r.Log.Contains('Required with -SkipSqlSetup')) '-SkipSqlSetup: SQL_BACKUP_DIR hint'

# ---- Test-ZipHash (reuse of a cached zip) ----
$zipTmp = [IO.Path]::GetTempFileName()
$shaTmp = [IO.Path]::GetTempFileName()
try {
    [IO.File]::WriteAllText($zipTmp, 'zip-bytes')
    $hex = (Get-FileHash -Algorithm SHA256 -Path $zipTmp).Hash.ToLowerInvariant()
    [IO.File]::WriteAllText($shaTmp, "$($hex.ToUpperInvariant())  backup-manager-1.2.0-win-x64.zip`n")
    Assert-True (Test-ZipHash $zipTmp $shaTmp) 'matching hash (any case, with file name) is accepted'
    [IO.File]::WriteAllText($zipTmp, 'zip-byte')
    Assert-True (-not (Test-ZipHash $zipTmp $shaTmp)) 'a truncated zip is rejected'
    [IO.File]::WriteAllText($shaTmp, '')
    Assert-True (-not (Test-ZipHash $zipTmp $shaTmp)) 'an empty .sha256 is rejected'
} finally {
    Remove-Item -LiteralPath $zipTmp, $shaTmp -ErrorAction SilentlyContinue
}

# ---- Get-SqlAdminSignInOrder ----
Assert-Equal 'env windows prompt' ((Get-SqlAdminSignInOrder 'backup_user' 'pw') -join ' ') 'SQL_USER and SQL_PASSWORD set: try them first'
Assert-Equal 'windows prompt' ((Get-SqlAdminSignInOrder '' '') -join ' ') 'nothing set: Windows, then the sa prompt'
Assert-Equal 'windows prompt' ((Get-SqlAdminSignInOrder 'backup_user' '') -join ' ') 'SQL_USER without a password is not tried'
Assert-Equal 'windows prompt' ((Get-SqlAdminSignInOrder '' 'pw') -join ' ') 'a password without SQL_USER is not tried'

# ---- Connect-SqlAdminLogin cannot be skipped ----
$adminFn = $ast.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq 'Connect-SqlAdminLogin' }, $true)
Assert-True ($adminFn -and $adminFn.Extent.Text -cnotmatch '\bSKIP\b') 'the sa prompt has no SKIP'
Assert-True ($adminFn -and $adminFn.Extent.Text -notmatch '\bthrow\b') 'the sa prompt keeps asking instead of giving up'

# ---- Get-QuickEditMode ----
Assert-Equal ([uint32]0x1E7) (Get-QuickEditMode ([uint32]0x1A7) $true) 'QuickEdit on: 0x40 and 0x80 set'
Assert-Equal ([uint32]0x1A7) (Get-QuickEditMode ([uint32]0x1E7) $false) 'QuickEdit off: 0x40 cleared, 0x80 kept'
Assert-Equal ([uint32]0x87) (Get-QuickEditMode ([uint32]0x07) $false) 'QuickEdit off sets ENABLE_EXTENDED_FLAGS'
Assert-Equal ([uint32]0x7) ((Get-QuickEditMode ([uint32]0x47) $true) -band [uint32]0x7) 'other mode bits are kept'

# ---- ConvertTo-SqlInstanceName / Format-SqlInstanceNames ----
Assert-Equal '' (ConvertTo-SqlInstanceName 'MSSQLSERVER') 'default instance is the empty SQL_INSTANCE'
Assert-Equal 'SQLEXPRESS' (ConvertTo-SqlInstanceName 'MSSQL$SQLEXPRESS') 'named instance is the part after MSSQL$'
Assert-Equal '(empty) = default instance, SQLEXPRESS' (Format-SqlInstanceNames @('', 'SQLEXPRESS')) 'instance list shows the SQL_INSTANCE values'
Assert-Equal 'none' (Format-SqlInstanceNames @()) 'no instances'
Assert-Equal '(empty) = default instance' (Format-SqlInstanceNames @('')) 'only the default instance is not "none"'

# ---- Test-ClientName ----
foreach ($n in @('acme', 'ACME-2', 'client_01', 'a', ('x' * 32), '0', '-', '_a-', 'users', 'user1', 'console', 'com10', 'nul-2')) {
    Assert-True (Test-ClientName $n) "client name '$n' is valid"
}
foreach ($n in @('', ' ', 'acme corp', 'acme.', '..', 'a\b', 'a/b', '..\x', 'acme$', 'a(b)', "acme`n", "acme`r`n", ('caf' + [char]0xE9), ([string][char]0x212A + 'elvin'), ('x' * 33), 'a*', 'a[1]', 'user', 'USER', 'con', 'Nul', 'prn', 'aux', 'com1', 'LPT9')) {
    Assert-True (-not (Test-ClientName $n)) "client name '$n' is invalid"
}
foreach ($n in @('users', 'user1', 'u', 'backup', 'default')) {
    Assert-True ((Get-InstallLayout $n 'C:\ProgramData').DefaultSqlUser -ne 'backup_user') "client '$n' never gets the default install's login backup_user"
}

# ---- Get-InstallLayout ----
$l = Get-InstallLayout '' 'C:\ProgramData'
Assert-Equal '' $l.Client 'no -Client: default install'
Assert-Equal 'C:\ProgramData\backup-manager' $l.DataDir 'default data folder unchanged'
Assert-Equal 'PunkDuck Backup Manager' $l.TaskName 'default task name unchanged'
Assert-Equal 'backup_user' $l.DefaultSqlUser 'default SQL login unchanged'
Assert-Equal 'backup' $l.TaskArguments 'default task arguments unchanged'
Assert-Equal 0 @($l.HomeArgs).Count 'default install passes no --home'
Assert-Equal 'C:\ProgramData\backup-manager' (Get-InstallLayout $null 'C:\ProgramData\').DataDir '$null client and a trailing backslash: same default folder'

$l = Get-InstallLayout 'Acme-2' 'C:\ProgramData'
Assert-CEqual 'Acme-2' $l.Client 'client name kept as given'
Assert-Equal 'C:\ProgramData\backup-manager-clients\Acme-2' $l.DataDir 'client data folder outside the default one'
Assert-True (-not $l.DataDir.StartsWith('C:\ProgramData\backup-manager\')) 'client folder is not below the default data folder (uninstall -Purge)'
Assert-Equal 'PunkDuck Backup Manager (Acme-2)' $l.TaskName 'client task name'
Assert-CEqual 'backup_acme-2' $l.DefaultSqlUser 'client SQL login is lower-case backup_<client>'
Assert-True (Test-SqlLoginName $l.DefaultSqlUser) 'client SQL login is a valid login name'
Assert-Equal 'Acme-2' (Get-ClientFromTaskName $l.TaskName) 'task name maps back to the client'
Assert-Equal '--home|C:\ProgramData\backup-manager-clients\Acme-2' (@($l.HomeArgs) -join '|') 'Invoke-App passes --home <client folder>'
Assert-Equal '--home C:\ProgramData\backup-manager-clients\Acme-2 backup' $l.TaskArguments 'task runs backup with --home, unquoted (cmd.exe and more than two quotes)'
Assert-Equal '--home "D:\Program Data\backup-manager-clients\acme" backup' (Get-InstallLayout 'acme' 'D:\Program Data').TaskArguments 'a folder with a space is quoted'
Assert-True (Test-SqlLoginName (Get-InstallLayout ('x' * 32) 'C:\ProgramData').DefaultSqlUser) 'longest client name gives a valid login'
foreach ($bad in @('acme corp', '..', 'a\b', ' ')) {
    $threw = $false
    try { Get-InstallLayout $bad 'C:\ProgramData' | Out-Null } catch { $threw = $true }
    Assert-True $threw "Get-InstallLayout refuses client '$bad'"
}

# ---- Get-ClientFromTaskName ----
Assert-Equal '' (Get-ClientFromTaskName 'PunkDuck Backup Manager') 'default task'
Assert-Equal 'acme' (Get-ClientFromTaskName 'PunkDuck Backup Manager (acme)') 'client task'
foreach ($t in @('Other task', 'PunkDuck Backup Manager (a b)', 'PunkDuck Backup Manager ()', 'PunkDuck Backup Manager (acme) old', 'PunkDuck Backup Manager acme', "PunkDuck Backup Manager (acme)`n")) {
    Assert-True ($null -eq (Get-ClientFromTaskName $t)) "'$t' is not one of our tasks"
}

# ---- Get-TaskStartTime ----
Assert-Equal '02:00' (Get-TaskStartTime '2026-11-18T02:00:00') 'trigger start time'
Assert-Equal '23:30' (Get-TaskStartTime '2026-11-18T23:30:00+01:00') 'trigger start time with an offset'
Assert-Equal '' (Get-TaskStartTime '') 'no start boundary'

# ---- Merge-ClientNames ----
$m = @(Merge-ClientNames @('beta', 'Acme', 'not a client', 'x.y') @('acme', 'gamma', ''))
Assert-CEqual 'Acme beta gamma' ($m -join ' ') 'folders and tasks merged, invalid names dropped, case-insensitive unique (first spelling kept), sorted'
Assert-Equal 0 @(Merge-ClientNames @() @()).Count 'no clients'

# ---- Get-DatabaseConflicts ----
$others = @(
    @{ Label = 'default install'; Instance = ''; Databases = @('Sales', 'HR') },
    @{ Label = 'client acme'; Instance = 'SQLEXPRESS'; Databases = @('AcmeDb') },
    @{ Label = 'client one'; Instance = ''; Databases = 'Single' }
)
Assert-Equal 0 @(Get-DatabaseConflicts '' @('Bakery') $others).Count 'no shared database'
$c = @(Get-DatabaseConflicts '' @('sales', 'Bakery', 'Single') $others)
Assert-Equal 'sales (default install)|Single (client one)' ($c -join '|') 'shared databases found, case-insensitive, with the other install'
Assert-Equal 0 @(Get-DatabaseConflicts 'OTHER' @('Sales') $others).Count 'same name on another instance is not shared'
Assert-Equal 1 @(Get-DatabaseConflicts ' SQLEXPRESS ' @('AcmeDb') $others).Count 'instance names are trimmed'
Assert-Equal 0 @(Get-DatabaseConflicts '' @('Sales') @()).Count 'no other installs'

# ---- uninstall.ps1 has the same client rules (it runs without install.ps1) ----
$uninstallPs1 = Join-Path (Join-Path (Split-Path -Parent $PSScriptRoot) 'packaging') 'uninstall.ps1'
$uTokens = $null
$uErrors = $null
$uAst = [System.Management.Automation.Language.Parser]::ParseFile($uninstallPs1, [ref]$uTokens, [ref]$uErrors)
if ($uErrors.Count) { throw "uninstall.ps1 does not parse: $($uErrors[0].Message)" }
$names = @('acme', 'Acme-2', '', ' ', 'a b', '..', 'a\b', ('x' * 32), ('x' * 33), "acme`n", 'user', 'USER', 'users', 'con', 'COM1', 'com10', ([string][char]0x212A + 'elvin'))
$tasks = @('PunkDuck Backup Manager', 'PunkDuck Backup Manager (acme)', 'PunkDuck Backup Manager (a b)', 'Other', "PunkDuck Backup Manager (acme)`n")
$expectedNames = @($names | ForEach-Object { Test-ClientName $_ })
$expectedTasks = @($tasks | ForEach-Object { "$(Get-ClientFromTaskName $_)|$($null -eq (Get-ClientFromTaskName $_))" })
& {
    foreach ($fn in @('Test-ClientName', 'Get-ClientFromTaskName')) {
        $def = $uAst.Find({ param($n) $n -is [System.Management.Automation.Language.FunctionDefinitionAst] -and $n.Name -eq $fn }, $true)
        Assert-True ($null -ne $def) "uninstall.ps1 defines $fn"
        if ($def) { . ([scriptblock]::Create($def.Extent.Text)) }   # local to this block
    }
    for ($k = 0; $k -lt $names.Count; $k++) {
        Assert-Equal $expectedNames[$k] (Test-ClientName $names[$k]) "uninstall.ps1 Test-ClientName agrees on '$($names[$k])'"
    }
    for ($k = 0; $k -lt $tasks.Count; $k++) {
        $got = "$(Get-ClientFromTaskName $tasks[$k])|$($null -eq (Get-ClientFromTaskName $tasks[$k]))"
        Assert-Equal $expectedTasks[$k] $got "uninstall.ps1 Get-ClientFromTaskName agrees on '$($tasks[$k])'"
    }
}

# ---- "irm | iex" and "& ([scriptblock]::Create((irm ...))) -Client x" keep working ----
# No mandatory parameter (iex binds none), and the install layout is set at the top level: a $script: variable
# is a different variable when the installer runs as a script block, so it must never hold the layout.
foreach ($p in $ast.ParamBlock.Parameters) {
    $mandatory = @($p.Attributes | Where-Object { $_.Extent.Text -match 'Mandatory' }).Count
    Assert-Equal 0 $mandatory "parameter $($p.Name.Extent.Text) is optional (irm | iex passes none)"
}
$layoutVars = @('Layout', 'TaskName', 'DataDir', 'EnvFile', 'LogDir', 'HomeArgs', 'DefaultSqlUser')
$allAssign = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.AssignmentStatementAst] }, $true)
$scriptAssign = $allAssign |
    Where-Object { $_.Left -is [System.Management.Automation.Language.VariableExpressionAst] -and
                   $_.Left.VariablePath.IsScript -and $layoutVars -contains $_.Left.VariablePath.UnqualifiedPath }
Assert-Equal 0 @($scriptAssign).Count 'the install layout is never assigned with $script:'
$layoutAssign = @($allAssign | Where-Object { $_.Left -is [System.Management.Automation.Language.VariableExpressionAst] -and
                                                 $_.Left.VariablePath.UserPath -eq 'Layout' })
Assert-Equal 1 $layoutAssign.Count '$Layout is assigned once'
$fnParent = $null
if ($layoutAssign.Count) {
    $fnParent = $layoutAssign[0].Parent
    while ($fnParent -and -not ($fnParent -is [System.Management.Automation.Language.FunctionDefinitionAst])) { $fnParent = $fnParent.Parent }
}
Assert-True ($null -eq $fnParent) '$Layout is assigned at the top level, not inside a function'

# ---- Security invariant: T-SQL is constant text, values only as parameters ----
# Every -Sql argument of Invoke-SqlAdmin is a $Sql* variable, and every $Sql* variable is assigned
# exactly once, at the top level, from a single-quoted string (no interpolation, no concatenation).
$calls = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.CommandAst] -and $n.GetCommandName() -eq 'Invoke-SqlAdmin' }, $true)
Assert-True ($calls.Count -ge 8) "found the Invoke-SqlAdmin calls ($($calls.Count))"
$sqlVars = @{}
foreach ($call in $calls) {
    $els = $call.CommandElements
    for ($k = 0; $k -lt $els.Count; $k++) {
        if ($els[$k] -is [System.Management.Automation.Language.CommandParameterAst] -and $els[$k].ParameterName -eq 'Sql') {
            $arg = $els[$k + 1]
            $ok = $arg -is [System.Management.Automation.Language.VariableExpressionAst] -and $arg.VariablePath.UserPath -like 'Sql*'
            Assert-True $ok "line $($call.Extent.StartLineNumber): -Sql must be a `$Sql* constant, got: $($arg.Extent.Text)"
            if ($ok) { $sqlVars[$arg.VariablePath.UserPath] = $true }
        }
    }
}
# The inner per-database script is passed as a parameter value; it is a constant too.
$sqlVars['SqlUserGrantsInner'] = $true
$assignments = $ast.FindAll({ param($n) $n -is [System.Management.Automation.Language.AssignmentStatementAst] }, $true)
foreach ($name in $sqlVars.Keys) {
    $mine = @($assignments | Where-Object { $_.Left -is [System.Management.Automation.Language.VariableExpressionAst] -and $_.Left.VariablePath.UserPath -eq $name })
    Assert-Equal 1 $mine.Count "`$$name is assigned exactly once"
    if ($mine.Count -ne 1) { continue }
    $rhs = $mine[0].Right
    $expr = if ($rhs -is [System.Management.Automation.Language.CommandExpressionAst]) { $rhs.Expression } else { $null }
    $constant = $expr -is [System.Management.Automation.Language.StringConstantExpressionAst] -and
        ($expr.StringConstantType -eq 'SingleQuoted' -or $expr.StringConstantType -eq 'SingleQuotedHereString')
    Assert-True $constant "`$$name must be a single-quoted constant string"
    Assert-True ($mine[0].Parent.Parent -eq $ast) "`$$name must be defined at the top level of install.ps1"
}

# ---- Install log: secrets never reach it ----
foreach ($k in @('SQL_PASSWORD', 'BACKUP_ENCRYPTION_KEY', 'BACKUP_ENCRYPTION_KEY_OLD', 'HEALTHCHECK_URL', 'GOOGLE_CLIENT_SECRET', 'KEY')) {
    Assert-True (Test-SecretSetting $k) "$k is a secret setting"
    Assert-Equal '[hidden]' (Format-LogSetting $k 'value') "$k is hidden in the log"
}
foreach ($k in @('SQL_USER', 'SQL_DATABASES', 'SQL_BACKUP_DIR', 'KEEP_LAST', 'GOOGLE_EMAIL', 'SERVER_NAME')) {
    Assert-True (-not (Test-SecretSetting $k)) "$k is not a secret setting"
    Assert-Equal 'v' (Format-LogSetting $k 'v') "$k is shown in the log"
}
Assert-Equal '' (Format-LogSetting 'SQL_PASSWORD' '') 'an empty secret shows as empty (the log still says it is not set)'
$logged = Format-SqlParamsForLog @{ login = 'backup_user'; pw = 'S3cret!'; inner = ('x' * 500); isMaster = 1 }
Assert-True (-not $logged.Contains('S3cret!')) 'the SQL password parameter is never logged'
Assert-True ($logged.Contains('pw=[hidden]')) 'the SQL password parameter shows as [hidden]'
Assert-True ($logged.Contains('login=backup_user')) 'other SQL parameters are logged'
Assert-True ($logged.Contains('inner=<T-SQL script, 500 characters')) 'long SQL parameters are shortened'

# The encryption key line is printed with the log muted, and Set-EnvValue logs secrets as [hidden].
$tmpEnv = [IO.Path]::GetTempFileName()
try {
    $script:LogFile = $null
    $script:LogBuffer = New-Object 'System.Collections.Generic.List[string]'
    [IO.File]::WriteAllLines($tmpEnv, @('SQL_USER=', 'SQL_PASSWORD='))
    Set-EnvValue $tmpEnv 'SQL_PASSWORD' 'TopSecret1'
    Set-EnvValue $tmpEnv 'SQL_USER' 'backup_user'
    $all = $script:LogBuffer -join "`n"
    Assert-True (-not $all.Contains('TopSecret1')) 'Set-EnvValue never logs a secret value'
    Assert-True ($all.Contains('SQL_PASSWORD=[hidden]')) 'Set-EnvValue logs that the secret changed'
    Assert-True ($all.Contains('SQL_USER=backup_user')) 'Set-EnvValue logs ordinary values'
    Assert-Equal 'TopSecret1' (Get-EnvValue $tmpEnv 'SQL_PASSWORD') 'the file still gets the real value'
    Write-SettingsToLog $tmpEnv 'Settings:'
    Assert-True (-not ($script:LogBuffer -join "`n").Contains('TopSecret1')) 'Write-SettingsToLog never logs a secret value'
} finally {
    Remove-Item -Force $tmpEnv
}

# The Write-Host proxy: logs what is printed, nothing while muted, and takes the real Write-Host parameters.
$script:LogFile = $null
$script:LogBuffer = New-Object 'System.Collections.Generic.List[string]'
$script:LogMuted = $true
try { Write-Host 'SECRETKEY' -ForegroundColor White } finally { $script:LogMuted = $false }
Assert-True (-not ($script:LogBuffer -join "`n").Contains('SECRETKEY')) 'nothing is logged while the log is muted'
$threw = $false
try {
    Write-Host 'plain line'
    Write-Host 'a' 'b' -Separator '-' -NoNewline -BackgroundColor DarkBlue -ForegroundColor White
    Microsoft.PowerShell.Utility\Write-Host ''
    'piped line' | Write-Host
} catch { $threw = $true }
Assert-True (-not $threw) 'the Write-Host proxy accepts every parameter of the real Write-Host and pipeline input'
$all = $script:LogBuffer -join "`n"
Assert-True ($all.Contains('  plain line')) 'Write-Host output is logged'
Assert-True ($all.Contains('  a-b')) 'the separator is used in the log'
Assert-True ($all.Contains('  piped line')) 'piped Write-Host input is logged'
Assert-True ($script:LogBuffer[0] -match '^\d{4}-\d{2}-\d{2} \d{2}:\d{2}:\d{2}  ') 'log lines start with an invariant timestamp'
Write-Log "first`nsecond"
Assert-True ($script:LogBuffer[-1] -match "first\r\n {21}second$") 'multi-line messages are indented under the timestamp'

# Start-InstallLog writes the lines kept in memory, then appends to the file.
$tmpLogDir = Join-Path ([IO.Path]::GetTempPath()) ('bm-log-test-' + [guid]::NewGuid())
try {
    $script:LogFile = $null
    $script:LogBuffer = New-Object 'System.Collections.Generic.List[string]'
    Write-Log 'before the folder existed'
    Start-InstallLog $tmpLogDir
    Write-Log 'after'
    Assert-True ([bool]$script:LogFile) 'Start-InstallLog sets the log file'
    Assert-True ((Split-Path -Leaf $script:LogFile) -match '^install-\d{8}-\d{6}\.log$') 'install log file name'
    $text = [IO.File]::ReadAllText($script:LogFile)
    Assert-True ($text.Contains('before the folder existed') -and $text.Contains('after')) 'buffered and new lines are in the file'
    Assert-Equal 0 $script:LogBuffer.Count 'the buffer is empty once written'
} finally {
    $script:LogFile = $null
    Remove-Item -Recurse -Force $tmpLogDir -ErrorAction SilentlyContinue
}

# Grants results: "change" only when something changed.
Assert-Equal 'SQL Server change:' (Get-GrantLogLabel '[u] created (CREATE USER [u] FOR LOGIN [u]); ALTER ROLE db_backupoperator ADD MEMBER [u]') 'created user is a change'
Assert-Equal 'SQL Server change:' (Get-GrantLogLabel '[u] remapped to the login; already in db_backupoperator') 'remapped user is a change'
Assert-Equal 'SQL Server change:' (Get-GrantLogLabel '[u] kept; ALTER ROLE db_backupoperator ADD MEMBER [u]') 'role membership added is a change'
Assert-Equal 'SQL Server change:' (Get-GrantLogLabel '[u] kept; GRANT CREATE DATABASE TO [u]') 'GRANT is a change (it runs every time)'
Assert-Equal 'SQL Server, no change:' (Get-GrantLogLabel '[u] kept; already in db_backupoperator') 'nothing done is not a change'
Assert-Equal 'SQL Server, no change:' (Get-GrantLogLabel '[dbo] kept; it is the database owner (dbo), nothing to grant') 'dbo is not a change'

# ---- Get-Package: never uses a zip planted in %TEMP%, reuses only its own admin-only folder ----
$pkgRoot = Join-Path ([IO.Path]::GetTempPath()) ('bm-pkg-test-' + [guid]::NewGuid())
$savedTemp = $env:TEMP
try {
    $AppName = 'backup-manager'; $Repo = 'o/r'; $Version = '9.9.9'; $ZipPath = ''
    $InstallDir = Join-Path $pkgRoot 'pf'
    $env:TEMP = Join-Path $pkgRoot 'temp'
    $planted = Join-Path (Join-Path $env:TEMP 'backup-manager-install') 'backup-manager-9.9.9-win-x64.zip'
    New-Item -ItemType Directory -Force -Path (Split-Path -Parent $planted) | Out-Null
    [IO.File]::WriteAllText($planted, 'evil')
    [IO.File]::WriteAllText("$planted.sha256", (Get-ActualHash $planted))
    $script:Downloads = 0
    function Invoke-WebRequest([switch]$UseBasicParsing, $Uri, $OutFile) {
        $script:Downloads++
        $text = if ($Uri -like '*.sha256') { Get-ActualHash ($OutFile -replace '\.sha256$', '') } else { 'good' }
        [IO.File]::WriteAllText($OutFile, $text)
    }
    $zip = Get-Package
    Assert-Equal 'good' ([IO.File]::ReadAllText($zip)) 'a zip planted in TEMP is not installed'
    Assert-Equal "$InstallDir.download" (Split-Path -Parent $zip) 'packages are kept next to the program folder'
    Assert-Equal 2 $script:Downloads 'zip and .sha256 downloaded'
    [void](Get-Package)
    Assert-Equal 2 $script:Downloads 'the second run reuses the verified download'
    $Version = '9.9.10'
    [void](Get-Package)
    Assert-Equal 'backup-manager-9.9.10-win-x64.zip,backup-manager-9.9.10-win-x64.zip.sha256' `
        (@(Get-ChildItem "$InstallDir.download" | ForEach-Object { $_.Name } | Sort-Object) -join ',') 'packages of other versions are deleted'
} finally {
    $env:TEMP = $savedTemp
    Remove-Item Function:\Invoke-WebRequest -ErrorAction SilentlyContinue
    Remove-Item -Recurse -Force $pkgRoot -ErrorAction SilentlyContinue
}

# ---- Clear-KeyFromClipboard ----
$script:Clip = "THEKEY`r`n"
function Get-Clipboard([switch]$Raw) { $script:Clip }
function Set-Clipboard($Value) { $script:Clip = $Value }
Clear-KeyFromClipboard 'THEKEY'
Assert-Equal ' ' $script:Clip 'the key is removed from the clipboard'
$script:Clip = 'something else'
Clear-KeyFromClipboard 'THEKEY'
Assert-Equal 'something else' $script:Clip 'other clipboard content is kept'
Remove-Item Function:\Get-Clipboard, Function:\Set-Clipboard

# ---- Get-SqlExposureWarning ----
Assert-True ((Get-SqlExposureWarning $false '')[0] -match 'TCP port 1433\.') 'default instance: port 1433'
Assert-True (((Get-SqlExposureWarning $false '1500') -join ' ') -match '-Port 1500') 'the configured port is in the test command'
Assert-True ((Get-SqlExposureWarning $true '1433')[0] -match 'IPAll') 'named instance: 1433 is only the template default'
Assert-True ((Get-SqlExposureWarning $true '49172')[0] -match 'TCP port 49172') 'named instance with a fixed port'

Write-Host ''
if ($script:Failures) {
    Write-Host "$($script:Failures) of $($script:Count) assertions failed." -ForegroundColor Red
    exit 1
}
Write-Host "All $($script:Count) assertions passed." -ForegroundColor Green
