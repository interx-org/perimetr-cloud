# Builds the Windows helpers with the compiler that is part of Windows itself.
$ErrorActionPreference = 'Stop'
$csc = Join-Path $env:SystemRoot 'Microsoft.NET\Framework64\v4.0.30319\csc.exe'
$priv = Join-Path $PSScriptRoot '..\priv'
$common = '/nologo', '/warn:4', '/warnaserror+', '/optimize+', '/platform:x64', '/target:exe'
& $csc $common "/out:$priv\perimetr-run.exe" (Join-Path $PSScriptRoot 'perimetr-run.cs') (Join-Path $PSScriptRoot 'container.cs')
if ($LASTEXITCODE) { exit $LASTEXITCODE }
& $csc $common /r:System.ServiceProcess.dll "/out:$priv\perimetr-service.exe" (Join-Path $PSScriptRoot 'perimetr-service.cs')
if ($LASTEXITCODE) { exit $LASTEXITCODE }
$window = '/nologo', '/warn:4', '/warnaserror+', '/optimize+', '/platform:x64', '/target:winexe', '/codepage:65001'
& $csc $window /r:System.ServiceProcess.dll /r:System.Windows.Forms.dll /r:System.Drawing.dll "/win32manifest:$(Join-Path $PSScriptRoot 'perimetr-control.manifest')" "/out:$priv\perimetr-control.exe" (Join-Path $PSScriptRoot 'perimetr-control.cs')
exit $LASTEXITCODE
