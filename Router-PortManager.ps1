Add-Type -AssemblyName System.Windows.Forms
Add-Type -AssemblyName System.Drawing

$ConfigDir = if ($PSScriptRoot) { $PSScriptRoot } else { Join-Path $env:APPDATA "RouterPortManager" }
if (-not (Test-Path $ConfigDir)) { New-Item -ItemType Directory -Path $ConfigDir -Force | Out-Null }
$ConfigPath = Join-Path $ConfigDir "config.json"

# Stato di sessione in memoria (rinnovato automaticamente via POST /login.cgi)
$Script:RouterSessionCookies = @{
    lang = "eng"
}
$Script:LastRouterError = ""

function Protect-Secret {
    param([string]$PlainText)
    if ([string]::IsNullOrEmpty($PlainText)) { return "" }
    try {
        $sec = ConvertTo-SecureString $PlainText -AsPlainText -Force
        return ConvertFrom-SecureString $sec
    } catch {
        return ""
    }
}

function Unprotect-Secret {
    param([string]$CipherText)
    if ([string]::IsNullOrEmpty($CipherText)) { return "" }
    try {
        $sec = ConvertTo-SecureString $CipherText
        $bstr = [System.Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec)
        try {
            return [System.Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr)
        } finally {
            [System.Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr)
        }
    } catch {
        return ""
    }
}

function Get-LocalIPv4 {
    try {
        $ip = (Get-NetIPConfiguration | Where-Object {
            $_.IPv4DefaultGateway -ne $null -and $_.NetAdapter.Status -eq "Up"
        }).IPv4Address.IPAddress | Select-Object -First 1
        if ($ip) { return [string]$ip }
    } catch {}
    try {
        $ip = ([System.Net.Dns]::GetHostAddresses([System.Net.Dns]::GetHostName()) |
            Where-Object { $_.AddressFamily -eq 'InterNetwork' -and -not [System.Net.IPAddress]::IsLoopback($_) } |
            Select-Object -First 1).IPAddressToString
        if ($ip) { return [string]$ip }
    } catch {}
    return "192.168.1.180"
}

function New-DefaultConfig {
    return [PSCustomObject]@{
        RouterAddress = "192.168.1.254"
        Username      = "admin"
        PasswordEnc   = ""
        WanIf         = "ppp,1,1,1"
        Rules         = @()
    }
}

function Load-AppConfig {
    if (-not (Test-Path $ConfigPath)) {
        return New-DefaultConfig
    }
    try {
        $raw = Get-Content -Path $ConfigPath -Raw -Encoding UTF8
        if ([string]::IsNullOrWhiteSpace($raw)) { return New-DefaultConfig }
        $obj = $raw | ConvertFrom-Json
        $rulesList = @()
        if ($obj.Rules) {
            foreach ($r in $obj.Rules) {
                $rulesList += [PSCustomObject]@{
                    Description  = [string]$r.Description
                    Protocol     = if ([string]::IsNullOrWhiteSpace($r.Protocol)) { "TCPorUDP" } else { [string]$r.Protocol }
                    ExternalPort = [int]$r.ExternalPort
                    InternalPort = [int]$r.InternalPort
                    InternalIP   = [string]$r.InternalIP
                    RouterId     = [string]$r.RouterId
                    Enabled      = [bool]$r.Enabled
                }
            }
        }
        return [PSCustomObject]@{
            RouterAddress = if ([string]::IsNullOrWhiteSpace($obj.RouterAddress)) { "192.168.1.254" } else { [string]$obj.RouterAddress }
            Username      = if ([string]::IsNullOrWhiteSpace($obj.Username)) { "admin" } else { [string]$obj.Username }
            PasswordEnc   = [string]$obj.PasswordEnc
            WanIf         = if ([string]::IsNullOrWhiteSpace($obj.WanIf)) { "ppp,1,1,1" } else { [string]$obj.WanIf }
            Rules         = $rulesList
        }
    } catch {
        [System.Windows.Forms.MessageBox]::Show(
            "Impossibile leggere config.json. Verrà usata una configurazione predefinita.`n$($_.Exception.Message)",
            "Avviso Configurazione",
            "OK",
            "Warning"
        ) | Out-Null
        return New-DefaultConfig
    }
}

function Save-AppConfig {
    param($Config)
    $toSave = [PSCustomObject]@{
        RouterAddress = [string]$Config.RouterAddress
        Username      = [string]$Config.Username
        PasswordEnc   = [string]$Config.PasswordEnc
        WanIf         = [string]$Config.WanIf
        Rules         = @($Config.Rules)
    }
    $toSave | ConvertTo-Json -Depth 4 | Set-Content -Path $ConfigPath -Encoding UTF8
}

# === CLIENT HTTP RAW CON LOGIN AUTOMATICO /login.cgi ===
function Get-RouterBaseUrl {
    param($Config)
    $addr = [string]$Config.RouterAddress
    if ([string]::IsNullOrWhiteSpace($addr)) { $addr = "192.168.1.254" }
    $addr = $addr.Trim().TrimEnd("/")
    if ($addr -notmatch "^https?://") { $addr = "http://$addr" }
    return $addr
}

function ConvertTo-FormUrlEncoded {
    param([hashtable]$Fields)
    $pairs = @()
    foreach ($k in $Fields.Keys) {
        $encKey = [System.Uri]::EscapeDataString([string]$k)
        $encVal = [System.Uri]::EscapeDataString([string]$Fields[$k])
        $pairs += "$encKey=$encVal"
    }
    return ($pairs -join "&")
}

function Get-CookieHeaderString {
    if (-not $Script:RouterSessionCookies -or $Script:RouterSessionCookies.Count -eq 0) {
        return ""
    }
    $parts = @()
    foreach ($k in $Script:RouterSessionCookies.Keys) {
        $v = [string]$Script:RouterSessionCookies[$k]
        if (-not [string]::IsNullOrWhiteSpace($v)) {
            $parts += "$k=$v"
        }
    }
    return ($parts -join "; ")
}

function Reset-RouterSession {
    $Script:RouterSessionCookies = @{
        lang = "eng"
    }
}

