# Sync the Winc config.json with a WebDAV server (status, upload, download).
# Windows PowerShell 5.1 or later.

param(
  [Parameter(Position = 0)]
  [string]$Action = ''
)

$ErrorActionPreference = 'Stop'
Set-StrictMode -Version 2.0

function Fail {
  param([string]$Message)
  throw (New-Object System.Exception $Message)
}

function Test-HasLineBreak {
  param([string]$Value)
  if ($Value -match '[\r\n]') { return $true }
  return $false
}

function Get-Sha256Hex {
  param([byte[]]$Bytes)
  $sha = [System.Security.Cryptography.SHA256]::Create()
  try {
    $hash = $sha.ComputeHash($Bytes)
    $sb = New-Object System.Text.StringBuilder
    foreach ($b in $hash) {
      [void]$sb.Append($b.ToString('x2'))
    }
    return $sb.ToString()
  } finally {
    $sha.Dispose()
  }
}

function Test-ConfigBytes {
  param([byte[]]$Bytes)
  if ($null -eq $Bytes -or $Bytes.Length -eq 0) { return 'file is empty' }
  if ($Bytes.Length -gt 8388608) { return 'file is larger than 8 MiB' }
  $i = 0
  if ($Bytes.Length -ge 3 -and $Bytes[0] -eq 0xEF -and $Bytes[1] -eq 0xBB -and $Bytes[2] -eq 0xBF) {
    $i = 3
  }
  while ($i -lt $Bytes.Length -and (
      $Bytes[$i] -eq 0x20 -or $Bytes[$i] -eq 0x09 -or $Bytes[$i] -eq 0x0A -or
      $Bytes[$i] -eq 0x0D -or $Bytes[$i] -eq 0x0B -or $Bytes[$i] -eq 0x0C)) {
    $i++
  }
  if ($i -ge $Bytes.Length) { return 'file is empty' }
  $first = $Bytes[$i]
  if ($first -ne 0x7B -and $first -ne 0x2F) {
    return 'content does not start with { or / (it may be an HTML error page)'
  }
  $foundClose = $false
  for ($j = $i; $j -lt $Bytes.Length; $j++) {
    if ($Bytes[$j] -eq 0x7D) {
      $foundClose = $true
      break
    }
  }
  if (-not $foundClose) { return 'content does not contain }' }
  return ''
}

function Test-Utf8Bytes {
  param([byte[]]$Bytes)
  try {
    $enc = New-Object System.Text.UTF8Encoding($false, $true)
    $null = $enc.GetString($Bytes)
    return $true
  } catch {
    return $false
  }
}

$script:BaseUrl = ''
$script:Account = ''
$script:Password = ''
$script:RemotePath = ''
$script:RemoteUrl = ''
$script:LocalPath = ''

