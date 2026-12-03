# Checks the twbs Windows service, for CI (see the windows-service job in
# .github/workflows/ci.yml). Run as administrator: it reads the API token
# in data\api_tokens.
#
#   check-service.ps1 -Release <folder> -Remember
#       the service runs the release in <folder>, as it should; then it
#       saves the cookie and the API token, and adds a user through the API
#   check-service.ps1 -Release <folder>
#       the same checks, and the cookie, token and user are still there
#   check-service.ps1 -Removed
#       no twbs service left and nothing on port 8080, but data\ kept
#
# Every problem found is listed, then it throws if there was any.

param(
    [string]$Release,
    [switch]$Remember,
    [switch]$Removed,
    [string]$Root = 'C:\ProgramData\twbs',
    [string]$StateFile = (Join-Path ([IO.Path]::GetTempPath()) 'twbs-service-check.json'))

$ErrorActionPreference = 'Stop'
$problems = New-Object Collections.Generic.List[string]
function Fail($text) { $problems.Add($text); "FAIL: $text" }
function Pass($text) { "ok: $text" }
function Check($ok, $text) { if ($ok) { Pass $text } else { Fail $text } }

# Status (and headers) of a request to the service; the status is the
# error message when nothing answered.
function Send($method, $path, $token, $body)
{
    $request = @{Uri = "http://127.0.0.1:8080$path"; Method = $method; UseBasicParsing = $true; TimeoutSec = 10}
    if ($token) { $request.Headers = @{Authorization = "Bearer $token"} }
    if ($body) { $request.Body = $body; $request.ContentType = 'application/json' }
    try {
        $response = Invoke-WebRequest @request
        @{Status = [int]$response.StatusCode; Headers = $response.Headers}
    }
    catch {
        if ($_.Exception.Response) { @{Status = [int]$_.Exception.Response.StatusCode} }
        else { @{Status = $_.Exception.Message} }
    }
}

# Call it as @(Get-Services): PowerShell unwraps a one-item array.
function Get-Services { Get-CimInstance Win32_Service | Where-Object { $_.DisplayName -like 'twbs_*' } }