function Update-SessionCookiesFromHeaders {
    param([string]$HeadersText)
    if ([string]::IsNullOrWhiteSpace($HeadersText)) { return }
    if (-not $Script:RouterSessionCookies) {
        $Script:RouterSessionCookies = @{ lang = "eng" }
    }

    $lines = $HeadersText -split "(\r\n|\n|\r)"
    foreach ($line in $lines) {
        if ($line -match '^(?i)Set-Cookie\s*:\s*(.+)$') {
            $cookieSpec = $Matches[1].Trim()
            $firstSemi = $cookieSpec.IndexOf(';')
            $nv = if ($firstSemi -ge 0) { $cookieSpec.Substring(0, $firstSemi) } else { $cookieSpec }
            $eqIdx = $nv.IndexOf('=')
            if ($eqIdx -gt 0) {
                $name = $nv.Substring(0, $eqIdx).Trim()
                $val  = $nv.Substring($eqIdx + 1).Trim()
                if ([string]::IsNullOrWhiteSpace($val) -or $val -eq "deleted") {
                    if ($Script:RouterSessionCookies.ContainsKey($name)) {
                        $Script:RouterSessionCookies.Remove($name)
                    }
                } else {
                    $Script:RouterSessionCookies[$name] = $val
                }
            }
        }
    }
}

function Send-RawHttpRequest {
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)][string]$Method,
        [Parameter(Mandatory)][string]$PathAndQuery,
        [string]$FormBody = "",
        [string]$CookieOverride = ""
    )

    Start-Sleep -Milliseconds 150

    $uri = [System.Uri](Get-RouterBaseUrl -Config $Config)
    $targetHost = $uri.Host
    $port = if ($uri.IsDefaultPort) { 80 } else { $uri.Port }

    $client = New-Object System.Net.Sockets.TcpClient
    $client.ReceiveTimeout = 8000
    $client.SendTimeout = 8000
    $client.Connect($targetHost, $port)

    try {
        $stream = $client.GetStream()
        $sb = New-Object System.Text.StringBuilder
        [void]$sb.Append("$Method $PathAndQuery HTTP/1.1`r`n")
        [void]$sb.Append("Host: $targetHost`r`n")
        [void]$sb.Append("Connection: close`r`n")
        [void]$sb.Append("User-Agent: Mozilla/5.0`r`n")

        $cookieStr = if (-not [string]::IsNullOrWhiteSpace($CookieOverride)) {
            $CookieOverride
        } else {
            Get-CookieHeaderString
        }
        if (-not [string]::IsNullOrWhiteSpace($cookieStr)) {
            [void]$sb.Append("Cookie: $cookieStr`r`n")
        }

        $bodyBytes = [System.Text.Encoding]::ASCII.GetBytes($FormBody)
        if ($Method.ToUpper() -eq "POST") {
            [void]$sb.Append("Content-Type: application/x-www-form-urlencoded`r`n")
            [void]$sb.Append("Content-Length: $($bodyBytes.Length)`r`n")
        }
        [void]$sb.Append("`r`n")

        $hdrBytes = [System.Text.Encoding]::ASCII.GetBytes($sb.ToString())
        $stream.Write($hdrBytes, 0, $hdrBytes.Length)
        if ($Method.ToUpper() -eq "POST" -and $bodyBytes.Length -gt 0) {
            $stream.Write($bodyBytes, 0, $bodyBytes.Length)
        }
        $stream.Flush()

        $ms = New-Object System.IO.MemoryStream
        $buf = New-Object byte[] 4096
        while (($read = $stream.Read($buf, 0, $buf.Length)) -gt 0) {
            $ms.Write($buf, 0, $read)
        }

        $rawBytes = $ms.ToArray()
        $rawText = [System.Text.Encoding]::GetEncoding("ISO-8859-1").GetString($rawBytes)

        $bodyStart = -1
        $sepLen = 0
        foreach ($sep in @("`r`n`r`n", "`n`n", "`r`r")) {
            $i = $rawText.IndexOf($sep)
            if ($i -ge 0 -and ($bodyStart -lt 0 -or $i -lt $bodyStart)) {
                $bodyStart = $i
                $sepLen = $sep.Length
            }
        }

        $headersPart = ""
        $bodyPart = $rawText
        if ($bodyStart -ge 0) {
            $headersPart = $rawText.Substring(0, $bodyStart)
            $dataOffset = $bodyStart + $sepLen
            if ($dataOffset -le $rawText.Length) {
                $bodyPart = $rawText.Substring($dataOffset)
                if ($headersPart -match '(?i)charset=utf-8' -and $dataOffset -le $rawBytes.Length) {
                    $bodyPart = [System.Text.Encoding]::UTF8.GetString($rawBytes, $dataOffset, $rawBytes.Length - $dataOffset)
                }
            } else {
                $bodyPart = ""
            }
        }

        Update-SessionCookiesFromHeaders -HeadersText $headersPart

        $statusCode = 0
        if ($headersPart -match '^HTTP/\S+\s+(\d{3})') {
            $statusCode = [int]$Matches[1]
        }

        return [PSCustomObject]@{
            StatusCode = $statusCode
            Headers    = $headersPart
            Body       = $bodyPart
        }
    } finally {
        $client.Close()
    }
}

function Invoke-RouterLogin {
    param($Config)

    $user = [string]$Config.Username
    $pass = Unprotect-Secret -CipherText ([string]$Config.PasswordEnc)

    if ([string]::IsNullOrWhiteSpace($user) -and [string]::IsNullOrEmpty($pass)) {
        throw "Username e Password non impostati. Clicca 'Config Router' per inserirli."
    }

    Reset-RouterSession

    $loginBody = ConvertTo-FormUrlEncoded -Fields @{
        name = $user
        pswd = $pass
    }

    $resp = Send-RawHttpRequest -Config $Config -Method "POST" -PathAndQuery "/login.cgi" -FormBody $loginBody

    if ($resp.Headers -match '(?im)^Location\s*:\s*.*login\.cgi' -or $resp.Headers -match '(?i)sid=deleted') {
        throw "Accesso al router rifiutato su /login.cgi. Verifica Username e Password in 'Config Router'."
    }

    return $true
}

