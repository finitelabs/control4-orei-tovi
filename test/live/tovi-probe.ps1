# Probe of an OREI ToVi X4UH-CB command line over Telnet.
# Records every byte sent and received, with timing, in a .log file next to this script.
#
#   Safe checks (read-only, plus EXITGUEST typed at the normal prompt):
#     powershell -ExecutionPolicy Bypass -File .\tovi-probe.ps1 -Address <controller-ip>
#
#   Guest-mode test on one decoder's RS-232 port (read the warning it prints first):
#     powershell -ExecutionPolicy Bypass -File .\tovi-probe.ps1 -Address <controller-ip> -Stage guest -Decoder 3

param(
  [Parameter(Mandatory = $true)][string]$Address,
  [int]$Port = 23,
  [ValidateSet('safe', 'guest')][string]$Stage = 'safe',
  [int]$Decoder = 3,
  [int]$Baud = 5,
  [string]$Format = '8n1',
  [string]$Query = '6B 61 20 30 31 20 66 66 0D',
  [string]$Log = ''
)

$ErrorActionPreference = 'Stop'
$latin1 = [System.Text.Encoding]::GetEncoding(28591)
if (-not $Log) {
  $folder = if ($PSScriptRoot) { $PSScriptRoot } else { (Get-Location).Path }
  $Log = Join-Path $folder ('tovi-probe-{0}-{1}.log' -f $Stage, (Get-Date -Format 'yyyyMMdd-HHmmss'))
}

function Format-Bytes([byte[]]$Bytes) {
  $sb = New-Object System.Text.StringBuilder
  foreach ($value in $Bytes) {
    if ($value -eq 13) { [void]$sb.Append('\r') }
    elseif ($value -eq 10) { [void]$sb.Append('\n') }
    elseif ($value -eq 92) { [void]$sb.Append('\\') }
    elseif ($value -ge 32 -and $value -le 126) { [void]$sb.Append([char]$value) }
    else { [void]$sb.Append(('\x{0:x2}' -f $value)) }
  }
  $sb.ToString()
}

function Note([string]$Name, [string]$Message) {
  $line = '{0} {1} {2}' -f (Get-Date -Format 'HH:mm:ss.fff'), $Name, $Message
  Write-Host $line
  [System.IO.File]::AppendAllText($Log, $line + "`r`n")
}

function Open-Line([string]$Name) {
  $client = New-Object System.Net.Sockets.TcpClient
  $pending = $client.BeginConnect($Address, $Port, $null, $null)
  if (-not $pending.AsyncWaitHandle.WaitOne(10000)) {
    $client.Close()
    throw "Could not connect to ${Address}:$Port within 10 seconds."
  }
  $client.EndConnect($pending)
  $line = @{
    Name   = $Name
    Client = $client
    Stream = $client.GetStream()
    Clock  = [System.Diagnostics.Stopwatch]::StartNew()
    Closed = $false
  }
  Note $Name "connected to ${Address}:$Port"
  $line
}

function Send-Bytes($Line, [byte[]]$Bytes) {
  if ($Line.Closed) {
    Note $Line.Name ('-- not sent, the connection is closed: ' + (Format-Bytes $Bytes))
    return
  }
  Note $Line.Name ('-> ' + (Format-Bytes $Bytes))
  $Line.Clock.Restart()
  $Line.Stream.Write($Bytes, 0, $Bytes.Length)
}

function Send-Text($Line, [string]$Text) {
  Send-Bytes $Line ($latin1.GetBytes($Text))
}

# Refuses every Telnet option and returns the data without the Telnet control bytes.
function Remove-Telnet($Line, [byte[]]$Chunk) {
  $plain = New-Object 'System.Collections.Generic.List[byte]'
  $reply = New-Object 'System.Collections.Generic.List[byte]'
  $i = 0
  while ($i -lt $Chunk.Length) {
    $value = $Chunk[$i]
    if ($value -ne 255) { $plain.Add($value); $i++; continue }
    if ($i + 1 -ge $Chunk.Length) { break }
    $verb = $Chunk[$i + 1]
    if ($verb -eq 255) {
      $plain.Add([byte]255)
      $i += 2
    }
    elseif ($verb -ge 251 -and $verb -le 254) {
      if (($i + 2 -lt $Chunk.Length) -and ($verb -eq 251 -or $verb -eq 253)) {
        $reply.Add([byte]255)
        if ($verb -eq 251) { $reply.Add([byte]254) } else { $reply.Add([byte]252) }
        $reply.Add($Chunk[$i + 2])
      }
      $i += 3
    }
    elseif ($verb -eq 250) {
      $end = -1
      for ($j = $i + 2; $j + 1 -lt $Chunk.Length; $j++) {
        if ($Chunk[$j] -eq 255 -and $Chunk[$j + 1] -eq 240) { $end = $j; break }
      }
      if ($end -lt 0) { $i = $Chunk.Length } else { $i = $end + 2 }
    }
    else { $i += 2 }
  }
  if ($reply.Count -gt 0) {
    $bytes = $reply.ToArray()
    Note $Line.Name ('-> ' + (Format-Bytes $bytes) + '  (refusing Telnet options)')
    $Line.Stream.Write($bytes, 0, $bytes.Length)
  }
  , $plain.ToArray()
}