if ($Removed) {
    Check (@(Get-Services).Count -eq 0) 'no twbs service is installed'
    $listening = $null
    foreach ($i in 1..15) {
        $listening = Get-NetTCPConnection -LocalPort 8080 -State Listen -ErrorAction SilentlyContinue
        if (-not $listening) { break }
        Start-Sleep -Seconds 1
    }
    Check (-not $listening) 'nothing listens on port 8080'
    Check (Test-Path (Join-Path $Root 'data\api_tokens')) 'data\ is kept'
}
else {
    $erts, $version = (Get-Content (Join-Path $Release 'releases\start_erl.data')).Trim() -split '\s+'
    $installed = (Get-Content (Join-Path $Root 'releases\start_erl.data')).Trim()
    Check ($installed -eq "$erts $version") "twbs $version (ERTS $erts) is installed (found: $installed)"

    $services = @(Get-Services)
    Check ($services.Count -eq 1 -and $services[0].DisplayName -eq "twbs_$version") "the one twbs service is twbs_$version (found: $($services.DisplayName -join ', '))"
    $service = $services | Where-Object { $_.DisplayName -eq "twbs_$version" }
    Check ($service.State -eq 'Running') "it is running (found: $($service.State))"
    Check ($service.StartMode -eq 'Auto') "it starts with Windows (found: $($service.StartMode))"
    Check ($service.StartName -eq 'NT AUTHORITY\LocalService') "it runs as LocalService (found: $($service.StartName))"

    $health = $null
    foreach ($i in 1..30) {
        $health = (Send GET '/healthz').Status
        if ($health -eq 200) { break }
        Start-Sleep -Seconds 1
    }
    Check ($health -eq 200) "/healthz answers 200 (found: $health)"
    $addresses = @(Get-NetTCPConnection -LocalPort 8080 -State Listen -ErrorAction SilentlyContinue | Select-Object -ExpandProperty LocalAddress -Unique)
    $open = @($addresses | Where-Object { $_ -notin '127.0.0.1', '::1' })
    Check ($addresses.Count -gt 0 -and $open.Count -eq 0) "port 8080 is on loopback only (found: $($addresses -join ', '))"

    # Users, Authenticated Users and Everyone get nothing: vm.args holds the cookie.
    $sids = (Get-Acl $Root).GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier]) | ForEach-Object { $_.IdentityReference.Value }
    $others = @($sids | Where-Object { $_ -in 'S-1-5-32-545', 'S-1-5-11', 'S-1-1-0' })
    Check ($others.Count -eq 0) "other users have no access to $Root (found: $($others -join ', '))"

    $vmargsFile = Join-Path $Root "releases\$version\vm.args"
    $vmargs = if (Test-Path $vmargsFile) { [IO.File]::ReadAllText($vmargsFile) } else { '' }
    $cookie = if ($vmargs -match '(?m)^-setcookie\s+(\S+)') { $Matches[1] } else { '' }
    Check ($cookie -match '^[0-9a-f]{64}$') 'the cookie is a random one, not the placeholder'

    # The same for erlsrv's registry key, which has a copy of vm.args; all
    # application packages (S-1-15-2-1) are kept out too.
    $key = Get-ChildItem 'HKLM:\SOFTWARE\Ericsson\Erlang\ErlSrv' |
        ForEach-Object { Join-Path $_.PSPath "twbs_$version" } | Where-Object { Test-Path $_ } | Select-Object -First 1
    if ($key) {
        $keySids = (Get-Acl $key).GetAccessRules($true, $true, [Security.Principal.SecurityIdentifier]) |
            ForEach-Object { $_.IdentityReference.Value }
        $keyOthers = @($keySids | Where-Object { $_ -in 'S-1-5-32-545', 'S-1-5-11', 'S-1-1-0', 'S-1-15-2-1' -or $_ -like 'S-1-15-3-*' })
        Check ($keyOthers.Count -eq 0) "other users have no access to the service's registry key (found: $($keyOthers -join ', '))"
        $copy = [string](Get-ItemProperty $key).Args
        Check ($cookie -and $copy.Contains("-setcookie $cookie")) "the service's registry key has the cookie in vm.args"
    }
    else { Fail "erlsrv's registry key for twbs_$version is missing" }

    $token = Get-Content (Join-Path $Root 'data\api_tokens') | ForEach-Object { $_.Trim() } |
        Where-Object { $_ -and -not $_.StartsWith('#') } | Select-Object -First 1
    Check ($token) 'data\api_tokens holds a token'
    $status = (Send GET '/api/users').Status
    Check ($status -eq 401) "/api/users without a token: 401 (found: $status)"
    $status = (Send GET '/api/users' 'not-the-token').Status
    Check ($status -eq 401) "/api/users with a wrong token: 401 (found: $status)"
    $status = (Send GET '/api/users' $token).Status
    Check ($status -eq 200) "/api/users with the token: 200 (found: $status)"

    if ($Remember) {
        $email = "ci-$([guid]::NewGuid().ToString('N'))@example.com"
        $created = Send POST '/api/users' $token "{`"name`": `"CI`", `"email`": `"$email`"}"
        Check ($created.Status -eq 201) "a user can be added: 201 (found: $($created.Status))"
        $user = if ($created.Headers) { ([uri]::new([uri]'http://127.0.0.1:8080/', [string]$created.Headers['Location'])).AbsolutePath } else { '' }
        @{Cookie = $cookie; Token = $token; User = $user} | ConvertTo-Json | Set-Content $StateFile
        Pass "remembered the cookie, the token and $user in $StateFile"
    }
    else {
        $state = Get-Content $StateFile -Raw | ConvertFrom-Json
        Check ($cookie -eq $state.Cookie) 'the cookie is the one installed first'
        Check ($token -eq $state.Token) 'the API token is the one installed first'
        $status = (Send GET $state.User $token).Status
        Check ($status -eq 200) "the user added first is still there: $($state.User) 200 (found: $status)"
    }
}

if ($problems.Count -gt 0) { throw "$($problems.Count) check(s) failed: $($problems -join '; ')" }