function Test-NeedsRouterLogin {
    param($Response)
    if (-not $Response) { return $true }
    if ($Response.StatusCode -in @(301, 302, 303, 307, 401, 403)) { return $true }
    if ($Response.Headers -match '(?i)sid=deleted') { return $true }
    if ($Response.Headers -match '(?im)^Location\s*:\s*.*login\.cgi') { return $true }
    if ($Response.Body -match '(?i)name=["'']?pswd["'']?|GPON Home Gateway Login|action=["'']?/?login\.cgi') { return $true }
    return $false
}

function Invoke-RawRouterHttp {
    param(
        [Parameter(Mandatory)]$Config,
        [Parameter(Mandatory)][string]$Method,
        [Parameter(Mandatory)][string]$PathAndQuery,
        [string]$FormBody = ""
    )

    if (-not $Script:RouterSessionCookies -or -not $Script:RouterSessionCookies.ContainsKey("sid")) {
        $null = Invoke-RouterLogin -Config $Config
    }

    $resp = Send-RawHttpRequest -Config $Config -Method $Method -PathAndQuery $PathAndQuery -FormBody $FormBody

    if (Test-NeedsRouterLogin -Response $resp) {
        $null = Invoke-RouterLogin -Config $Config
        $resp = Send-RawHttpRequest -Config $Config -Method $Method -PathAndQuery $PathAndQuery -FormBody $FormBody
        if (Test-NeedsRouterLogin -Response $resp) {
            throw "Sessione del router non valida anche dopo nuovo login su $PathAndQuery."
        }
    }

    return $resp.Body
}

function Decode-Html {
    param([string]$Text)
    if ([string]::IsNullOrEmpty($Text)) { return "" }
    return [System.Net.WebUtility]::HtmlDecode($Text).Trim()
}

function Get-JsPropString {
    param([string]$Block, [string]$PropName)
    $m = [regex]::Match($Block, '(?i)\b' + [regex]::Escape($PropName) + '\s*:\s*["'']([^"''\r\n]*)["'']')
    if ($m.Success) { return Decode-Html $m.Groups[1].Value }
    return ""
}

function Get-JsPropRaw {
    param([string]$Block, [string]$PropName)
    $m = [regex]::Match($Block, '(?i)\b' + [regex]::Escape($PropName) + '\s*:\s*([^,\r\n}]+)')
    if ($m.Success) { return $m.Groups[1].Value.Trim().Trim('"').Trim("'") }
    return ""
}

function Get-RouterPortRules {
    param($Config)
    $html = Invoke-RawRouterHttp -Config $Config -Method "GET" -PathAndQuery "/nat_glb.cgi?v=vhost"

    if ($html -match '(?i)login\.cgi|pswd|username|unauthorized|401' -and $html -notmatch 'port_mappings|ExternalPort') {
        throw "Il router ha richiesto il login. Controlla Username e Password in 'Config Router'."
    }

    $ipToHost = @{}
    foreach ($dm in [regex]::Matches($html, '(?is)\{[^\{\}]*\bIPAddress\s*:[^\{\}]*\}')) {
        $db = $dm.Value
        $dip = Get-JsPropString -Block $db -PropName "IPAddress"
        $dhn = Get-JsPropString -Block $db -PropName "HostName"
        if (-not [string]::IsNullOrWhiteSpace($dip) -and -not [string]::IsNullOrWhiteSpace($dhn) -and -not $ipToHost.ContainsKey($dip)) {
            $ipToHost[$dip] = $dhn
        }
    }

    # Determina tipo interfaccia predefinito (ppp o ip) e prefisso ID (es. 1,1,1) se presente nello script
    $defaultWanType = if ($html -match 'v=del_vhost&t=ppp') { "ppp" } elseif ($html -match 'v=del_vhost&t=ip') { "ip" } else { "ppp" }
    $wanPrefix = ""
    if ($html -match 'wanConnDev\.did[^0-9]*(\d+)') {
        $d1 = $Matches[1]
        if ($html -match 'wanConnDev\._oid[^0-9]*(\d+)') {
            $d2 = $Matches[1]
            if ($html -match '(pppConn|ipConn)\._oid[^0-9]*(\d+)') {
                $d3 = $Matches[2]
                $wanPrefix = "$d1,$d2,$d3"
            }
        }
    }
    if ([string]::IsNullOrWhiteSpace($wanPrefix)) {
        $wanPrefix = "1,1,1"
    }

    $parsed = @()

    $objMatches = [regex]::Matches($html, '(?is)\{[^\{\}]*\bExternalPort\s*:[^\{\}]*\}')
    foreach ($om in $objMatches) {
        $blk = $om.Value
        $extRaw = Get-JsPropRaw -Block $blk -PropName "ExternalPort"
        if ($extRaw -notmatch '^(\d+)') { continue }
        $extP = [int]$Matches[1]
        if ($extP -le 0) { continue }

        $intRaw = Get-JsPropRaw -Block $blk -PropName "InternalPort"
        $intP = if ($intRaw -match '^(\d+)') { [int]$Matches[1] } else { $extP }

        $intIp = Get-JsPropString -Block $blk -PropName "InternalClient"
        if ([string]::IsNullOrWhiteSpace($intIp)) {
            $intIp = Get-JsPropString -Block $blk -PropName "ServerIP"
        }

        $proto = Get-JsPropString -Block $blk -PropName "PortMappingProtocol"
        if ([string]::IsNullOrWhiteSpace($proto)) {
            $proto = Get-JsPropString -Block $blk -PropName "Protocol"
        }
        if ([string]::IsNullOrWhiteSpace($proto)) {
            $proto = "TCPorUDP"
        }

        $appName = Get-JsPropString -Block $blk -PropName "X_ASB_COM_AppName"
        if ([string]::IsNullOrWhiteSpace($appName)) {
            $appName = Get-JsPropString -Block $blk -PropName "PortMappingDescription"
        }

        $enRaw = (Get-JsPropRaw -Block $blk -PropName "PortMappingEnabled").ToLower()
        $isActive = ($enRaw -in @("1", "true", "on", "active", "enabled"))

        $pmOid = Get-JsPropRaw -Block $blk -PropName "_oid"
        $routerId = ""
        if (-not [string]::IsNullOrWhiteSpace($pmOid)) {
            if ($pmOid -match '^\d+(?:,\d+){3}$') {
                $routerId = "${defaultWanType}:$pmOid"
            } else {
                $routerId = "${defaultWanType}:$wanPrefix,$pmOid"
            }
        }

        $devHost = if ($intIp -and $ipToHost.ContainsKey($intIp)) { $ipToHost[$intIp] } else { "" }
        $desc = if ($appName -and $appName -ne "Customer settings") {
            $appName
        } elseif ($devHost) {
            "$devHost ($extP)"
        } else {
            "Porta $extP ($intIp)"
        }

        $parsed += [PSCustomObject]@{
            Description  = $desc
            Protocol     = $proto
            ExternalPort = $extP
            InternalPort = if ($intP -gt 0) { $intP } else { $extP }
            InternalIP   = $intIp
            RouterId     = $routerId
            Enabled      = $isActive
        }
    }

    return $parsed
}