# Listens for $Seconds, or until $Quiet seconds have passed since the last byte.
function Read-Reply($Line, [double]$Seconds, [double]$Quiet = 0) {
  $text = New-Object System.Text.StringBuilder
  $watch = [System.Diagnostics.Stopwatch]::StartNew()
  $last = -1.0
  $buffer = New-Object byte[] 4096
  $socket = $Line.Client.Client
  while (-not $Line.Closed) {
    $now = $watch.Elapsed.TotalSeconds
    if ($now -ge $Seconds) { break }
    if ($Quiet -gt 0 -and $last -ge 0 -and ($now - $last) -ge $Quiet) { break }
    if (-not $socket.Poll(50000, [System.Net.Sockets.SelectMode]::SelectRead)) { continue }
    $count = 0
    try { $count = $socket.Receive($buffer) }
    catch {
      Note $Line.Name ('<- socket error: ' + $_.Exception.Message)
      $Line.Closed = $true
      break
    }
    if ($count -eq 0) {
      Note $Line.Name ('<- CLOSED by the controller  (+{0:0} ms)' -f $Line.Clock.Elapsed.TotalMilliseconds)
      $Line.Closed = $true
      break
    }
    $last = $watch.Elapsed.TotalSeconds
    $chunk = New-Object byte[] $count
    [Array]::Copy($buffer, $chunk, $count)
    Note $Line.Name ('<- ' + (Format-Bytes $chunk) + ('  (+{0:0} ms)' -f $Line.Clock.Elapsed.TotalMilliseconds))
    $data = Remove-Telnet $Line $chunk
    [void]$text.Append($latin1.GetString($data))
  }
  if ($text.Length -eq 0 -and -not $Line.Closed) {
    Note $Line.Name ('<- nothing in {0} s' -f $Seconds)
  }
  $text.ToString()
}

function Send-Command($Line, [string]$Command, [double]$Seconds = 8) {
  Send-Text $Line ($Command + "`r")
  Read-Reply $Line $Seconds 1.0
}

function Close-Line($Line) {
  if ($Line -and -not $Line.Closed) {
    Note $Line.Name 'closing'
    $Line.Client.Close()
    $Line.Closed = $true
  }
}

function Test-CommandLine($Line) {
  $status = Send-Command $Line 'TOV GET STATUS'
  ($status.Length -gt 40) -and ($status -match '>\s*$')
}

$dec = '{0:000}' -f $Decoder
$a = $null
$b = $null
Note '--' ("=== {0} {1}:{2} stage={3} decoder={4}" -f (Get-Date -Format 'yyyy-MM-dd HH:mm:ss'), $Address, $Port, $Stage, $dec)

