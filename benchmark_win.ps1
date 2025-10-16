#
#Windows Benchmark (ohne WSL), reine Open-Source Tools:
#- CPU: 7-Zip Benchmark (MIPS)
#- RAM: .NET/C# Memory-Bandwidth Microbenchmark (MB/s)
#- Disk: fio (Windows build ZIP)
#Outputs: ./bench-results/results.json + results.csv

#Hinweis: Für Aggregator-Kompatibilität wird cpu.bogo_ops_per_s = 7-Zip Total-MIPS gesetzt.
#

param(
  [int]$CpuWorkers = [environment]::ProcessorCount,
  [int]$DurationSec = 60,
  [int]$MemGB = 2,
  [string]$WorkDir = "$PSScriptRoot\bench-tools",
  [string]$OutDir = "$PSScriptRoot\bench-results",

  # --- Download-Quellen (bei Bedarf anpassbar) ---
  # Offizieller 7-Zip Installer (x64); still: /S
  [string]$SevenZipInstallerUrl = "https://www.7-zip.org/a/7z2408-x64.exe",
  # Offizielles fio Release (x64 zip)
  [string]$FioMsiUrl = "https://github.com/axboe/fio/releases/download/fio-3.41/fio-3.41-x64.msi"
)

[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

Set-StrictMode -Version Latest
$ErrorActionPreference = "Stop"

# Sicherstellen, dass moderne TLS-Protokolle genutzt werden
if ([Net.ServicePointManager]::SecurityProtocol -band [Net.SecurityProtocolType]::Tls12) { } else {
  [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
}

function Ensure-Dir($p) { if (-not (Test-Path $p)) { New-Item -ItemType Directory -Path $p | Out-Null } }

function Download-File($Url, $DestPath) {
  Write-Host "Downloading: $Url"
  $tmp = [System.IO.Path]::GetTempFileName()
  try {
    Invoke-WebRequest -Uri $Url -OutFile $tmp -UseBasicParsing
    Move-Item -Force $tmp $DestPath
  } catch {
    if (Test-Path $tmp) { Remove-Item $tmp -Force }
    throw "Download fehlgeschlagen: $Url`n$($_.Exception.Message)"
  }
}

function Expand-Zip($ZipPath, $DestDir) {
  Ensure-Dir $DestDir
  Write-Host "Extracting: $ZipPath -> $DestDir"
  Expand-Archive -Path $ZipPath -DestinationPath $DestDir -Force
}

function Find-ExeInPathOrDefault([string]$exeName, [string]$defaultPath) {
  $cmd = Get-Command $exeName -ErrorAction SilentlyContinue
  $p = if ($cmd) { $cmd.Source } else { $null }
  if ($p) { return $p }
  if (Test-Path $defaultPath) { return $defaultPath }
  return $null
}

# -------------------- Install / Verify 7-Zip --------------------
function Ensure-7Zip() {
  # 1) Bereits vorhanden?
  $existing = Find-ExeInPathOrDefault "7z.exe" "C:\Program Files\7-Zip\7z.exe"
  if ($existing) { return $existing }

  # 2) Silent-Install in Standardpfad (benötigt i.d.R. Admin)
  Ensure-Dir $WorkDir
  $installer = Join-Path $WorkDir "7z-installer.exe"
  Download-File -Url $SevenZipInstallerUrl -DestPath $installer
  Write-Host "Installing 7-Zip silently..."
  try {
    $p = Start-Process -FilePath $installer -ArgumentList "/S" -PassThru -Wait -WindowStyle Hidden
    if ($p.ExitCode -ne 0) {
      throw "7-Zip Installer ExitCode $($p.ExitCode)"
    }
  } finally {
    if (Test-Path $installer) { Remove-Item $installer -Force }
  }

  $installedPath = "C:\Program Files\7-Zip\7z.exe"
  if (Test-Path $installedPath) { return $installedPath }

  throw "7-Zip konnte nicht installiert oder gefunden werden."
}

# -------------------- Install / Verify fio --------------------
function Ensure-Fio() {
  Ensure-Dir $WorkDir
  $fioDir = "$env:ProgramFiles\fio"
  $fioExe = Join-Path $fioDir "fio.exe"
  if (Test-Path $fioExe) { return $fioExe }

  $msiPath = Join-Path $WorkDir "fio-x64.msi"
  Download-File -Url $FioMsiUrl -DestPath $msiPath
  Write-Host "Installing fio MSI..."
  $installArgs = "/i `"$msiPath`" /qn /norestart"
  $p = Start-Process -FilePath "msiexec.exe" -ArgumentList $installArgs -Wait -PassThru
  if ($p.ExitCode -ne 0) {
    throw "fio MSI Installer ExitCode $($p.ExitCode)"
  }
  Remove-Item $msiPath -Force

  if (Test-Path $fioExe) { return $fioExe }
  throw "fio.exe konnte nach MSI-Installation nicht gefunden werden."
}

# -------------------- RAM Benchmark (C#) --------------------
Add-Type -Language CSharp -TypeDefinition @"
using System;
using System.Diagnostics;

public static class MemBench {
  public static double RunGB(int gigabytes, int seconds) {
    long totalBytes = (long)gigabytes * 1024L * 1024L * 1024L;
    int bufSize = 64 * 1024 * 1024; // 64MB
    byte[] src = new byte[bufSize];
    byte[] dst = new byte[bufSize];
    new Random(42).NextBytes(src);

    long copied = 0;
    var sw = Stopwatch.StartNew();
    while (sw.Elapsed.TotalSeconds < seconds) {
      long remain = totalBytes;
      while (remain > 0 && sw.Elapsed.TotalSeconds < seconds) {
        Buffer.BlockCopy(src, 0, dst, 0, bufSize);
        copied += bufSize;
        remain -= bufSize;
      }
    }
    sw.Stop();
    double mb = copied / (1024.0 * 1024.0);
    return mb / sw.Elapsed.TotalSeconds; // MB/s
  }
}
"@

function Run-MemBench {
  param([int]$gb, [int]$sec)
  try {
    [double]$mbps = [MemBench]::RunGB($gb, $sec)
    return [ordered]@{
      tool = "membench-dotnet"
      vm_workers = 1
      vm_bytes = "$($gb)G"
      duration_s = $sec
      mb_per_s = [math]::Round($mbps, 2)
      # für Aggregator: bogo_ops_per_s == MB/s (Einheit beachten)
      bogo_ops_per_s = [math]::Round($mbps, 2)
    }
  } catch {
    return [ordered]@{
      tool = "membench-dotnet"; vm_workers = 1; vm_bytes = "$($gb)G"; duration_s = $sec;
      mb_per_s = $null; bogo_ops_per_s = $null
    }
  }
}

# -------------------- CPU Benchmark (7-Zip) --------------------
function Run-7z-Benchmark {
  param([string]$SevenZipExe, [int]$workers, [int]$targetSec)
  $arguments = @("b", "-mmt=$workers")
  $out = & $SevenZipExe @arguments 2>&1
  Write-Host "7-Zip Benchmark Output:"
  $out | ForEach-Object { Write-Host $_ }
  # MIPS extrahieren
  $regex = "([0-9]+(\.[0-9]+)?)\s*MIPS"
  $compLine = ($out -split "`r?`n") | Where-Object { $_ -match "(?i)compress(ing)?\s*:" } | Select-Object -Last 1
  $decoLine = ($out -split "`r?`n") | Where-Object { $_ -match "(?i)decompress(ing)?\s*:" } | Select-Object -Last 1
  $totLine  = ($out -split "`r?`n") | Where-Object { $_ -match "(?i)\b(tot|total)\b" } | Select-Object -Last 1

  function Extract-Mips($line) {
    if (-not $line) { return $null }
    $m = [regex]::Match($line, $regex, "IgnoreCase")
    if ($m.Success) { return [double]$m.Groups[1].Value } else { return $null }
  }

  [ordered]@{
    tool = "7zip"
    workers = $workers
    duration_s = $targetSec
    compress_mips = if ($compLine) {
      $fields = $compLine -split "\s+"
      [double]($fields[-2])
    } else { $null }
    decompress_mips = if ($decoLine) {
      $fields = $decoLine -split "\s+"
      [double]($fields[-2])
    } else { $null }
    total_mips = if ($totLine) {
      $fields = $totLine -split "\s+"
      [double]($fields[-1])
    } else { $null }
    raw_output = $out
  }
}

# -------------------- fio Jobs --------------------
function Run-FioJob($fioExe, $name, $rw, $bs, $size, $numjobs, $durationSec) {
  $arguments = @(
    "--name=$name","--ioengine=windowsaio","--rw=$rw","--bs=$bs","--size=$size",
    "--time_based=1","--runtime=$durationSec","--numjobs=$numjobs","--group_reporting=1",
    "--direct=1","--randrepeat=0","--exitall=1","--output-format=json","--thread=1","--unlink=1"
  )

function Get-MeanLatency($job, $type) {
    $typeObj = $job.$type
    if ($typeObj -and $typeObj.PSObject.Properties['clat'] -and $typeObj.clat.PSObject.Properties['mean']) {
        return $typeObj.clat.mean
    } elseif ($typeObj -and $typeObj.PSObject.Properties['lat'] -and $typeObj.lat.PSObject.Properties['mean']) {
        return $typeObj.lat.mean
    } else {
        return $null
    }
}

  $json = & $fioExe @arguments 2>&1
  if (-not $json) { return $null }
  $json = $json -join "`n"   
  # Debug-Ausgabe bei Fehler
  if ($json -notmatch "^{") {
    Write-Warning "fio-Ausgabe ist kein JSON! Ausgabe:"
    Write-Warning $json
    return $null
  }
  $obj = $json | ConvertFrom-Json

  $read_bw = ($obj.jobs | Where-Object { $_.read -and $_.read.bw } | ForEach-Object { $_.read.bw }) | Measure-Object -Sum | Select-Object -ExpandProperty Sum
  $write_bw = ($obj.jobs | Where-Object { $_.write -and $_.write.bw } | ForEach-Object { $_.write.bw }) | Measure-Object -Sum | Select-Object -ExpandProperty Sum
  $read_iops = ($obj.jobs | Where-Object { $_.read -and $_.read.iops } | ForEach-Object { $_.read.iops }) | Measure-Object -Sum | Select-Object -ExpandProperty Sum
  $write_iops = ($obj.jobs | Where-Object { $_.write -and $_.write.iops } | ForEach-Object { $_.write.iops }) | Measure-Object -Sum | Select-Object -ExpandProperty Sum
  $read_lat = ($obj.jobs | ForEach-Object { Get-MeanLatency $_ 'read' }) | Where-Object { $_ -ne $null } | Measure-Object -Average | Select-Object -ExpandProperty Average
  $write_lat = ($obj.jobs | ForEach-Object { Get-MeanLatency $_ 'write' }) | Where-Object { $_ -ne $null } | Measure-Object -Average | Select-Object -ExpandProperty Average
  
  
  
  [ordered]@{
    name = $name
    iops = [math]::Round($read_iops + $write_iops, 2)
    bw_MBps = [math]::Round((($read_bw + $write_bw) / 1024.0), 2)
    lat_mean_ms = if ($read_lat -and $write_lat) { [math]::Round((($read_lat + $write_lat)/2.0), 3) } else { $null }
  }
}

# ==================== Ablauf ====================
Ensure-Dir $WorkDir
Ensure-Dir $OutDir

# Speicherplatz-Check im WorkDir (mind. 12 GB)
$workDrive = (Get-Item $WorkDir).PSDrive.Name
$freeGB = [math]::Round((Get-PSDrive -Name $workDrive).Free / 1GB, 2)
if ($freeGB -lt 12) {
    Write-Host "❌ Nicht genug freier Speicherplatz im WorkDir-Laufwerk ($workDrive): $freeGB GB frei, mindestens 12 GB benötigt."
    exit 1
}

# Install / Locate tools
$SevenZipExe = Ensure-7Zip
$fioExe = Ensure-Fio

Write-Host "`n== CPU: 7-Zip Benchmark =="
$cpuRes = Run-7z-Benchmark -SevenZipExe $SevenZipExe -workers $CpuWorkers -targetSec $DurationSec

Write-Host "`n== RAM: .NET Memory Bandwidth =="
$memRes = Run-MemBench -gb $MemGB -sec $DurationSec

Write-Host "`n== Disk: fio Tests =="
$diskJobs = @()
$diskJobs += Run-FioJob -fioExe $fioExe -name "4k_randread"  -rw "randread"  -bs "4k" -size "1G" -numjobs 4 -durationSec $DurationSec
$diskJobs += Run-FioJob -fioExe $fioExe -name "4k_randwrite" -rw "randwrite" -bs "4k" -size "1G" -numjobs 4 -durationSec $DurationSec
$diskJobs += Run-FioJob -fioExe $fioExe -name "1M_read"      -rw "read"      -bs "1M" -size "1G" -numjobs 2 -durationSec $DurationSec
$diskJobs += Run-FioJob -fioExe $fioExe -name "1M_write"     -rw "write"     -bs "1M" -size "1G" -numjobs 2 -durationSec $DurationSec
$diskJobs = $diskJobs | Where-Object { $_ -ne $null }

# Ergebnisobjekt
$result = [ordered]@{
  host = $env:COMPUTERNAME
  os = "Windows"
  timestamp = (Get-Date).ToUniversalTime().ToString("o")
  cpu = [ordered]@{
    tool = $cpuRes.tool
    workers = $CpuWorkers
    duration_s = $DurationSec
    bogo_ops_per_s = if ($cpuRes.total_mips) { [math]::Round($cpuRes.total_mips,2) } else { $null }  # Mapping: Total-MIPS
    rating_mips_total = $cpuRes.total_mips
    rating_mips_compress = $cpuRes.compress_mips
    rating_mips_decompress = $cpuRes.decompress_mips
  }
  memory = $memRes
  disk = @{ tool = "fio"; jobs = $diskJobs }
}

# Output
$jsonPath = Join-Path $OutDir "results.json"
$csvPath  = Join-Path $OutDir "results.csv"

$result | ConvertTo-Json -Depth 8 | Out-File -Encoding UTF8 $jsonPath

$csv = [PSCustomObject]@{
  host = $result.host; os = $result.os; timestamp = $result.timestamp
  cpu_total_mips = $result.cpu.rating_mips_total
  mem_MBps = $result.memory.mb_per_s
  randread_4k_iops = ($diskJobs | Where-Object name -eq "4k_randread").iops
  randwrite_4k_iops = ($diskJobs | Where-Object name -eq "4k_randwrite").iops
  read_1M_MBps = ($diskJobs | Where-Object name -eq "1M_read").bw_MBps
  write_1M_MBps = ($diskJobs | Where-Object name -eq "1M_write").bw_MBps
}
$csv | Export-Csv -NoTypeInformation -Encoding UTF8 $csvPath

Write-Host "`n✅ Fertig."
Write-Host "JSON: $jsonPath"
Write-Host "CSV : $csvPath"