function Add-RuleOnRouter {
    param($Config, $Rule)
    $wanIfVal = if ([string]::IsNullOrWhiteSpace($Config.WanIf)) { "ppp,1,1,1" } else { [string]$Config.WanIf }
    $fields = @{
        appname     = "0"
        nat_value   = "0"
        etPortStart = [string][int]$Rule.ExternalPort
        etPortEnd   = [string][int]$Rule.ExternalPort
        inPortStart = [string][int]$Rule.InternalPort
        inPortEnd   = [string][int]$Rule.InternalPort
        servername  = "0"
        serverIp    = [string]$Rule.InternalIP
        proto       = [string]$Rule.Protocol
        en_map      = "on"
        wanif       = $wanIfVal
        add         = "Add"
    }
    $encoded = ConvertTo-FormUrlEncoded -Fields $fields
    $null = Invoke-RawRouterHttp -Config $Config -Method "POST" -PathAndQuery "/nat_glb.cgi?v=add_vhost" -FormBody $encoded
}

function Delete-RuleOnRouter {
    param($Config, $Rule)
    $rawId = [string]$Rule.RouterId

    if ([string]::IsNullOrWhiteSpace($rawId)) {
        $liveRules = Get-RouterPortRules -Config $Config
        $match = $liveRules | Where-Object {
            $_.ExternalPort -eq [int]$Rule.ExternalPort -and
            $_.InternalIP -eq [string]$Rule.InternalIP -and
            -not [string]::IsNullOrWhiteSpace($_.RouterId)
        } | Select-Object -First 1
        if ($match) { $rawId = [string]$match.RouterId }
    }

    if (-not [string]::IsNullOrWhiteSpace($rawId)) {
        $wanType = "ppp"
        $idPart = $rawId
        if ($rawId -match '^(ppp|ip):(.+)$') {
            $wanType = $Matches[1]
            $idPart = $Matches[2]
        }
        # Non encode le virgole: il router si aspetta l'ID nella forma "1,1,1,5" non "1%2C1%2C1%2C5"
        $escId = [System.Uri]::EscapeUriString($idPart)
        $null = Invoke-RawRouterHttp -Config $Config -Method "GET" -PathAndQuery "/nat_glb.cgi?v=del_vhost&t=$wanType&id=$escId"
    }
}

function Sync-RulesWithRouter {
    param($Config, [switch]$Silent)

    try {
        $routerRules = Get-RouterPortRules -Config $Config
        $Script:LastRouterError = ""
    } catch {
        $Script:LastRouterError = $_.Exception.Message
        if (-not $Silent) {
            [System.Windows.Forms.MessageBox]::Show(
                $_.Exception.Message,
                "Errore Lettura Router",
                "OK",
                "Warning"
            ) | Out-Null
        }
        return $false
    }

    $byPortIp = @{}
    $byPort   = @{}
    foreach ($rr in $routerRules) {
        $k1 = "$($rr.ExternalPort)|$($rr.InternalIP)"
        if (-not $byPortIp.ContainsKey($k1)) { $byPortIp[$k1] = $rr }
        $k2 = "$($rr.ExternalPort)"
        if (-not $byPort.ContainsKey($k2)) { $byPort[$k2] = $rr }
    }

    $matchedRouterIds = @{}
    $updatedRules = @()

    foreach ($r in $Config.Rules) {
        $k1 = "$([int]$r.ExternalPort)|$([string]$r.InternalIP)"
        $k2 = "$([int]$r.ExternalPort)"
        $found = $null
        if ($byPortIp.ContainsKey($k1)) {
            $found = $byPortIp[$k1]
        } elseif ($byPort.ContainsKey($k2) -and -not $matchedRouterIds.ContainsKey($byPort[$k2].RouterId)) {
            $found = $byPort[$k2]
        }

        if ($found) {
            if ($found.RouterId) { $matchedRouterIds[$found.RouterId] = $true }
            $updatedRules += [PSCustomObject]@{
                Description  = if ([string]::IsNullOrWhiteSpace($r.Description)) { $found.Description } else { [string]$r.Description }
                Protocol     = if ([string]::IsNullOrWhiteSpace($r.Protocol)) { $found.Protocol } else { [string]$r.Protocol }
                ExternalPort = [int]$r.ExternalPort
                InternalPort = [int]$r.InternalPort
                InternalIP   = [string]$r.InternalIP
                RouterId     = [string]$found.RouterId
                Enabled      = [bool]$found.Enabled
            }
        } else {
            $updatedRules += [PSCustomObject]@{
                Description  = [string]$r.Description
                Protocol     = if ([string]::IsNullOrWhiteSpace($r.Protocol)) { "TCPorUDP" } else { [string]$r.Protocol }
                ExternalPort = [int]$r.ExternalPort
                InternalPort = [int]$r.InternalPort
                InternalIP   = [string]$r.InternalIP
                RouterId     = ""
                Enabled      = $false
            }
        }
    }

    foreach ($rr in $routerRules) {
        if (-not [string]::IsNullOrWhiteSpace($rr.RouterId) -and $matchedRouterIds.ContainsKey($rr.RouterId)) {
            continue
        }
        $updatedRules += [PSCustomObject]@{
            Description  = [string]$rr.Description
            Protocol     = [string]$rr.Protocol
            ExternalPort = [int]$rr.ExternalPort
            InternalPort = [int]$rr.InternalPort
            InternalIP   = [string]$rr.InternalIP
            RouterId     = [string]$rr.RouterId
            Enabled      = [bool]$rr.Enabled
        }
    }

    $Config.Rules = $updatedRules
    Save-AppConfig -Config $Config
    return $true
}

