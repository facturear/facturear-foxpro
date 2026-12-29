# Compila el SDK y corre test.prg con el runtime de Visual FoxPro 9, a traves de ParallelFox.exe (ver ci.yml)
$ErrorActionPreference = 'Stop'
$root = (Resolve-Path "$PSScriptRoot\..").Path
Set-Content "$root\test\now.txt" ([DateTimeOffset]::UtcNow.ToUnixTimeSeconds())
$fox = (New-Object -ComObject ParallelFox.Application).VFP
$fox.DoCmd('SET RESOURCE OFF')
$fox.DoCmd('SET LOGERRORS ON')
foreach ($file in 'src\facturear.prg', 'test\test.prg', 'examples\emitir.prg', 'examples\lote.prg') {
  $fox.DoCmd("COMPILE '$root\$file'")
  $errors = [IO.Path]::ChangeExtension("$root\$file", 'err')
  if (Test-Path $errors) { Get-Content $errors; throw "$file no compila" }
}
$fox.DoCmd("DO '$root\test\test.prg' WITH '$root'")
Get-Content "$root\test\test.log" -Encoding 1252
if ((Get-Content "$root\test\test.log" -Tail 1) -ne 'TODO BIEN') { exit 1 }