try {
  if ($Stage -eq 'safe') {
    Note '--' '=== 1. what the controller prints on connect'
    $a = Open-Line 'A'
    $null = Read-Reply $a 2

    Note '--' '=== 2. a bare Enter'
    Send-Text $a "`r"
    $null = Read-Reply $a 3 0.7

    Note '--' '=== 3. system status'
    $null = Send-Command $a 'TOV GET STATUS'

    Note '--' "=== 4. decoder $dec status"
    $null = Send-Command $a "TOV GET DEC $dec STATUS"

    Note '--' '=== 5. an unknown command, to see the error format'
    $null = Send-Command $a 'TOV GET INVALID' 4

    Note '--' '=== 6. HELP'
    $null = Send-Command $a 'HELP' 8

    Note '--' '=== 7. EXITGUEST typed at the normal prompt'
    $null = Send-Command $a 'EXITGUEST' 5
    if ($a.Closed) {
      Note '--' 'RESULT: the controller closed the connection after EXITGUEST at a normal prompt'
      $a = Open-Line 'A'
      $null = Read-Reply $a 2
    }
    else {
      Note '--' 'RESULT: the connection stayed open after EXITGUEST at a normal prompt'
    }

    Note '--' '=== 8. is the command line still answering?'
    $ok = Test-CommandLine $a
    Note '--' ('RESULT: command line answering after the checks: {0}' -f $ok)
  }
  else {
    Write-Host ''
    Write-Host "This test puts the controller's command line into guest mode on decoder $dec"
    Write-Host 'and then leaves it with EXITGUEST. If this firmware does not honour EXITGUEST,'
    Write-Host 'the command line can stay in guest mode and Control4 cannot switch the matrix'
    Write-Host 'until the controller is power-cycled. Be near the controller.'
    Write-Host "For a clean log, clear the IP Address on the OREI ToVi driver in Composer first."
    Write-Host ''
    $queryBytes = [byte[]]($Query.Trim() -split '\s+' | ForEach-Object { [Convert]::ToByte($_, 16) })

    Note '--' '=== 1. connect'
    $a = Open-Line 'A'
    $null = Read-Reply $a 2
    Send-Text $a "`r"
    $null = Read-Reply $a 3 0.7

    Note '--' "=== 2. decoder $dec status before"
    $null = Send-Command $a "TOV GET DEC $dec STATUS"

    Note '--' '=== 3. configure the serial port for guest use'
    $null = Send-Command $a "TOV SET DEC $dec GUEST ON BR $Baud BIT $Format" 5

    Note '--' "=== 4. decoder $dec status after"
    $null = Send-Command $a "TOV GET DEC $dec STATUS"

    Note '--' '=== 5. one-way send: does a reply from the device show up by itself?'
    $null = Send-Command $a ("TOV SET DEC $dec SENDGUEST HEX " + $Query.Trim()) 5
    $null = Read-Reply $a 3

    Note '--' '=== 6. enter guest mode (the reference says nothing is printed on success)'
    Send-Text $a "TOV SET DEC $dec GUEST`r"
    $entry = Read-Reply $a 3

    Note '--' '=== 7. send the query through guest mode and wait for the device to answer'
    Send-Bytes $a $queryBytes
    $reply1 = Read-Reply $a 3

    Note '--' '=== 8. a second connection while A is in guest mode: does it get a normal command line?'
    $b = Open-Line 'B'
    $null = Read-Reply $b 2
    Send-Text $b "`r"
    $null = Read-Reply $b 3 0.7
    $statusB = Send-Command $b 'TOV GET STATUS'

    Note '--' '=== 9. did anything B sent arrive on A, and does A still reach the device?'
    $null = Read-Reply $a 1
    Send-Bytes $a $queryBytes
    $reply2 = Read-Reply $a 3

    Note '--' '=== 10. leave guest mode: EXITGUEST with no Enter'
    Send-Text $a 'EXITGUEST'
    $exit = Read-Reply $a 3
    if ($exit -notmatch 'SUCCESS') {
      Note '--' '=== 10b. nothing confirmed it; sending Enter'
      Send-Text $a "`r"
      $exit = $exit + (Read-Reply $a 3)
    }

    Note '--' '=== 11. is A back at the command line?'
    Send-Text $a "`r"
    $null = Read-Reply $a 3 0.7
    $back = Test-CommandLine $a
    if (-not $back) {
      Note '--' '=== 11b. not yet; one more EXITGUEST with Enter before and after'
      Send-Text $a "`rEXITGUEST`r"
      $null = Read-Reply $a 4
      $back = Test-CommandLine $a
    }

    Note '--' '=== 12. second connection after the exit'
    $null = Send-Command $b 'TOV GET STATUS'

    Note '--' ('RESULT: output on entering guest mode: {0}' -f ($entry.Length -gt 0))
    Note '--' ('RESULT: device answered inside guest mode: first {0}, second {1}' -f ($reply1.Length -gt 0), ($reply2.Length -gt 0))
    Note '--' ('RESULT: second connection answered while A was in guest mode: {0}' -f (($statusB.Length -gt 40) -and ($statusB -match '>\s*$')))
    Note '--' ('RESULT: EXITGUEST confirmed: {0}' -f ($exit -match 'SUCCESS'))
    Note '--' ('RESULT: command line answering at the end: {0}' -f $back)
    if (-not $back) {
      Write-Host ''
      Write-Host 'The command line did not come back. Power-cycle the controller, then send the log.'
    }
  }
}
catch {
  Note '--' ('STOPPED: ' + $_.Exception.Message)
}
finally {
  Close-Line $a
  Close-Line $b
  Write-Host ''
  Write-Host "Log written to $Log"
}