# === DIALOG CONFIGURAZIONE ROUTER ===
function Show-RouterConfigDialog {
    param($Config)

    $dlg = New-Object System.Windows.Forms.Form
    $dlg.Text = "Configurazione Router e Credenziali"
    $dlg.Size = New-Object System.Drawing.Size(440, 275)
    $dlg.StartPosition = "CenterParent"
    $dlg.FormBorderStyle = "FixedDialog"
    $dlg.MaximizeBox = $false
    $dlg.MinimizeBox = $false

    $lblAddr = New-Object System.Windows.Forms.Label
    $lblAddr.Text = "Indirizzo Router (IP / URL):"
    $lblAddr.Location = New-Object System.Drawing.Point(16, 18)
    $lblAddr.Size = New-Object System.Drawing.Size(160, 20)

    $txtAddr = New-Object System.Windows.Forms.TextBox
    $txtAddr.Text = $Config.RouterAddress
    $txtAddr.Location = New-Object System.Drawing.Point(180, 15)
    $txtAddr.Size = New-Object System.Drawing.Size(230, 22)

    $lblWan = New-Object System.Windows.Forms.Label
    $lblWan.Text = "WAN Interface (wanif):"
    $lblWan.Location = New-Object System.Drawing.Point(16, 50)
    $lblWan.Size = New-Object System.Drawing.Size(160, 20)

    $txtWan = New-Object System.Windows.Forms.TextBox
    $txtWan.Text = $Config.WanIf
    $txtWan.Location = New-Object System.Drawing.Point(180, 47)
    $txtWan.Size = New-Object System.Drawing.Size(230, 22)

    $lblUser = New-Object System.Windows.Forms.Label
    $lblUser.Text = "Username:"
    $lblUser.Location = New-Object System.Drawing.Point(16, 82)
    $lblUser.Size = New-Object System.Drawing.Size(160, 20)

    $txtUser = New-Object System.Windows.Forms.TextBox
    $txtUser.Text = $Config.Username
    $txtUser.Location = New-Object System.Drawing.Point(180, 79)
    $txtUser.Size = New-Object System.Drawing.Size(230, 22)

    $lblPass = New-Object System.Windows.Forms.Label
    $lblPass.Text = "Password:"
    $lblPass.Location = New-Object System.Drawing.Point(16, 114)
    $lblPass.Size = New-Object System.Drawing.Size(160, 20)

    $txtPass = New-Object System.Windows.Forms.TextBox
    $txtPass.Text = Unprotect-Secret -CipherText $Config.PasswordEnc
    $txtPass.UseSystemPasswordChar = $true
    $txtPass.Location = New-Object System.Drawing.Point(180, 111)
    $txtPass.Size = New-Object System.Drawing.Size(230, 22)

    $chkShowPass = New-Object System.Windows.Forms.CheckBox
    $chkShowPass.Text = "Mostra password"
    $chkShowPass.Location = New-Object System.Drawing.Point(180, 137)
    $chkShowPass.Size = New-Object System.Drawing.Size(140, 20)
    $chkShowPass.Add_CheckedChanged({
        $txtPass.UseSystemPasswordChar = -not $chkShowPass.Checked
    })

    $btnOk = New-Object System.Windows.Forms.Button
    $btnOk.Text = "Salva"
    $btnOk.Location = New-Object System.Drawing.Point(234, 185)
    $btnOk.Size = New-Object System.Drawing.Size(84, 28)
    $btnOk.DialogResult = [System.Windows.Forms.DialogResult]::OK

    $btnCancel = New-Object System.Windows.Forms.Button
    $btnCancel.Text = "Annulla"
    $btnCancel.Location = New-Object System.Drawing.Point(326, 185)
    $btnCancel.Size = New-Object System.Drawing.Size(84, 28)
    $btnCancel.DialogResult = [System.Windows.Forms.DialogResult]::Cancel

    $dlg.Controls.AddRange(@($lblAddr, $txtAddr, $lblWan, $txtWan, $lblUser, $txtUser, $lblPass, $txtPass, $chkShowPass, $btnOk, $btnCancel))
    $dlg.AcceptButton = $btnOk
    $dlg.CancelButton = $btnCancel

    if ($dlg.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
        $Config.RouterAddress = if ([string]::IsNullOrWhiteSpace($txtAddr.Text)) { "192.168.1.254" } else { $txtAddr.Text.Trim() }
        $Config.WanIf = if ([string]::IsNullOrWhiteSpace($txtWan.Text)) { "ppp,1,1,1" } else { $txtWan.Text.Trim() }
        $Config.Username = $txtUser.Text.Trim()
        $Config.PasswordEnc = Protect-Secret -PlainText $txtPass.Text
        Reset-RouterSession
        Save-AppConfig -Config $Config
        return $true
    }
    return $false
}

