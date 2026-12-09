$ErrorActionPreference='Stop'
$root=Split-Path (Split-Path $PSScriptRoot -Parent) -Parent
function Assert($ok,$message){if(-not $ok){throw $message}}

# Desde PowerShell 7.6.11, un bloque con .GetNewClosure() creado dentro de un script lanzado con
# «& HDZnew.ps1» (así lo arranca la GUI) ya no encuentra las funciones de ese script: la fusión
# Dolby Vision falló con «Set-ProgresoFusion no se reconoce». En el motor y sus módulos, ningún
# cierre puede llamar a una función propia.
$archivos=@('HDZnew.ps1','HDZ-Capturas.ps1','HDZ-Core.ps1','HDZ-History.ps1','HDZ-Ocr.ps1','HDZ-Torrent.ps1','HDZ-Disco.ps1') |
    ForEach-Object { Join-Path $root $_ } | Where-Object { Test-Path -LiteralPath $_ }
$asts=@{}
foreach($f in $archivos){
    $tok=$null; $err=$null
    $asts[$f]=[Management.Automation.Language.Parser]::ParseFile($f,[ref]$tok,[ref]$err)
}
$propias=[Collections.Generic.HashSet[string]]::new([StringComparer]::OrdinalIgnoreCase)
foreach($a in $asts.Values){
    foreach($fn in $a.FindAll({param($n) $n -is [Management.Automation.Language.FunctionDefinitionAst]},$true)){ [void]$propias.Add($fn.Name) }
}
Assert ($propias.Contains('Set-ProgresoFusion')) 'No se encontró Set-ProgresoFusion: la prueba ya no mira el motor correcto'

$fallos=@()
foreach($f in $archivos){
    $cierres=$asts[$f].FindAll({param($n)
        $n -is [Management.Automation.Language.InvokeMemberExpressionAst] -and
        "$($n.Member)" -eq 'GetNewClosure' -and
        $n.Expression -is [Management.Automation.Language.ScriptBlockExpressionAst]},$true)
    foreach($c in $cierres){
        foreach($cmd in $c.Expression.FindAll({param($n) $n -is [Management.Automation.Language.CommandAst]},$true)){
            $nombre=$cmd.GetCommandName()
            if($nombre -and $propias.Contains($nombre)){
                $fallos+="$(Split-Path -Leaf $f):$($cmd.Extent.StartLineNumber) llama a $nombre dentro de un GetNewClosure()"
            }
        }
    }
}
Assert ($fallos.Count -eq 0) ("Cierres que no verán las funciones del motor:`n  " + ($fallos -join "`n  "))

# Comprobación real del mismo patrón que la fusión: lanzador con «&» → función del motor →
# Invoke-ProcesoMonitorizado → callback que llama a otra función del motor.
$tmp=Join-Path ([IO.Path]::GetTempPath()) ("hdz_cierres_" + [guid]::NewGuid().ToString('N'))
New-Item -ItemType Directory -Path $tmp | Out-Null
try {
    $motor=Join-Path $tmp 'motor.ps1'; $lanzador=Join-Path $tmp 'lanzador.ps1'
    $src=Get-Content -LiteralPath (Join-Path $root 'HDZnew.ps1') -Raw
    $m=[regex]::Match($src,'(?ms)^function Invoke-ProcesoMonitorizado\b.*?^}')
    Assert $m.Success 'No se encontró Invoke-ProcesoMonitorizado en HDZnew.ps1'
    @"
$($m.Value)
function Set-ProgresoFusion([int]`$pct, [string]`$fase) { `$script:visto++ }
function Probar {
    `$duracionTotal = 10.0
    `$cb = { param(`$line) if (`$line -match 'linea' -and `$duracionTotal -gt 0) { Set-ProgresoFusion 50 'x' } }
    `$exit = Invoke-ProcesoMonitorizado 'pwsh' @('-NoProfile','-Command','[Console]::Error.WriteLine(''linea'')') `$cb
    "exit=`$exit visto=`$script:visto"
}
`$script:visto = 0
try { Probar } catch { "FALLO: `$(`$_.Exception.Message)" }
"@ | Set-Content -LiteralPath $motor -Encoding utf8
    "& '$motor'" | Set-Content -LiteralPath $lanzador -Encoding utf8
    $salida="$(pwsh -NoProfile -ExecutionPolicy Bypass -File $lanzador)"
    Assert ($salida -match 'exit=0 visto=1') "El callback no llegó a la función del motor desde el lanzador: $salida"
} finally { Remove-Item -LiteralPath $tmp -Recurse -Force -ErrorAction SilentlyContinue }

Write-Host 'OK Test-CierresMotor'
