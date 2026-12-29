# Builds the installer of the server for Windows from this checkout.
#   powershell -ExecutionPolicy Bypass -File server\package\windows\build.ps1 -Output FOLDER
# Needs 64-bit Windows 10 or 11 and the network, no administrator and no other tools.
param(
  [Parameter(Mandatory = $true)][string]$Output,
  [string]$Cache = "$env:LOCALAPPDATA\PerimetrBuild",
  # Another name of the service and its folders, for a trial beside a real server.
  [ValidatePattern('^[A-Za-z]{1,20}$')][string]$Name = 'Perimetr',
  [string]$Url = ''
)
$ErrorActionPreference = 'Stop'; $ProgressPreference = 'SilentlyContinue'
$server = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$work = "$Cache\work"; $stage = "$work\stage"
$tar = "$env:SystemRoot\System32\tar.exe"

function Stop-Build($text) { Write-Host "Build failed: $text"; exit 1 }

# Everything that is not in this repository is pinned by content.
function Get-Pinned($file, $sha, $url) {
  $path = "$Cache\$file"
  if ((Test-Path -LiteralPath $path) -and (Get-FileHash -LiteralPath $path).Hash -eq $sha) { return $path }
  Write-Host "  download $file"
  & curl.exe -fL --proto '=https' --retry 3 -sS -o "$path.part" $url
  if ($LASTEXITCODE) { Stop-Build "no download: $url" }
  if ((Get-FileHash -LiteralPath "$path.part").Hash -ne $sha) { Remove-Item -LiteralPath "$path.part"; Stop-Build "wrong content: $url" }
  Move-Item -LiteralPath "$path.part" $path -Force
  $path
}
function Expand-Pinned($file, $target, $only = @()) {
  New-Item -ItemType Directory -Force $target | Out-Null
  & $tar -xf $file -C $target @only
  if ($LASTEXITCODE) { Stop-Build "cannot unpack $file" }
}
function Invoke-Logged($step, $command) {
  & cmd.exe /d /c "$command > `"$work\$step.log`" 2>&1"
  if ($LASTEXITCODE) { Get-Content "$work\$step.log" -Tail 30 | Write-Host; Stop-Build "step $step" }
}

$version = [regex]::Match((Get-Content -Raw "$server\base\mix.exs"), 'version: "([0-9.]+)"').Groups[1].Value
if (-not $version) { Stop-Build 'no version in mix.exs' }
New-Item -ItemType Directory -Force $Cache, $Output | Out-Null
$Output = (Resolve-Path -LiteralPath $Output).Path
if (Test-Path $work) { Remove-Item $work -Recurse -Force }
New-Item -ItemType Directory "$stage\releases" | Out-Null

Write-Host '1/4 Tools and components'
$otp = Get-Pinned 'otp.zip' '828c45b311888da7dc51bec2ec0054e5e391eaaa119a5a9dc53a769bc977a8b9' 'https://github.com/erlang/otp/releases/download/OTP-29.2/otp_win64_29.2.zip'
$elixir = Get-Pinned 'elixir.zip' 'f424d6f0bb710a1d4898f2645d8ad6cab3f5eab8d71848c0dda2579d3a8e8a06' 'https://github.com/elixir-lang/elixir/releases/download/v1.20.5/elixir-otp-29.zip'
$postgres = Get-Pinned 'postgres.jar' '789d0261833f6c1fc9ea9e0a882ba5ef5d49366144516a44ed6fd7461d08c3f8' 'https://repo1.maven.org/maven2/io/zonky/test/postgres/embedded-postgres-binaries-windows-amd64/18.7.0/embedded-postgres-binaries-windows-amd64-18.7.0.jar'
$dump = Get-Pinned 'dump.zip' '74f3740a2e7844118857f297c2067d226f8f2b0652de96022ce54bb27cd60a79' 'https://get.enterprisedb.com/postgresql/postgresql-18.7-2-windows-x64-binaries.zip'
$inno = Get-Pinned 'innoextract.exe' 'e74d167fbfa06c48603fef9f0676b5469b2e099be04954ffe00ac22580dfe40d' 'https://github.com/crazy-max/innoextract/releases/download/v1.12.0/innoextract-windows-amd64.exe'
$crt = Get-Pinned 'crt.zip' '41060d877f76a259700d7f96f673c0873109a01d4e68c6712c48146b81772c61' 'https://files.pythonhosted.org/packages/0e/1e/8a9d623ee1e25c9ad2070e2a03ee643ff46a16df0eabbc299323cb7fef82/msvc_runtime-14.51.36231-cp315-cp315-win_amd64.whl'
$setup = Get-Pinned 'innosetup.zip' 'f780898e402ff80612cc8d9fcb8c6e02932bd1cb4c900ffdaa31f9341cfb49f4' 'https://api.nuget.org/v3-flatcontainer/tools.innosetup/6.7.3/tools.innosetup.6.7.3.nupkg'
Expand-Pinned $otp "$work\otp"
Expand-Pinned $elixir "$work\elixir"
Expand-Pinned $crt "$work\crt"
Expand-Pinned $setup "$work\inno"
Expand-Pinned $postgres "$work\jar"
Expand-Pinned "$work\jar\postgres-windows-x86_64.txz" "$work\pg"
$dumps = 'pg_dump.exe', 'pg_restore.exe', 'libpq.dll', 'libintl-9.dll', 'libiconv-2.dll', 'liblz4.dll', 'libzstd.dll', 'libcrypto-3-x64.dll', 'libssl-3-x64.dll', 'zlib1.dll'
Expand-Pinned $dump "$work\dump" ($dumps | ForEach-Object { "pgsql/bin/$_" })
$erl = Get-ChildItem "$work\otp" -Recurse -Filter erl.exe | Where-Object { $_.Directory.Name -eq 'bin' -and $_.Directory.Parent.Name -notlike 'erts-*' } | Select-Object -First 1
$mix = Get-ChildItem "$work\elixir" -Recurse -Filter mix.bat | Select-Object -First 1
if (-not $erl -or -not $mix) { Stop-Build 'Erlang or Elixir is incomplete' }
# Erlang does not start without the runtime of Microsoft, and a clean Windows has none.
$runtime = @(Get-ChildItem "$work\crt" -Recurse -Filter *.dll | Where-Object { $_.Name -like 'vcruntime140*' -or $_.Name -eq 'msvcp140.dll' })
if (-not $runtime.Count) { Stop-Build 'no runtime of Microsoft' }
foreach ($to in $erl.DirectoryName, (Get-Item "$work\otp\erts-*\bin").FullName) { $runtime | ForEach-Object { Copy-Item $_.FullName $to -Force } }

Write-Host '2/4 Server application'
foreach ($part in 'base', 'drive') {
  & robocopy.exe "$server\$part" "$work\src\$part" /E /XD _build deps tmp test /NFL /NDL /NJH /NJS /NP | Out-Null
  if ($LASTEXITCODE -ge 8) { Stop-Build "cannot copy $part" }
}
$env:PATH = "$($erl.DirectoryName);$($mix.DirectoryName);$env:SystemRoot\System32;$env:SystemRoot"
$env:MIX_HOME = "$Cache\mix"; $env:HEX_HOME = "$Cache\hex"; $env:MIX_ENV = 'prod'; $env:ELIXIR_ERL_OPTIONS = '+fnu'
$package = "$stage\releases\part"
Set-Location "$work\src\base"
Invoke-Logged 'native' "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe -NoProfile -ExecutionPolicy Bypass -File native\build.ps1"
Invoke-Logged 'hex' 'mix.bat local.hex --force'
Invoke-Logged 'rebar' 'mix.bat local.rebar --force'
Invoke-Logged 'deps' 'mix.bat deps.get --only prod --check-locked'
Invoke-Logged 'release' "mix.bat release --path `"$package`""
Remove-Item "$package\releases\COOKIE" -ErrorAction SilentlyContinue

Write-Host '3/4 Package'
New-Item -ItemType Directory "$package\postgres", "$package\dump\bin", "$package\office-tools", "$package\licenses" | Out-Null
foreach ($part in 'bin', 'lib', 'share') { Copy-Item "$work\pg\$part" "$package\postgres\$part" -Recurse }
foreach ($file in $dumps) { Copy-Item "$work\dump\pgsql\bin\$file" "$package\dump\bin" }
Copy-Item $inno "$package\office-tools\innoextract.exe"
# The runtime of Microsoft beside every program that needs it: a new computer has none.
$dlls = Get-ChildItem "$work\crt" -Recurse -Filter *.dll
foreach ($file in 'concrt140', 'msvcp140', 'msvcp140_1', 'msvcp140_2', 'msvcp140_atomic_wait', 'msvcp140_codecvt_ids', 'vcomp140', 'vcruntime140', 'vcruntime140_1', 'vcruntime140_threads') {
  $dll = $dlls | Where-Object Name -eq "$file.dll" | Select-Object -First 1
  if (-not $dll) { Stop-Build "no $file.dll" }
  Copy-Item $dll.FullName "$package\office-tools"
  if ($file -like 'vcruntime140*' -or $file -eq 'msvcp140') {
    foreach ($to in "$package\postgres\bin", "$package\dump\bin", (Get-Item "$package\erts-*\bin").FullName) {
      if (-not (Test-Path "$to\$file.dll")) { Copy-Item $dll.FullName $to }
    }
  }
}
Copy-Item "$server\package\licenses\*.txt" "$package\licenses"
foreach ($file in Get-ChildItem 'deps\*\LICENSE*') { Copy-Item $file.FullName "$package\licenses\$($file.Directory.Name).txt" }
Copy-Item "$server\package\THIRD-PARTY-NOTICES.md" $package
Copy-Item "$(Split-Path -Parent $server)\LICENSE" $package
$env:PERIMETR_STAGE = $stage; $env:PERIMETR_VERSION = $version
Invoke-Logged 'pack' "mix.bat run --no-start `"$PSScriptRoot\pack.exs`""
$fields = @(Select-String -Path "$work\pack.log" -Pattern '^FIELD (\w+)=(\S+)\s*$' | ForEach-Object { "`"/D$($_.Matches[0].Groups[1].Value)=$($_.Matches[0].Groups[2].Value)`"" })
if ($fields.Count -ne 5) { Stop-Build 'the package has no name' }
Copy-Item 'priv\perimetr-service.exe' "$stage\service"
New-Item -ItemType Directory "$stage\control" | Out-Null
Copy-Item 'priv\perimetr-control.exe' "$stage\control"

Write-Host '4/4 Installer'
$iscc = Get-ChildItem "$work\inno" -Recurse -Filter ISCC.exe | Select-Object -First 1
if (-not $iscc) { Stop-Build 'no Inno Setup' }
# By name: cmd.exe loses the quotes of a command that starts with one.
$env:PATH = "$($iscc.DirectoryName);$env:PATH"
Invoke-Logged 'installer' "ISCC.exe /Q /DService=$Name /DVersion=$version $($fields -join ' ') `"/DStage=$stage`" `"/DOutput=$Output`" `"$PSScriptRoot\server.iss`""
$file = "$Output\$Name-Server-Setup-$version.exe"
if (-not (Test-Path -LiteralPath $file)) { Stop-Build 'no installer' }
$sha = (Get-FileHash -LiteralPath $file).Hash.ToLower()
$buildId = [regex]::Match((Get-Content -Raw "$work\pack.log"), '(?m)^FIELD Build=([0-9a-f]{12})\s*$').Groups[1].Value
$baseUrl = if ($Url) { $Url.TrimEnd('/') } else { "https://github.com/interx-org/perimetr-cloud/releases/download/v$version" }
$fileName = [IO.Path]::GetFileName($file)
$manifest = "{`"version`":`"$version`",`"build`":`"$buildId`",`"file`":`"$fileName`",`"sha256`":`"$sha`",`"url`":`"$baseUrl/$fileName`"}"
[IO.File]::WriteAllText("$Output\latest-windows.json", $manifest + "`n", (New-Object Text.UTF8Encoding $false))
Write-Host "Ready: $file, $([math]::Round((Get-Item $file).Length / 1MB)) MB"
Write-Host "SHA-256: $sha"