# === DIALOG AGGIUNGI / MODIFICA REGOLA ===
function Show-RuleDialog {
    param($ExistingRule = $null)

    $dlg = New-Object System.Windows.Forms.Form
    $dlg.Text = if ($ExistingRule) { "Modifica Regola Port Forwarding" } else { "Nuova Regola Port Forwarding" }
    $dlg.Size = New-Object System.Drawing.Size(420, 275)
    $dlg.StartPosition = "CenterParent"
    $dlg.FormBorderStyle = "FixedDialog"
    $dlg.MaximizeBox = $false
    $dlg.MinimizeBox = $false

    $lblDesc = New-Object System.Windows.Forms.Label
    $lblDesc.Text = "Nome / Servizio:"
    $lblDesc.Location = New-Object System.Drawing.Point(16, 18)
    $lblDesc.Size = New-Object System.Drawing.Size(140, 20)

    $txtDesc = New-Object System.Windows.Forms.TextBox
    $txtDesc.Text = if ($ExistingRule) { $ExistingRule.Description } else { "" }
    $txtDesc.Location = New-Object System.Drawing.Point(165, 15)
    $txtDesc.Size = New-Object System.Drawing.Size(225, 22)

    $lblProto = New-Object System.Windows.Forms.Label
    $lblProto.Text = "Protocollo:"
    $lblProto.Location = New-Object System.Drawing.Point(16, 50)
    $lblProto.Size = New-Object System.Drawing.Size(140, 20)

    $cmbProto = New-Object System.Windows.Forms.ComboBox
    $cmbProto.DropDownStyle = "DropDownList"
    $cmbProto.Items.AddRange(@("TCPorUDP", "TCP", "UDP"))
    $defaultProto = if ($ExistingRule -and $ExistingRule.Protocol) { $ExistingRule.Protocol } else { "TCPorUDP" }
    if ($cmbProto.Items.Contains($defaultProto)) { $cmbProto.SelectedItem = $defaultProto } else { $cmbProto.SelectedIndex = 0 }
    $cmbProto.Location = New-Object System.Drawing.Point(165, 47)
    $cmbProto.Size = New-Object System.Drawing.Size(120, 22)

    $lblExt = New-Object System.Windows.Forms.Label
    $lblExt.Text = "Porta Esterna (1-65535):"
    $lblExt.Location = New-Object System.Drawing.Point(16, 82)
    $lblExt.Size = New-Object System.Drawing.Size(145, 20)

    $numExt = New-Object System.Windows.Forms.NumericUpDown
    $numExt.Minimum = 1
    $numExt.Maximum = 65535
    $numExt.Value = if ($ExistingRule) { [decimal]$ExistingRule.ExternalPort } else { 51830 }
    $numExt.Location = New-Object System.Drawing.Point(165, 80)
    $numExt.Size = New-Object System.Drawing.Size(100, 22)

    $lblIntPort = New-Object System.Windows.Forms.Label
    $lblIntPort.Text = "Porta Interna (1-65535):"
    $lblIntPort.Location = New-Object System.Drawing.Point(16, 114)
    $lblIntPort.Size = New-Object System.Drawing.Size(145, 20)

    $numIntPort = New-Object System.Windows.Forms.NumericUpDown
    $numIntPort.Minimum = 1
    $numIntPort.Maximum = 65535
    $numIntPort.Value = if ($ExistingRule) { [decimal]$ExistingRule.InternalPort } else { 51830 }
    $numIntPort.Location = New-Object System.Drawing.Point(165, 112)
    $numIntPort.Size = New-Object System.Drawing.Size(100, 22)

    $lblIP = New-Object System.Windows.Forms.Label
    $lblIP.Text = "IP Locale Destinazione:"
    $lblIP.Location = New-Object System.Drawing.Point(16, 146)
    $lblIP.Size = New-Object System.Drawing.Size(145, 20)

    $txtIP = New-Object System.Windows.Forms.TextBox
    $txtIP.Text = if ($ExistingRule -and $ExistingRule.InternalIP) { $ExistingRule.InternalIP } else { Get-LocalIPv4 }
    $txtIP.Location = New-Object System.Drawing.Point(165, 144)
    $txtIP.Size = New-Object System.Drawing.Size(150, 22)

    $btnMyIP = New-Object System.Windows.Forms.Button
    $btnMyIP.Text = "IP PC"
    $btnMyIP.Location = New-Object System.Drawing.Point(322, 143)
    $btnMyIP.Size = New-Object System.Drawing.Size(68, 24)
    $btnMyIP.Add_Click({ $txtIP.Text = Get-LocalIPv4 })

    $btnOk = New-Object System.Windows.Forms.Button
    $btnOk.Text = "OK"
    $btnOk.Location = New-Object System.Drawing.Point(214, 192)
    $btnOk.Size = New-Object System.Drawing.Size(84, 28)

    $btnCancel = New-Object System.Windows.Forms.Button
    $btnCancel.Text = "Annulla"
    $btnCancel.Location = New-Object System.Drawing.Point(306, 192)
    $btnCancel.Size = New-Object System.Drawing.Size(84, 28)
    $btnCancel.DialogResult = [System.Windows.Forms.DialogResult]::Cancel

    $resultRule = $null
    $btnOk.Add_Click({
        $ipCandidate = $txtIP.Text.Trim()
        $parsedIP = $null
        if (-not [System.Net.IPAddress]::TryParse($ipCandidate, [ref]$parsedIP)) {
            [System.Windows.Forms.MessageBox]::Show(
                "Inserisci un indirizzo IPv4 valido per la destinazione locale.",
                "IP non valido",
                "OK",
                "Error"
            ) | Out-Null
            return
        }
        $descVal = $txtDesc.Text.Trim()
        if ([string]::IsNullOrWhiteSpace($descVal)) {
            $descVal = "Porta $([int]$numExt.Value)/$($cmbProto.SelectedItem)"
        }
        $script:resultRule = [PSCustomObject]@{
            Description  = $descVal
            Protocol     = [string]$cmbProto.SelectedItem
            ExternalPort = [int]$numExt.Value
            InternalPort = [int]$numIntPort.Value
            InternalIP   = $ipCandidate
            RouterId     = if ($ExistingRule) { [string]$ExistingRule.RouterId } else { "" }
            Enabled      = if ($ExistingRule) { [bool]$ExistingRule.Enabled } else { $false }
        }
        $dlg.DialogResult = [System.Windows.Forms.DialogResult]::OK
        $dlg.Close()
    })

    $dlg.Controls.AddRange(@(
        $lblDesc, $txtDesc, $lblProto, $cmbProto,
        $lblExt, $numExt, $lblIntPort, $numIntPort,
        $lblIP, $txtIP, $btnMyIP, $btnOk, $btnCancel
    ))
    $dlg.AcceptButton = $btnOk
    $dlg.CancelButton = $btnCancel

    if ($dlg.ShowDialog() -eq [System.Windows.Forms.DialogResult]::OK) {
        return $script:resultRule
    }
    return $null
}