function Initialize-Settings {
  $base = $env:PLUGIN_WEBDAV_URL
  $account = $env:PLUGIN_WEBDAV_ACCOUNT
  $password = $env:PLUGIN_WEBDAV_PASSWORD
  $remoteRaw = $env:PLUGIN_WEBDAV_REMOTE
  $configRaw = $env:PLUGIN_WINC_CONFIG
  if ($null -eq $base) { $base = '' }
  if ($null -eq $account) { $account = '' }
  if ($null -eq $password) { $password = '' }
  if ($null -eq $remoteRaw) { $remoteRaw = '' }
  if ($null -eq $configRaw) { $configRaw = '' }

  if ([string]::IsNullOrEmpty($base)) { Fail "Set the WebDAV URL in the plugin settings." }
  if ($base -match '[\s\x00-\x1f\x7f]') {
    Fail "The WebDAV URL must not contain whitespace or control characters."
  }
  $base = $base.TrimEnd('/')
  if ([string]::IsNullOrEmpty($base)) { Fail "The WebDAV URL is empty." }
  if ($base -match '^https://') {
    if ($base -notmatch '^https://[^/?#\s]+') {
      Fail "The WebDAV URL must include a host after https://."
    }
  } elseif ($base -match '^http://') {
    if ($base -notmatch '^http://(127\.0\.0\.1|localhost)(:\d{1,5})?(/[^\s]*)?$') {
      Fail "Plain http:// is allowed only for http://127.0.0.1 or http://localhost local testing. Use https:// for remote servers."
    }
  } else {
    Fail "The WebDAV URL must start with https:// (or http://127.0.0.1 / http://localhost for local testing)."
  }
  $script:BaseUrl = $base

  if ([string]::IsNullOrEmpty($account)) { Fail "Set the WebDAV account in the plugin settings." }
  if ([string]::IsNullOrEmpty($password)) { Fail "Set the WebDAV app password in the plugin settings." }
  if (Test-HasLineBreak $account) { Fail "The WebDAV account must not contain line breaks." }
  if (Test-HasLineBreak $password) { Fail "The WebDAV app password must not contain line breaks." }
  $script:Account = $account
  $script:Password = $password

  $remoteNorm = $remoteRaw.Replace('\', '/')
  $remotePath = ''
  foreach ($seg in $remoteNorm.Split('/')) {
    if ($seg -eq '') { continue }
    if ($seg -eq '.' -or $seg -eq '..') {
      Fail ("Remote config path must not contain . or .. segments: " + $remoteRaw)
    }
    if ($seg -notmatch '^[A-Za-z0-9][A-Za-z0-9._-]*$') {
      Fail ("Remote config path contains invalid characters: " + $remoteRaw)
    }
    if ($remotePath -eq '') { $remotePath = $seg } else { $remotePath = $remotePath + '/' + $seg }
  }
  if ($remotePath -eq '') { Fail "Remote config path is empty." }
  $script:RemotePath = $remotePath
  $script:RemoteUrl = $script:BaseUrl + '/' + $script:RemotePath

  $winOs = ($env:OS -eq 'Windows_NT')
  $homeDir = [Environment]::GetFolderPath('UserProfile')
  if ([string]::IsNullOrEmpty($homeDir)) { $homeDir = $env:USERPROFILE }
  if ([string]::IsNullOrEmpty($homeDir)) { $homeDir = $env:HOME }

  if (-not [string]::IsNullOrWhiteSpace($configRaw)) {
    if ($configRaw -eq '~' -or $configRaw.StartsWith('~/') -or $configRaw.StartsWith('~\')) {
      if ([string]::IsNullOrEmpty($homeDir)) {
        Fail "Could not determine the home folder for the local config path."
      }
      if ($configRaw -eq '~') {
        $script:LocalPath = $homeDir
      } else {
        $script:LocalPath = [IO.Path]::Combine($homeDir, $configRaw.Substring(2))
      }
    } else {
      $script:LocalPath = $configRaw
    }
  } else {
    if ($winOs) {
      if (-not [string]::IsNullOrEmpty($env:APPDATA)) {
        $script:LocalPath = [IO.Path]::Combine($env:APPDATA, 'winc', 'config.json')
      } elseif (-not [string]::IsNullOrEmpty($homeDir)) {
        $script:LocalPath = [IO.Path]::Combine($homeDir, 'AppData', 'Roaming', 'winc', 'config.json')
      } else {
        Fail "Could not determine APPDATA for the default Winc config path."
      }
    } else {
      if ([string]::IsNullOrEmpty($homeDir)) {
        Fail "Could not determine the home folder for the default Winc config path."
      }
      $isMac = $false
      try {
        $isMac = [System.Runtime.InteropServices.RuntimeInformation]::IsOSPlatform(
          [System.Runtime.InteropServices.OSPlatform]::OSX)
      } catch {
        $isMac = $false
      }
      if ($isMac) {
        $script:LocalPath = [IO.Path]::Combine($homeDir, 'Library', 'Application Support', 'winc', 'config.json')
      } elseif (-not [string]::IsNullOrEmpty($env:XDG_CONFIG_HOME)) {
        $script:LocalPath = [IO.Path]::Combine($env:XDG_CONFIG_HOME, 'winc', 'config.json')
      } else {
        $script:LocalPath = [IO.Path]::Combine($homeDir, '.config', 'winc', 'config.json')
      }
    }
  }
}

function Read-DavResponse {
  param([System.Net.HttpWebResponse]$Response)
  $status = [int]$Response.StatusCode
  $lastModified = ''
  $headerValue = $Response.Headers['Last-Modified']
  if ($null -ne $headerValue) { $lastModified = [string]$headerValue }
  $bytes = New-Object byte[] 0
  $stream = $Response.GetResponseStream()
  if ($null -ne $stream) {
    $ms = New-Object System.IO.MemoryStream
    try {
      $buffer = New-Object byte[] 8192
      while ($true) {
        $read = $stream.Read($buffer, 0, $buffer.Length)
        if ($read -le 0) { break }
        $ms.Write($buffer, 0, $read)
        if ($ms.Length -gt 16777216) { Fail "The server response is too large." }
      }
      $bytes = $ms.ToArray()
    } finally {
      $ms.Dispose()
      $stream.Close()
    }
  }
  $result = New-Object PSObject -Property @{
    Status = $status
    Content = $bytes
    LastModified = $lastModified
  }
  return $result
}

function Invoke-Dav {
  param(
    [string]$Method,
    [string]$Url,
    [byte[]]$Body,
    [string]$ContentType
  )
  $request = [System.Net.HttpWebRequest][System.Net.WebRequest]::Create($Url)
  $request.Method = $Method
  $request.Credentials = New-Object System.Net.NetworkCredential($script:Account, $script:Password)
  $request.PreAuthenticate = $true
  $authBytes = [System.Text.Encoding]::UTF8.GetBytes($script:Account + ':' + $script:Password)
  $request.Headers['Authorization'] = 'Basic ' + [Convert]::ToBase64String($authBytes)
  $request.Timeout = 30000
  $request.ReadWriteTimeout = 60000
  $request.AllowAutoRedirect = $true
  $request.UserAgent = 'winc-webdav-plugin/1.0'
  $hasBody = ($Method -eq 'PUT' -and $null -ne $Body)
  if ($hasBody) {
    $request.ContentType = $ContentType
    $request.ContentLength = $Body.Length
  }
  try {
    if ($hasBody) {
      $reqStream = $request.GetRequestStream()
      try {
        $reqStream.Write($Body, 0, $Body.Length)
      } finally {
        $reqStream.Close()
      }
    }
    $response = $null
    try {
      $response = [System.Net.HttpWebResponse]$request.GetResponse()
      return (Read-DavResponse -Response $response)
    } finally {
      if ($null -ne $response) { $response.Close() }
    }
  } catch [System.Net.WebException] {
    $we = $_.Exception
    if ($null -ne $we.Response) {
      $errResp = [System.Net.HttpWebResponse]$we.Response
      try {
        return (Read-DavResponse -Response $errResp)
      } finally {
        $errResp.Close()
      }
    }
    Fail ("Request to " + $Url + " failed: " + $we.Message)
  }
}

function Write-AuthError {
  param([int]$Code)
  Fail ("Authentication failed (HTTP " + $Code + "). Check the account and app password.")
}

function Write-LocalSummary {
  Write-Output ("Local path: " + $script:LocalPath)
  if ([IO.File]::Exists($script:LocalPath)) {
    $bytes = [IO.File]::ReadAllBytes($script:LocalPath)
    Write-Output ("Local size: " + $bytes.Length + " bytes")
    Write-Output ("Local sha256: " + (Get-Sha256Hex $bytes))
  } else {
    Write-Output "Local: not found"
  }
}

function Ensure-RemoteParents {
  $segments = $script:RemotePath.Split('/')
  if ($segments.Length -le 1) { return }
  $dir = ''
  for ($i = 0; $i -lt $segments.Length - 1; $i++) {
    if ($dir -eq '') { $dir = $segments[$i] } else { $dir = $dir + '/' + $segments[$i] }
    $dirUrl = $script:BaseUrl + '/' + $dir
    $resp = Invoke-Dav -Method 'MKCOL' -Url $dirUrl -Body $null -ContentType ''
    $st = $resp.Status
    if ($st -eq 401 -or $st -eq 403) {
      Fail ("Authentication failed (HTTP " + $st + ") while creating remote folder " + $dir + ".")
    }
    if (-not ($st -eq 200 -or $st -eq 201 -or $st -eq 204 -or $st -eq 301 -or $st -eq 302 -or $st -eq 405)) {
      Fail ("Could not create remote folder " + $dir + " (HTTP " + $st + ").")
    }
  }
}

function Do-Status {
  $resp = Invoke-Dav -Method 'GET' -Url $script:RemoteUrl -Body $null -ContentType ''
  $code = $resp.Status
  if ($code -eq 200) {
    Write-LocalSummary
    Write-Output ("Remote url: " + $script:RemoteUrl)
    Write-Output ("Remote size: " + $resp.Content.Length + " bytes")
    $remoteHash = Get-Sha256Hex $resp.Content
    Write-Output ("Remote sha256: " + $remoteHash)
    $lastMod = $resp.LastModified
    if ([string]::IsNullOrEmpty($lastMod)) { $lastMod = 'unknown' }
    Write-Output ("Remote Last-Modified: " + $lastMod)
    $same = $false
    if ([IO.File]::Exists($script:LocalPath)) {
      $localBytes = [IO.File]::ReadAllBytes($script:LocalPath)
      if ((Get-Sha256Hex $localBytes) -eq $remoteHash) { $same = $true }
    }
    if ($same) {
      Write-Output "In sync"
    } else {
      Write-Output "Different"
    }
  } elseif ($code -eq 404 -or $code -eq 409) {
    Write-Output ("Remote url: " + $script:RemoteUrl)
    Write-Output "Remote: not uploaded yet (HTTP 404 or 409)"
    Write-LocalSummary
  } elseif ($code -eq 401 -or $code -eq 403) {
    Write-AuthError $code
  } else {
    Fail ("Remote server returned HTTP " + $code + " for " + $script:RemoteUrl + ".")
  }
}

function Do-Upload {
  if (-not [IO.File]::Exists($script:LocalPath)) {
    Fail ("Local Winc config not found: " + $script:LocalPath)
  }
  $localBytes = [IO.File]::ReadAllBytes($script:LocalPath)
  $problem = Test-ConfigBytes $localBytes
  if ($problem -ne '') {
    Fail ("Local config is not a valid Winc config: " + $problem + " (" + $script:LocalPath + ")")
  }
  $localHash = Get-Sha256Hex $localBytes

  $remote = Invoke-Dav -Method 'GET' -Url $script:RemoteUrl -Body $null -ContentType ''
  if ($remote.Status -eq 200) {
    if ((Get-Sha256Hex $remote.Content) -eq $localHash) {
      Write-Output ("Already up to date: " + $script:RemoteUrl)
      return
    }
    $bakUrl = $script:RemoteUrl + '.bak'
    $bakResp = Invoke-Dav -Method 'PUT' -Url $bakUrl -Body $remote.Content -ContentType 'application/json'
    if ($bakResp.Status -ne 200 -and $bakResp.Status -ne 201 -and $bakResp.Status -ne 204) {
      if ($bakResp.Status -eq 401 -or $bakResp.Status -eq 403) { Write-AuthError $bakResp.Status }
      Fail ("Could not create remote backup " + $bakUrl + " (HTTP " + $bakResp.Status + ").")
    }
    Write-Output ("Remote backup: " + $bakUrl)
  } elseif ($remote.Status -eq 404 -or $remote.Status -eq 409) {
    Ensure-RemoteParents
  } elseif ($remote.Status -eq 401 -or $remote.Status -eq 403) {
    Write-AuthError $remote.Status
  } else {
    Fail ("Remote server returned HTTP " + $remote.Status + " for " + $script:RemoteUrl + ".")
  }

  $putResp = Invoke-Dav -Method 'PUT' -Url $script:RemoteUrl -Body $localBytes -ContentType 'application/json'
  if ($putResp.Status -ne 200 -and $putResp.Status -ne 201 -and $putResp.Status -ne 204) {
    if ($putResp.Status -eq 401 -or $putResp.Status -eq 403) { Write-AuthError $putResp.Status }
    Fail ("Could not upload " + $script:RemoteUrl + " (HTTP " + $putResp.Status + ").")
  }

  $verify = Invoke-Dav -Method 'GET' -Url $script:RemoteUrl -Body $null -ContentType ''
  if ($verify.Status -eq 200) {
    if ((Get-Sha256Hex $verify.Content) -ne $localHash) {
      Fail "Upload verification failed: the remote file does not match the local config."
    }
  } elseif ($verify.Status -eq 401 -or $verify.Status -eq 403) {
    Write-AuthError $verify.Status
  } else {
    Fail ("Could not verify the upload (HTTP " + $verify.Status + ").")
  }

  Write-Output ("Uploaded: " + $script:RemoteUrl)
  Write-Output ("Size: " + $localBytes.Length + " bytes")
  Write-Output ("SHA-256: " + $localHash)
}

function Do-Download {
  $resp = Invoke-Dav -Method 'GET' -Url $script:RemoteUrl -Body $null -ContentType ''
  if ($resp.Status -eq 404 -or $resp.Status -eq 409) {
    Fail ("Remote config not found at " + $script:RemoteUrl + " (HTTP 404). Run Upload Config first.")
  } elseif ($resp.Status -eq 401 -or $resp.Status -eq 403) {
    Write-AuthError $resp.Status
  } elseif ($resp.Status -ne 200) {
    Fail ("Remote server returned HTTP " + $resp.Status + " for " + $script:RemoteUrl + ".")
  }

  $bytes = $resp.Content
  $problem = Test-ConfigBytes $bytes
  if ($problem -ne '') {
    Fail ("Downloaded content is not a valid Winc config: " + $problem)
  }
  if (-not (Test-Utf8Bytes $bytes)) {
    Fail "Downloaded content is not a valid Winc config: content is not valid UTF-8."
  }
  $hash = Get-Sha256Hex $bytes

  $parent = [IO.Path]::GetDirectoryName($script:LocalPath)
  if (-not [string]::IsNullOrEmpty($parent) -and -not [IO.Directory]::Exists($parent)) {
    [IO.Directory]::CreateDirectory($parent) | Out-Null
  }

  $tmpLocal = $script:LocalPath + '.tmp-' + [Guid]::NewGuid().ToString('N')
  try {
    [IO.File]::WriteAllBytes($tmpLocal, $bytes)
    if ([IO.File]::Exists($script:LocalPath)) {
      $bakLocal = $script:LocalPath + '.bak'
      [IO.File]::Copy($script:LocalPath, $bakLocal, $true)
      Write-Output ("Local backup: " + $bakLocal)
      try {
        [IO.File]::Replace($tmpLocal, $script:LocalPath, [NullString]::Value)
      } catch [System.PlatformNotSupportedException] {
        Move-Item -LiteralPath $tmpLocal -Destination $script:LocalPath -Force
      }
    } else {
      [IO.File]::Move($tmpLocal, $script:LocalPath)
    }
  } finally {
    if ([IO.File]::Exists($tmpLocal)) {
      try { [IO.File]::Delete($tmpLocal) } catch { }
    }
  }

  Write-Output ("Downloaded: " + $script:LocalPath)
  Write-Output ("Size: " + $bytes.Length + " bytes")
  Write-Output ("SHA-256: " + $hash)
  Write-Output "Restart Winc or reload the window before editing settings so the old config is not written back."
}

$exitCode = 0
try {
  $act = $Action.ToLowerInvariant()
  if ($act -ne 'status' -and $act -ne 'upload' -and $act -ne 'download') {
    Fail "Usage: sync.ps1 status|upload|download"
  }
  [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
  [Net.ServicePointManager]::Expect100Continue = $false
  Initialize-Settings
  if ($act -eq 'status') {
    Do-Status
  } elseif ($act -eq 'upload') {
    Do-Upload
  } else {
    Do-Download
  }
} catch {
  [Console]::Error.WriteLine("Error: " + $_.Exception.Message)
  $exitCode = 1
}

exit $exitCode