# === FINESTRA PRINCIPALE ===
$config = Load-AppConfig

$form = New-Object System.Windows.Forms.Form
$form.Text = "Router Port Forwarding Manager (GPON)"
$form.Size = New-Object System.Drawing.Size(840, 470)
$form.MinimumSize = New-Object System.Drawing.Size(700, 360)
$form.StartPosition = "CenterScreen"

$lblInfo = New-Object System.Windows.Forms.Label
$lblInfo.Dock = "Top"
$lblInfo.Height = 28
$lblInfo.TextAlign = "MiddleLeft"
$lblInfo.Padding = New-Object System.Windows.Forms.Padding(10, 0, 10, 0)

$grid = New-Object System.Windows.Forms.DataGridView
$grid.Dock = "Fill"
$grid.ReadOnly = $true
$grid.AllowUserToAddRows = $false
$grid.AllowUserToDeleteRows = $false
$grid.SelectionMode = "FullRowSelect"
$grid.MultiSelect = $false
$grid.AutoSizeColumnsMode = "Fill"
$grid.RowHeadersVisible = $false

$colStatus = New-Object System.Windows.Forms.DataGridViewTextBoxColumn
$colStatus.Name = "Stato"; $colStatus.HeaderText = "Stato"; $colStatus.FillWeight = 65

$colDesc = New-Object System.Windows.Forms.DataGridViewTextBoxColumn
$colDesc.Name = "Servizio"; $colDesc.HeaderText = "Servizio"; $colDesc.FillWeight = 140

$colProto = New-Object System.Windows.Forms.DataGridViewTextBoxColumn
$colProto.Name = "Protocollo"; $colProto.HeaderText = "Proto"; $colProto.FillWeight = 65

$colExt = New-Object System.Windows.Forms.DataGridViewTextBoxColumn
$colExt.Name = "PortaEsterna"; $colExt.HeaderText = "Porta Est."; $colExt.FillWeight = 70

$colIntIP = New-Object System.Windows.Forms.DataGridViewTextBoxColumn
$colIntIP.Name = "IPInterno"; $colIntIP.HeaderText = "IP Locale"; $colIntIP.FillWeight = 105

$colIntPort = New-Object System.Windows.Forms.DataGridViewTextBoxColumn
$colIntPort.Name = "PortaInterna"; $colIntPort.HeaderText = "Porta Int."; $colIntPort.FillWeight = 70

$colId = New-Object System.Windows.Forms.DataGridViewTextBoxColumn
$colId.Name = "RouterId"; $colId.HeaderText = "ID Router"; $colId.FillWeight = 95

$cols = [System.Windows.Forms.DataGridViewColumn[]]@($colStatus, $colDesc, $colProto, $colExt, $colIntIP, $colIntPort, $colId)
$grid.Columns.AddRange($cols)

$panelBottom = New-Object System.Windows.Forms.FlowLayoutPanel
$panelBottom.Dock = "Bottom"
$panelBottom.Height = 46
$panelBottom.Padding = New-Object System.Windows.Forms.Padding(8, 8, 8, 6)
$panelBottom.FlowDirection = "LeftToRight"

$btnToggle  = New-Object System.Windows.Forms.Button; $btnToggle.Text  = "Attiva / Disattiva"; $btnToggle.Size = New-Object System.Drawing.Size(130, 28)
$btnAdd     = New-Object System.Windows.Forms.Button; $btnAdd.Text     = "Aggiungi";          $btnAdd.Size = New-Object System.Drawing.Size(90, 28)
$btnEdit    = New-Object System.Windows.Forms.Button; $btnEdit.Text    = "Modifica";          $btnEdit.Size = New-Object System.Drawing.Size(90, 28)
$btnDelete  = New-Object System.Windows.Forms.Button; $btnDelete.Text  = "Rimuovi";           $btnDelete.Size = New-Object System.Drawing.Size(90, 28)
$btnRefresh = New-Object System.Windows.Forms.Button; $btnRefresh.Text = "Aggiorna Router";   $btnRefresh.Size = New-Object System.Drawing.Size(115, 28)
$btnRouter  = New-Object System.Windows.Forms.Button; $btnRouter.Text  = "Config Router";     $btnRouter.Size = New-Object System.Drawing.Size(110, 28)

$panelBottom.Controls.AddRange(@($btnToggle, $btnAdd, $btnEdit, $btnDelete, $btnRefresh, $btnRouter))

function Update-HeaderLabel {
    $routerText = Get-RouterBaseUrl -Config $config
    $userText = if ([string]::IsNullOrWhiteSpace($config.Username)) { "nessun utente" } else { "utente: $($config.Username)" }
    if (-not [string]::IsNullOrWhiteSpace($Script:LastRouterError)) {
        $lblInfo.ForeColor = [System.Drawing.Color]::FromArgb(160, 25, 25)
        $lblInfo.Text = "Router: $routerText | $userText | ERRORE: $($Script:LastRouterError)"
    } else {
        $lblInfo.ForeColor = [System.Drawing.SystemColors]::ControlText
        $lblInfo.Text = "Router: $routerText  |  Auth: $userText  |  Config: $ConfigPath"
    }
}

function Refresh-Grid {
    param([int]$SelectIndex = -1)
    $grid.Rows.Clear()
    foreach ($r in $config.Rules) {
        $statoLabel = if ($r.Enabled) { "ACCESA" } else { "SPENTA" }
        $idx = $grid.Rows.Add($statoLabel, $r.Description, $r.Protocol, $r.ExternalPort, $r.InternalIP, $r.InternalPort, $r.RouterId)
        if ($r.Enabled) {
            $grid.Rows[$idx].DefaultCellStyle.BackColor = [System.Drawing.Color]::FromArgb(224, 247, 232)
            $grid.Rows[$idx].DefaultCellStyle.ForeColor = [System.Drawing.Color]::FromArgb(15, 90, 40)
        } else {
            $grid.Rows[$idx].DefaultCellStyle.BackColor = [System.Drawing.Color]::FromArgb(252, 232, 232)
            $grid.Rows[$idx].DefaultCellStyle.ForeColor = [System.Drawing.Color]::FromArgb(130, 25, 25)
        }
    }
    if ($SelectIndex -ge 0 -and $SelectIndex -lt $grid.Rows.Count) {
        $grid.ClearSelection()
        $grid.Rows[$SelectIndex].Selected = $true
    }
    Update-HeaderLabel
}

function Get-SelectedRuleIndex {
    if ($grid.SelectedRows.Count -eq 0) { return -1 }
    return $grid.SelectedRows[0].Index
}

$btnToggle.Add_Click({
    $idx = Get-SelectedRuleIndex
    if ($idx -lt 0) { return }
    $rule = $config.Rules[$idx]

    try {
        if ($rule.Enabled) {
            # Disattiva: elimina dal router e aggiorna stato locale (senza Sync per evitare race condition)
            Delete-RuleOnRouter -Config $config -Rule $rule
            $rule.Enabled  = $false
            $rule.RouterId = ""
        } else {
            # Attiva: aggiunge al router e aggiorna stato locale (RouterId sarà popolato al prossimo Refresh)
            Add-RuleOnRouter -Config $config -Rule $rule
            $rule.Enabled = $true
        }
        Save-AppConfig -Config $config
        Refresh-Grid -SelectIndex $idx
    } catch {
        [System.Windows.Forms.MessageBox]::Show("Operazione sul router fallita:`n$($_.Exception.Message)", "Errore", "OK", "Error") | Out-Null
    }
})

$btnAdd.Add_Click({
    $newRule = Show-RuleDialog -ExistingRule $null
    if ($null -eq $newRule) { return }

    try {
        Add-RuleOnRouter -Config $config -Rule $newRule
        $newRule.Enabled = $true
        # RouterId sarà popolato al prossimo Refresh; non chiamare Sync qui per evitare race condition
        $config.Rules += $newRule
        Save-AppConfig -Config $config
        Refresh-Grid -SelectIndex ($config.Rules.Count - 1)
    } catch {
        [System.Windows.Forms.MessageBox]::Show("Aggiunta sul router fallita:`n$($_.Exception.Message)", "Errore", "OK", "Error") | Out-Null
    }
})

$btnEdit.Add_Click({
    $idx = Get-SelectedRuleIndex
    if ($idx -lt 0) { return }
    $current = $config.Rules[$idx]
    $edited  = Show-RuleDialog -ExistingRule $current
    if ($null -eq $edited) { return }

    try {
        if ($current.Enabled) {
            # Elimina vecchia regola dal router e aggiunge la nuova
            Delete-RuleOnRouter -Config $config -Rule $current
            Add-RuleOnRouter    -Config $config -Rule $edited
            $edited.Enabled  = $true
            $edited.RouterId = ""   # sarà aggiornato al prossimo Refresh
        } else {
            $edited.Enabled  = $false
            $edited.RouterId = ""
        }

        # Sostituzione sicura: array fisso PowerShell non supporta assegnazione per indice affidabile
        $list = [System.Collections.Generic.List[object]]::new()
        foreach ($r in $config.Rules) { $list.Add($r) }
        $list[$idx] = $edited
        $config.Rules = $list.ToArray()

        Save-AppConfig -Config $config
        Refresh-Grid -SelectIndex $idx
    } catch {
        [System.Windows.Forms.MessageBox]::Show("Modifica sul router fallita:`n$($_.Exception.Message)", "Errore", "OK", "Error") | Out-Null
    }
})

$btnDelete.Add_Click({
    $idx = Get-SelectedRuleIndex
    if ($idx -lt 0) { return }
    $rule = $config.Rules[$idx]

    $ask = [System.Windows.Forms.MessageBox]::Show(
        "Rimuovere definitivamente la regola '$($rule.Description)' ($($rule.Protocol) $($rule.ExternalPort))?",
        "Conferma Rimozione",
        "YesNo",
        "Question"
    )
    if ($ask -ne [System.Windows.Forms.DialogResult]::Yes) { return }

    try {
        # Elimina dal router sia se attiva sia se ha un RouterId noto (es. disabilitata ma presente)
        if ($rule.Enabled -or -not [string]::IsNullOrWhiteSpace($rule.RouterId)) {
            Delete-RuleOnRouter -Config $config -Rule $rule
        }
        $list = New-Object System.Collections.ArrayList
        for ($i = 0; $i -lt $config.Rules.Count; $i++) {
            if ($i -ne $idx) { [void]$list.Add($config.Rules[$i]) }
        }
        $config.Rules = @($list.ToArray())
        Save-AppConfig -Config $config
        Refresh-Grid -SelectIndex ([Math]::Min($idx, $config.Rules.Count - 1))
    } catch {
        [System.Windows.Forms.MessageBox]::Show("Rimozione sul router fallita:`n$($_.Exception.Message)", "Errore", "OK", "Error") | Out-Null
    }
})

$btnRefresh.Add_Click({
    $null = Sync-RulesWithRouter -Config $config -Silent:$false
    Refresh-Grid
})

$btnRouter.Add_Click({
    if (Show-RouterConfigDialog -Config $config) {
        $null = Sync-RulesWithRouter -Config $config -Silent:$true
        Refresh-Grid
    }
})

$grid.Add_CellDoubleClick({
    $btnToggle.PerformClick()
})

$form.Controls.AddRange(@($grid, $panelBottom, $lblInfo))

$form.Add_Shown({
    $null = Sync-RulesWithRouter -Config $config -Silent:$true
    Refresh-Grid
})

[void]$form.ShowDialog()